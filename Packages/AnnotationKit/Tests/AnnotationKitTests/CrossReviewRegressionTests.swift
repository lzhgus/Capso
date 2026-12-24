import CoreGraphics
import Foundation
import Testing
@testable import AnnotationKit

@Suite("Cross-Review Regression Tests")
struct CrossReviewRegressionTests {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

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
            space: sRGBColorSpace,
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
                space: sRGBColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pixels
    }

    // MARK: - 1. NEON-PKG-19: Uncropped Loupe Track & Outside-Crop Redaction

    @Test("NEON-PKG-19: loupe near crop boundary samples uncropped sourceImage pixels and redacts outside-crop secrets")
    func loupeNearCropBoundarySamplesRealSourcePixels() throws {
        // 300x200 image: left half (x < 100) is bright green, right half (x >= 100) is white.
        let w = 300, h = 200
        let ctx = Self.makeBitmapContext(width: w, height: h)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: h))
        let source = try #require(ctx.makeImage())

        let cropRect = CGRect(x: 100, y: 0, width: 150, height: 200)
        let loupe = LoupeObject(center: CGPoint(x: 95, y: 100), radius: 50, magnification: 2)

        let cpuImg = try #require(AnnotationRenderer.render(sourceImage: source, objects: [loupe], cropRect: cropRect))
        let cpuPx = try Self.extractRGBA8(cpuImg)

        // Output pixel at crop-local x = 3 (image x = 103, y = 100) magnifies image x = 99 (GREEN outside crop!).
        let off = (100 * 150 + 3) * 4
        #expect(cpuPx[off + 1] > 230 && cpuPx[off] < 30, "CPU should sample green pixel outside crop")

        // Place a solid black redaction over the outside-crop green strip (x = 90..100) AFTER the loupe:
        // render must still redact it inside the loupe.
        let redaction = PixelateObject(rect: CGRect(x: 90, y: 60, width: 10, height: 80), blockSize: 10, mode: .solid)
        redaction.style = StrokeStyle(color: .black)
        let redactedImg = try #require(AnnotationRenderer.render(
            sourceImage: source,
            objects: [loupe, redaction],
            cropRect: cropRect
        ))
        let redactedPx = try Self.extractRGBA8(redactedImg)
        #expect(redactedPx[off] < 30 && redactedPx[off + 1] < 30 && redactedPx[off + 2] < 30)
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

    // MARK: - 3. NEON-PKG-17: SpotlightObject Clip / Blend Mode / Standardized Holes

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
    }

    // MARK: - 4. NEON-PKG-20 & ASTRA-APP-7: Shared Render Outset & Loupe-Aware Invalidation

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
}
