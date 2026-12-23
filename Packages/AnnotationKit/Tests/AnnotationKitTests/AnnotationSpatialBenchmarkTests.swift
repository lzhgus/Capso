import CoreGraphics
import Foundation
import Testing
@testable import AnnotationKit

@Suite("AnnotationKit Spatial Index & Delta Undo Benchmarks", .serialized)
struct AnnotationSpatialBenchmarkTests {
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

    /// Builds a deterministic 500-object mixed-type 4K canvas.
    private static func make500Objects() -> [any AnnotationObject] {
        var result: [any AnnotationObject] = []
        result.reserveCapacity(500)
        for i in 0..<500 {
            let col = i % 25
            let row = i / 25
            let x = CGFloat(col * 150 + (i % 3) * 8)
            let y = CGFloat(row * 105 + (i % 5) * 4)
            switch i % 10 {
            case 0:
                result.append(RectangleObject(
                    rect: CGRect(x: x, y: y, width: 90, height: 60),
                    style: StrokeStyle(color: .red, lineWidth: 3, filled: i % 20 == 0)
                ))
            case 1:
                result.append(EllipseObject(
                    rect: CGRect(x: x, y: y, width: 84, height: 56),
                    style: StrokeStyle(color: .blue, lineWidth: 3, filled: false)
                ))
            case 2:
                result.append(ArrowObject(
                    start: CGPoint(x: x, y: y),
                    end: CGPoint(x: x + 95, y: y + 55),
                    style: StrokeStyle(color: .orange, lineWidth: 4)
                ))
            case 3:
                let line = LineObject(
                    start: CGPoint(x: x, y: y + 10),
                    end: CGPoint(x: x + 100, y: y + 50),
                    style: StrokeStyle(color: .green, lineWidth: 3)
                )
                line.controlPoint = CGPoint(x: x + 50, y: y - 10)
                result.append(line)
            case 4:
                result.append(PixelateObject(
                    rect: CGRect(x: x, y: y, width: 100, height: 48),
                    blockSize: 12,
                    mode: .pixelate
                ))
            case 5:
                result.append(CounterObject(
                    center: CGPoint(x: x + 30, y: y + 30),
                    tip: CGPoint(x: x + 85, y: y + 55),
                    number: (i / 10) + 1,
                    radius: 18
                ))
            case 6:
                result.append(LoupeObject(
                    center: CGPoint(x: x + 45, y: y + 40),
                    radius: 36,
                    magnification: 2
                ))
            case 7:
                result.append(TextObject(
                    text: "Note #\(i)",
                    origin: CGPoint(x: x, y: y),
                    boxSize: CGSize(width: 110, height: 32),
                    fontSize: 22
                ))
            case 8:
                let pts = (0..<24).map { k in
                    CGPoint(x: x + CGFloat(k) * 4, y: y + sin(CGFloat(k) * 0.4) * 18 + 20)
                }
                result.append(FreehandObject(points: pts, style: StrokeStyle(color: .purple, lineWidth: 4)))
            default:
                result.append(SpotlightObject(rect: CGRect(x: x, y: y, width: 96, height: 64)))
            }
        }
        return result
    }

    private static func makeQueryPoints(count: Int) -> [CGPoint] {
        var pts: [CGPoint] = []
        pts.reserveCapacity(count)
        for i in 0..<count {
            let slot = (i * 37) % 500
            let col = slot % 25
            let row = slot / 25
            if i % 3 == 0 {
                pts.append(CGPoint(x: CGFloat(col * 150) + 138, y: CGFloat(row * 105) + 96))
            } else {
                pts.append(CGPoint(x: CGFloat(col * 150) + 25, y: CGFloat(row * 105) + 25))
            }
        }
        return pts
    }

    private static func makeDirtyRects(count: Int) -> [CGRect] {
        var rects: [CGRect] = []
        rects.reserveCapacity(count)
        for i in 0..<count {
            let x = CGFloat((i * 193) % 3680)
            let y = CGFloat((i * 131) % 2040)
            rects.append(CGRect(x: x, y: y, width: 160, height: 120))
        }
        return rects
    }

    @Test("Benchmark 500-object spatial queries and delta undo/redo")
    @MainActor
    func benchmark500Objects() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 3840, height: 2160))
        doc.addObjects(Self.make500Objects())

        let queryPoints = Self.makeQueryPoints(count: 1000)
        let dirtyRects = Self.makeDirtyRects(count: 1000)

        // Verify exact parity between spatial index and linear scan on every benchmark query.
        for pt in queryPoints {
            let expected = doc.objects.reversed().first { $0.hitTest(point: pt, threshold: 8) }
            #expect(doc.objectAt(point: pt)?.id == expected?.id)
        }
        for rect in dirtyRects {
            let expected = doc.objects.filter { $0.bounds.intersects(rect) }.map(\.id)
            #expect(doc.objectsIntersecting(rect).map(\.id) == expected)
        }

        let linearObjectAt1kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            var hits = 0
            for pt in queryPoints {
                for obj in doc.objects.reversed() where obj.hitTest(point: pt, threshold: 8) {
                    hits += 1
                    break
                }
            }
            Self.blackBox(hits)
        }

        let spatialObjectAt1kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            var hits = 0
            for pt in queryPoints {
                if doc.objectAt(point: pt) != nil { hits += 1 }
            }
            Self.blackBox(hits)
        }

        let linearIntersect1kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            var total = 0
            for rect in dirtyRects {
                var matched: [any AnnotationObject] = []
                for obj in doc.objects where obj.bounds.intersects(rect) {
                    matched.append(obj)
                }
                total += matched.count
            }
            Self.blackBox(total)
        }

        let spatialIntersect1kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            var total = 0
            for rect in dirtyRects {
                total += doc.objectsIntersecting(rect).count
            }
            Self.blackBox(total)
        }

        // Pure 50 single-object move undo pushes on an already-populated 500-object document.
        let moveDoc = AnnotationDocument(imageSize: CGSize(width: 3840, height: 2160))
        moveDoc.addObjects(Self.make500Objects())
        let moveTarget = moveDoc.objects[250]
        moveDoc.selectObject(id: moveTarget.id)
        let push50MovesUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            for i in 0..<50 {
                moveDoc.beginDrag()
                let dx: CGFloat = (i % 2 == 0) ? 4 : -4
                moveTarget.move(by: CGSize(width: dx, height: 1))
                moveDoc.endDrag()
            }
            Self.blackBox(moveDoc.canUndo)
        }
        let retainedSnapshots50Moves = moveDoc.retainedUndoSnapshotCount
        let retainedBytes50Moves = moveDoc.estimatedUndoMemoryBytes
        let legacySnapshots50Moves = 50 * 500
        let legacyBytes50Moves = legacySnapshots50Moves * MemoryLayout<AnnotationDocument.ObjectSnapshot>.stride

        // Pure 50 add + remove undo pushes on a 500-object document.
        let addDoc = AnnotationDocument(imageSize: CGSize(width: 3840, height: 2160))
        addDoc.addObjects(Self.make500Objects())
        let push50AddRemoveUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            for i in 0..<25 {
                let r = RectangleObject(rect: CGRect(x: CGFloat(i * 10), y: 20, width: 40, height: 30))
                addDoc.addObject(r)
                addDoc.removeObject(id: r.id)
            }
            Self.blackBox(addDoc.objects.count)
        }
        let retainedSnapshots50AddRemove = addDoc.retainedUndoSnapshotCount

        // Pure 50 undo + 50 redo round-trips on a 500-object document (50 single-object moves).
        let rtDoc = AnnotationDocument(imageSize: CGSize(width: 3840, height: 2160))
        rtDoc.addObjects(Self.make500Objects())
        let rtTarget = rtDoc.objects[250]
        rtDoc.selectObject(id: rtTarget.id)
        for _ in 0..<50 {
            rtDoc.beginDrag()
            rtTarget.move(by: CGSize(width: 2, height: 1))
            rtDoc.endDrag()
        }
        let undoRedo50RoundTripUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 11) {
            for _ in 0..<50 { rtDoc.undo() }
            for _ in 0..<50 { rtDoc.redo() }
            Self.blackBox(rtDoc.objects.count)
        }

        print("""
        === SPATIAL & DELTA UNDO BENCHMARKS (500 objects, median µs) ===
        objectAt_linear_500objs_1000queries_us:    \(String(format: "%.1f", linearObjectAt1kUS))
        objectAt_spatial_500objs_1000queries_us:   \(String(format: "%.1f", spatialObjectAt1kUS))
        objectAt_speedup:                          \(String(format: "%.1fx", linearObjectAt1kUS / max(0.1, spatialObjectAt1kUS)))
        intersect_linear_500objs_1000queries_us:   \(String(format: "%.1f", linearIntersect1kUS))
        intersect_spatial_500objs_1000queries_us:  \(String(format: "%.1f", spatialIntersect1kUS))
        intersect_speedup:                         \(String(format: "%.1fx", linearIntersect1kUS / max(0.1, spatialIntersect1kUS)))
        undoPush_500objs_50moves_us:               \(String(format: "%.1f", push50MovesUS))
        undoPush_500objs_50addRemove_us:           \(String(format: "%.1f", push50AddRemoveUS))
        undoRedo_500objs_50roundtrips_us:          \(String(format: "%.1f", undoRedo50RoundTripUS))
        retained_snapshots_50moves:                \(retainedSnapshots50Moves) (vs \(legacySnapshots50Moves) legacy = \(String(format: "%.1fx", Double(legacySnapshots50Moves) / Double(max(1, retainedSnapshots50Moves)))) fewer)
        retained_snapshots_50addRemove:            \(retainedSnapshots50AddRemove) (vs \(legacySnapshots50Moves) legacy = \(String(format: "%.1fx", Double(legacySnapshots50Moves) / Double(max(1, retainedSnapshots50AddRemove)))) fewer)
        retained_bytes_50moves:                    \(retainedBytes50Moves) B (vs \(legacyBytes50Moves) B legacy = \(String(format: "%.1fx", Double(legacyBytes50Moves) / Double(max(1, retainedBytes50Moves)))) less)
        ================================================================
        """)
    }
}
