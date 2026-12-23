// Packages/EditorKit/Tests/EditorKitTests/GPUFrameCompositorTests.swift

import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
@testable import EditorKit

@Suite("GPU FrameCompositor Target-Resolution Blur & Zero-Readback Canvas", .serialized)
struct GPUFrameCompositorTests {

    private func makeMetalCIContext() -> CIContext {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [.useSoftwareRenderer: false])
        }
        return CIContext()
    }

    private func renderRGBA8(_ image: CIImage, width: Int, height: Int, context: CIContext? = nil) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        (context ?? makeMetalCIContext()).render(
            image,
            toBitmap: &bytes,
            rowBytes: width * 4,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            format: .RGBA8,
            colorSpace: colorSpace
        )
        return bytes
    }

    @Test("Target-resolution blur routes downscaled & moderate-zoom frames to renderSize and keeps upscaled zoom on full precision")
    func targetResolutionBlurRouting() {
        let size4K = CGSize(width: 3840, height: 2160)
        let style = BackgroundStyle(enabled: false)

        // 4K -> 720p (outputScale = 1/3)
        let comp720p = FrameCompositor(sourceSize: size4K, backgroundStyle: style, outputScale: 1.0 / 3.0)
        #expect(comp720p.debugUsesTargetResolutionBlur(zoomTransform: .identity) == true)
        #expect(comp720p.debugUsesTargetResolutionBlur(
            zoomTransform: FrameTransform(scale: 1.8, translateX: 0.5, translateY: 0.5)
        ) == true)
        #expect(comp720p.debugUsesTargetResolutionBlur(
            zoomTransform: FrameTransform(scale: 3.0, translateX: 0.5, translateY: 0.5)
        ) == true)
        // 4.0x zoom on 1/3 scale -> combinedScale = 1.333 > 1.0 -> full precision before zoom.
        #expect(comp720p.debugUsesTargetResolutionBlur(
            zoomTransform: FrameTransform(scale: 4.0, translateX: 0.5, translateY: 0.5)
        ) == false)

        // Full 1.0x outputScale always stays on full-precision source space.
        let compFull = FrameCompositor(sourceSize: size4K, backgroundStyle: style, outputScale: 1.0)
        #expect(compFull.debugUsesTargetResolutionBlur(zoomTransform: .identity) == false)
        #expect(compFull.debugUsesTargetResolutionBlur(
            zoomTransform: FrameTransform(scale: 2.0, translateX: 0.5, translateY: 0.5)
        ) == false)
    }

    @Test("Target-resolution blur produces visually equivalent output with sharp outside edges and zero border bleed", arguments: [
        FrameTransform.identity,
        FrameTransform(scale: 1.5, translateX: 0.5, translateY: 0.5),
        FrameTransform(scale: 1.8, translateX: 0.30, translateY: 0.35),
    ])
    func targetResolutionBlurVisualParity(zoom: FrameTransform) {
        let sourceSize = CGSize(width: 1200, height: 800)
        let outputScale: CGFloat = 0.5 // renderSize = 600x400; max combined scale = 0.9 <= 1.0
        let renderW = 600
        let renderH = 400

        // High-contrast rasterized checkerboard (pixel-backed like a real decoded video frame)
        // so any unblurred leak or over-blurring stands out cleanly.
        let ctx = makeMetalCIContext()
        let proceduralChecker = CIImage(color: .white).applyingFilter("CICheckerboardGenerator", parameters: [
            "inputColor0": CIColor.white,
            "inputColor1": CIColor.black,
            "inputWidth": 32,
            "inputSharpness": 1,
        ]).cropped(to: CGRect(origin: .zero, size: sourceSize))
        let checkerCG = ctx.createCGImage(proceduralChecker, from: CGRect(origin: .zero, size: sourceSize))!
        let checker = CIImage(cgImage: checkerCG)

        // Target blur region overlaps left edge when zoomed into (0.30, 0.35) to verify unclamped rect mapping.
        let blurRect = NormalizedRect(x: 0.01, y: 0.20, width: 0.35, height: 0.40)
        let blurEffect = RecordingEffectSegment(
            startTime: 0,
            endTime: 2,
            payload: .blur(BlurEffectPayload(rect: blurRect, radius: 24))
        )

        let compositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: outputScale,
            prefersGPULiveShadow: true
        )
        #expect(compositor.debugUsesTargetResolutionBlur(zoomTransform: zoom) == true)

        let composed = compositor.compose(
            frame: checker,
            zoomTransform: zoom,
            cursorPosition: nil,
            cursorImage: nil,
            blurEffects: [blurEffect],
            time: 1.0
        )
        #expect(composed.extent == CGRect(x: 0, y: 0, width: renderW, height: renderH))

        let bytes = renderRGBA8(composed, width: renderW, height: renderH, context: ctx)
        let unblurredBytes = renderRGBA8(
            compositor.compose(frame: checker, zoomTransform: zoom, cursorPosition: nil, cursorImage: nil),
            width: renderW,
            height: renderH,
            context: ctx
        )

        // Compare blurred interior against full-res reference downscaled to 600x400.
        let refCompositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: BackgroundStyle(enabled: false),
            outputScale: 1.0
        )
        let refFull = refCompositor.compose(
            frame: checker,
            zoomTransform: zoom,
            cursorPosition: nil,
            cursorImage: nil,
            blurEffects: [blurEffect],
            time: 1.0
        )
        let refDownscaled = refFull
            .transformed(by: CGAffineTransform(scaleX: outputScale, y: outputScale))
            .cropped(to: CGRect(x: 0, y: 0, width: renderW, height: renderH))
        let refBytes = renderRGBA8(refDownscaled, width: renderW, height: renderH, context: ctx)

        let mapped = blurRect.transformed(by: zoom)
        let mappedTopDown = CGRect(
            x: mapped.x * Double(renderW),
            y: mapped.y * Double(renderH),
            width: mapped.width * Double(renderW),
            height: mapped.height * Double(renderH)
        )
        let interiorRect = mappedTopDown.insetBy(dx: 4, dy: 4)
        let outsideGuardRect = mappedTopDown.insetBy(dx: -2, dy: -2)

        var interiorDiffSum = 0
        var interiorCount = 0
        var outsideMismatchCount = 0
        var firstMismatches: [String] = []
        for y in 0..<renderH {
            for x in 0..<renderW {
                let pt = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let idx = (y * renderW + x) * 4
                if interiorRect.contains(pt) {
                    interiorDiffSum += abs(Int(bytes[idx]) - Int(refBytes[idx]))
                    interiorCount += 1
                } else if !outsideGuardRect.contains(pt) {
                    if abs(Int(bytes[idx]) - Int(unblurredBytes[idx])) > 1 {
                        outsideMismatchCount += 1
                        if firstMismatches.count < 8 {
                            firstMismatches.append("(\(x),\(y)): blurred=\(bytes[idx]) unblurred=\(unblurredBytes[idx])")
                        }
                    }
                }
            }
        }
        #expect(interiorCount > 100)
        let interiorMAD = Double(interiorDiffSum) / Double(max(1, interiorCount))
        #expect(interiorMAD < 8.0, "Target-resolution blur interior diverged from full-res reference: MAD=\(interiorMAD)")
        #expect(outsideMismatchCount == 0, "Pixels outside blur rect must remain identical to unblurred frame (mappedTopDown=\(mappedTopDown), samples=\(firstMismatches))")

        // Interior of transformed blur region must have low contrast (smoothly blurred).
        let interiorX = max(8, min(renderW - 9, Int(((mapped.x + mapped.width * 0.5) * Double(renderW)).rounded())))
        let interiorY = max(8, min(renderH - 9, Int(((mapped.y + mapped.height * 0.5) * Double(renderH)).rounded())))
        var minVal = 255
        var maxVal = 0
        for dy in -6...6 {
            for dx in -6...6 {
                let v = Int(bytes[((interiorY + dy) * renderW + (interiorX + dx)) * 4])
                minVal = min(minVal, v)
                maxVal = max(maxVal, v)
            }
        }
        #expect(maxVal - minVal < 30, "Expected smooth blurred interior at (\(interiorX),\(interiorY)), got range \(minVal)...\(maxVal)")
    }

    @Test("Target-resolution blur completely off-screen under zoom skips work and leaves frame untouched")
    func targetResolutionBlurOffScreenUnderZoom() {
        let sourceSize = CGSize(width: 800, height: 600)
        let outputScale: CGFloat = 0.5
        let renderW = 400
        let renderH = 300

        let checker = CIImage(color: .white).applyingFilter("CICheckerboardGenerator", parameters: [
            "inputColor0": CIColor.white,
            "inputColor1": CIColor.black,
            "inputWidth": 8,
            "inputSharpness": 1,
        ]).cropped(to: CGRect(origin: .zero, size: sourceSize))

        // Blur in bottom-right corner; zoom focuses on top-left corner so blur is completely off-screen.
        let offscreenBlur = RecordingEffectSegment(
            startTime: 0,
            endTime: 2,
            payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.85, y: 0.85, width: 0.14, height: 0.14), radius: 20))
        )
        let zoom = FrameTransform(scale: 2.0, translateX: 0.15, translateY: 0.15)
        let comp = FrameCompositor(sourceSize: sourceSize, backgroundStyle: BackgroundStyle(enabled: false), outputScale: outputScale)
        #expect(comp.debugUsesTargetResolutionBlur(zoomTransform: zoom) == true)

        let withBlur = comp.compose(frame: checker, zoomTransform: zoom, cursorPosition: nil, cursorImage: nil, blurEffects: [offscreenBlur], time: 1.0)
        let withoutBlur = comp.compose(frame: checker, zoomTransform: zoom, cursorPosition: nil, cursorImage: nil, blurEffects: [], time: 1.0)

        let a = renderRGBA8(withBlur, width: renderW, height: renderH)
        let b = renderRGBA8(withoutBlur, width: renderW, height: renderH)
        #expect(a == b)
    }

    @Test("GPU-preferred FrameCompositor caches static gradient+shadow backdrop with zero CPU createCGImage shadow readback")
    func gpuPreferredZeroReadbackStaticBackdrop() throws {
        let style = BackgroundStyle(
            enabled: true,
            colorType: .gradient,
            gradientFrom: CodableColor(red: 0.15, green: 0.25, blue: 0.85),
            gradientTo: CodableColor(red: 0.85, green: 0.25, blue: 0.45),
            gradientAngle: 135,
            padding: 36,
            cornerRadius: 20,
            shadowEnabled: true,
            shadowRadius: 16,
            shadowOpacity: 0.713
        )
        let sourceSize = CGSize(width: 640, height: 360)

        // 1. GPU-preferred compositor MUST NOT touch CPU shadowCache (zero createCGImage readback).
        let beforeCount = FrameCompositor.shadowCacheStats().count
        let gpuCompositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: style,
            outputScale: 0.5,
            prefersGPULiveShadow: true
        )
        let afterCount = FrameCompositor.shadowCacheStats().count
        #expect(afterCount <= beforeCount,
                "prefersGPULiveShadow:true must never add entries to the CPU shadowCache")
        #expect(gpuCompositor.debugCachedShadow != nil)
        #expect(gpuCompositor.debugCachedStaticBackdrop != nil)
        #expect(gpuCompositor.debugCachedStaticBackdrop?.extent == CGRect(origin: .zero, size: gpuCompositor.outputSize))

        // 2. Verify rendered pixels contain video content, gradient canvas corners, and feathered drop shadow.
        let source = CIImage(color: CIColor(red: 0.2, green: 0.8, blue: 0.3, alpha: 1))
            .cropped(to: CGRect(origin: .zero, size: sourceSize))
        let outW = Int(gpuCompositor.outputSize.width)
        let outH = Int(gpuCompositor.outputSize.height)
        let ctx = makeMetalCIContext()
        let gpuOut = renderRGBA8(
            gpuCompositor.compose(frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil),
            width: outW,
            height: outH,
            context: ctx
        )
        // Render identical setup with shadow disabled to verify the cached GPU shadow actually darkens padding.
        var noShadowStyle = style
        noShadowStyle.shadowEnabled = false
        let noShadowComp = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: noShadowStyle,
            outputScale: 0.5,
            prefersGPULiveShadow: true
        )
        #expect(noShadowComp.debugCachedStaticBackdrop != nil)
        let noShadowOut = renderRGBA8(
            noShadowComp.compose(frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil),
            width: outW,
            height: outH,
            context: ctx
        )

        func rgb(_ bytes: [UInt8], _ x: Int, _ yFromBottom: Int) -> (r: Int, g: Int, b: Int) {
            let row = outH - 1 - yFromBottom
            let i = (row * outW + x) * 4
            return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
        }

        // Center is green video content.
        let center = rgb(gpuOut, outW / 2, outH / 2)
        #expect(center.g > 180 && center.r < 90)

        // Just below the bottom edge of frameRect, drop shadow darkens the gradient backdrop.
        let frameRect = gpuCompositor.debugFrameRect
        let probeX = Int(frameRect.midX)
        let probeY = max(1, Int(frameRect.minY) - 3)
        let shadowed = rgb(gpuOut, probeX, probeY)
        let unshadowed = rgb(noShadowOut, probeX, probeY)
        let shadowedLuma = shadowed.r + shadowed.g + shadowed.b
        let unshadowedLuma = unshadowed.r + unshadowed.g + unshadowed.b
        #expect(shadowedLuma + 40 < unshadowedLuma,
                "Expected cached GPU drop shadow to darken backdrop below frame: shadowed=\(shadowed) unshadowed=\(unshadowed)")

        // 3. Liquid glass background keeps dynamic canvas (cachedStaticBackdrop == nil) while still caching GPU shadow.
        var glassStyle = style
        glassStyle.colorType = .liquidGlass
        let glassCompositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: glassStyle,
            outputScale: 0.5,
            prefersGPULiveShadow: true
        )
        #expect(glassCompositor.debugCachedStaticBackdrop == nil)
        #expect(glassCompositor.debugCachedShadow != nil)
    }

    @Test("Benchmark: 4K->720p target-resolution blur + GPU-cached backdrop rendering")
    func bench4KTo720pGPUCompositing() {
        let size4K = CGSize(width: 3840, height: 2160)
        let style = BackgroundStyle(
            enabled: true,
            colorType: .gradient,
            gradientFrom: CodableColor(red: 0.1, green: 0.2, blue: 0.7),
            gradientTo: CodableColor(red: 0.6, green: 0.2, blue: 0.8),
            gradientAngle: 135,
            padding: 48,
            cornerRadius: 16,
            shadowEnabled: true,
            shadowRadius: 18,
            shadowOpacity: 0.6
        )
        let blur = [
            RecordingEffectSegment(
                startTime: 0,
                endTime: 10,
                payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.1, y: 0.1, width: 0.25, height: 0.15), radius: 18))
            )
        ]
        let partitioned = FrameCompositor.PartitionedEffects(effects: blur)
        let frame4K = CIImage(color: .white).applyingFilter("CICheckerboardGenerator", parameters: [
            "inputColor0": CIColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1),
            "inputColor1": CIColor(red: 0.9, green: 0.9, blue: 0.95, alpha: 1),
            "inputWidth": 32,
            "inputSharpness": 1,
        ]).cropped(to: CGRect(origin: .zero, size: size4K))
        let ctx = makeMetalCIContext()
        let clock = ContinuousClock()

        // Init timing (zero CPU readback).
        let initStart = clock.now
        let comp = FrameCompositor(
            sourceSize: size4K,
            backgroundStyle: style,
            outputScale: 1280.0 / 3936.0,
            prefersGPULiveShadow: true
        )
        let initElapsed = clock.now - initStart
        let initMs = Double(initElapsed.components.seconds) * 1_000.0 + Double(initElapsed.components.attoseconds) / 1e15

        let outW = Int(comp.outputSize.width)
        let outH = Int(comp.outputSize.height)
        var pbOpt: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            outW,
            outH,
            kCVPixelFormatType_32BGRA,
            [
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            ] as CFDictionary,
            &pbOpt
        )
        let pb = pbOpt!
        let bounds = CGRect(origin: .zero, size: comp.outputSize)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        // Warmup frame (populates GPU-cached static backdrop intermediate).
        let warmImg = comp.compose(
            frame: frame4K,
            zoomTransform: FrameTransform(scale: 1.5, translateX: 0.5, translateY: 0.5),
            cursorPosition: nil,
            cursorImage: nil,
            time: 0.5,
            partitionedEffects: partitioned
        )
        ctx.render(warmImg, to: pb, bounds: bounds, colorSpace: sRGB)

        let frames = 30
        let renderStart = clock.now
        for i in 0..<frames {
            let t = Double(i) / 30.0
            let zoom = FrameTransform(scale: 1.0 + 0.8 * (Double(i) / Double(frames)), translateX: 0.5, translateY: 0.5)
            let img = comp.compose(
                frame: frame4K,
                zoomTransform: zoom,
                cursorPosition: nil,
                cursorImage: nil,
                time: t,
                partitionedEffects: partitioned
            )
            ctx.render(img, to: pb, bounds: bounds, colorSpace: sRGB)
        }
        let renderElapsed = clock.now - renderStart
        let renderMs = Double(renderElapsed.components.seconds) * 1_000.0 + Double(renderElapsed.components.attoseconds) / 1e15
        let fps = Double(frames) / (renderMs / 1000.0)
        print(String(format: "[BENCH][EditorKit] FrameCompositor 4K->720p GPU init=%.3f ms, 30 frames=%.2f ms (%.2f ms/f, %.1f fps)", initMs, renderMs, renderMs / Double(frames), fps))
        #expect(renderMs > 0)
    }
}
