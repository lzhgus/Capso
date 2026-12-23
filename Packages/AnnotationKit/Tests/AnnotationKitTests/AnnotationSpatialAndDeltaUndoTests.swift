import CoreGraphics
import Foundation
import Testing
@testable import AnnotationKit

/// Custom non-built-in `AnnotationObject` conformer to prove both spatial indexing
/// and delta undo remain 100% exact for arbitrary external conformers.
private final class CustomTestAnnotation: AnnotationObject, @unchecked Sendable {
    let id = ObjectID()
    var style: StrokeStyle
    var rect: CGRect
    var tag: Int

    init(rect: CGRect, tag: Int = 0, style: StrokeStyle = StrokeStyle()) {
        self.rect = rect
        self.tag = tag
        self.style = style
    }

    var bounds: CGRect { rect }

    func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        rect.insetBy(dx: -threshold, dy: -threshold).contains(point)
    }

    func render(in context: CGContext) {}

    func move(by delta: CGSize) {
        rect = rect.offsetBy(dx: delta.width, dy: delta.height)
    }

    func copy() -> any AnnotationObject {
        CustomTestAnnotation(rect: rect, tag: tag, style: style)
    }
}

/// Canonical value representation of an `AnnotationObject` used to compare
/// `AnnotationDocument` state against the full-snapshot oracle.
private enum ObjectFingerprint: Equatable {
    case rectangle(CGRect, CGFloat, StrokeStyle)
    case ellipse(CGRect, StrokeStyle)
    case line(CGPoint, CGPoint, CGPoint?, StrokeStyle)
    case arrow(CGPoint, CGPoint, CGPoint?, CGFloat, StrokeStyle)
    case freehand([CGPoint], StrokeStyle)
    case pixelate(CGRect, CGFloat, RedactionMode, StrokeStyle)
    case spotlight(CGRect, StrokeStyle)
    case loupe(CGPoint, CGFloat, CGFloat, StrokeStyle)
    case counter(CGPoint, CGPoint?, Int, CGFloat, StrokeStyle)
    case text(String, CGPoint, CGSize?, CGFloat, String, AnnotationColor?, AnnotationColor?, AnnotationColor?, StrokeStyle)
    case custom(CGRect, Int, StrokeStyle)

    static func of(_ obj: any AnnotationObject) -> ObjectFingerprint {
        switch obj {
        case let r as RectangleObject:
            return .rectangle(r.rect, r.cornerRadius, r.style)
        case let e as EllipseObject:
            return .ellipse(e.rect, e.style)
        case let l as LineObject:
            return .line(l.start, l.end, l.controlPoint, l.style)
        case let a as ArrowObject:
            return .arrow(a.start, a.end, a.controlPoint, a.headLength, a.style)
        case let f as FreehandObject:
            return .freehand(f.points, f.style)
        case let p as PixelateObject:
            return .pixelate(p.rect, p.blockSize, p.mode, p.style)
        case let s as SpotlightObject:
            return .spotlight(s.rect, s.style)
        case let l as LoupeObject:
            return .loupe(l.center, l.radius, l.magnification, l.style)
        case let c as CounterObject:
            return .counter(c.center, c.tip, c.number, c.radius, c.style)
        case let t as TextObject:
            return .text(
                t.text, t.origin, t.boxSize, t.fontSize, t.fontName,
                t.fillColor, t.outlineColor, t.glyphStrokeColor, t.style
            )
        case let c as CustomTestAnnotation:
            return .custom(c.rect, c.tag, c.style)
        default:
            fatalError("Unhandled AnnotationObject type \(type(of: obj))")
        }
    }

    func materialize(offset: CGSize = .zero) -> any AnnotationObject {
        let obj: any AnnotationObject
        switch self {
        case let .rectangle(r, cr, s):
            let o = RectangleObject(rect: r, style: s); o.cornerRadius = cr; obj = o
        case let .ellipse(r, s):
            obj = EllipseObject(rect: r, style: s)
        case let .line(st, en, cp, s):
            let o = LineObject(start: st, end: en, style: s); o.controlPoint = cp; obj = o
        case let .arrow(st, en, cp, hl, s):
            let o = ArrowObject(start: st, end: en, style: s); o.controlPoint = cp; o.headLength = hl; obj = o
        case let .freehand(pts, s):
            obj = FreehandObject(points: pts, style: s)
        case let .pixelate(r, bs, m, s):
            let o = PixelateObject(rect: r, blockSize: bs, mode: m); o.style = s; obj = o
        case let .spotlight(r, s):
            obj = SpotlightObject(rect: r, style: s)
        case let .loupe(c, rad, mag, s):
            obj = LoupeObject(center: c, radius: rad, magnification: mag, style: s)
        case let .counter(c, tip, num, rad, s):
            obj = CounterObject(center: c, tip: tip, number: num, radius: rad, style: s)
        case let .text(txt, orig, box, fs, fn, fc, oc, gsc, s):
            obj = TextObject(
                text: txt, origin: orig, boxSize: box, fontSize: fs, fontName: fn,
                fillColor: fc, outlineColor: oc, glyphStrokeColor: gsc, style: s
            )
        case let .custom(r, tag, s):
            obj = CustomTestAnnotation(rect: r, tag: tag, style: s)
        }
        if offset != .zero {
            obj.move(by: offset)
        }
        return obj
    }
}

/// Reference full-snapshot oracle replicating the exact legacy O(N) undo semantics.
@MainActor
private final class FullSnapshotOracle {
    private static let maxUndoDepth = 50
    struct Snap {
        var objects: [ObjectFingerprint]
        var cropRect: CGRect?
        var imageSize: CGSize
        var pendingOffset: CGSize = .zero
    }

    var imageSize: CGSize
    var objects: [any AnnotationObject] = []
    var cropRect: CGRect?
    var undoStack: [Snap] = []
    var redoStack: [Snap] = []

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var hasUnsavedChanges: Bool { !objects.isEmpty || cropRect != nil || canUndo }

    init(imageSize: CGSize) {
        self.imageSize = imageSize
    }

    private func capture() -> Snap {
        Snap(objects: objects.map(ObjectFingerprint.of), cropRect: cropRect, imageSize: imageSize)
    }

    private func pushUndo() {
        undoStack.append(capture())
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
        redoStack.removeAll(keepingCapacity: true)
    }

    private func apply(_ snap: Snap) {
        objects = snap.objects.map { $0.materialize(offset: snap.pendingOffset) }
        cropRect = snap.cropRect
        imageSize = snap.imageSize
    }

    func addObject(_ obj: any AnnotationObject) {
        pushUndo()
        objects.append(obj)
    }

    func addObjects(_ list: [any AnnotationObject]) {
        guard !list.isEmpty else { return }
        pushUndo()
        objects.append(contentsOf: list)
    }

    func removeObject(at index: Int?) {
        pushUndo()
        if let index, index >= 0 && index < objects.count {
            objects.remove(at: index)
        }
    }

    func removeAllObjects() {
        guard !objects.isEmpty else { return }
        pushUndo()
        objects.removeAll()
    }

    func reorderObject(from: Int, to: Int) {
        guard from >= 0, from < objects.count, to >= 0, to < objects.count, from != to else { return }
        pushUndo()
        let obj = objects.remove(at: from)
        objects.insert(obj, at: to)
    }

    func beginDrag() {
        pushUndo()
    }

    func setCropRect(_ rect: CGRect?) {
        pushUndo()
        cropRect = rect
    }

    func replaceImage(size: CGSize) {
        pushUndo()
        imageSize = size
        cropRect = nil
    }

    func updateImageSizePreservingObjects(size: CGSize, objectOffset: CGSize) {
        imageSize = size
        cropRect = nil
        if objectOffset != .zero {
            for obj in objects { obj.move(by: objectOffset) }
        }
        for i in undoStack.indices {
            undoStack[i].pendingOffset.width += objectOffset.width
            undoStack[i].pendingOffset.height += objectOffset.height
            undoStack[i].cropRect = nil
            undoStack[i].imageSize = size
        }
        for i in redoStack.indices {
            redoStack[i].pendingOffset.width += objectOffset.width
            redoStack[i].pendingOffset.height += objectOffset.height
            redoStack[i].cropRect = nil
            redoStack[i].imageSize = size
        }
    }

    func undo() {
        guard let snap = undoStack.popLast() else { return }
        redoStack.append(capture())
        apply(snap)
    }

    func redo() {
        guard let snap = redoStack.popLast() else { return }
        undoStack.append(capture())
        apply(snap)
    }

    func fingerprints() -> [ObjectFingerprint] {
        objects.map(ObjectFingerprint.of)
    }
}

private struct DeterministicRNG {
    var state: UInt64
    mutating func nextUInt64() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
    mutating func nextInt(_ upperBound: Int) -> Int {
        Int(nextUInt64() % UInt64(upperBound))
    }
    mutating func nextCGFloat(in range: ClosedRange<CGFloat>) -> CGFloat {
        let unit = CGFloat(nextUInt64() >> 11) / CGFloat(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }
}

@Suite("AnnotationDocument Spatial Index & Structural Delta Undo")
struct AnnotationSpatialAndDeltaUndoTests {
    private static func makeObject(kind: Int, rng: inout DeterministicRNG) -> any AnnotationObject {
        let x = rng.nextCGFloat(in: -200...2200).rounded()
        let y = rng.nextCGFloat(in: -200...1400).rounded()
        let w = rng.nextCGFloat(in: 12...180).rounded()
        let h = rng.nextCGFloat(in: 12...140).rounded()
        let colors: [AnnotationColor] = [.red, .orange, .yellow, .green, .blue, .purple, .white, .black]
        let style = StrokeStyle(
            color: colors[rng.nextInt(colors.count)],
            lineWidth: CGFloat(1 + rng.nextInt(14)),
            opacity: rng.nextInt(2) == 0 ? 1.0 : 0.7,
            filled: rng.nextInt(2) == 0,
            pattern: StrokePattern.allCases[rng.nextInt(StrokePattern.allCases.count)],
            arrowHead: ArrowHeadStyle.allCases[rng.nextInt(ArrowHeadStyle.allCases.count)]
        )
        switch kind % 11 {
        case 0:
            let r = RectangleObject(rect: CGRect(x: x, y: y, width: w, height: h), style: style)
            r.cornerRadius = CGFloat(rng.nextInt(10))
            return r
        case 1:
            return EllipseObject(rect: CGRect(x: x, y: y, width: w, height: h), style: style)
        case 2:
            let l = LineObject(start: CGPoint(x: x, y: y), end: CGPoint(x: x + w, y: y + h), style: style)
            if rng.nextInt(2) == 0 {
                l.controlPoint = CGPoint(x: x + w * 0.5, y: y - 30)
            }
            return l
        case 3:
            let a = ArrowObject(start: CGPoint(x: x, y: y), end: CGPoint(x: x + w, y: y + h), style: style)
            if rng.nextInt(2) == 0 {
                a.controlPoint = CGPoint(x: x + w * 0.4, y: y + h + 25)
            }
            a.headLength = CGFloat(10 + rng.nextInt(16))
            return a
        case 4:
            let pts = (0..<(3 + rng.nextInt(12))).map { k in
                CGPoint(x: x + CGFloat(k * 9), y: y + CGFloat((k % 3) * 12))
            }
            return FreehandObject(points: pts, style: style)
        case 5:
            let p = PixelateObject(
                rect: CGRect(x: x, y: y, width: w, height: h),
                blockSize: CGFloat(6 + rng.nextInt(16)),
                mode: RedactionMode.allCases[rng.nextInt(RedactionMode.allCases.count)]
            )
            p.style = style
            return p
        case 6:
            return SpotlightObject(rect: CGRect(x: x, y: y, width: w, height: h), style: style)
        case 7:
            return LoupeObject(
                center: CGPoint(x: x + w * 0.5, y: y + h * 0.5),
                radius: CGFloat(24 + rng.nextInt(60)),
                magnification: LoupeObject.magnifications[rng.nextInt(LoupeObject.magnifications.count)],
                style: style
            )
        case 8:
            return CounterObject(
                center: CGPoint(x: x + 20, y: y + 20),
                tip: rng.nextInt(2) == 0 ? CGPoint(x: x + w, y: y + h) : nil,
                number: 1 + rng.nextInt(25),
                radius: CGFloat(14 + rng.nextInt(12)),
                style: style
            )
        case 9:
            return TextObject(
                text: "Txt-\(rng.nextInt(999))",
                origin: CGPoint(x: x, y: y),
                boxSize: rng.nextInt(2) == 0 ? CGSize(width: max(60, w), height: max(28, h)) : nil,
                fontSize: CGFloat(16 + rng.nextInt(32)),
                fillColor: rng.nextInt(2) == 0 ? .black : nil,
                outlineColor: rng.nextInt(2) == 0 ? .white : nil,
                glyphStrokeColor: rng.nextInt(2) == 0 ? .yellow : nil,
                style: style
            )
        default:
            return CustomTestAnnotation(rect: CGRect(x: x, y: y, width: w, height: h), tag: rng.nextInt(100), style: style)
        }
    }

    private static func mutateObjectDirectly(_ obj: any AnnotationObject, rng: inout DeterministicRNG) {
        let dx = rng.nextCGFloat(in: -120...120).rounded()
        let dy = rng.nextCGFloat(in: -120...120).rounded()
        switch obj {
        case let r as RectangleObject:
            if rng.nextInt(2) == 0 {
                r.rect = CGRect(x: r.rect.minX + dx, y: r.rect.minY + dy, width: max(10, r.rect.width + 15), height: max(10, r.rect.height + 10))
                r.cornerRadius = CGFloat(rng.nextInt(12))
            } else {
                r.move(by: CGSize(width: dx, height: dy))
                r.style.lineWidth = CGFloat(1 + rng.nextInt(12))
                r.style.filled.toggle()
            }
        case let e as EllipseObject:
            e.rect = CGRect(x: e.rect.minX + dx, y: e.rect.minY + dy, width: max(10, e.rect.width + 20), height: max(10, e.rect.height - 5))
            e.style.filled.toggle()
        case let l as LineObject:
            l.start = CGPoint(x: l.start.x + dx, y: l.start.y + dy)
            l.end = CGPoint(x: l.end.x + dx + 12, y: l.end.y + dy - 8)
            l.controlPoint = rng.nextInt(2) == 0 ? CGPoint(x: l.start.x + 30, y: l.end.y - 20) : nil
        case let a as ArrowObject:
            a.start.x += dx
            a.end.y += dy
            a.headLength = CGFloat(10 + rng.nextInt(20))
            a.style.lineWidth = CGFloat(2 + rng.nextInt(10))
        case let f as FreehandObject:
            if rng.nextInt(3) == 0 {
                _ = f.addPointReturningDirtyRect(CGPoint(x: (f.points.last?.x ?? 0) + 15, y: (f.points.last?.y ?? 0) + 12), minimumDistance: 0)
            } else if rng.nextInt(2) == 0 {
                f.move(by: CGSize(width: dx, height: dy))
            } else {
                var pts = f.points
                pts.append(CGPoint(x: dx, y: dy))
                f.points = pts
            }
        case let p as PixelateObject:
            p.rect = p.rect.offsetBy(dx: dx, dy: dy)
            p.blockSize = CGFloat(6 + rng.nextInt(20))
            p.mode = RedactionMode.allCases[rng.nextInt(RedactionMode.allCases.count)]
        case let s as SpotlightObject:
            s.rect = CGRect(x: s.rect.minX + dx, y: s.rect.minY + dy, width: max(20, s.rect.width + 10), height: max(20, s.rect.height + 10))
        case let l as LoupeObject:
            l.center = CGPoint(x: l.center.x + dx, y: l.center.y + dy)
            l.radius = CGFloat(28 + rng.nextInt(50))
            l.magnification = LoupeObject.magnifications[rng.nextInt(LoupeObject.magnifications.count)]
        case let c as CounterObject:
            c.move(by: CGSize(width: dx, height: dy))
            c.number += 1
            c.tip = rng.nextInt(2) == 0 ? CGPoint(x: c.center.x + 60, y: c.center.y + 40) : nil
        case let t as TextObject:
            t.text = "Edited-\(rng.nextInt(1000))"
            t.origin = CGPoint(x: t.origin.x + dx, y: t.origin.y + dy)
            t.fontSize = CGFloat(14 + rng.nextInt(36))
            t.fillColor = rng.nextInt(2) == 0 ? .blue : nil
        case let c as CustomTestAnnotation:
            c.rect = c.rect.offsetBy(dx: dx, dy: dy)
            c.tag += 1
        default:
            obj.move(by: CGSize(width: dx, height: dy))
        }
    }

    @MainActor
    private static func verifySpatialParity(doc: AnnotationDocument, rng: inout DeterministicRNG, queryCount: Int) {
        let objects = doc.objects
        for q in 0..<queryCount {
            let pt: CGPoint
            if !objects.isEmpty && q % 3 != 0 {
                let target = objects[rng.nextInt(objects.count)]
                let b = target.bounds.standardized
                pt = CGPoint(
                    x: b.midX + rng.nextCGFloat(in: -b.width * 0.6...b.width * 0.6),
                    y: b.midY + rng.nextCGFloat(in: -b.height * 0.6...b.height * 0.6)
                )
            } else {
                pt = CGPoint(x: rng.nextCGFloat(in: -300...2500), y: rng.nextCGFloat(in: -300...1600))
            }
            let threshold: CGFloat = (q % 7 == 0) ? 24 : 8
            let actual = doc.objectAt(point: pt, threshold: threshold)
            let expected = objects.reversed().first { $0.hitTest(point: pt, threshold: threshold) }
            #expect(actual?.id == expected?.id, "objectAt mismatch at \(pt) threshold=\(threshold)")

            let rect = CGRect(
                x: rng.nextCGFloat(in: -300...2300),
                y: rng.nextCGFloat(in: -300...1500),
                width: rng.nextCGFloat(in: 20...450),
                height: rng.nextCGFloat(in: 20...350)
            )
            let actualIntersecting = doc.objectsIntersecting(rect).map(\.id)
            let expectedIntersecting = objects.filter { $0.bounds.intersects(rect) }.map(\.id)
            #expect(actualIntersecting == expectedIntersecting, "objectsIntersecting mismatch for \(rect)")
        }
    }

    @Test("Spatial index matches linear oracle across 200+ mixed objects, eccentric ellipses, direct mutations, reorder, negative coords, and edge rects")
    @MainActor
    func spatialIndexParityAndZeroStaleBounds() {
        var rng = DeterministicRNG(state: 0xC0FFEE1234567890)
        let doc = AnnotationDocument(imageSize: CGSize(width: 1920, height: 1080))

        // Add 220 mixed objects including eccentric ellipses, huge objects, negative coords, and custom objects.
        var initial: [any AnnotationObject] = []
        for i in 0..<200 {
            initial.append(Self.makeObject(kind: i, rng: &rng))
        }
        // Extreme eccentric ellipses (aspect > 10:1) to stress analytical hit envelope!
        initial.append(EllipseObject(rect: CGRect(x: 400, y: 400, width: 320, height: 16), style: StrokeStyle(lineWidth: 4, filled: false)))
        initial.append(EllipseObject(rect: CGRect(x: 900, y: 200, width: 14, height: 280), style: StrokeStyle(lineWidth: 6, filled: true)))
        // Huge object spanning many cells (overflow path)
        initial.append(RectangleObject(rect: CGRect(x: 50, y: 50, width: 1800, height: 1000), style: StrokeStyle(lineWidth: 3, filled: false)))
        // Zero-width / zero-height degenerate objects
        initial.append(RectangleObject(rect: CGRect(x: 600, y: 600, width: 0, height: 0), style: StrokeStyle(lineWidth: 3, filled: true)))
        initial.append(LineObject(start: CGPoint(x: 700, y: 700), end: CGPoint(x: 700, y: 700)))
        // Overlapping stack at same location to verify exact top-most z-order
        for k in 0..<15 {
            initial.append(RectangleObject(
                rect: CGRect(x: 1000 + CGFloat(k * 2), y: 500 + CGFloat(k * 2), width: 80, height: 60),
                style: StrokeStyle(lineWidth: 3, filled: true)
            ))
        }
        doc.addObjects(initial)

        // 1. Initial parity check (includes threshold=8 and threshold=24 > eccentric threshold 16).
        Self.verifySpatialParity(doc: doc, rng: &rng, queryCount: 250)

        // 2. Direct eccentric ellipse boundary hit tests (points far outside rect.maxX that still hit!)
        let flatEllipse = doc.objects[200]
        let farRightPt = CGPoint(x: 400 + 320 + 60, y: 408) // > 60px outside bounds.maxX!
        #expect(flatEllipse.hitTest(point: farRightPt, threshold: 8))
        #expect(doc.objectAt(point: farRightPt, threshold: 8)?.id == doc.objects.reversed().first { $0.hitTest(point: farRightPt, threshold: 8) }?.id)
        let veryFarRightPt = CGPoint(x: 400 + 320 + 130, y: 408)
        #expect(flatEllipse.hitTest(point: veryFarRightPt, threshold: 24))
        #expect(doc.objectAt(point: veryFarRightPt, threshold: 24)?.id == doc.objects.reversed().first { $0.hitTest(point: veryFarRightPt, threshold: 24) }?.id)

        // 3. Direct in-place mutations WITHOUT calling any AnnotationDocument methods (zero stale bounds!).
        for _ in 0..<40 {
            let idx = rng.nextInt(doc.objects.count)
            Self.mutateObjectDirectly(doc.objects[idx], rng: &rng)
            // Single-object incremental update path!
            let b = doc.objects[idx].bounds.standardized
            let probe = CGPoint(x: b.midX, y: b.midY)
            let actual = doc.objectAt(point: probe)
            let expected = doc.objects.reversed().first { $0.hitTest(point: probe, threshold: 8) }
            #expect(actual?.id == expected?.id)
        }
        Self.verifySpatialParity(doc: doc, rng: &rng, queryCount: 150)

        // 4. Multi-object direct mutation burst (without intermediate queries) then verify parity.
        for _ in 0..<15 {
            Self.mutateObjectDirectly(doc.objects[rng.nextInt(doc.objects.count)], rng: &rng)
        }
        Self.verifySpatialParity(doc: doc, rng: &rng, queryCount: 150)

        // 5. Reorder, add, remove, canvas offset, undo, redo — verify parity after each.
        doc.reorderObject(from: doc.objects.count - 1, to: 0)
        Self.verifySpatialParity(doc: doc, rng: &rng, queryCount: 80)

        doc.addObject(RectangleObject(rect: CGRect(x: -500, y: -500, width: 60, height: 60), style: StrokeStyle(filled: true)))
        Self.verifySpatialParity(doc: doc, rng: &rng, queryCount: 80)

        doc.removeObject(id: doc.objects[50].id)
        Self.verifySpatialParity(doc: doc, rng: &rng, queryCount: 80)

        doc.updateImageSizePreservingObjects(size: CGSize(width: 2400, height: 1400), objectOffset: CGSize(width: 120, height: -80))
        Self.verifySpatialParity(doc: doc, rng: &rng, queryCount: 80)

        doc.undo()
        doc.undo()
        Self.verifySpatialParity(doc: doc, rng: &rng, queryCount: 80)

        doc.redo()
        Self.verifySpatialParity(doc: doc, rng: &rng, queryCount: 80)

        // 6. Edge-case rects (empty, null, infinite)
        #expect(doc.objectsIntersecting(.null).isEmpty)
        #expect(doc.objectsIntersecting(.zero).isEmpty)
        #expect(doc.objectsIntersecting(CGRect(x: 100, y: 100, width: 0, height: 50)).isEmpty)
        #expect(doc.objectsIntersecting(.infinite).map(\.id) == doc.objects.filter { $0.bounds.intersects(.infinite) }.map(\.id))
        #expect(doc.objectAt(point: CGPoint(x: CGFloat.nan, y: 0)) == nil)
    }

    @Test("Exhaustive differential fuzzing: delta undo matches full-snapshot oracle across 300 mixed operations")
    @MainActor
    func differentialDeltaUndoMatchesOracle() {
        var rng = DeterministicRNG(state: 0xFEEDFACE98765432)
        let initialSize = CGSize(width: 1600, height: 1000)
        let doc = AnnotationDocument(imageSize: initialSize)
        let oracle = FullSnapshotOracle(imageSize: initialSize)

        func assertParity(step: Int, op: String) {
            #expect(doc.objects.map(ObjectFingerprint.of) == oracle.fingerprints(), "Step \(step) (\(op)): objects diverged")
            #expect(doc.cropRect == oracle.cropRect, "Step \(step) (\(op)): cropRect diverged")
            #expect(doc.imageSize == oracle.imageSize, "Step \(step) (\(op)): imageSize diverged")
            #expect(doc.canUndo == oracle.canUndo, "Step \(step) (\(op)): canUndo diverged")
            #expect(doc.canRedo == oracle.canRedo, "Step \(step) (\(op)): canRedo diverged")
            #expect(doc.hasUnsavedChanges == oracle.hasUnsavedChanges, "Step \(step) (\(op)): hasUnsavedChanges diverged")
            #expect(doc.hasSpotlights == doc.objects.contains(where: { $0 is SpotlightObject }), "Step \(step) (\(op)): hasSpotlights diverged")
        }

        // Seed 30 initial objects across all 11 types (including custom conformer).
        var seedDoc: [any AnnotationObject] = []
        var seedOracle: [any AnnotationObject] = []
        for i in 0..<30 {
            let obj = Self.makeObject(kind: i, rng: &rng)
            seedDoc.append(obj)
            seedOracle.append(ObjectFingerprint.of(obj).materialize())
        }
        doc.addObjects(seedDoc)
        oracle.addObjects(seedOracle)
        assertParity(step: 0, op: "seed")

        for step in 1...300 {
            let roll = rng.nextInt(100)
            let op: String

            if roll < 14 {
                // addObject
                op = "addObject"
                let obj = Self.makeObject(kind: rng.nextInt(11), rng: &rng)
                let copy = ObjectFingerprint.of(obj).materialize()
                doc.addObject(obj)
                oracle.addObject(copy)
            } else if roll < 20 {
                // addObjects batch
                op = "addObjects"
                let count = 1 + rng.nextInt(4)
                var batchDoc: [any AnnotationObject] = []
                var batchOracle: [any AnnotationObject] = []
                for _ in 0..<count {
                    let o = Self.makeObject(kind: rng.nextInt(11), rng: &rng)
                    batchDoc.append(o)
                    batchOracle.append(ObjectFingerprint.of(o).materialize())
                }
                doc.addObjects(batchDoc)
                oracle.addObjects(batchOracle)
            } else if roll < 28 {
                // removeObject (existing or missing ID)
                op = "removeObject"
                if !doc.objects.isEmpty && rng.nextInt(5) != 0 {
                    let idx = rng.nextInt(doc.objects.count)
                    let id = doc.objects[idx].id
                    doc.removeObject(id: id)
                    oracle.removeObject(at: idx)
                } else {
                    doc.removeObject(id: ObjectID())
                    oracle.removeObject(at: nil)
                }
            } else if roll < 44 && !doc.objects.isEmpty {
                // beginDrag + direct single-object mutation (half with endDrag(), half WITHOUT endDrag()!)
                op = "dragSingle"
                let idx = rng.nextInt(doc.objects.count)
                if rng.nextInt(2) == 0 {
                    doc.selectObject(id: doc.objects[idx].id)
                } else {
                    doc.clearSelection() // Mutate UNSELECTED object directly!
                }
                doc.beginDrag()
                oracle.beginDrag()
                var mutRngA = rng
                var mutRngB = rng
                let ticks = 1 + rng.nextInt(4)
                for _ in 0..<ticks {
                    Self.mutateObjectDirectly(doc.objects[idx], rng: &mutRngA)
                    Self.mutateObjectDirectly(oracle.objects[idx], rng: &mutRngB)
                }
                rng = mutRngA
                if rng.nextInt(2) == 0 {
                    doc.endDrag()
                }
            } else if roll < 50 && doc.objects.count >= 2 {
                // beginDrag + multi-object direct mutation (2-3 objects in one drag!)
                op = "dragMulti"
                doc.beginDrag()
                oracle.beginDrag()
                let howMany = min(doc.objects.count, 2 + rng.nextInt(2))
                for _ in 0..<howMany {
                    let idx = rng.nextInt(doc.objects.count)
                    var mutRngA = rng
                    var mutRngB = rng
                    Self.mutateObjectDirectly(doc.objects[idx], rng: &mutRngA)
                    Self.mutateObjectDirectly(oracle.objects[idx], rng: &mutRngB)
                    rng = mutRngA
                }
            } else if roll < 54 {
                // No-op beginDrag()
                op = "dragNoOp"
                doc.beginDrag()
                oracle.beginDrag()
                if rng.nextInt(2) == 0 { doc.endDrag() }
            } else if roll < 60 && doc.objects.count >= 2 {
                // reorderObject
                op = "reorder"
                let from = rng.nextInt(doc.objects.count)
                var to = rng.nextInt(doc.objects.count)
                if to == from { to = (to + 1) % doc.objects.count }
                doc.reorderObject(from: from, to: to)
                oracle.reorderObject(from: from, to: to)
            } else if roll < 66 {
                // setCropRect
                op = "setCropRect"
                let rect: CGRect? = rng.nextInt(3) == 0
                    ? nil
                    : CGRect(x: CGFloat(rng.nextInt(200)), y: CGFloat(rng.nextInt(200)), width: 400, height: 300)
                doc.setCropRect(rect)
                oracle.setCropRect(rect)
            } else if roll < 70 {
                // replaceImage
                op = "replaceImage"
                let newSize = CGSize(width: CGFloat(800 + rng.nextInt(800)), height: CGFloat(600 + rng.nextInt(600)))
                doc.replaceImage(size: newSize)
                oracle.replaceImage(size: newSize)
            } else if roll < 76 {
                // updateImageSizePreservingObjects
                op = "updateImageSizePreservingObjects"
                let newSize = CGSize(width: CGFloat(1000 + rng.nextInt(1200)), height: CGFloat(700 + rng.nextInt(900)))
                let offset = CGSize(width: rng.nextCGFloat(in: -50...50).rounded(), height: rng.nextCGFloat(in: -50...50).rounded())
                doc.updateImageSizePreservingObjects(size: newSize, objectOffset: offset)
                oracle.updateImageSizePreservingObjects(size: newSize, objectOffset: offset)
            } else if roll < 79 && !doc.objects.isEmpty {
                // removeAllObjects (clear)
                op = "removeAllObjects"
                doc.removeAllObjects()
                oracle.removeAllObjects()
            } else if roll < 82 && !doc.objects.isEmpty {
                // Unprotected direct mutation between commands (no beginDrag!)
                op = "unprotectedDirectMutate"
                let idx = rng.nextInt(doc.objects.count)
                var mutRngA = rng
                var mutRngB = rng
                Self.mutateObjectDirectly(doc.objects[idx], rng: &mutRngA)
                Self.mutateObjectDirectly(oracle.objects[idx], rng: &mutRngB)
                rng = mutRngA
            } else if roll < 92 {
                // undo
                op = "undo"
                let hadUndo = doc.canUndo
                doc.undo()
                oracle.undo()
                if hadUndo { #expect(doc.selectedObjectID == nil) }
            } else {
                // redo
                op = "redo"
                let hadRedo = doc.canRedo
                doc.redo()
                oracle.redo()
                if hadRedo { #expect(doc.selectedObjectID == nil) }
            }

            assertParity(step: step, op: op)
            if step % 25 == 0 {
                Self.verifySpatialParity(doc: doc, rng: &rng, queryCount: 20)
            }
        }

        // Drain full undo stack back to oldest retained state, then full redo stack forward!
        var undoSteps = 0
        while doc.canUndo {
            doc.undo()
            oracle.undo()
            undoSteps += 1
            assertParity(step: 1000 + undoSteps, op: "drainUndo")
        }
        #expect(undoSteps <= 50)
        var redoSteps = 0
        while doc.canRedo {
            doc.redo()
            oracle.redo()
            redoSteps += 1
            assertParity(step: 2000 + redoSteps, op: "drainRedo")
        }
        #expect(redoSteps == undoSteps)
    }

    @Test("Delta undo stays O(1) retained memory on 500-object canvas across 50-deep edits")
    @MainActor
    func deltaUndoRetainedMemoryReduction() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 3840, height: 2160))
        var initial: [any AnnotationObject] = []
        initial.reserveCapacity(500)
        for i in 0..<500 {
            let x = CGFloat((i % 25) * 140)
            let y = CGFloat((i / 25) * 100)
            initial.append(RectangleObject(rect: CGRect(x: x, y: y, width: 80, height: 50)))
        }
        doc.addObjects(initial)

        // Push 50 single-object drag moves (evicting the initial 500-object addObjects batch from the 50-deep stack).
        let target = doc.objects[250]
        doc.selectObject(id: target.id)
        for _ in 0..<50 {
            doc.beginDrag()
            target.move(by: CGSize(width: 4, height: 2))
            doc.endDrag()
        }

        // Legacy full-snapshot stack would retain 50 * 500 = 25,000 ObjectSnapshots.
        // Delta undo retains only 2 snapshots per modified entry = 100 ObjectSnapshots (250x reduction!).
        #expect(doc.retainedUndoSnapshotCount == 100)
        let legacySnapshotCount = 50 * 500
        #expect(legacySnapshotCount / max(1, doc.retainedUndoSnapshotCount) >= 200)

        // Verify undoing all 50 moves restores original position accurately.
        for _ in 0..<50 {
            doc.undo()
        }
        let restored = doc.objects[250] as? RectangleObject
        #expect(restored?.rect == CGRect(x: CGFloat((250 % 25) * 140), y: CGFloat((250 / 25) * 100), width: 80, height: 50))
    }

    @Test("Mid-drag updateImageSizePreservingObjects shifts earlier mutations without double-shifting later mutations")
    @MainActor
    func midDragCanvasShiftDeltaParity() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let oracle = FullSnapshotOracle(imageSize: CGSize(width: 800, height: 600))

        let r1 = RectangleObject(rect: CGRect(x: 100, y: 100, width: 50, height: 40))
        let r2 = RectangleObject(rect: CGRect(x: 300, y: 200, width: 60, height: 50))
        doc.addObjects([r1, r2])
        oracle.addObjects([ObjectFingerprint.of(r1).materialize(), ObjectFingerprint.of(r2).materialize()])

        doc.beginDrag()
        oracle.beginDrag()

        // Mutate r1 BEFORE canvas shift
        doc.objects[0].move(by: CGSize(width: 10, height: 5))
        oracle.objects[0].move(by: CGSize(width: 10, height: 5))

        // Canvas shifts mid-drag!
        doc.updateImageSizePreservingObjects(size: CGSize(width: 1000, height: 800), objectOffset: CGSize(width: 40, height: 30))
        oracle.updateImageSizePreservingObjects(size: CGSize(width: 1000, height: 800), objectOffset: CGSize(width: 40, height: 30))

        // Mutate r2 AFTER canvas shift
        doc.objects[1].move(by: CGSize(width: -20, height: 15))
        oracle.objects[1].move(by: CGSize(width: -20, height: 15))

        doc.undo()
        oracle.undo()
        #expect(doc.objects.map(ObjectFingerprint.of) == oracle.fingerprints())

        doc.redo()
        oracle.redo()
        #expect(doc.objects.map(ObjectFingerprint.of) == oracle.fingerprints())
    }
}
