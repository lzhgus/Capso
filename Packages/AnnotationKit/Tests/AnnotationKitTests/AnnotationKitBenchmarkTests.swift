import CoreGraphics
import Foundation
import Testing
@testable import AnnotationKit

@Suite("AnnotationKit Performance Benchmarks", .serialized)
struct AnnotationKitBenchmarkTests {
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

    private static func makeBitmapContext(width: Int, height: Int) -> CGContext {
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

    private static func make4KBorderedImage() -> CGImage {
        let w = 3840, h = 2160
        let ctx = makeBitmapContext(width: w, height: h)
        ctx.setFillColor(CGColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Content with uneven borders: top=120, bottom=40, left=80, right=20
        ctx.setFillColor(CGColor(red: 0.12, green: 0.28, blue: 0.65, alpha: 1))
        ctx.fill(CGRect(x: 80, y: 40, width: w - 100, height: h - 160))
        return ctx.makeImage()!
    }

    private static func make4KGradientImage() -> CGImage {
        let w = 3840, h = 2160
        let ctx = makeBitmapContext(width: w, height: h)
        let grad = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [
                CGColor(red: 0.1, green: 0.2, blue: 0.5, alpha: 1),
                CGColor(red: 0.9, green: 0.5, blue: 0.2, alpha: 1),
            ] as CFArray,
            locations: nil
        )!
        ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: w, y: h), options: [])
        return ctx.makeImage()!
    }

    @Test("Run AnnotationKit microbenchmarks")
    @MainActor
    func runBenchmarks() throws {
        let bordered4K = Self.make4KBorderedImage()
        let gradient4K = Self.make4KGradientImage()

        // 1. ImageAutoBalancer on 4K non-bordered (gradient) screenshot
        var sinkRect: CGRect?
        let autoBalanceNoBorderUS = Self.measureMedianMicroseconds(warmup: 1, iterations: 5) {
            sinkRect = ImageAutoBalancer.balancedCropRect(in: gradient4K)
            Self.blackBox(sinkRect)
        }

        // 2. ImageAutoBalancer on 4K uneven-bordered screenshot
        let autoBalanceBorderedUS = Self.measureMedianMicroseconds(warmup: 1, iterations: 5) {
            sinkRect = ImageAutoBalancer.balancedCropRect(in: bordered4K)
            Self.blackBox(sinkRect)
        }
        #expect(sinkRect == CGRect(x: 60, y: 100, width: 3780, height: 2040))

        // 3. PixelateObject .blur cold render on 400x240 crop of 4K image
        let smallCtx = Self.makeBitmapContext(width: 500, height: 300)
        smallCtx.translateBy(x: 0, y: 300)
        smallCtx.scaleBy(x: 1, y: -1)
        let blurCropUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            let obj = PixelateObject(rect: CGRect(x: 50, y: 30, width: 400, height: 240), blockSize: 12, mode: .blur)
            obj.renderWithSource(in: smallCtx, sourceImage: gradient4K)
            Self.blackBox(obj.cachedRedactedImage)
        }

        // 4. PixelateObject .blur full-4K interactive prewarm/miss
        let blur4KUS = Self.measureMedianMicroseconds(warmup: 1, iterations: 5) {
            PixelateObject.clearInteractiveBlurCache(for: gradient4K)
            let obj = PixelateObject(rect: CGRect(x: 50, y: 30, width: 400, height: 240), blockSize: 12, mode: .blur)
            obj.renderWithSource(in: smallCtx, sourceImage: gradient4K, isInteractive: true)
            Self.blackBox(obj)
        }
        PixelateObject.clearInteractiveBlurCache(for: gradient4K)

        // 5. PixelateObject .pixelate cold render on 400x240 crop of 4K image
        let pixelateCropUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            let obj = PixelateObject(rect: CGRect(x: 50, y: 30, width: 400, height: 240), blockSize: 12, mode: .pixelate)
            obj.renderWithSource(in: smallCtx, sourceImage: gradient4K)
            Self.blackBox(obj.cachedRedactedImage)
        }

        // 6. AnnotationRenderer.drawLoupe on 4K image with 40 distant annotations
        var sceneObjects: [any AnnotationObject] = []
        for i in 0..<20 {
            let y = CGFloat(100 + i * 90)
            sceneObjects.append(TextObject(text: "Label #\(i) annotation text", origin: CGPoint(x: 100, y: y), fontSize: 28))
            sceneObjects.append(ArrowObject(start: CGPoint(x: 400, y: y), end: CGPoint(x: 800, y: y + 40)))
        }
        let loupe = LoupeObject(center: CGPoint(x: 2400, y: 1200), radius: 80, magnification: 2)
        sceneObjects.append(loupe)
        let loupeIndex = sceneObjects.count - 1
        let loupeCtx = Self.makeBitmapContext(width: 240, height: 240)
        loupeCtx.translateBy(x: -2280, y: 1320)
        loupeCtx.scaleBy(x: 1, y: -1)
        let drawLoupeUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            AnnotationRenderer.drawLoupe(loupe, at: loupeIndex, in: sceneObjects, sourceImage: gradient4K, in: loupeCtx)
            Self.blackBox(loupeCtx)
        }

        // 7. SpotlightObject.renderDim with 2 overlapping spotlights on 4K canvas
        let spotCtx = Self.makeBitmapContext(width: 3840, height: 2160)
        spotCtx.translateBy(x: 0, y: 2160)
        spotCtx.scaleBy(x: 1, y: -1)
        let canvas4K = CGRect(x: 0, y: 0, width: 3840, height: 2160)
        let overlappingSpots: [any AnnotationObject] = [
            SpotlightObject(rect: CGRect(x: 500, y: 400, width: 300, height: 240)),
            SpotlightObject(rect: CGRect(x: 680, y: 500, width: 300, height: 240)),
        ]
        let spotlightOverlap4KUS = Self.measureMedianMicroseconds(warmup: 1, iterations: 5) {
            SpotlightObject.renderDim(for: overlappingSpots, canvas: canvas4K, in: spotCtx)
            Self.blackBox(spotCtx)
        }

        // 8. BezierSmoothing.segmentBounds x 10,000 & FreehandObject 2,000-point stroke
        let testPoints: [CGPoint] = (0..<2000).map { i in
            let t = CGFloat(i)
            return CGPoint(x: 20 + t * 1.8, y: 400 + sin(t * 0.15) * 120 + cos(t * 0.04) * 50)
        }
        let segStart = CGPoint(x: 10, y: 20)
        let seg = BezierSmoothing.CubicSegment(
            end: CGPoint(x: 110, y: 45),
            control1: CGPoint(x: 35, y: 160),
            control2: CGPoint(x: 85, y: -40)
        )
        let segBounds10kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            var acc: CGFloat = 0
            for _ in 0..<10_000 {
                let r = BezierSmoothing.segmentBounds(from: segStart, segment: seg)
                acc += r.width + r.height
            }
            Self.blackBox(acc)
        }

        let freehand2kUS = Self.measureMedianMicroseconds(warmup: 1, iterations: 7) {
            let stroke = FreehandObject(style: StrokeStyle(lineWidth: 4))
            stroke.points.reserveCapacity(2000)
            var dirtyCount = 0
            for p in testPoints {
                if stroke.addPointReturningDirtyRect(p, minimumDistance: 0) != nil {
                    dirtyCount += 1
                }
            }
            Self.blackBox(dirtyCount)
        }

        // 9. Curved ArrowObject hitTest x 10,000 & tapered render x 500
        let curvedArrow = ArrowObject(
            start: CGPoint(x: 40, y: 40),
            end: CGPoint(x: 440, y: 240),
            style: StrokeStyle(color: .red, lineWidth: 5, arrowHead: .tapered)
        )
        curvedArrow.controlPoint = CGPoint(x: 240, y: 20)
        let arrowHitTest10kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            var hits = 0
            for i in 0..<10_000 {
                let pt = CGPoint(x: CGFloat(50 + (i % 380)), y: CGFloat(60 + ((i * 7) % 160)))
                if curvedArrow.hitTest(point: pt, threshold: 6) { hits += 1 }
            }
            Self.blackBox(hits)
        }
        let arrowRender500US = Self.measureMedianMicroseconds(warmup: 1, iterations: 7) {
            for _ in 0..<500 {
                curvedArrow.render(in: smallCtx)
            }
            Self.blackBox(smallCtx)
        }

        // 10. AnnotationDocument pushUndo (100 objects x 50 edits) & updateImageSizePreservingObjects
        let docPushUndo50US = Self.measureMedianMicroseconds(warmup: 1, iterations: 7) {
            let doc = AnnotationDocument(imageSize: CGSize(width: 3840, height: 2160))
            var initial: [any AnnotationObject] = []
            for i in 0..<25 {
                let y = CGFloat(i * 40)
                initial.append(RectangleObject(rect: CGRect(x: 20, y: y, width: 100, height: 30)))
                initial.append(ArrowObject(start: CGPoint(x: 150, y: y), end: CGPoint(x: 300, y: y + 20)))
                initial.append(PixelateObject(rect: CGRect(x: 350, y: y, width: 120, height: 30), mode: .blur))
                initial.append(FreehandObject(points: Array(testPoints.prefix(200))))
            }
            doc.addObjects(initial)
            for i in 0..<50 {
                doc.setCropRect(CGRect(x: CGFloat(i), y: CGFloat(i), width: 2000, height: 1200))
            }
            Self.blackBox(doc.canUndo)
        }

        let docShift50US = Self.measureMedianMicroseconds(warmup: 1, iterations: 7) {
            let doc = AnnotationDocument(imageSize: CGSize(width: 3840, height: 2160))
            var initial: [any AnnotationObject] = []
            for i in 0..<20 {
                initial.append(FreehandObject(points: Array(testPoints.prefix(200))))
                initial.append(RectangleObject(rect: CGRect(x: CGFloat(i * 30), y: 20, width: 80, height: 40)))
            }
            doc.addObjects(initial)
            for i in 0..<50 {
                doc.setCropRect(CGRect(x: CGFloat(i), y: 0, width: 1000, height: 800))
            }
            doc.updateImageSizePreservingObjects(
                size: CGSize(width: 4000, height: 2200),
                objectOffset: CGSize(width: 80, height: 20)
            )
            Self.blackBox(doc.imageSize)
        }

        // 11. CounterObject render x 500
        let counters = (1...20).map { n in
            CounterObject(center: CGPoint(x: CGFloat(n * 22), y: 120), number: n, radius: 16)
        }
        let counterRender500US = Self.measureMedianMicroseconds(warmup: 1, iterations: 7) {
            for _ in 0..<25 {
                for c in counters { c.render(in: smallCtx) }
            }
            Self.blackBox(smallCtx)
        }

        print("""
        === ANNOTATIONKIT BENCHMARKS (median µs) ===
        autoBalance_4K_noBorder_us: \(String(format: "%.1f", autoBalanceNoBorderUS))
        autoBalance_4K_bordered_us: \(String(format: "%.1f", autoBalanceBorderedUS))
        blur_400x240_cold_us: \(String(format: "%.1f", blurCropUS))
        blur_4K_full_prewarm_us: \(String(format: "%.1f", blur4KUS))
        pixelate_400x240_cold_us: \(String(format: "%.1f", pixelateCropUS))
        drawLoupe_4K_40objs_us: \(String(format: "%.1f", drawLoupeUS))
        spotlight_4K_2overlap_us: \(String(format: "%.1f", spotlightOverlap4KUS))
        bezier_segmentBounds_10k_us: \(String(format: "%.1f", segBounds10kUS))
        freehand_addPoint_2k_us: \(String(format: "%.1f", freehand2kUS))
        arrow_curved_hitTest_10k_us: \(String(format: "%.1f", arrowHitTest10kUS))
        arrow_tapered_render_500_us: \(String(format: "%.1f", arrowRender500US))
        doc_pushUndo_100objs_x50_us: \(String(format: "%.1f", docPushUndo50US))
        doc_shiftUndoStack_50deep_us: \(String(format: "%.1f", docShift50US))
        counter_render_500_us: \(String(format: "%.1f", counterRender500US))
        ============================================
        """)
    }
}
