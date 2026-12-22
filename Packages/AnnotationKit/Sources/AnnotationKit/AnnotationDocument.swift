// Packages/AnnotationKit/Sources/AnnotationKit/AnnotationDocument.swift
import Foundation
import CoreGraphics
import Observation

@MainActor
@Observable
public final class AnnotationDocument {
    public private(set) var imageSize: CGSize
    public private(set) var objects: [any AnnotationObject] = []
    public private(set) var selectedObjectID: ObjectID?
    public private(set) var cropRect: CGRect?

    private static let maxUndoDepth = 50
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    @ObservationIgnored
    private var objectsByID: [ObjectID: any AnnotationObject] = [:]

    /// Compact value-type snapshot of an annotation object. Avoids allocating
    /// heap classes, `NSLock`s, and CSPRNG `UUID`s on every undo checkpoint,
    /// while CoW-sharing `FreehandObject.points` in O(1).
    private enum ObjectSnapshot {
        case rectangle(rect: CGRect, cornerRadius: CGFloat, style: StrokeStyle)
        case ellipse(rect: CGRect, style: StrokeStyle)
        case line(start: CGPoint, end: CGPoint, controlPoint: CGPoint?, style: StrokeStyle)
        case arrow(start: CGPoint, end: CGPoint, controlPoint: CGPoint?, headLength: CGFloat, style: StrokeStyle)
        case freehand(points: [CGPoint], style: StrokeStyle)
        case pixelate(rect: CGRect, blockSize: CGFloat, mode: RedactionMode, style: StrokeStyle)
        case spotlight(rect: CGRect, style: StrokeStyle)
        case loupe(center: CGPoint, radius: CGFloat, magnification: CGFloat, style: StrokeStyle)
        case counter(center: CGPoint, tip: CGPoint?, number: Int, radius: CGFloat, style: StrokeStyle)
        case text(
            text: String,
            origin: CGPoint,
            boxSize: CGSize?,
            fontSize: CGFloat,
            fontName: String,
            fillColor: AnnotationColor?,
            outlineColor: AnnotationColor?,
            glyphStrokeColor: AnnotationColor?,
            style: StrokeStyle
        )
        case custom(any AnnotationObject)

        @inline(__always)
        static func capture(_ object: any AnnotationObject) -> ObjectSnapshot {
            switch object {
            case let rect as RectangleObject:
                return .rectangle(rect: rect.rect, cornerRadius: rect.cornerRadius, style: rect.style)
            case let ellipse as EllipseObject:
                return .ellipse(rect: ellipse.rect, style: ellipse.style)
            case let line as LineObject:
                return .line(start: line.start, end: line.end, controlPoint: line.controlPoint, style: line.style)
            case let arrow as ArrowObject:
                return .arrow(
                    start: arrow.start,
                    end: arrow.end,
                    controlPoint: arrow.controlPoint,
                    headLength: arrow.headLength,
                    style: arrow.style
                )
            case let freehand as FreehandObject:
                return .freehand(points: freehand.points, style: freehand.style)
            case let pixelate as PixelateObject:
                return .pixelate(rect: pixelate.rect, blockSize: pixelate.blockSize, mode: pixelate.mode, style: pixelate.style)
            case let spotlight as SpotlightObject:
                return .spotlight(rect: spotlight.rect, style: spotlight.style)
            case let loupe as LoupeObject:
                return .loupe(center: loupe.center, radius: loupe.radius, magnification: loupe.magnification, style: loupe.style)
            case let counter as CounterObject:
                return .counter(center: counter.center, tip: counter.tip, number: counter.number, radius: counter.radius, style: counter.style)
            case let text as TextObject:
                return .text(
                    text: text.text,
                    origin: text.origin,
                    boxSize: text.boxSize,
                    fontSize: text.fontSize,
                    fontName: text.fontName,
                    fillColor: text.fillColor,
                    outlineColor: text.outlineColor,
                    glyphStrokeColor: text.glyphStrokeColor,
                    style: text.style
                )
            default:
                return .custom(object.copy())
            }
        }

        func materialize(offset: CGSize) -> any AnnotationObject {
            let dx = offset.width
            let dy = offset.height
            let hasOffset = dx != 0 || dy != 0

            switch self {
            case let .rectangle(rect, cornerRadius, style):
                let r = hasOffset ? rect.offsetBy(dx: dx, dy: dy) : rect
                let obj = RectangleObject(rect: r, style: style)
                obj.cornerRadius = cornerRadius
                return obj
            case let .ellipse(rect, style):
                let r = hasOffset ? rect.offsetBy(dx: dx, dy: dy) : rect
                return EllipseObject(rect: r, style: style)
            case let .line(start, end, controlPoint, style):
                let obj = LineObject(
                    start: hasOffset ? CGPoint(x: start.x + dx, y: start.y + dy) : start,
                    end: hasOffset ? CGPoint(x: end.x + dx, y: end.y + dy) : end,
                    style: style
                )
                obj.controlPoint = controlPoint.map { hasOffset ? CGPoint(x: $0.x + dx, y: $0.y + dy) : $0 }
                return obj
            case let .arrow(start, end, controlPoint, headLength, style):
                let obj = ArrowObject(
                    start: hasOffset ? CGPoint(x: start.x + dx, y: start.y + dy) : start,
                    end: hasOffset ? CGPoint(x: end.x + dx, y: end.y + dy) : end,
                    style: style
                )
                obj.controlPoint = controlPoint.map { hasOffset ? CGPoint(x: $0.x + dx, y: $0.y + dy) : $0 }
                obj.headLength = headLength
                return obj
            case let .freehand(points, style):
                if !hasOffset {
                    return FreehandObject(points: points, style: style)
                }
                var shifted = points
                for i in 0..<shifted.count {
                    shifted[i].x += dx
                    shifted[i].y += dy
                }
                return FreehandObject(points: shifted, style: style)
            case let .pixelate(rect, blockSize, mode, style):
                let r = hasOffset ? rect.offsetBy(dx: dx, dy: dy) : rect
                let obj = PixelateObject(rect: r, blockSize: blockSize, mode: mode)
                obj.style = style
                return obj
            case let .spotlight(rect, style):
                let r = hasOffset ? rect.offsetBy(dx: dx, dy: dy) : rect
                return SpotlightObject(rect: r, style: style)
            case let .loupe(center, radius, magnification, style):
                let c = hasOffset ? CGPoint(x: center.x + dx, y: center.y + dy) : center
                return LoupeObject(center: c, radius: radius, magnification: magnification, style: style)
            case let .counter(center, tip, number, radius, style):
                let c = hasOffset ? CGPoint(x: center.x + dx, y: center.y + dy) : center
                let t = tip.map { hasOffset ? CGPoint(x: $0.x + dx, y: $0.y + dy) : $0 }
                return CounterObject(center: c, tip: t, number: number, radius: radius, style: style)
            case let .text(text, origin, boxSize, fontSize, fontName, fillColor, outlineColor, glyphStrokeColor, style):
                let o = hasOffset ? CGPoint(x: origin.x + dx, y: origin.y + dy) : origin
                return TextObject(
                    text: text,
                    origin: o,
                    boxSize: boxSize,
                    fontSize: fontSize,
                    fontName: fontName,
                    fillColor: fillColor,
                    outlineColor: outlineColor,
                    glyphStrokeColor: glyphStrokeColor,
                    style: style
                )
            case let .custom(obj):
                if hasOffset { obj.move(by: offset) }
                return obj
            }
        }
    }

    private struct Snapshot {
        let objects: [ObjectSnapshot]
        var cropRect: CGRect?
        var imageSize: CGSize
        /// Deferred coordinate shift accumulated by `updateImageSizePreservingObjects`,
        /// applied lazily only if/when this snapshot is restored.
        var pendingOffset: CGSize = .zero
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    /// Whether the document has anything a user would be upset to lose.
    /// `canUndo` is included (not just `objects`/`cropRect`) so that
    /// destructive edits which don't leave visible objects behind — e.g. a
    /// rotate/flip via `replaceImage` — still count as unsaved work.
    public var hasUnsavedChanges: Bool {
        !objects.isEmpty || cropRect != nil || canUndo
    }

    public init(imageSize: CGSize) {
        self.imageSize = imageSize
    }

    public func addObject(_ object: any AnnotationObject) {
        pushUndo()
        objects.append(object)
        objectsByID[object.id] = object
        selectedObjectID = object.id
    }

    /// Adds several objects as a single undo step, leaving the selection as it is.
    public func addObjects(_ newObjects: [any AnnotationObject]) {
        guard !newObjects.isEmpty else { return }
        pushUndo()
        objects.append(contentsOf: newObjects)
        for object in newObjects {
            objectsByID[object.id] = object
        }
    }

    /// Drops the rects an existing redaction already covers almost exactly
    /// (intersection over union of at least `threshold`).
    public func rectsNotYetRedacted(_ rects: [CGRect], threshold: CGFloat = 0.8) -> [CGRect] {
        let redacted = objects.compactMap { ($0 as? PixelateObject)?.rect }
        guard !redacted.isEmpty else { return rects }
        return rects.filter { rect in
            !redacted.contains { AnnotationGeometry.intersectionOverUnion($0, rect) >= threshold }
        }
    }

    public func removeObject(id: ObjectID) {
        pushUndo()
        objects.removeAll { $0.id == id }
        objectsByID.removeValue(forKey: id)
        if selectedObjectID == id { selectedObjectID = nil }
    }

    public func removeSelected() {
        guard let id = selectedObjectID else { return }
        removeObject(id: id)
    }

    @discardableResult
    public func duplicateSelected(by offset: CGSize) -> Bool {
        guard let selectedObject else { return false }
        let duplicate = selectedObject.copy()
        duplicate.move(by: offset)
        addObject(duplicate)
        return true
    }

    public func selectObject(id: ObjectID?) {
        selectedObjectID = id
    }

    public func clearSelection() {
        selectedObjectID = nil
    }

    public var selectedObject: (any AnnotationObject)? {
        guard let id = selectedObjectID else { return nil }
        return objectsByID[id]
    }

    public func objectAt(point: CGPoint, threshold: CGFloat = 8) -> (any AnnotationObject)? {
        for object in objects.reversed() {
            if object.hitTest(point: point, threshold: threshold) {
                return object
            }
        }
        return nil
    }

    public func moveObject(id: ObjectID, by delta: CGSize) {
        guard let obj = objectsByID[id] else { return }
        obj.move(by: delta)
    }

    public func beginDrag() {
        pushUndo()
    }

    public func setCropRect(_ rect: CGRect?) {
        pushUndo()
        cropRect = rect
    }

    /// Called after the crop editor replaces the working image (e.g. after
    /// rotate + commit). Updates `imageSize`, clears any stored crop rect
    /// (coordinates are no longer meaningful), and pushes an undo snapshot.
    /// Callers are expected to avoid calling this when `objects` is non-empty
    /// — the annotations' coordinates would be invalidated.
    public func replaceImage(size: CGSize) {
        pushUndo()
        imageSize = size
        cropRect = nil
    }

    /// Updates the backing image size while keeping annotation coordinates meaningful.
    /// Used when the visible canvas grows or shifts around already-created objects.
    public func updateImageSizePreservingObjects(size: CGSize, objectOffset: CGSize = .zero) {
        imageSize = size
        cropRect = nil
        if objectOffset != .zero {
            for object in objects {
                object.move(by: objectOffset)
            }
        }
        // Accumulate shift in O(depth) on undo/redo snapshots without mutating objects
        // or breaking CoW sharing on freehand point arrays.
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

    private func currentSnapshot() -> Snapshot {
        var captured: [ObjectSnapshot] = []
        captured.reserveCapacity(objects.count)
        for object in objects {
            captured.append(ObjectSnapshot.capture(object))
        }
        return Snapshot(objects: captured, cropRect: cropRect, imageSize: imageSize)
    }

    private func apply(_ snapshot: Snapshot) {
        var restored: [any AnnotationObject] = []
        restored.reserveCapacity(snapshot.objects.count)
        var newIndex: [ObjectID: any AnnotationObject] = Dictionary(minimumCapacity: snapshot.objects.count)
        for entry in snapshot.objects {
            let obj = entry.materialize(offset: snapshot.pendingOffset)
            restored.append(obj)
            newIndex[obj.id] = obj
        }
        objects = restored
        objectsByID = newIndex
        cropRect = snapshot.cropRect
        imageSize = snapshot.imageSize
        selectedObjectID = nil
    }

    private func pushUndo() {
        undoStack.append(currentSnapshot())
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
        redoStack.removeAll(keepingCapacity: true)
    }

    public func undo() {
        guard let snapshot = undoStack.popLast() else { return }
        redoStack.append(currentSnapshot())
        apply(snapshot)
    }

    public func redo() {
        guard let snapshot = redoStack.popLast() else { return }
        undoStack.append(currentSnapshot())
        apply(snapshot)
    }
}
