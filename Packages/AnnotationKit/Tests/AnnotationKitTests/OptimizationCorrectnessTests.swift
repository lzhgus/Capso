import CoreGraphics
import Foundation
import Testing
@testable import AnnotationKit

@Suite("Optimization Correctness Regressions")
struct OptimizationCorrectnessTests {
    private func makeBitmapContext(width: Int, height: Int) -> CGContext {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
    }

    /// Reference naive full-buffer AutoBalancer for verifying exact equivalence.
    private func referenceBalancedCropRect(in image: CGImage, tolerance: Int = 14) -> CGRect? {
        let w = image.width
        let h = image.height
        guard w >= 40, h >= 40 else { return nil }
        let ctx = makeBitmapContext(width: w, height: h)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let corners = [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)].map { ($0.1 * w + $0.0) * 4 }
        func avg(_ c: Int) -> Int { corners.reduce(0) { $0 + Int(pixels[$1 + c]) } / 4 }
        let (r, g, b, a) = (avg(0), avg(1), avg(2), avg(3))
        func matches(_ off: Int) -> Bool {
            abs(Int(pixels[off]) - r) <= tolerance
                && abs(Int(pixels[off + 1]) - g) <= tolerance
                && abs(Int(pixels[off + 2]) - b) <= tolerance
                && abs(Int(pixels[off + 3]) - a) <= tolerance
        }
        guard corners.allSatisfy(matches) else { return nil }
        func rowMatches(_ y: Int) -> Bool { (0..<w).allSatisfy { matches((y * w + $0) * 4) } }
        let top = (0..<h).first { !rowMatches($0) } ?? h
        guard top < h else { return nil }
        let bottom = (0..<h).first { !rowMatches(h - 1 - $0) } ?? h
        let rows = top..<(h - bottom)
        func colMatches(_ x: Int) -> Bool { rows.allSatisfy { matches(($0 * w + x) * 4) } }
        let left = (0..<w).first { !colMatches($0) } ?? w
        let right = (0..<w).first { !colMatches(w - 1 - $0) } ?? w
        guard w - left - right >= 20, h - top - bottom >= 20 else { return nil }
        let sides = [top, bottom, left, right]
        guard sides.filter({ $0 > 0 }).count >= 2,
              let target = sides.min(), sides.contains(where: { $0 > target }) else { return nil }
        return CGRect(x: left - target, y: top - target, width: w - left - right + target * 2, height: h - top - bottom + target * 2)
    }

    @Test("ImageAutoBalancer matches reference on spire + isolated 1px border outlier + noisy border")
    func autoBalancerMatchesReferenceOnEdgeCases() throws {
        // Case 1: Narrow spire at top (x=180..220), wide body in middle, and a single 1px dot at (15, 290)
        // far from top, bottom, and midpoint probe rows.
        let ctx1 = makeBitmapContext(width: 400, height: 360)
        ctx1.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1))
        ctx1.fill(CGRect(x: 0, y: 0, width: 400, height: 360))
        ctx1.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.7, alpha: 1))
        // Note: CGContext is bottom-left origin.
        ctx1.fill(CGRect(x: 180, y: 200, width: 40, height: 100)) // top spire
        ctx1.fill(CGRect(x: 80, y: 120, width: 240, height: 80))   // middle body
        ctx1.fill(CGRect(x: 15, y: 70, width: 1, height: 1))      // single-pixel left outlier
        ctx1.fill(CGRect(x: 375, y: 250, width: 1, height: 1))    // single-pixel right outlier
        let img1 = try #require(ctx1.makeImage())
        #expect(ImageAutoBalancer.balancedCropRect(in: img1) == referenceBalancedCropRect(in: img1))

        // Case 2: Noisy border within tolerance (tests SIMD tolerance range path, not exact-equality fast path)
        let ctx2 = makeBitmapContext(width: 300, height: 240)
        let raw = ctx2.data!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<240 {
            for x in 0..<300 {
                let off = (y * 300 + x) * 4
                let jitter = UInt8((x &+ y) % 9) // 0..8 within tolerance=14
                raw[off] = 240 &+ jitter
                raw[off + 1] = 240 &+ jitter
                raw[off + 2] = 240 &+ jitter
                raw[off + 3] = 255
            }
        }
        ctx2.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.2, alpha: 1))
        ctx2.fill(CGRect(x: 70, y: 30, width: 180, height: 130))
        let img2 = try #require(ctx2.makeImage())
        let actual2 = ImageAutoBalancer.balancedCropRect(in: img2, tolerance: 14)
        let expected2 = referenceBalancedCropRect(in: img2, tolerance: 14)
        #expect(actual2 != nil)
        #expect(actual2 == expected2)

        // Case 3: Negative tolerance returns nil
        #expect(ImageAutoBalancer.balancedCropRect(in: img1, tolerance: -1) == nil)

        // Case 4: BGRA8 (premultipliedFirst | byteOrder32Little) exercises BGRA direct-buffer fast path
        let bgraCtx = try #require(CGContext(
            data: nil, width: 220, height: 180, bitsPerComponent: 8, bytesPerRow: 220 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        bgraCtx.setFillColor(CGColor(red: 0.9, green: 0.92, blue: 0.95, alpha: 1))
        bgraCtx.fill(CGRect(x: 0, y: 0, width: 220, height: 180))
        bgraCtx.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.2, alpha: 1))
        bgraCtx.fill(CGRect(x: 50, y: 15, width: 140, height: 120))
        let bgraImg = try #require(bgraCtx.makeImage())
        #expect(ImageAutoBalancer.balancedCropRect(in: bgraImg) == referenceBalancedCropRect(in: bgraImg))

        // Case 5: Display P3 color space exercises strip-decoding fallback path
        if let p3 = CGColorSpace(name: CGColorSpace.displayP3),
           let p3Ctx = CGContext(
            data: nil, width: 220, height: 180, bitsPerComponent: 8, bytesPerRow: 220 * 4,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ) {
            p3Ctx.setFillColor(CGColor(colorSpace: p3, components: [0.95, 0.95, 0.95, 1])!)
            p3Ctx.fill(CGRect(x: 0, y: 0, width: 220, height: 180))
            p3Ctx.setFillColor(CGColor(colorSpace: p3, components: [0.1, 0.7, 0.2, 1])!)
            p3Ctx.fill(CGRect(x: 45, y: 20, width: 130, height: 110))
            if let p3Img = p3Ctx.makeImage() {
                #expect(ImageAutoBalancer.balancedCropRect(in: p3Img) == referenceBalancedCropRect(in: p3Img))
            }

            // Case 6: Display P3 image with transparent (alpha=0) borders exercises strip-fallback
            // reused buffer with `.copy` blend mode (must not blend over stale/uninitialized memory).
            if let p3AlphaCtx = CGContext(
                data: nil, width: 240, height: 220, bitsPerComponent: 8, bytesPerRow: 240 * 4,
                space: p3,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                p3AlphaCtx.clear(CGRect(x: 0, y: 0, width: 240, height: 220))
                p3AlphaCtx.setFillColor(CGColor(colorSpace: p3, components: [0.2, 0.4, 0.9, 1])!)
                // Uneven transparent borders: left=60, right=20, bottom=30, top=70
                p3AlphaCtx.fill(CGRect(x: 60, y: 30, width: 160, height: 120))
                if let p3AlphaImg = p3AlphaCtx.makeImage() {
                    let actual = ImageAutoBalancer.balancedCropRect(in: p3AlphaImg)
                    let expected = referenceBalancedCropRect(in: p3AlphaImg)
                    #expect(actual != nil)
                    #expect(actual == expected)
                }
            }
        }
    }

    @Test("Pixelate and blur redaction preserve alpha=0 on fully transparent regions (no uninitialized buffer bleed)")
    func redactionPreservesTransparentAlpha() throws {
        let w = 128, h = 128
        let srcCtx = makeBitmapContext(width: w, height: h)
        srcCtx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        let transparentSource = try #require(srcCtx.makeImage())

        for mode in [RedactionMode.pixelate, RedactionMode.blur] {
            let redaction = PixelateObject(
                rect: CGRect(x: 16, y: 16, width: 96, height: 96),
                blockSize: 8,
                mode: mode
            )
            let rendered = try #require(AnnotationRenderer.render(sourceImage: transparentSource, objects: [redaction]))
            var pixels = [UInt8](repeating: 0xFF, count: w * h * 4)
            let readCtx = try #require(CGContext(
                data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            readCtx.setBlendMode(.copy)
            readCtx.draw(rendered, in: CGRect(x: 0, y: 0, width: w, height: h))
            for i in stride(from: 0, to: pixels.count, by: 4) {
                #expect(pixels[i] == 0 && pixels[i + 1] == 0 && pixels[i + 2] == 0 && pixels[i + 3] == 0)
            }
        }
    }

    @Test("Analytical BezierSmoothing.segmentBounds matches CGMutablePath.boundingBoxOfPath")
    func analyticalSegmentBoundsMatchesCoreGraphics() {
        var seed: UInt64 = 0xDEADBEEF12345678
        func nextCoord() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let v = Double(seed >> 33) / Double(1 << 31)
            return CGFloat((v - 0.5) * 1000.0)
        }

        for _ in 0..<200 {
            let start = CGPoint(x: nextCoord(), y: nextCoord())
            let seg = BezierSmoothing.CubicSegment(
                end: CGPoint(x: nextCoord(), y: nextCoord()),
                control1: CGPoint(x: nextCoord(), y: nextCoord()),
                control2: CGPoint(x: nextCoord(), y: nextCoord())
            )
            let analytical = BezierSmoothing.segmentBounds(from: start, segment: seg)
            let path = CGMutablePath()
            path.move(to: start)
            path.addCurve(to: seg.end, control1: seg.control1, control2: seg.control2)
            let cg = path.boundingBoxOfPath

            #expect(abs(analytical.minX - cg.minX) < 1e-6)
            #expect(abs(analytical.minY - cg.minY) < 1e-6)
            #expect(abs(analytical.maxX - cg.maxX) < 1e-6)
            #expect(abs(analytical.maxY - cg.maxY) < 1e-6)
        }
    }

    @Test("Analytical distanceToQuadraticCurve matches fine-sampled curve distance")
    func analyticalQuadraticDistanceMatchesReference() {
        let cases: [(CGPoint, CGPoint, CGPoint, CGPoint)] = [
            (CGPoint(x: 0, y: 0), CGPoint(x: 50, y: 120), CGPoint(x: 100, y: 0), CGPoint(x: 50, y: 30)),
            (CGPoint(x: 0, y: 0), CGPoint(x: 50, y: 120), CGPoint(x: 100, y: 0), CGPoint(x: 50, y: 90)),
            (CGPoint(x: 10, y: 20), CGPoint(x: 60, y: 20), CGPoint(x: 110, y: 20), CGPoint(x: 55, y: 35)), // collinear
            (CGPoint(x: 10, y: 10), CGPoint(x: 200, y: -150), CGPoint(x: 40, y: 120), CGPoint(x: 110, y: 10)), // sharp bend
        ]

        for (start, control, end, pt) in cases {
            let analytical = AnnotationGeometry.distanceToQuadraticCurve(
                point: pt, start: start, control: control, end: end
            )
            var ref = CGFloat.greatestFiniteMagnitude
            var prev = start
            for i in 1...1024 {
                let t = CGFloat(i) / 1024
                let cur = AnnotationGeometry.quadraticPoint(t: t, start: start, control: control, end: end)
                ref = min(ref, AnnotationGeometry.distanceToSegment(point: pt, start: prev, end: cur))
                prev = cur
            }
            #expect(abs(analytical - ref) < 0.05, "analytical=\(analytical) ref=\(ref)")
        }
    }

    @Test("AnnotationDocument value-type undo snapshots preserve all 10 object types and deferred offsets")
    @MainActor
    func documentSnapshotPreservesAllObjectTypesAndOffsets() throws {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let rect = RectangleObject(rect: CGRect(x: 10, y: 20, width: 60, height: 40), style: StrokeStyle(color: .blue, lineWidth: 5, filled: true))
        rect.cornerRadius = 8
        let ellipse = EllipseObject(rect: CGRect(x: 100, y: 20, width: 50, height: 30))
        let line = LineObject(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 80, y: 40), style: StrokeStyle(pattern: .dashed))
        line.controlPoint = CGPoint(x: 40, y: 90)
        let arrow = ArrowObject(start: CGPoint(x: 10, y: 100), end: CGPoint(x: 120, y: 100), style: StrokeStyle(arrowHead: .tapered))
        arrow.controlPoint = CGPoint(x: 65, y: 140)
        arrow.headLength = 22
        let freehand = FreehandObject(points: [CGPoint(x: 5, y: 5), CGPoint(x: 15, y: 25), CGPoint(x: 35, y: 15)])
        let pixelate = PixelateObject(rect: CGRect(x: 200, y: 200, width: 80, height: 50), blockSize: 16, mode: .blur)
        let spotlight = SpotlightObject(rect: CGRect(x: 300, y: 200, width: 90, height: 90))
        let loupe = LoupeObject(center: CGPoint(x: 450, y: 300), radius: 55, magnification: 3)
        let counter = CounterObject(center: CGPoint(x: 520, y: 100), tip: CGPoint(x: 590, y: 130), number: 7, radius: 18)
        let text = TextObject(
            text: "Hello",
            origin: CGPoint(x: 50, y: 400),
            boxSize: CGSize(width: 120, height: 40),
            fontSize: 32,
            fillColor: .black,
            outlineColor: .white,
            glyphStrokeColor: .yellow
        )

        doc.addObjects([rect, ellipse, line, arrow, freehand, pixelate, spotlight, loupe, counter, text])
        doc.setCropRect(CGRect(x: 10, y: 10, width: 500, height: 400))

        // Shift twice before undoing to exercise accumulated deferred offset.
        doc.updateImageSizePreservingObjects(size: CGSize(width: 900, height: 700), objectOffset: CGSize(width: 20, height: 10))
        doc.updateImageSizePreservingObjects(size: CGSize(width: 950, height: 750), objectOffset: CGSize(width: 5, height: -5))

        doc.undo()
        #expect(doc.objects.count == 10)
        let r2 = try #require(doc.objects[0] as? RectangleObject)
        #expect(r2.rect == CGRect(x: 35, y: 25, width: 60, height: 40))
        #expect(r2.cornerRadius == 8)
        let a2 = try #require(doc.objects[3] as? ArrowObject)
        #expect(a2.controlPoint == CGPoint(x: 90, y: 145))
        #expect(a2.headLength == 22)
        let f2 = try #require(doc.objects[4] as? FreehandObject)
        #expect(f2.points == [CGPoint(x: 30, y: 10), CGPoint(x: 40, y: 30), CGPoint(x: 60, y: 20)])
        let c2 = try #require(doc.objects[8] as? CounterObject)
        #expect(c2.tip == CGPoint(x: 615, y: 135))
        #expect(c2.number == 7)
        let t2 = try #require(doc.objects[9] as? TextObject)
        #expect(t2.origin == CGPoint(x: 75, y: 405))
        #expect(t2.glyphStrokeColor == .yellow)

        // Verify O(1) lookup and moveObject after undo materialization.
        doc.selectObject(id: r2.id)
        #expect(doc.selectedObject?.id == r2.id)
        doc.moveObject(id: r2.id, by: CGSize(width: 10, height: 0))
        #expect(r2.rect.minX == 45)
    }

    @Test("Spotlight 4-band split transparency layer matches full-canvas transparency layer pixel-for-pixel")
    func spotlightLargeCanvasBandSplitMatchesFullLayer() {
        let w = 1024, h = 768
        let canvas = CGRect(x: 0, y: 0, width: w, height: h)
        let holes = [
            SpotlightObject(rect: CGRect(x: 200, y: 150, width: 180, height: 140)),
            SpotlightObject(rect: CGRect(x: 310, y: 220, width: 180, height: 140)),
        ]

        var actual = [UInt8](repeating: 0, count: w * h * 4)
        let actCtx = CGContext(
            data: &actual, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        actCtx.setFillColor(gray: 1, alpha: 1)
        actCtx.fill(canvas)
        actCtx.translateBy(x: 0, y: CGFloat(h))
        actCtx.scaleBy(x: 1, y: -1)
        SpotlightObject.renderDim(for: holes, canvas: canvas, in: actCtx)

        var expected = [UInt8](repeating: 0, count: w * h * 4)
        let expCtx = CGContext(
            data: &expected, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        expCtx.setFillColor(gray: 1, alpha: 1)
        expCtx.fill(canvas)
        expCtx.translateBy(x: 0, y: CGFloat(h))
        expCtx.scaleBy(x: 1, y: -1)
        expCtx.setFillColor(CGColor(gray: 0, alpha: SpotlightObject.dimOpacity))
        expCtx.beginTransparencyLayer(in: canvas, auxiliaryInfo: nil)
        expCtx.fill(canvas)
        expCtx.setBlendMode(.clear)
        for spot in holes {
            let r = min(SpotlightObject.cornerRadius, spot.rect.width / 2, spot.rect.height / 2)
            expCtx.addPath(CGPath(roundedRect: spot.rect, cornerWidth: r, cornerHeight: r, transform: nil))
            expCtx.fillPath()
        }
        expCtx.endTransparencyLayer()

        var maxDiff = 0
        for i in 0..<actual.count {
            maxDiff = max(maxDiff, abs(Int(actual[i]) - Int(expected[i])))
        }
        #expect(maxDiff <= 1)
    }
}
