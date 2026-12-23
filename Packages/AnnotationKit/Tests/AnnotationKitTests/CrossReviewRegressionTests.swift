import CoreGraphics
import CoreImage
import Foundation
import IOSurface
import Metal
import Testing
@testable import AnnotationKit

@Suite("Cross-Review Regression Tests")
struct CrossReviewRegressionTests {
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

    private static func extractRGBA8(from surface: IOSurfaceRef) throws -> [UInt8] {
        let w = IOSurfaceGetWidth(surface)
        let h = IOSurfaceGetHeight(surface)
        let rowBytes = IOSurfaceGetBytesPerRow(surface)
        #expect(IOSurfaceLock(surface, .readOnly, nil) == kIOReturnSuccess)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let sOff = y * rowBytes + x * 4
                let dOff = (y * w + x) * 4
                // IOSurface is 32BGRA -> convert to RGBA
                out[dOff] = base[sOff + 2]
                out[dOff + 1] = base[sOff + 1]
                out[dOff + 2] = base[sOff]
                out[dOff + 3] = base[sOff + 3]
            }
        }
        return out
    }

    private static func extractRGBA8(from texture: MTLTexture) throws -> [UInt8] {
        let ci = try #require(CIImage(
            mtlTexture: texture,
            options: [.colorSpace: AnnotationGPUContext.sRGBColorSpace, .properties: [:]]
        ))
        let cg = try #require(AnnotationGPUContext.makeCGImage(
            from: ci,
            extent: CGRect(x: 0, y: 0, width: texture.width, height: texture.height),
            colorSpace: AnnotationGPUContext.sRGBColorSpace,
            deferred: false
        ))
        return try extractRGBA8(cg)
    }

    // MARK: - 1. ASTRA-PKG-2 & NEON-PKG-19: Sparse Overlay Fail-Closed, Uncropped Loupe Track, Centralized Outset

    @Test("ASTRA-PKG-2: sparse overlay allocation failure fails closed (never drops redactions or leaks to loupe)")
    func sparseOverlayAllocationFailureFailsClosed() throws {
        let ctx = Self.makeBitmapContext(width: 200, height: 200)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        let source = try #require(ctx.makeImage())

        let redaction = PixelateObject(rect: CGRect(x: 50, y: 50, width: 80, height: 80), blockSize: 12, mode: .solid)
        let loupe = LoupeObject(center: CGPoint(x: 90, y: 90), radius: 50, magnification: 2)

        // 1. Failure during flushPendingBatch (on-canvas redaction) must return nil.
        let batchFail = AnnotationRenderer.renderCIImageImpl(
            sourceImage: source,
            objects: [redaction],
            useCachedSourceTexture: false,
            sparseContextFactory: { _, _ in nil }
        )
        #expect(batchFail == nil)

        // 2. Failure during loupe laterRedactions must return nil (never sampling unredacted loupeBaseTrack).
        let laterRedactionFail = AnnotationRenderer.renderCIImageImpl(
            sourceImage: source,
            objects: [loupe, redaction],
            useCachedSourceTexture: false,
            sparseContextFactory: { _, _ in nil }
        )
        #expect(laterRedactionFail == nil)

        // 3. Genuinely off-canvas annotation returns .empty without allocating a context, so render succeeds.
        let offCanvas = RectangleObject(rect: CGRect(x: 500, y: 500, width: 40, height: 40))
        var factoryCalls = 0
        let offCanvasResult = AnnotationRenderer.renderCIImageImpl(
            sourceImage: source,
            objects: [offCanvas],
            useCachedSourceTexture: false,
            sparseContextFactory: { _, _ in
                factoryCalls += 1
                return nil
            }
        )
        #expect(offCanvasResult != nil)
        #expect(factoryCalls == 0)
    }

    @Test("NEON-PKG-19: loupe near crop boundary samples uncropped sourceImage pixels and outside-crop redactions matching CPU render")
    func loupeNearCropBoundarySamplesRealSourcePixels() throws {
        // 300x200 image: left half (x < 100) is bright green, right half (x >= 100) is white.
        let w = 300, h = 200
        let ctx = Self.makeBitmapContext(width: w, height: h)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: h))
        let source = try #require(ctx.makeImage())

        // Crop starts at x = 100; loupe centered at (110, 100) with radius 40, magnification 2
        // has sampleRect covering x = 88..132 (reaching into the green strip at x = 88..100!).
        // Magnified green pixels (x = 90..100 -> 2x around 110) land at output x = 70..90 in image space,
        // wait: (99 - 110) * 2 + 110 = 88 (outside crop), whereas with center at (115, 100), radius 50:
        // sample at x = 95 maps to (95 - 115) * 2 + 115 = 75 (outside crop),
        // sample at x = 98 maps to (98 - 115) * 2 + 115 = 81... wait: for it to appear INSIDE crop x >= 100,
        // we need (x_sample - center.x) * mag + center.x >= 100, while x_sample < 100!
        // Since mag > 1, if center.x > 100 and x_sample < 100, then (x_sample - center.x) < 0,
        // so magnified x is < x_sample < 100!
        // Conversely, if center.x < 100 (e.g. center at (95, 100), radius 50, crop at x = 100..250):
        // x_sample = 105 (white) maps to (105 - 95) * 2 + 95 = 115 (inside crop!), AND
        // x_sample = 99 (green, outside crop!) maps to (99 - 95) * 2 + 95 = 103 (INSIDE crop x = 100..250!).
        let cropRect = CGRect(x: 100, y: 0, width: 150, height: 200)
        let loupe = LoupeObject(center: CGPoint(x: 95, y: 100), radius: 50, magnification: 2)

        let cpuImg = try #require(AnnotationRenderer.render(sourceImage: source, objects: [loupe], cropRect: cropRect))
        let gpuImg = try #require(AnnotationRenderer.renderGPU(sourceImage: source, objects: [loupe], cropRect: cropRect))
        let cpuPx = try Self.extractRGBA8(cpuImg)
        let gpuPx = try Self.extractRGBA8(gpuImg)

        // Output pixel at crop-local x = 3 (image x = 103, y = 100) magnifies image x = 99 (GREEN outside crop!).
        let off = (100 * 150 + 3) * 4
        #expect(cpuPx[off + 1] > 230 && cpuPx[off] < 30, "CPU should sample green pixel outside crop")
        #expect(gpuPx[off + 1] > 230 && gpuPx[off] < 30, "GPU must also sample green pixel outside crop")

        // Now place a solid black redaction over the outside-crop green strip (x = 90..100) AFTER the loupe:
        // GPU must still redact it inside the loupe!
        let redaction = PixelateObject(rect: CGRect(x: 90, y: 60, width: 10, height: 80), blockSize: 10, mode: .solid)
        redaction.style = StrokeStyle(color: .black)
        let redactedGPU = try #require(AnnotationRenderer.renderGPU(
            sourceImage: source,
            objects: [loupe, redaction],
            cropRect: cropRect
        ))
        let redactedPx = try Self.extractRGBA8(redactedGPU)
        #expect(redactedPx[off] < 30 && redactedPx[off + 1] < 30 && redactedPx[off + 2] < 30)
    }

    @Test("NEON-PKG-19: centralized renderOutset prevents clipping tapered arrowheads in GPU render")
    func taperedArrowheadNotClippedInGPURender() throws {
        let w = 260, h = 200
        let ctx = Self.makeBitmapContext(width: w, height: h)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let source = try #require(ctx.makeImage())

        let arrow = ArrowObject(
            start: CGPoint(x: 100, y: 100),
            end: CGPoint(x: 110, y: 100),
            style: StrokeStyle(color: .red, lineWidth: 12, arrowHead: .tapered)
        )
        arrow.headLength = 60

        let cpuImg = try #require(AnnotationRenderer.render(sourceImage: source, objects: [arrow]))
        let gpuImg = try #require(AnnotationRenderer.renderGPU(sourceImage: source, objects: [arrow]))
        let cpuPx = try Self.extractRGBA8(cpuImg)
        let gpuPx = try Self.extractRGBA8(gpuImg)

        // Tapered head extends 1.3 * 60 = 78 px behind tip (to x = 32), which is 18 px past `bounds.minX` (40)!
        // Verify CPU and GPU agree across the entire arrow extent (including past bounds.minX).
        var maxDiff = 0
        for y in 40..<160 {
            for x in 20..<180 {
                let off = (y * w + x) * 4
                for c in 0..<3 {
                    maxDiff = max(maxDiff, abs(Int(cpuPx[off + c]) - Int(gpuPx[off + c])))
                }
            }
        }
        #expect(maxDiff <= 15, "Tapered arrowhead clipped or diverged between CPU and GPU (maxDiff=\(maxDiff))")
    }

    // MARK: - 2. ASTRA-PKG-8 / NEON-PKG-21: Duplicate-ID Undo / Lookup / Removal

    @Test("ASTRA-PKG-8 / NEON-PKG-21: adding same object twice and undoing once preserves lookup, selection, drag undo, and removal")
    @MainActor
    func duplicateIDUndoPreservesSurvivingObject() throws {
        let doc = AnnotationDocument(imageSize: CGSize(width: 400, height: 400))
        let rect = RectangleObject(rect: CGRect(x: 20, y: 30, width: 60, height: 40))

        doc.addObject(rect)
        doc.addObject(rect)
        #expect(doc.objects.count == 2)

        // Undo the second add: one instance of `rect` survives at index 0.
        doc.undo()
        #expect(doc.objects.count == 1)
        #expect(doc.objects[0] === rect)

        // Lookup & selection must still resolve the surviving object.
        doc.selectObject(id: rect.id)
        #expect(doc.selectedObject === rect)

        // moveObject by ID must still move the surviving object.
        doc.moveObject(id: rect.id, by: CGSize(width: 15, height: 10))
        #expect(rect.rect.origin == CGPoint(x: 35, y: 40))

        // Drag mutation tracking (`indexByTag`) must also work for the surviving object.
        doc.beginDrag()
        rect.rect.origin.x += 50
        doc.endDrag()
        #expect(rect.rect.origin.x == 85)
        doc.undo()
        let afterDragUndo = try #require(doc.objects.first as? RectangleObject)
        #expect(afterDragUndo.rect.origin.x == 35)

        // Removal by ID must remove the surviving object, and undo/redo must stay consistent.
        let survivingID = afterDragUndo.id
        doc.removeObject(id: survivingID)
        #expect(doc.objects.isEmpty)
        doc.undo()
        #expect(doc.objects.count == 1)
        doc.redo()
        #expect(doc.objects.isEmpty)
    }

    // MARK: - 3. NEON-PKG-14, NEON-PKG-15 / ASTRA-PKG-15, NEON-PKG-16: BeautifyGPUCompositor

    @Test("NEON-PKG-14: LiquidGlassKey distinguishes aspect ratios (16:9 vs 9:16) and downsample tiers")
    func liquidGlassKeyDistinguishesAspectRatiosAndTiers() throws {
        // Left half bright red, right half bright blue -> 16:9 vs 9:16 aspect-fill crop differs clearly!
        let ctx = Self.makeBitmapContext(width: 400, height: 400, bgra: true)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 400))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 200, y: 0, width: 200, height: 400))
        // Add a distinct green band at top/bottom to differentiate horizontal vs vertical aspect-fill.
        ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 320, width: 400, height: 80))
        let source = try #require(ctx.makeImage())

        let sharedCache = BeautifyGPUCompositor.RenderCache()
        defer { sharedCache.clearAll() }

        let wideParams = BeautifyGPUCompositor.Parameters(
            background: .liquidGlass,
            canvasSize: CGSize(width: 640, height: 360),
            imageRectTopLeft: CGRect(x: 270, y: 130, width: 100, height: 100),
            cornerRadius: 8,
            ambientShadow: nil,
            contactShadow: nil
        )
        let tallParams = BeautifyGPUCompositor.Parameters(
            background: .liquidGlass,
            canvasSize: CGSize(width: 360, height: 640),
            imageRectTopLeft: CGRect(x: 130, y: 270, width: 100, height: 100),
            cornerRadius: 8,
            ambientShadow: nil,
            contactShadow: nil
        )

        // Warm cache with 16:9, then render 9:16 on the SAME cache and compare against a fresh cache.
        _ = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: wideParams, cache: sharedCache))
        let tallShared = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: tallParams, cache: sharedCache))

        let freshCache = BeautifyGPUCompositor.RenderCache()
        defer { freshCache.clearAll() }
        let tallFresh = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: tallParams, cache: freshCache))

        let sharedPx = try Self.extractRGBA8(tallShared)
        let freshPx = try Self.extractRGBA8(tallFresh)
        var maxDiff = 0
        for i in 0..<sharedPx.count {
            maxDiff = max(maxDiff, abs(Int(sharedPx[i]) - Int(freshPx[i])))
        }
        #expect(maxDiff <= 2, "Switching 16:9 -> 9:16 reused stale LiquidGlass texture (maxDiff=\(maxDiff))")

        // Also check < 320 vs >= 320 downsample tier on same 1:1 aspect ratio.
        let smallParams = BeautifyGPUCompositor.Parameters(
            background: .liquidGlass,
            canvasSize: CGSize(width: 200, height: 200),
            imageRectTopLeft: CGRect(x: 80, y: 80, width: 40, height: 40),
            cornerRadius: 4,
            ambientShadow: nil,
            contactShadow: nil
        )
        let largeParams = BeautifyGPUCompositor.Parameters(
            background: .liquidGlass,
            canvasSize: CGSize(width: 400, height: 400),
            imageRectTopLeft: CGRect(x: 160, y: 160, width: 80, height: 80),
            cornerRadius: 4,
            ambientShadow: nil,
            contactShadow: nil
        )
        _ = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: smallParams, cache: sharedCache))
        let largeShared = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: largeParams, cache: sharedCache))
        let freshLargeCache = BeautifyGPUCompositor.RenderCache()
        defer { freshLargeCache.clearAll() }
        let largeFresh = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: largeParams, cache: freshLargeCache))
        let lsPx = try Self.extractRGBA8(largeShared)
        let lfPx = try Self.extractRGBA8(largeFresh)
        var tierMaxDiff = 0
        for i in 0..<lsPx.count {
            tierMaxDiff = max(tierMaxDiff, abs(Int(lsPx[i]) - Int(lfPx[i])))
        }
        #expect(tierMaxDiff <= 2, "Downsample tier switch (<320 -> >=320) reused wrong tier (maxDiff=\(tierMaxDiff))")
    }

    @Test("NEON-PKG-15 / ASTRA-PKG-15: retained textures/surfaces are never overwritten and concurrent multi-task renders are race-free")
    func renderCacheOwnershipAndConcurrentSafety() async throws {
        let ctx = Self.makeBitmapContext(width: 120, height: 100, bgra: true)
        ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 100))
        let source = try #require(ctx.makeImage())

        let cache = BeautifyGPUCompositor.RenderCache()
        defer { cache.clearAll() }

        func makeParams(_ color: BeautifyGPUCompositor.RGBAColor) -> BeautifyGPUCompositor.Parameters {
            BeautifyGPUCompositor.Parameters(
                background: .solid(color),
                canvasSize: CGSize(width: 240, height: 200),
                imageRectTopLeft: CGRect(x: 60, y: 50, width: 120, height: 100),
                cornerRadius: 12,
                ambientShadow: .init(blur: 20, offsetY: 8, opacity: 0.3),
                contactShadow: .init(blur: 6, offsetY: 2, opacity: 0.2)
            )
        }

        // 1. Retained MTLTexture consumers must not have pixels overwritten by subsequent renders.
        let redTex = try #require(BeautifyGPUCompositor.renderToMetalTexture(
            contentImage: source,
            parameters: makeParams(.init(r: 1, g: 0, b: 0, a: 1)),
            cache: cache
        ))
        let blueTex = try #require(BeautifyGPUCompositor.renderToMetalTexture(
            contentImage: source,
            parameters: makeParams(.init(r: 0, g: 0, b: 1, a: 1)),
            cache: cache
        ))
        #expect(ObjectIdentifier(redTex) != ObjectIdentifier(blueTex))
        let redTexPx = try Self.extractRGBA8(from: redTex)
        let blueTexPx = try Self.extractRGBA8(from: blueTex)
        #expect(redTexPx[0] > 230 && redTexPx[2] < 25, "Retained red MTLTexture was overwritten")
        #expect(blueTexPx[2] > 230 && blueTexPx[0] < 25, "Blue MTLTexture had wrong color")

        // 2. Retained IOSurface consumers (even 3+ held simultaneously) must not be overwritten.
        let surfR = try #require(BeautifyGPUCompositor.renderToIOSurface(
            contentImage: source,
            parameters: makeParams(.init(r: 1, g: 0, b: 0, a: 1)),
            cache: cache
        ))
        let surfG = try #require(BeautifyGPUCompositor.renderToIOSurface(
            contentImage: source,
            parameters: makeParams(.init(r: 0, g: 1, b: 0, a: 1)),
            cache: cache
        ))
        let surfB = try #require(BeautifyGPUCompositor.renderToIOSurface(
            contentImage: source,
            parameters: makeParams(.init(r: 0, g: 0, b: 1, a: 1)),
            cache: cache
        ))
        let pxR = try Self.extractRGBA8(from: surfR)
        let pxG = try Self.extractRGBA8(from: surfG)
        let pxB = try Self.extractRGBA8(from: surfB)
        #expect(pxR[0] > 230 && pxR[1] < 25 && pxR[2] < 25)
        #expect(pxG[1] > 230 && pxG[0] < 25 && pxG[2] < 25)
        #expect(pxB[2] > 230 && pxB[0] < 25 && pxB[1] < 25)

        // 3. Concurrent multi-task renders sharing the same RenderCache (with shadows + IOSurface + MTLTexture).
        let palette: [BeautifyGPUCompositor.RGBAColor] = [
            .init(r: 1, g: 0, b: 0, a: 1),
            .init(r: 0, g: 1, b: 0, a: 1),
            .init(r: 0, g: 0, b: 1, a: 1),
            .init(r: 1, g: 1, b: 0, a: 1),
            .init(r: 1, g: 0, b: 1, a: 1),
            .init(r: 0, g: 1, b: 1, a: 1),
            .init(r: 1, g: 0.5, b: 0, a: 1),
            .init(r: 0.5, g: 0, b: 1, a: 1),
        ]

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (idx, color) in palette.enumerated() {
                group.addTask {
                    let params = makeParams(color)
                    let expectedR = Int((color.r * 255).rounded())
                    let expectedG = Int((color.g * 255).rounded())
                    let expectedB = Int((color.b * 255).rounded())

                    for iter in 0..<4 {
                        if (idx + iter).isMultiple(of: 2) {
                            let surf = try #require(BeautifyGPUCompositor.renderToIOSurface(
                                contentImage: source,
                                parameters: params,
                                cache: cache
                            ))
                            let px = try Self.extractRGBA8(from: surf)
                            // Top-left corner (0, 0) is pure background.
                            #expect(abs(Int(px[0]) - expectedR) <= 10)
                            #expect(abs(Int(px[1]) - expectedG) <= 10)
                            #expect(abs(Int(px[2]) - expectedB) <= 10)
                            // Just below the card (y=154, x=120) must be darkened by shadow.
                            let below = (154 * 240 + 120) * 4
                            let cornerSum = Int(px[0]) + Int(px[1]) + Int(px[2])
                            let belowSum = Int(px[below]) + Int(px[below + 1]) + Int(px[below + 2])
                            #expect(belowSum < cornerSum - 10, "Shadow missing or unwritten under concurrent render")
                        } else {
                            let tex = try #require(BeautifyGPUCompositor.renderToMetalTexture(
                                contentImage: source,
                                parameters: params,
                                cache: cache
                            ))
                            let px = try Self.extractRGBA8(from: tex)
                            #expect(abs(Int(px[0]) - expectedR) <= 10)
                            #expect(abs(Int(px[1]) - expectedG) <= 10)
                            #expect(abs(Int(px[2]) - expectedB) <= 10)
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    @Test("NEON-PKG-16: compositeShadow scales pad per axis when imageRect size differs from contentSize")
    func compositeShadowScalesPadPerAxis() throws {
        // Content is 400x200, placed into a 360x260 canvas at scaled imageRect (80, 80, 200, 100) (0.5x per axis).
        let ctx = Self.makeBitmapContext(width: 400, height: 200, bgra: true)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        let source = try #require(ctx.makeImage())

        let cache = BeautifyGPUCompositor.RenderCache()
        defer { cache.clearAll() }

        let params = BeautifyGPUCompositor.Parameters(
            background: .solid(.init(r: 1, g: 1, b: 1, a: 1)),
            canvasSize: CGSize(width: 360, height: 260),
            imageRectTopLeft: CGRect(x: 80, y: 80, width: 200, height: 100),
            cornerRadius: 0,
            ambientShadow: .init(blur: 16, offsetY: 0, opacity: 0.6),
            contactShadow: nil
        )
        let out = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: params, cache: cache))
        let px = try Self.extractRGBA8(out)

        // With offsetY == 0 and symmetrical margins (80 px left & right, 80 px top & bottom),
        // the shadow just outside all 4 edges of `imageRectTopLeft` (x=80..280, y=80..180)
        // must hug the scaled rect symmetrically (rather than shifting outward by unscaled `pad`).
        let leftOutside = (130 * 360 + 76) * 4
        let rightOutside = (130 * 360 + 283) * 4
        let topOutside = (76 * 360 + 180) * 4
        let botOutside = (183 * 360 + 180) * 4
        let farCorner = (10 * 360 + 10) * 4

        #expect(px[farCorner] == 255)
        #expect(px[leftOutside] < 240, "Left shadow should hug imageRect left edge, got \(px[leftOutside])")
        #expect(px[rightOutside] < 240, "Right shadow should hug imageRect right edge, got \(px[rightOutside])")
        #expect(px[topOutside] < 240, "Top shadow should hug imageRect top edge, got \(px[topOutside])")
        #expect(px[botOutside] < 240, "Bottom shadow should hug imageRect bottom edge, got \(px[botOutside])")
        #expect(abs(Int(px[leftOutside]) - Int(px[rightOutside])) <= 4)
        #expect(abs(Int(px[topOutside]) - Int(px[botOutside])) <= 4)
    }

    // MARK: - 4. NEON-PKG-17: SpotlightObject Clip / Blend Mode / Standardized Holes

    @Test("NEON-PKG-17: public SpotlightObject.renderDim honors circular clips, non-normal blend modes, and unstandardized/empty holes")
    func spotlightPublicRenderDimHonorsClipsBlendModesAndHoles() throws {
        let size = 200
        let canvas = CGRect(x: 0, y: 0, width: size, height: size)

        // 1. Circular clip: pixels outside the circular clip MUST stay pure white (255),
        // while pixels inside the circle outside the spotlight hole are dimmed.
        var clipPixels = [UInt8](repeating: 0, count: size * size * 4)
        let clipCtx = try #require(CGContext(
            data: &clipPixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        clipCtx.setFillColor(gray: 1, alpha: 1)
        clipCtx.fill(canvas)
        clipCtx.translateBy(x: 0, y: CGFloat(size))
        clipCtx.scaleBy(x: 1, y: -1)

        clipCtx.saveGState()
        clipCtx.addEllipse(in: CGRect(x: 20, y: 20, width: 160, height: 160))
        clipCtx.clip()
        // Use a small hole so 4-band outer fast path would have fired if not gated!
        SpotlightObject.renderDim(
            for: [SpotlightObject(rect: CGRect(x: 90, y: 90, width: 20, height: 20))],
            canvas: canvas,
            in: clipCtx
        )
        clipCtx.restoreGState()

        // Corner (25, 25) is inside bounding box (20..180) of the circle, but OUTSIDE the circle itself!
        let outsideCircleOff = (25 * size + 25) * 4
        #expect(clipPixels[outsideCircleOff] == 255, "Circular clip was bypassed by vImage dim!")
        // Inside circle (60, 100) outside hole must be dimmed.
        let insideCircleOff = (100 * size + 60) * 4
        #expect(abs(Int(clipPixels[insideCircleOff]) - Int(255 * (1 - SpotlightObject.dimOpacity))) <= 2)
        // Inside spotlight hole (100, 100) stays bright white.
        let insideHoleOff = (100 * size + 100) * 4
        #expect(clipPixels[insideHoleOff] == 255)

        // 2. Non-normal blend mode (.copy) + global alpha (0.5): must match pure CGContext.fill reference.
        var actualBlend = [UInt8](repeating: 0, count: size * size * 4)
        let actCtx = try #require(CGContext(
            data: &actualBlend, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        actCtx.setFillColor(gray: 1, alpha: 1)
        actCtx.fill(canvas)
        actCtx.translateBy(x: 0, y: CGFloat(size))
        actCtx.scaleBy(x: 1, y: -1)
        actCtx.setBlendMode(.copy)
        actCtx.setAlpha(0.5)
        SpotlightObject.renderDim(
            for: [SpotlightObject(rect: CGRect(x: 500, y: 500, width: 10, height: 10))],
            canvas: canvas,
            in: actCtx
        )

        var expectedBlend = [UInt8](repeating: 0, count: size * size * 4)
        let expCtx = try #require(CGContext(
            data: &expectedBlend, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        expCtx.setFillColor(gray: 1, alpha: 1)
        expCtx.fill(canvas)
        expCtx.translateBy(x: 0, y: CGFloat(size))
        expCtx.scaleBy(x: 1, y: -1)
        expCtx.setBlendMode(.copy)
        expCtx.setAlpha(0.5)
        expCtx.setFillColor(CGColor(gray: 0, alpha: SpotlightObject.dimOpacity))
        expCtx.fill(canvas)

        var maxBlendDiff = 0
        for i in 0..<actualBlend.count {
            maxBlendDiff = max(maxBlendDiff, abs(Int(actualBlend[i]) - Int(expectedBlend[i])))
        }
        #expect(maxBlendDiff <= 1, "Non-normal blend mode / global alpha diverged by \(maxBlendDiff)")

        // 3. Unstandardized (negative size) and zero-size spotlight rects must not crash and must standardize cleanly.
        let unstandardized: [any AnnotationObject] = [
            SpotlightObject(rect: CGRect(x: 120, y: 120, width: -60, height: -60)),
            SpotlightObject(rect: CGRect(x: 10, y: 10, width: 0, height: 50)),
        ]
        var stdPixels = [UInt8](repeating: 0, count: size * size * 4)
        let stdCtx = try #require(CGContext(
            data: &stdPixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        stdCtx.setFillColor(gray: 1, alpha: 1)
        stdCtx.fill(canvas)
        stdCtx.translateBy(x: 0, y: CGFloat(size))
        stdCtx.scaleBy(x: 1, y: -1)
        SpotlightObject.renderDim(for: unstandardized, canvas: canvas, in: stdCtx)
        // Standardized hole is (60, 60, 60, 60), so (90, 90) stays bright and (10, 10) is dimmed.
        #expect(stdPixels[(90 * size + 90) * 4] == 255)
        #expect(stdPixels[(10 * size + 10) * 4] < 130)
        #expect(SpotlightObject.dimOverlayCIImage(for: unstandardized, canvas: canvas) != nil)
    }

    // MARK: - 5. NEON-PKG-18: Large Loupe (radius = 500) Retains Glass Shadow, Dark Base, and Ring

    @Test("NEON-PKG-18: GPU compositeCIImage retains glass shadow, dark base, and border ring for radius = 500 and extreme scales")
    func largeLoupeRetainsGlassAndRingInGPURender() throws {
        let w = 1200, h = 1200
        let ctx = Self.makeBitmapContext(width: w, height: h)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let source = try #require(ctx.makeImage())

        let loupe = LoupeObject(
            center: CGPoint(x: 600, y: 600),
            radius: 500,
            magnification: 2,
            style: StrokeStyle(color: .blue, lineWidth: 6)
        )
        let gpuImg = try #require(AnnotationRenderer.renderGPU(sourceImage: source, objects: [loupe]))
        let px = try Self.extractRGBA8(gpuImg)

        // Ring pixel at left edge of circle (x = 100, y = 600) must be blue!
        let ringOff = (600 * w + 100) * 4
        #expect(px[ringOff + 2] > 180 && px[ringOff] < 60, "Large loupe (r=500) missing blue border ring")

        // Glass shadow just outside the ring (x = 95, y = 600 — 2 px past the 3 px outer half of the ring)
        // must visibly darken the white background, matching CPU render!
        let shadowOff = (600 * w + 95) * 4
        #expect(px[shadowOff] < 245, "Large loupe (r=500) missing outer glass shadow (got \(px[shadowOff]))")
        let farOutsideOff = (600 * w + 20) * 4
        #expect(px[farOutsideOff] == 255)

        // Extending past the image edge with expandsCanvas=true must show dark opaque glass base.
        let edgeLoupe = LoupeObject(
            center: CGPoint(x: 100, y: 600),
            radius: 500,
            magnification: 2,
            style: StrokeStyle(color: .blue, lineWidth: 6)
        )
        let edgeGPU = try #require(AnnotationRenderer.renderGPU(sourceImage: source, objects: [edgeLoupe], expandsCanvas: true))
        let edgeOrigin = AnnotationRenderer.canvasRect(imageSize: CGSize(width: w, height: h), objects: [edgeLoupe]).origin
        let edgePx = try Self.extractRGBA8(edgeGPU)
        // Image coord (-250, 600) is inside the loupe circle (dist=350 < 500) and outside sourceImage (x < 0).
        let gx = -250 - Int(edgeOrigin.x)
        let gy = 600 - Int(edgeOrigin.y)
        let glassOff = (gy * edgeGPU.width + gx) * 4
        #expect(edgePx[glassOff + 3] == 255 && edgePx[glassOff] < 60, "Large loupe missing dark glass base")

        // Direct compositeCIImage with scale outside 0.25...4 (e.g. 0.1 and 6.0) must still draw ring.
        let baseCI = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: 300, height: 300))
        let smallLoupe = LoupeObject(
            center: CGPoint(x: 150, y: 150),
            radius: 60,
            magnification: 2,
            style: StrokeStyle(color: .blue, lineWidth: 4)
        )
        for extremeScale in [CGFloat(0.1), CGFloat(6.0)] {
            let outCI = smallLoupe.compositeCIImage(
                over: baseCI,
                sample: baseCI,
                canvasRect: CGRect(x: 0, y: 0, width: 300, height: 300),
                scale: extremeScale
            )
            let outCG = try #require(AnnotationGPUContext.makeCGImage(
                from: outCI,
                extent: CGRect(x: 0, y: 0, width: 300, height: 300)
            ))
            let outPx = try Self.extractRGBA8(outCG)
            let rOff = (150 * 300 + 90) * 4
            #expect(
                Int(outPx[rOff + 2]) > 180 && Int(outPx[rOff + 2]) - Int(outPx[rOff]) > 60,
                "Ring missing at extreme scale \(extremeScale) (rgb=\(outPx[rOff]),\(outPx[rOff+1]),\(outPx[rOff+2]))"
            )
        }
    }

    // MARK: - 6. NEON-PKG-20 & ASTRA-APP-7: Shared Render Outset & Loupe-Aware Invalidation

    @Test("NEON-PKG-20 & ASTRA-APP-7: shared renderOutset includes Loupe 24px shadow and loupeAwareInvalidationRect unions intersecting loupes")
    @MainActor
    func sharedRenderOutsetAndLoupeAwareInvalidation() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let loupe = LoupeObject(
            center: CGPoint(x: 200, y: 200),
            radius: 60,
            magnification: 2,
            style: StrokeStyle(color: .blue, lineWidth: 3)
        )
        let distantLoupe = LoupeObject(
            center: CGPoint(x: 650, y: 450),
            radius: 50,
            magnification: 2,
            style: StrokeStyle(color: .blue, lineWidth: 3)
        )
        let rect = RectangleObject(rect: CGRect(x: 190, y: 190, width: 20, height: 20))

        // 1. Centralized renderOutset covers Loupe 24px glass shadow and matches AnnotationSpatialIndex.
        let expectedLoupeOutset = max(loupe.style.lineWidth * 0.5, 24) + 4
        #expect(AnnotationRenderer.renderOutset(for: loupe) == expectedLoupeOutset)
        #expect(AnnotationSpatialIndex.renderOutset(for: loupe) == expectedLoupeOutset)

        doc.addObjects([rect, loupe, distantLoupe])
        #expect(doc.hasLoupes)
        #expect(doc.maxRenderOutset >= expectedLoupeOutset)

        // Spatial query along the outer 24px shadow halo (200 - 60 - 20 = 120) must find the loupe!
        let shadowProbe = CGRect(x: 118, y: 195, width: 4, height: 10)
        let renderPad = doc.maxRenderOutset
        let found = doc.objectsIntersecting(shadowProbe.insetBy(dx: -renderPad, dy: -renderPad))
        #expect(found.contains { $0.id == loupe.id })

        // 2. Moving/deleting/pasting an object whose old or new rect intersects `loupe.sampleRect`
        // MUST union `loupe`'s full `renderBounds` into the invalidation rect, without including `distantLoupe`.
        let oldRectBounds = AnnotationRenderer.renderBounds(for: rect)
        let movedAwayBounds = oldRectBounds.offsetBy(dx: 200, dy: 0)
        let loupeRenderBounds = AnnotationRenderer.renderBounds(for: loupe)
        let distantRenderBounds = AnnotationRenderer.renderBounds(for: distantLoupe)

        // Move out of loupe sampleRect (intersects previous)
        let moveOutDirty = AnnotationRenderer.loupeAwareInvalidationRect(
            previous: oldRectBounds,
            current: movedAwayBounds,
            in: doc.objects
        )
        #expect(moveOutDirty.contains(loupeRenderBounds))
        #expect(moveOutDirty.contains(movedAwayBounds))
        #expect(!moveOutDirty.intersects(distantRenderBounds))

        // Paste / move into loupe sampleRect (intersects current only)
        let pasteInDirty = AnnotationRenderer.loupeAwareInvalidationRect(
            previous: nil,
            current: oldRectBounds,
            in: doc.objects
        )
        #expect(pasteInDirty.contains(loupeRenderBounds))
        #expect(!pasteInDirty.intersects(distantRenderBounds))

        // Delete from loupe sampleRect (intersects previous only)
        let deleteDirty = AnnotationRenderer.loupeAwareInvalidationRect(
            previous: oldRectBounds,
            current: nil,
            in: doc.objects
        )
        #expect(deleteDirty.contains(loupeRenderBounds))
        #expect(!deleteDirty.intersects(distantRenderBounds))

        // Mutation far from both loupes stays tightly local.
        let farRect = CGRect(x: 10, y: 10, width: 20, height: 20)
        let farDirty = AnnotationRenderer.loupeAwareInvalidationRect(
            previous: farRect,
            current: farRect.offsetBy(dx: 5, dy: 5),
            in: doc.objects
        )
        #expect(!farDirty.intersects(loupeRenderBounds))
        #expect(!farDirty.intersects(distantRenderBounds))

        // 3. `hasLoupes` tracks removals and undo accurately.
        doc.removeObject(id: loupe.id)
        #expect(doc.hasLoupes)
        doc.removeObject(id: distantLoupe.id)
        #expect(!doc.hasLoupes)
        doc.undo()
        #expect(doc.hasLoupes)
        doc.removeAllObjects()
        #expect(!doc.hasLoupes)
    }

    @Test("ASTRA2-PKG-6: LiquidGlassKey distinguishes equal-aspect resolutions within the same downsample tier (640x360 vs 1280x720)")
    func liquidGlassKeyDistinguishesEqualAspectResolutionsInSameTier() throws {
        // High-contrast vertical stripes make blur-radius relative to canvas width unmistakably distinct
        // between 640x360 (work 160x90, sigma 30) and 1280x720 (work 320x180, sigma 30).
        let ctx = Self.makeBitmapContext(width: 400, height: 400, bgra: true)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 400))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 200, y: 0, width: 200, height: 400))
        let source = try #require(ctx.makeImage())

        let warmCache = BeautifyGPUCompositor.RenderCache()
        defer { warmCache.clearAll() }

        let small16x9 = BeautifyGPUCompositor.Parameters(
            background: .liquidGlass,
            canvasSize: CGSize(width: 640, height: 360),
            imageRectTopLeft: CGRect(x: 270, y: 130, width: 100, height: 100),
            cornerRadius: 8,
            ambientShadow: nil,
            contactShadow: nil
        )
        let large16x9 = BeautifyGPUCompositor.Parameters(
            background: .liquidGlass,
            canvasSize: CGSize(width: 1280, height: 720),
            imageRectTopLeft: CGRect(x: 540, y: 260, width: 200, height: 200),
            cornerRadius: 8,
            ambientShadow: nil,
            contactShadow: nil
        )

        // Warm cache at 640x360, then render 1280x720 on the SAME cache and compare against a fresh cache.
        _ = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: small16x9, cache: warmCache))
        let largeWarm = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: large16x9, cache: warmCache))

        let freshCache = BeautifyGPUCompositor.RenderCache()
        defer { freshCache.clearAll() }
        let largeFresh = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: large16x9, cache: freshCache))

        let warmPx = try Self.extractRGBA8(largeWarm)
        let freshPx = try Self.extractRGBA8(largeFresh)
        var maxDiff = 0
        for i in 0..<warmPx.count {
            maxDiff = max(maxDiff, abs(Int(warmPx[i]) - Int(freshPx[i])))
        }
        #expect(maxDiff <= 2, "640x360 and 1280x720 shared mismatched LiquidGlass blur working image (maxDiff=\(maxDiff))")

        // Also check same working dimensions (200x200) across tiers: 200x200 (1x, sigma=120) vs 800x800 (4x, sigma=30).
        let tier1Square = BeautifyGPUCompositor.Parameters(
            background: .liquidGlass,
            canvasSize: CGSize(width: 200, height: 200),
            imageRectTopLeft: CGRect(x: 80, y: 80, width: 40, height: 40),
            cornerRadius: 4,
            ambientShadow: nil,
            contactShadow: nil
        )
        let tier4Square = BeautifyGPUCompositor.Parameters(
            background: .liquidGlass,
            canvasSize: CGSize(width: 800, height: 800),
            imageRectTopLeft: CGRect(x: 320, y: 320, width: 160, height: 160),
            cornerRadius: 4,
            ambientShadow: nil,
            contactShadow: nil
        )
        _ = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: tier1Square, cache: warmCache))
        let tier4Warm = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: tier4Square, cache: warmCache))
        let freshTier4Cache = BeautifyGPUCompositor.RenderCache()
        defer { freshTier4Cache.clearAll() }
        let tier4Fresh = try #require(BeautifyGPUCompositor.renderCGImage(contentImage: source, parameters: tier4Square, cache: freshTier4Cache))
        let t4WarmPx = try Self.extractRGBA8(tier4Warm)
        let t4FreshPx = try Self.extractRGBA8(tier4Fresh)
        var tierMaxDiff = 0
        for i in 0..<t4WarmPx.count {
            tierMaxDiff = max(tierMaxDiff, abs(Int(t4WarmPx[i]) - Int(t4FreshPx[i])))
        }
        #expect(tierMaxDiff <= 2, "200x200 and 800x800 (both 200x200 working size) shared mismatched blur tier (maxDiff=\(tierMaxDiff))")
    }
}
