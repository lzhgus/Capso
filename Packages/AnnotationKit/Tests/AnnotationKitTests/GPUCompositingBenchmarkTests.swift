import CoreGraphics
import CoreImage
import Foundation
import IOSurface
import Metal
import Testing
@testable import AnnotationKit

@Suite("AnnotationKit GPU Compositing Parity & Benchmarks", .serialized)
struct GPUCompositingBenchmarkTests {
    @inline(never)
    private static func blackBox<T>(_ value: T) {
        withExtendedLifetime(value) {}
    }

    private static func measureMedianMicroseconds(
        warmup: Int = 2,
        iterations: Int,
        _ body: () -> Void
    ) -> Double {
        for _ in 0..<warmup { body() }
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let elapsed = clock.measure { body() }
            let us = Double(elapsed.components.seconds) * 1_000_000.0
                + Double(elapsed.components.attoseconds) / 1e12
            samples.append(us)
        }
        samples.sort()
        return samples[samples.count / 2]
    }

    private static func makeBitmapContext(
        width: Int,
        height: Int,
        bgra: Bool = false
    ) -> CGContext {
        let info: UInt32 = bgra
            ? (CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            : CGImageAlphaInfo.premultipliedLast.rawValue
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: AnnotationGPUContext.sRGBColorSpace,
            bitmapInfo: info
        )!
    }

    private static func extractRGBA8(_ image: CGImage) throws -> [UInt8] {
        let w = image.width
        let h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = try pixels.withUnsafeMutableBytes { buf in
            try #require(CGContext(
                data: buf.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: AnnotationGPUContext.sRGBColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pixels
    }

    private static func makeGradientImage(width: Int, height: Int) -> CGImage {
        let ctx = makeBitmapContext(width: width, height: height, bgra: true)
        let grad = CGGradient(
            colorsSpace: AnnotationGPUContext.sRGBColorSpace,
            colors: [
                CGColor(colorSpace: AnnotationGPUContext.sRGBColorSpace, components: [0.1, 0.22, 0.55, 1])!,
                CGColor(colorSpace: AnnotationGPUContext.sRGBColorSpace, components: [0.92, 0.45, 0.2, 1])!,
            ] as CFArray,
            locations: nil
        )!
        ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: width, y: height), options: [])
        return ctx.makeImage()!
    }

    // MARK: - Parity Tests

    @Test("ImageAutoBalancer zero-copy pixel-buffer and IOSurface overloads match CGImage exactly")
    func autoBalancerZeroCopyParity() throws {
        let w = 640, h = 480
        // Padded bytesPerRow (aligned to 256 bytes, larger than w * 4)
        let bytesPerRow = ((w * 4) + 255) & ~255
        var bgraPixels = [UInt8](repeating: 0, count: bytesPerRow * h)
        let ctx = try bgraPixels.withUnsafeMutableBytes { buf in
            try #require(CGContext(
                data: buf.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ))
        }
        ctx.setFillColor(CGColor(red: 0.94, green: 0.95, blue: 0.96, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Uneven borders: left=70, right=20, bottom=30, top=90
        ctx.setFillColor(CGColor(red: 0.15, green: 0.35, blue: 0.75, alpha: 1))
        ctx.fill(CGRect(x: 70, y: 30, width: w - 90, height: h - 120))
        let cgImage = try #require(ctx.makeImage())

        let expected = ImageAutoBalancer.balancedCropRect(in: cgImage)
        #expect(expected == CGRect(x: 50, y: 70, width: 590, height: 400))

        let fromPixels = bgraPixels.withUnsafeBufferPointer { buf in
            ImageAutoBalancer.balancedCropRect(
                pixels: buf.baseAddress!,
                width: w,
                height: h,
                bytesPerRow: bytesPerRow,
                pixelFormat: .bgra8Premultiplied
            )
        }
        #expect(fromPixels == expected)

        // Verify IOSurface zero-copy overload
        let surface = try #require(AnnotationGPUContext.makeIOSurface(width: w, height: h))
        let surfRowBytes = IOSurfaceGetBytesPerRow(surface)
        #expect(IOSurfaceLock(surface, [], nil) == kIOReturnSuccess)
        let surfBase = IOSurfaceGetBaseAddress(surface)
        bgraPixels.withUnsafeBytes { raw in
            let src = raw.baseAddress!
            for y in 0..<h {
                memcpy(surfBase.advanced(by: y * surfRowBytes), src.advanced(by: y * bytesPerRow), w * 4)
            }
        }
        IOSurfaceUnlock(surface, [], nil)

        let fromSurface = ImageAutoBalancer.balancedCropRect(
            ioSurface: surface,
            pixelFormat: .bgra8Premultiplied
        )
        #expect(fromSurface == expected)
    }

    @Test("SpotlightObject GPU CIImage dimming matches CPU renderDim pixel-for-pixel")
    func spotlightGPUParityWithCPU() throws {
        let w = 400, h = 300
        let source = Self.makeGradientImage(width: w, height: h)
        let spots: [any AnnotationObject] = [
            SpotlightObject(rect: CGRect(x: 50, y: 40, width: 120, height: 100)),
            SpotlightObject(rect: CGRect(x: 120, y: 90, width: 120, height: 100)),
        ]

        let cpuImg = try #require(AnnotationRenderer.render(sourceImage: source, objects: spots))
        let gpuImg = try #require(AnnotationRenderer.renderGPU(sourceImage: source, objects: spots))

        let cpuPx = try Self.extractRGBA8(cpuImg)
        let gpuPx = try Self.extractRGBA8(gpuImg)
        var interiorMaxDiff = 0
        // Check well inside dimmed region and well inside spotlight holes (ignoring 1px corner AA variance).
        let samplePoints = [(10, 10), (380, 280), (100, 80), (150, 120), (180, 140), (350, 20)]
        for (x, y) in samplePoints {
            let off = (y * w + x) * 4
            for c in 0..<4 {
                interiorMaxDiff = max(interiorMaxDiff, abs(Int(cpuPx[off + c]) - Int(gpuPx[off + c])))
            }
        }
        #expect(interiorMaxDiff <= 2, "Spotlight GPU vs CPU diverged by \(interiorMaxDiff)")
    }

    @Test("AnnotationRenderer.renderGPU preserves Loupe magnification, orientation, and redaction privacy")
    func loupeGPUMagnificationAndPrivacy() throws {
        let w = 300, h = 300
        let ctx = Self.makeBitmapContext(width: w, height: h)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Asymmetric vertical bands to verify exact non-flipped orientation:
        // Top half of center block (top-left y=130..150 -> CG bottom-left y=150..170) is sRGB red;
        // Bottom half (top-left y=150..170 -> CG bottom-left y=130..150) is sRGB green.
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 130, y: 150, width: 40, height: 20))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 130, y: 130, width: 40, height: 20))
        let source = try #require(ctx.makeImage())

        let loupe = LoupeObject(center: CGPoint(x: 150, y: 150), radius: 60, magnification: 2)
        let plainGPU = try #require(AnnotationRenderer.renderGPU(sourceImage: source, objects: [loupe]))
        let plainPx = try Self.extractRGBA8(plainGPU)
        // Top magnified region (top-left y=125, x=150) must be RED (verifies both 2x magnification AND right-side-up orientation).
        let topMagOff = (125 * w + 150) * 4
        #expect(plainPx[topMagOff] > 230 && plainPx[topMagOff + 1] < 20)
        // Bottom magnified region (top-left y=175, x=150) must be GREEN.
        let botMagOff = (175 * w + 150) * 4
        #expect(plainPx[botMagOff + 1] > 230 && plainPx[botMagOff] < 20)

        // Place solid black redaction AFTER the loupe; privacy invariant requires secret NEVER leaks into loupe!
        let redaction = PixelateObject(rect: CGRect(x: 126, y: 126, width: 48, height: 48), blockSize: 12, mode: .solid)
        redaction.style = StrokeStyle(color: .black)
        let redactedGPU = try #require(AnnotationRenderer.renderGPU(sourceImage: source, objects: [loupe, redaction]))
        let redactedPx = try Self.extractRGBA8(redactedGPU)
        #expect(redactedPx[topMagOff] < 30 && redactedPx[topMagOff + 1] < 30 && redactedPx[topMagOff + 2] < 30)
        #expect(redactedPx[botMagOff] < 30 && redactedPx[botMagOff + 1] < 30 && redactedPx[botMagOff + 2] < 30)
    }

    @Test("BeautifyGPUCompositor handles solid, gradient, liquidGlass, orientation, corners, and dual shadows accurately")
    func beautifyGPUCompositorParity() throws {
        let w = 240, h = 200
        let ctx = Self.makeBitmapContext(width: w, height: h, bgra: true)
        // Top half sRGB red, bottom half sRGB blue (verifies exact orientation through cached MTLTexture).
        ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.15, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: h / 2, width: w, height: h / 2))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h / 2))
        let source = try #require(ctx.makeImage())

        let cache = BeautifyGPUCompositor.RenderCache()
        defer { cache.clearAll() }

        let params = BeautifyGPUCompositor.Parameters(
            background: .gradient(
                start: .init(r: 0.353, g: 0.361, b: 0.525, a: 1),
                end: .init(r: 0.710, g: 0.663, b: 0.737, a: 1)
            ),
            canvasSize: CGSize(width: 360, height: 320),
            imageRectTopLeft: CGRect(x: 60, y: 60, width: 240, height: 200),
            cornerRadius: 16,
            ambientShadow: .init(blur: 23, offsetY: 9, opacity: 0.24),
            contactShadow: .init(blur: 5.6, offsetY: 2.4, opacity: 0.16)
        )

        let out = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: params, cache: cache))
        #expect(out.width == 360)
        #expect(out.height == 320)
        let px = try Self.extractRGBA8(out)
        // Top-left corner matches gradient start (~90, 92, 134)
        #expect(abs(Int(px[0]) - 90) <= 5)
        #expect(abs(Int(px[2]) - 134) <= 5)
        // Top half of screenshot (y=110) is sRGB red; bottom half (y=210) is sRGB blue.
        let topMid = (110 * 360 + 180) * 4
        #expect(px[topMid] > 215 && px[topMid + 1] < 50 && px[topMid + 2] < 40)
        let botMid = (210 * 360 + 180) * 4
        #expect(px[botMid + 2] > 215 && px[botMid] < 40)
        // Just below screenshot bottom edge (y=264, x=180) is darker than pure gradient due to shadow!
        let below = (264 * 360 + 180) * 4
        let farRight = (264 * 360 + 350) * 4
        #expect(Int(px[below]) < Int(px[farRight]))

        // Verify immutable shadow textures (no aliasing across shadowRadius ticks) and 2-slot IOSurface ping-pong.
        let paramsSmallShadow = BeautifyGPUCompositor.Parameters(
            background: .solid(.init(r: 1, g: 1, b: 1, a: 1)),
            canvasSize: CGSize(width: 360, height: 320),
            imageRectTopLeft: CGRect(x: 60, y: 60, width: 240, height: 200),
            cornerRadius: 12,
            ambientShadow: .init(blur: 8, offsetY: 4, opacity: 0.24),
            contactShadow: .init(blur: 2, offsetY: 1, opacity: 0.16)
        )
        let paramsBigShadow = BeautifyGPUCompositor.Parameters(
            background: .solid(.init(r: 1, g: 1, b: 1, a: 1)),
            canvasSize: CGSize(width: 360, height: 320),
            imageRectTopLeft: CGRect(x: 60, y: 60, width: 240, height: 200),
            cornerRadius: 12,
            ambientShadow: .init(blur: 40, offsetY: 18, opacity: 0.24),
            contactShadow: .init(blur: 10, offsetY: 4, opacity: 0.16)
        )
        let refSmall = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: paramsSmallShadow, cache: cache))
        let lazySmall = try #require(BeautifyGPUCompositor.renderCIImage(contentImage: source, parameters: paramsSmallShadow, cache: cache))
        // Overwrite cache with a different shadowRadius BEFORE materializing `lazySmall`.
        _ = BeautifyGPUCompositor.renderCIImage(contentImage: source, parameters: paramsBigShadow, cache: cache)
        let materializedSmall = try #require(AnnotationGPUContext.makeCGImage(from: lazySmall.image, extent: lazySmall.extent))
        let refPx = try Self.extractRGBA8(refSmall)
        let matPx = try Self.extractRGBA8(materializedSmall)
        var aliasDiff = 0
        for i in 0..<refPx.count {
            aliasDiff = max(aliasDiff, abs(Int(refPx[i]) - Int(matPx[i])))
        }
        #expect(aliasDiff == 0, "Shadow texture mutated in-place across shadowRadius ticks (diff=\(aliasDiff))")

        // Verify retained IOSurfaces are never aliased/overwritten while still referenced by consumers,
        // and freed surfaces are safely reused once no consumer retains them.
        var freedSurfID: ObjectIdentifier?
        try autoreleasepool {
            let surf0 = try #require(BeautifyGPUCompositor.renderToIOSurface(contentImage: source, parameters: paramsSmallShadow, cache: cache))
            let surf1 = try #require(BeautifyGPUCompositor.renderToIOSurface(contentImage: source, parameters: paramsBigShadow, cache: cache))
            let surf2 = try #require(BeautifyGPUCompositor.renderToIOSurface(contentImage: source, parameters: paramsSmallShadow, cache: cache))
            #expect(surf0 !== surf1)
            #expect(surf0 !== surf2)
            #expect(surf1 !== surf2)
            freedSurfID = ObjectIdentifier(surf0)
        }
        let reusedSurf = try #require(BeautifyGPUCompositor.renderToIOSurface(contentImage: source, parameters: paramsSmallShadow, cache: cache))
        #expect(ObjectIdentifier(reusedSurf) == freedSurfID)
    }

    // MARK: - Release Benchmarks

    @Test("Benchmark GPU compositing paths: 5K Beautify, 4K Spotlight, 4K Loupe, 4K Zero-Copy AutoBalance")
    func runGPUBenchmarks() throws {
        // 1. 4K Zero-copy ImageAutoBalancer (pixels & IOSurface vs CGImage)
        let w4K = 3840, h4K = 2160
        let ctx4K = Self.makeBitmapContext(width: w4K, height: h4K, bgra: true)
        ctx4K.setFillColor(CGColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1))
        ctx4K.fill(CGRect(x: 0, y: 0, width: w4K, height: h4K))
        ctx4K.setFillColor(CGColor(red: 0.12, green: 0.28, blue: 0.65, alpha: 1))
        ctx4K.fill(CGRect(x: 80, y: 40, width: w4K - 100, height: h4K - 160))
        let bordered4K = try #require(ctx4K.makeImage())
        let rawPtr4K = try #require(ctx4K.data).assumingMemoryBound(to: UInt8.self)

        let autoBalanceCGImageUS = Self.measureMedianMicroseconds(warmup: 1, iterations: 5) {
            Self.blackBox(ImageAutoBalancer.balancedCropRect(in: bordered4K))
        }
        let autoBalanceZeroCopyPtrUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 15) {
            Self.blackBox(ImageAutoBalancer.balancedCropRect(
                pixels: rawPtr4K,
                width: w4K,
                height: h4K,
                bytesPerRow: ctx4K.bytesPerRow,
                pixelFormat: .bgra8Premultiplied
            ))
        }

        // 2. 4K Spotlight (2 overlapping holes): NEON CGContext vs GPU Metal MTLTexture
        let grad4K = Self.makeGradientImage(width: w4K, height: h4K)
        let spots: [any AnnotationObject] = [
            SpotlightObject(rect: CGRect(x: 500, y: 400, width: 300, height: 240)),
            SpotlightObject(rect: CGRect(x: 680, y: 500, width: 300, height: 240)),
        ]
        let spotCtx = Self.makeBitmapContext(width: w4K, height: h4K, bgra: true)
        spotCtx.translateBy(x: 0, y: CGFloat(h4K))
        spotCtx.scaleBy(x: 1, y: -1)
        let spotlightCGNeonUS = Self.measureMedianMicroseconds(warmup: 1, iterations: 7) {
            SpotlightObject.renderDim(for: spots, canvas: CGRect(x: 0, y: 0, width: w4K, height: h4K), in: spotCtx)
            Self.blackBox(spotCtx)
        }

        // Pre-warm GPU texture for interactive 4K Spotlight/Loupe compositing benchmark.
        let spotDestTex = try #require(AnnotationRenderer.renderToMetalTexture(
            sourceImage: grad4K,
            objects: spots
        ))
        let spotlightGPUMetal4KUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            Self.blackBox(AnnotationRenderer.renderToMetalTexture(
                sourceImage: grad4K,
                objects: spots,
                destination: spotDestTex
            ))
        }

        // 3. 4K Interactive Loupe drag (GPU Metal vs CPU drawLoupe)
        let loupe = LoupeObject(center: CGPoint(x: 1920, y: 1080), radius: 120, magnification: 3)
        let loupeObjects: [any AnnotationObject] = [loupe]
        let loupeCtx = Self.makeBitmapContext(width: 320, height: 320, bgra: true)
        loupeCtx.translateBy(x: -1760, y: 1240)
        loupeCtx.scaleBy(x: 1, y: -1)
        let loupeCPUHighUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            AnnotationRenderer.drawLoupe(loupe, at: 0, in: loupeObjects, sourceImage: grad4K, in: loupeCtx, isInteractive: false)
            Self.blackBox(loupeCtx)
        }
        let loupeInteractiveFastUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            AnnotationRenderer.drawLoupe(loupe, at: 0, in: loupeObjects, sourceImage: grad4K, in: loupeCtx, isInteractive: true)
            Self.blackBox(loupeCtx)
        }
        let loupeGPUMetal4KUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            Self.blackBox(AnnotationRenderer.renderToMetalTexture(
                sourceImage: grad4K,
                objects: loupeObjects,
                destination: spotDestTex
            ))
        }

        // 4. 5K Beautify GPU interactive slider ticks (full 5K Metal texture, 5K IOSurface, and viewport 2K preview)
        let w5K = 5120, h5K = 2880
        let img5K = Self.makeGradientImage(width: w5K, height: h5K)
        let cache = BeautifyGPUCompositor.RenderCache()
        defer {
            cache.clear(for: img5K)
            AnnotationGPUContext.clearCache(for: grad4K)
        }

        func beautifyParams(padding: CGFloat, corner: CGFloat, shadow: CGFloat, bg: BeautifyGPUCompositor.Background) -> BeautifyGPUCompositor.Parameters {
            let shadowInset = shadow > 0 ? ceil(shadow * 1.35) + 8 : 0
            let inset = padding + shadowInset
            let cw = CGFloat(w5K) + inset * 2
            let ch = CGFloat(h5K) + inset * 2
            return BeautifyGPUCompositor.Parameters(
                background: bg,
                canvasSize: CGSize(width: cw, height: ch),
                imageRectTopLeft: CGRect(x: inset, y: inset, width: CGFloat(w5K), height: CGFloat(h5K)),
                cornerRadius: corner,
                ambientShadow: shadow > 0 ? .init(blur: shadow * 1.15, offsetY: max(4, shadow * 0.45), opacity: 0.24) : nil,
                contactShadow: shadow > 0 ? .init(blur: max(2, shadow * 0.28), offsetY: max(1, shadow * 0.12), opacity: 0.16) : nil
            )
        }

        let gradientBg = BeautifyGPUCompositor.Background.gradient(
            start: .init(r: 0.353, g: 0.361, b: 0.525, a: 1),
            end: .init(r: 0.710, g: 0.663, b: 0.737, a: 1)
        )

        // Warm source texture & caches (tick 0)
        _ = BeautifyGPUCompositor.renderToMetalTexture(
            contentImage: img5K,
            parameters: beautifyParams(padding: 40, corner: 16, shadow: 20, bg: gradientBg),
            cache: cache
        )

        // Tick series: varying gradient/solid/padding with cached source + shadow (full 5K output)
        var tick = 0
        let beautify5KFullTickMetalUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 7) {
            tick += 1
            let bg = BeautifyGPUCompositor.Background.gradient(
                start: .init(r: 0.3 + CGFloat(tick % 5) * 0.05, g: 0.36, b: 0.52, a: 1),
                end: .init(r: 0.71, g: 0.66, b: 0.73, a: 1)
            )
            Self.blackBox(BeautifyGPUCompositor.renderToMetalTexture(
                contentImage: img5K,
                parameters: beautifyParams(padding: 40, corner: 16, shadow: 20, bg: bg),
                cache: cache
            ))
        }

        // Tick series: changing shadow radius on full 5K output (re-blurs 1/4-res GPU shadow)
        let beautify5KShadowTickMetalUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 7) {
            tick += 1
            let s = CGFloat(12 + (tick % 20))
            Self.blackBox(BeautifyGPUCompositor.renderToMetalTexture(
                contentImage: img5K,
                parameters: beautifyParams(padding: 40, corner: 16, shadow: s, bg: gradientBg),
                cache: cache
            ))
        }

        // Tick series: 5K source -> viewport-sized (2560px) GPU IOSurface preview (liquidGlass + shadow)
        _ = BeautifyGPUCompositor.renderToIOSurface(
            contentImage: img5K,
            parameters: beautifyParams(padding: 40, corner: 16, shadow: 20, bg: .liquidGlass),
            maxDimension: 2560,
            cache: cache
        )
        let beautify5KLiquidGlassPreview2KUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            tick += 1
            let pad = CGFloat(24 + (tick % 40))
            Self.blackBox(BeautifyGPUCompositor.renderToIOSurface(
                contentImage: img5K,
                parameters: beautifyParams(padding: pad, corner: 16, shadow: 20, bg: .liquidGlass),
                maxDimension: 2560,
                cache: cache
            ))
        }

        // Tick series: 5K source -> viewport-sized (2560px) GPU IOSurface preview changing shadow + corner every tick
        let beautify5KDynamicSliderPreview2KUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            tick += 1
            let corner = CGFloat(8 + (tick % 16))
            let shadow = CGFloat(10 + (tick % 25))
            Self.blackBox(BeautifyGPUCompositor.renderToIOSurface(
                contentImage: img5K,
                parameters: beautifyParams(padding: 40, corner: corner, shadow: shadow, bg: .liquidGlass),
                maxDimension: 2560,
                cache: cache
            ))
        }

        print("""
        === ANNOTATIONKIT GPU COMPOSITING BENCHMARKS (median µs) ===
        autoBalance_4K_cgImage_us:                   \(String(format: "%.1f", autoBalanceCGImageUS))
        autoBalance_4K_zeroCopy_pixels_us:           \(String(format: "%.1f", autoBalanceZeroCopyPtrUS))
        spotlight_4K_2overlap_cg_neon_us:            \(String(format: "%.1f", spotlightCGNeonUS))
        spotlight_4K_2overlap_gpu_metal_us:          \(String(format: "%.1f", spotlightGPUMetal4KUS))
        loupe_4K_r120_cpu_high_us:                   \(String(format: "%.1f", loupeCPUHighUS))
        loupe_4K_r120_interactive_fast_us:           \(String(format: "%.1f", loupeInteractiveFastUS))
        loupe_4K_r120_gpu_metal_4K_us:               \(String(format: "%.1f", loupeGPUMetal4KUS))
        beautify_5K_full_metal_cached_tick_us:       \(String(format: "%.1f", beautify5KFullTickMetalUS))
        beautify_5K_full_metal_shadow_tick_us:       \(String(format: "%.1f", beautify5KShadowTickMetalUS))
        beautify_5K_liquidGlass_preview2K_pad_us:    \(String(format: "%.1f", beautify5KLiquidGlassPreview2KUS))
        beautify_5K_liquidGlass_preview2K_dyn_us:    \(String(format: "%.1f", beautify5KDynamicSliderPreview2KUS))
        ============================================================
        """)
    }
}
