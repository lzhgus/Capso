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
    private var undoStack: [UndoEntry] = []
    private var redoStack: [UndoEntry] = []

    @ObservationIgnored
    private var objectsByID: [ObjectID: any AnnotationObject] = [:]
    @ObservationIgnored
    private var indexByTag: [UInt64: Int] = [:]
    @ObservationIgnored
    private var customObjectIndices: [Int] = []
    @ObservationIgnored
    private var spotlightCount: Int = 0
    @ObservationIgnored
    private var loupeCount: Int = 0
    @ObservationIgnored
    private var hasDuplicateIDs: Bool = false
    @ObservationIgnored
    private var objectsVersion: UInt64 = 0
    @ObservationIgnored
    private let spatialIndex = AnnotationSpatialIndex()

    @ObservationIgnored
    private var pendingDrag: PendingDragState?
    @ObservationIgnored
    private var isApplyingInternalTransform = false

    internal var activeDragSessionID: UInt64? {
        pendingDrag?.sessionID
    }

    /// Whether the document currently contains at least one `SpotlightObject` (O(1)).
    public var hasSpotlights: Bool {
        spotlightCount > 0
    }

    /// Whether the document currently contains at least one `LoupeObject` (O(1)).
    public var hasLoupes: Bool {
        loupeCount > 0
    }

    /// Conservative maximum render outset across all objects in the document,
    /// suitable for expanding partial dirty rects before calling `objectsIntersecting(_:)`.
    public var maxRenderOutset: CGFloat {
        spatialIndex.maxRenderOutset(
            for: objects,
            imageSize: imageSize,
            objectsVersion: objectsVersion
        )
    }

    private final class PendingDragState {
        let sessionID: UInt64
        /// Before-snapshots captured copy-on-write on first mutation of each built-in object.
        var beforeSnapshots: [Int: ObjectSnapshot] = [:]
        /// Snapshots captured eagerly at `beginDrag()` ONLY for non-built-in custom `AnnotationObject`s.
        var customBeforeSnapshots: [(index: Int, snapshot: ObjectSnapshot)] = []

        init(sessionID: UInt64) {
            self.sessionID = sessionID
        }
    }

    /// Compact value-type snapshot of an annotation object. Avoids allocating
    /// heap classes, `NSLock`s, and CSPRNG `UUID`s on every undo checkpoint,
    /// while CoW-sharing `FreehandObject.points` in O(1).
    internal enum ObjectSnapshot {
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

        func shifted(by offset: CGSize) -> ObjectSnapshot {
            guard offset.width != 0 || offset.height != 0 else { return self }
            let dx = offset.width
            let dy = offset.height
            switch self {
            case let .rectangle(rect, cornerRadius, style):
                return .rectangle(rect: rect.offsetBy(dx: dx, dy: dy), cornerRadius: cornerRadius, style: style)
            case let .ellipse(rect, style):
                return .ellipse(rect: rect.offsetBy(dx: dx, dy: dy), style: style)
            case let .line(start, end, controlPoint, style):
                return .line(
                    start: CGPoint(x: start.x + dx, y: start.y + dy),
                    end: CGPoint(x: end.x + dx, y: end.y + dy),
                    controlPoint: controlPoint.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                    style: style
                )
            case let .arrow(start, end, controlPoint, headLength, style):
                return .arrow(
                    start: CGPoint(x: start.x + dx, y: start.y + dy),
                    end: CGPoint(x: end.x + dx, y: end.y + dy),
                    controlPoint: controlPoint.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                    headLength: headLength,
                    style: style
                )
            case let .freehand(points, style):
                var shifted = points
                for i in 0..<shifted.count {
                    shifted[i].x += dx
                    shifted[i].y += dy
                }
                return .freehand(points: shifted, style: style)
            case let .pixelate(rect, blockSize, mode, style):
                return .pixelate(rect: rect.offsetBy(dx: dx, dy: dy), blockSize: blockSize, mode: mode, style: style)
            case let .spotlight(rect, style):
                return .spotlight(rect: rect.offsetBy(dx: dx, dy: dy), style: style)
            case let .loupe(center, radius, magnification, style):
                return .loupe(center: CGPoint(x: center.x + dx, y: center.y + dy), radius: radius, magnification: magnification, style: style)
            case let .counter(center, tip, number, radius, style):
                return .counter(
                    center: CGPoint(x: center.x + dx, y: center.y + dy),
                    tip: tip.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                    number: number,
                    radius: radius,
                    style: style
                )
            case let .text(text, origin, boxSize, fontSize, fontName, fillColor, outlineColor, glyphStrokeColor, style):
                return .text(
                    text: text,
                    origin: CGPoint(x: origin.x + dx, y: origin.y + dy),
                    boxSize: boxSize,
                    fontSize: fontSize,
                    fontName: fontName,
                    fillColor: fillColor,
                    outlineColor: outlineColor,
                    glyphStrokeColor: glyphStrokeColor,
                    style: style
                )
            case let .custom(obj):
                let copy = obj.copy()
                copy.move(by: offset)
                return .custom(copy)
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
                let copy = obj.copy()
                if hasOffset { copy.move(by: offset) }
                return copy
            }
        }
    }

    /// O(1) structural undo/redo delta for single-object and batch mutations.
    private enum AnnotationDelta {
        case noOp
        case pendingDrag(sessionID: UInt64)
        case added(index: Int, snapshot: ObjectSnapshot)
        case removed(index: Int, snapshot: ObjectSnapshot)
        case modified(index: Int, old: ObjectSnapshot, new: ObjectSnapshot)
        case reordered(from: Int, to: Int)
        case offsetAll(dx: CGFloat, dy: CGFloat)
        case cropRectChanged(old: CGRect?, new: CGRect?)
        case imageReplaced(oldSize: CGSize, newSize: CGSize, oldCropRect: CGRect?)
        case batch([AnnotationDelta])

        var snapshotCount: Int {
            switch self {
            case .noOp, .pendingDrag, .reordered, .offsetAll, .cropRectChanged, .imageReplaced:
                return 0
            case .added, .removed:
                return 1
            case .modified:
                return 2
            case let .batch(subdeltas):
                var total = 0
                for sub in subdeltas { total += sub.snapshotCount }
                return total
            }
        }

        var extraHeapBytes: Int {
            switch self {
            case let .batch(subdeltas):
                var total = subdeltas.count * MemoryLayout<AnnotationDelta>.stride
                for sub in subdeltas { total += sub.extraHeapBytes }
                return total
            default:
                return 0
            }
        }
    }

    private struct UndoEntry {
        var delta: AnnotationDelta
        /// Deferred coordinate shift accumulated by `updateImageSizePreservingObjects`,
        /// applied lazily only if/when this delta is undone or redone.
        var pendingOffset: CGSize = .zero
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    /// Diagnostic counters for tests & benchmarks verifying O(1) delta undo memory.
    internal var retainedUndoSnapshotCount: Int {
        var total = 0
        for entry in undoStack { total += entry.delta.snapshotCount }
        if let pending = pendingDrag {
            total += pending.beforeSnapshots.count + pending.customBeforeSnapshots.count
        }
        return total
    }

    internal var retainedRedoSnapshotCount: Int {
        var total = 0
        for entry in redoStack { total += entry.delta.snapshotCount }
        return total
    }

    internal var estimatedUndoMemoryBytes: Int {
        var total = undoStack.count * MemoryLayout<UndoEntry>.stride
        for entry in undoStack {
            total += entry.delta.extraHeapBytes
        }
        if let pending = pendingDrag {
            total += (pending.beforeSnapshots.count + pending.customBeforeSnapshots.count)
                * MemoryLayout<ObjectSnapshot>.stride
        }
        return total
    }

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

    // MARK: - Copy-on-Write Mutation Capture for Direct Property Edits

    internal func captureBeforeMutationIfOwned(
        _ object: any TrackedAnnotationObject,
        sessionID: UInt64
    ) {
        guard !isApplyingInternalTransform,
              let pending = pendingDrag,
              pending.sessionID == sessionID,
              let index = indexByTag[object.spatialTag],
              index < objects.count,
              objects[index] === object else {
            return
        }
        if pending.beforeSnapshots[index] == nil {
            pending.beforeSnapshots[index] = ObjectSnapshot.capture(object)
        }
        object.lastCapturedDragSessionID = sessionID
    }

    // MARK: - Object Mutation Commands

    public func addObject(_ object: any AnnotationObject) {
        sealPendingDragIfNeeded()
        let index = objects.count
        let snapshot = ObjectSnapshot.capture(object)
        objects.append(object)
        if objectsByID.updateValue(object, forKey: object.id) != nil {
            hasDuplicateIDs = true
        }
        registerObjectMetadata(object, at: index)
        objectsVersion &+= 1
        spatialIndex.noteAppended(object, at: index, objectsVersion: objectsVersion)
        selectedObjectID = object.id
        pushDelta(.added(index: index, snapshot: snapshot))
    }

    /// Adds several objects as a single undo step, leaving the selection as it is.
    public func addObjects(_ newObjects: [any AnnotationObject]) {
        guard !newObjects.isEmpty else { return }
        sealPendingDragIfNeeded()
        let startIndex = objects.count
        var subdeltas: [AnnotationDelta] = []
        subdeltas.reserveCapacity(newObjects.count)
        objects.reserveCapacity(objects.count + newObjects.count)
        for (offset, object) in newObjects.enumerated() {
            let idx = startIndex + offset
            subdeltas.append(.added(index: idx, snapshot: ObjectSnapshot.capture(object)))
            objects.append(object)
            if objectsByID.updateValue(object, forKey: object.id) != nil {
                hasDuplicateIDs = true
            }
            registerObjectMetadata(object, at: idx)
        }
        objectsVersion &+= 1
        if newObjects.count == 1 {
            spatialIndex.noteAppended(newObjects[0], at: startIndex, objectsVersion: objectsVersion)
            pushDelta(subdeltas[0])
        } else {
            spatialIndex.invalidateAll()
            pushDelta(.batch(subdeltas))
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
        sealPendingDragIfNeeded()
        guard let target = objectsByID[id] else {
            // Preserve exact legacy semantics: even a missing-ID remove pushes a no-op undo step.
            pushDelta(.noOp)
            return
        }

        // O(1) direct removal fast path when IDs are unique (the standard case).
        if !hasDuplicateIDs,
           let tracked = target as? any TrackedAnnotationObject,
           let idx = indexByTag[tracked.spatialTag],
           idx < objects.count,
           objects[idx] === target {
            let removed = objects.remove(at: idx)
            objectsByID.removeValue(forKey: id)
            unregisterObjectMetadata(removed, at: idx)
            if selectedObjectID == id { selectedObjectID = nil }
            if idx < objects.count {
                reindexMetadata(from: idx)
            }
            objectsVersion &+= 1
            spatialIndex.invalidateAll()
            pushDelta(.removed(index: idx, snapshot: ObjectSnapshot.capture(removed)))
            return
        }

        var removedDeltas: [AnnotationDelta] = []
        var idx = objects.count - 1
        var lowestRemovedIndex = objects.count
        while idx >= 0 {
            if objects[idx].id == id {
                let removed = objects.remove(at: idx)
                unregisterObjectMetadata(removed, at: idx)
                removedDeltas.append(.removed(index: idx, snapshot: ObjectSnapshot.capture(removed)))
                lowestRemovedIndex = idx
            }
            idx -= 1
        }
        objectsByID.removeValue(forKey: id)
        hasDuplicateIDs = objectsByID.count < objects.count
        if selectedObjectID == id { selectedObjectID = nil }

        if lowestRemovedIndex < objects.count {
            reindexMetadata(from: lowestRemovedIndex)
        }
        objectsVersion &+= 1
        spatialIndex.invalidateAll()

        if removedDeltas.isEmpty {
            pushDelta(.noOp)
        } else if removedDeltas.count == 1 {
            pushDelta(removedDeltas[0])
        } else {
            pushDelta(.batch(removedDeltas))
        }
    }

    public func removeSelected() {
        guard let id = selectedObjectID else { return }
        removeObject(id: id)
    }

    /// Removes all objects as a single undo step and clears selection.
    public func removeAllObjects() {
        guard !objects.isEmpty else { return }
        sealPendingDragIfNeeded()
        var subdeltas: [AnnotationDelta] = []
        subdeltas.reserveCapacity(objects.count)
        // Record removals from back to front so forward redo removes valid indices
        // and reverse undo inserts from 0..<count in exact original z-order.
        var idx = objects.count - 1
        while idx >= 0 {
            subdeltas.append(.removed(index: idx, snapshot: ObjectSnapshot.capture(objects[idx])))
            idx -= 1
        }
        objects.removeAll(keepingCapacity: true)
        objectsByID.removeAll(keepingCapacity: true)
        indexByTag.removeAll(keepingCapacity: true)
        customObjectIndices.removeAll(keepingCapacity: true)
        spotlightCount = 0
        loupeCount = 0
        hasDuplicateIDs = false
        selectedObjectID = nil
        objectsVersion &+= 1
        spatialIndex.invalidateAll()
        if subdeltas.count == 1 {
            pushDelta(subdeltas[0])
        } else {
            pushDelta(.batch(subdeltas))
        }
    }

    /// Reorders the object at `sourceIndex` to `destinationIndex` as a single O(1) undo step.
    public func reorderObject(from sourceIndex: Int, to destinationIndex: Int) {
        guard sourceIndex >= 0, sourceIndex < objects.count,
              destinationIndex >= 0, destinationIndex < objects.count,
              sourceIndex != destinationIndex else {
            return
        }
        sealPendingDragIfNeeded()
        let moved = objects.remove(at: sourceIndex)
        objects.insert(moved, at: destinationIndex)
        reindexMetadata(from: min(sourceIndex, destinationIndex))
        objectsVersion &+= 1
        spatialIndex.invalidateAll()
        pushDelta(.reordered(from: sourceIndex, to: destinationIndex))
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

    // MARK: - Spatial Queries

    public func objectAt(point: CGPoint, threshold: CGFloat = 8) -> (any AnnotationObject)? {
        spatialIndex.objectAt(
            point: point,
            threshold: threshold,
            objects: objects,
            imageSize: imageSize,
            objectsVersion: objectsVersion
        )
    }

    /// Returns all objects whose `bounds` intersect `rect`, in exact bottom-to-top z-order.
    public func objectsIntersecting(_ rect: CGRect) -> [any AnnotationObject] {
        spatialIndex.objectsIntersecting(
            rect,
            objects: objects,
            imageSize: imageSize,
            objectsVersion: objectsVersion
        )
    }

    public func moveObject(id: ObjectID, by delta: CGSize) {
        guard let obj = objectsByID[id] else { return }
        obj.move(by: delta)
    }

    // MARK: - Drag / In-Place Mutation Undo Checkpoints

    public func beginDrag() {
        sealPendingDragIfNeeded()
        let sessionID = AnnotationMutationTracker.allocateDragSessionID()
        let state = PendingDragState(sessionID: sessionID)
        if !customObjectIndices.isEmpty {
            state.customBeforeSnapshots.reserveCapacity(customObjectIndices.count)
            for idx in customObjectIndices where idx < objects.count {
                state.customBeforeSnapshots.append((index: idx, snapshot: ObjectSnapshot.capture(objects[idx])))
            }
        }
        pendingDrag = state
        AnnotationMutationTracker.registerActiveDrag(for: self)
        pushDelta(.pendingDrag(sessionID: sessionID))
    }

    /// Optional explicit seal for an active `beginDrag()` session.
    /// Callers that omit `endDrag()` are sealed automatically before the next command, undo, or redo.
    public func endDrag() {
        sealPendingDragIfNeeded()
    }

    public func setCropRect(_ rect: CGRect?) {
        sealPendingDragIfNeeded()
        let oldRect = cropRect
        cropRect = rect
        pushDelta(.cropRectChanged(old: oldRect, new: rect))
    }

    /// Called after the crop editor replaces the working image (e.g. after
    /// rotate + commit). Updates `imageSize`, clears any stored crop rect
    /// (coordinates are no longer meaningful), and pushes an undo delta.
    /// Callers are expected to avoid calling this when `objects` is non-empty
    /// — the annotations' coordinates would be invalidated.
    public func replaceImage(size: CGSize) {
        sealPendingDragIfNeeded()
        let oldSize = imageSize
        let oldCrop = cropRect
        imageSize = size
        cropRect = nil
        pushDelta(.imageReplaced(oldSize: oldSize, newSize: size, oldCropRect: oldCrop))
    }

    /// Updates the backing image size while keeping annotation coordinates meaningful.
    /// Used when the visible canvas grows or shifts around already-created objects.
    public func updateImageSizePreservingObjects(size: CGSize, objectOffset: CGSize = .zero) {
        imageSize = size
        cropRect = nil
        if objectOffset != .zero {
            isApplyingInternalTransform = true
            for object in objects {
                object.move(by: objectOffset)
            }
            isApplyingInternalTransform = false
            if let pending = pendingDrag {
                for key in pending.beforeSnapshots.keys {
                    if let snap = pending.beforeSnapshots[key] {
                        pending.beforeSnapshots[key] = snap.shifted(by: objectOffset)
                    }
                }
                for i in pending.customBeforeSnapshots.indices {
                    pending.customBeforeSnapshots[i].snapshot =
                        pending.customBeforeSnapshots[i].snapshot.shifted(by: objectOffset)
                }
            }
            spatialIndex.invalidateAll()
        }
        // Accumulate shift in O(depth) on undo/redo deltas without mutating snapshots
        // or breaking CoW sharing on freehand point arrays.
        for i in undoStack.indices {
            undoStack[i].pendingOffset.width += objectOffset.width
            undoStack[i].pendingOffset.height += objectOffset.height
            undoStack[i].delta = Self.clearCropAndUpdateSize(in: undoStack[i].delta, newSize: size)
        }
        for i in redoStack.indices {
            redoStack[i].pendingOffset.width += objectOffset.width
            redoStack[i].pendingOffset.height += objectOffset.height
            redoStack[i].delta = Self.clearCropAndUpdateSize(in: redoStack[i].delta, newSize: size)
        }
    }

    // MARK: - Undo / Redo Execution

    public func undo() {
        sealPendingDragIfNeeded()
        guard let entry = undoStack.popLast() else { return }
        let redoDelta = applyReverse(entry.delta, offset: entry.pendingOffset)
        redoStack.append(UndoEntry(delta: redoDelta, pendingOffset: .zero))
        selectedObjectID = nil
    }

    public func redo() {
        sealPendingDragIfNeeded()
        guard let entry = redoStack.popLast() else { return }
        let undoDelta = applyForward(entry.delta, offset: entry.pendingOffset)
        undoStack.append(UndoEntry(delta: undoDelta, pendingOffset: .zero))
        selectedObjectID = nil
    }

    // MARK: - Delta Application Helpers

    private func applyReverse(_ delta: AnnotationDelta, offset: CGSize) -> AnnotationDelta {
        switch delta {
        case .noOp, .pendingDrag:
            return .noOp

        case let .added(index, _):
            guard index >= 0 && index < objects.count else { return .noOp }
            let hadDuplicates = hasDuplicateIDs
            let removed = objects.remove(at: index)
            let liveSnapshot = ObjectSnapshot.capture(removed)
            updateLookupAfterRemoval(removed: removed, at: index, hadDuplicateIDs: hadDuplicates)
            objectsVersion &+= 1
            spatialIndex.invalidateAll()
            return .added(index: index, snapshot: liveSnapshot)

        case let .removed(index, snapshot):
            let clamped = max(0, min(index, objects.count))
            let restored = snapshot.materialize(offset: offset)
            let shiftedSnap = offset == .zero ? snapshot : snapshot.shifted(by: offset)
            objects.insert(restored, at: clamped)
            objectsByID[restored.id] = restored
            hasDuplicateIDs = objectsByID.count < objects.count
            if clamped == objects.count - 1 {
                registerObjectMetadata(restored, at: clamped)
            } else {
                if restored is SpotlightObject { spotlightCount += 1 }
                if restored is LoupeObject { loupeCount += 1 }
                reindexMetadata(from: clamped)
            }
            objectsVersion &+= 1
            spatialIndex.invalidateAll()
            return .removed(index: clamped, snapshot: shiftedSnap)

        case let .modified(index, old, _):
            guard index >= 0 && index < objects.count else { return .noOp }
            let currentObj = objects[index]
            let liveNewSnapshot = ObjectSnapshot.capture(currentObj)
            let restored = old.materialize(offset: offset)
            let shiftedOld = offset == .zero ? old : old.shifted(by: offset)
            replaceObject(at: index, oldObject: currentObj, with: restored)
            return .modified(index: index, old: shiftedOld, new: liveNewSnapshot)

        case let .reordered(from, to):
            guard to >= 0 && to < objects.count && from >= 0 && from < objects.count else {
                return .noOp
            }
            let moved = objects.remove(at: to)
            objects.insert(moved, at: from)
            reindexMetadata(from: min(from, to))
            objectsVersion &+= 1
            spatialIndex.invalidateAll()
            return .reordered(from: from, to: to)

        case let .offsetAll(dx, dy):
            isApplyingInternalTransform = true
            let reverseDelta = CGSize(width: -dx, height: -dy)
            for object in objects {
                object.move(by: reverseDelta)
            }
            isApplyingInternalTransform = false
            spatialIndex.invalidateAll()
            return .offsetAll(dx: dx, dy: dy)

        case let .cropRectChanged(old, new):
            cropRect = old
            return .cropRectChanged(old: old, new: new)

        case let .imageReplaced(oldSize, newSize, oldCropRect):
            imageSize = oldSize
            cropRect = oldCropRect
            return .imageReplaced(oldSize: oldSize, newSize: newSize, oldCropRect: oldCropRect)

        case let .batch(subdeltas):
            var redoSubdeltas: [AnnotationDelta] = []
            redoSubdeltas.reserveCapacity(subdeltas.count)
            var idx = subdeltas.count - 1
            while idx >= 0 {
                redoSubdeltas.append(applyReverse(subdeltas[idx], offset: offset))
                idx -= 1
            }
            redoSubdeltas.reverse()
            return .batch(redoSubdeltas)
        }
    }

    private func applyForward(_ delta: AnnotationDelta, offset: CGSize) -> AnnotationDelta {
        switch delta {
        case .noOp, .pendingDrag:
            return .noOp

        case let .added(index, snapshot):
            let clamped = max(0, min(index, objects.count))
            let restored = snapshot.materialize(offset: offset)
            let shiftedSnap = offset == .zero ? snapshot : snapshot.shifted(by: offset)
            objects.insert(restored, at: clamped)
            objectsByID[restored.id] = restored
            hasDuplicateIDs = objectsByID.count < objects.count
            if clamped == objects.count - 1 {
                registerObjectMetadata(restored, at: clamped)
            } else {
                if restored is SpotlightObject { spotlightCount += 1 }
                if restored is LoupeObject { loupeCount += 1 }
                reindexMetadata(from: clamped)
            }
            objectsVersion &+= 1
            spatialIndex.invalidateAll()
            return .added(index: clamped, snapshot: shiftedSnap)

        case let .removed(index, _):
            guard index >= 0 && index < objects.count else { return .noOp }
            let hadDuplicates = hasDuplicateIDs
            let removed = objects.remove(at: index)
            let liveSnapshot = ObjectSnapshot.capture(removed)
            updateLookupAfterRemoval(removed: removed, at: index, hadDuplicateIDs: hadDuplicates)
            objectsVersion &+= 1
            spatialIndex.invalidateAll()
            return .removed(index: index, snapshot: liveSnapshot)

        case let .modified(index, old, new):
            guard index >= 0 && index < objects.count else { return .noOp }
            let currentObj = objects[index]
            let liveOldSnapshot = ObjectSnapshot.capture(currentObj)
            let restored = new.materialize(offset: offset)
            let shiftedNew = offset == .zero ? new : new.shifted(by: offset)
            let _ = old
            replaceObject(at: index, oldObject: currentObj, with: restored)
            return .modified(index: index, old: liveOldSnapshot, new: shiftedNew)

        case let .reordered(from, to):
            guard from >= 0 && from < objects.count && to >= 0 && to < objects.count else {
                return .noOp
            }
            let moved = objects.remove(at: from)
            objects.insert(moved, at: to)
            reindexMetadata(from: min(from, to))
            objectsVersion &+= 1
            spatialIndex.invalidateAll()
            return .reordered(from: from, to: to)

        case let .offsetAll(dx, dy):
            isApplyingInternalTransform = true
            let forwardDelta = CGSize(width: dx, height: dy)
            for object in objects {
                object.move(by: forwardDelta)
            }
            isApplyingInternalTransform = false
            spatialIndex.invalidateAll()
            return .offsetAll(dx: dx, dy: dy)

        case let .cropRectChanged(old, new):
            cropRect = new
            return .cropRectChanged(old: old, new: new)

        case let .imageReplaced(oldSize, newSize, oldCropRect):
            imageSize = newSize
            cropRect = nil
            return .imageReplaced(oldSize: oldSize, newSize: newSize, oldCropRect: oldCropRect)

        case let .batch(subdeltas):
            var undoSubdeltas: [AnnotationDelta] = []
            undoSubdeltas.reserveCapacity(subdeltas.count)
            for sub in subdeltas {
                undoSubdeltas.append(applyForward(sub, offset: offset))
            }
            return .batch(undoSubdeltas)
        }
    }

    // MARK: - Internal Bookkeeping

    private func updateLookupAfterRemoval(
        removed: any AnnotationObject,
        at index: Int,
        hadDuplicateIDs: Bool
    ) {
        if hadDuplicateIDs {
            objectsByID[removed.id] = objects.first(where: { $0.id == removed.id })
            hasDuplicateIDs = objectsByID.count < objects.count
            unregisterObjectMetadata(removed, at: index)
            reindexMetadata(from: 0)
        } else {
            objectsByID.removeValue(forKey: removed.id)
            unregisterObjectMetadata(removed, at: index)
            if index < objects.count {
                reindexMetadata(from: index)
            }
        }
    }

    private func replaceObject(
        at index: Int,
        oldObject: any AnnotationObject,
        with newObject: any AnnotationObject
    ) {
        let hadDuplicates = hasDuplicateIDs
        objects[index] = newObject
        if oldObject.id != newObject.id {
            if hadDuplicates {
                objectsByID[oldObject.id] = objects.first(where: { $0.id == oldObject.id })
            } else {
                objectsByID.removeValue(forKey: oldObject.id)
            }
        }
        objectsByID[newObject.id] = newObject
        hasDuplicateIDs = objectsByID.count < objects.count

        if oldObject is SpotlightObject { spotlightCount -= 1 }
        if newObject is SpotlightObject { spotlightCount += 1 }
        if oldObject is LoupeObject { loupeCount -= 1 }
        if newObject is LoupeObject { loupeCount += 1 }

        if let oldTracked = oldObject as? any TrackedAnnotationObject {
            indexByTag.removeValue(forKey: oldTracked.spatialTag)
        } else {
            customObjectIndices.removeAll { $0 == index }
        }

        if let newTracked = newObject as? any TrackedAnnotationObject {
            indexByTag[newTracked.spatialTag] = index
        } else {
            customObjectIndices.append(index)
        }

        if hadDuplicates {
            reindexMetadata(from: 0)
        }

        objectsVersion &+= 1
        spatialIndex.invalidateAll()
    }

    private func registerObjectMetadata(_ object: any AnnotationObject, at index: Int) {
        if object is SpotlightObject {
            spotlightCount += 1
        }
        if object is LoupeObject {
            loupeCount += 1
        }
        if let tracked = object as? any TrackedAnnotationObject {
            indexByTag[tracked.spatialTag] = index
        } else {
            customObjectIndices.append(index)
        }
    }

    private func unregisterObjectMetadata(_ object: any AnnotationObject, at index: Int) {
        if object is SpotlightObject {
            spotlightCount -= 1
        }
        if object is LoupeObject {
            loupeCount -= 1
        }
        if let tracked = object as? any TrackedAnnotationObject {
            indexByTag.removeValue(forKey: tracked.spatialTag)
        } else {
            customObjectIndices.removeAll { $0 == index }
        }
    }

    private func reindexMetadata(from startIndex: Int) {
        let hadCustom = !customObjectIndices.isEmpty
        if hadCustom {
            customObjectIndices.removeAll { $0 >= startIndex }
        }
        for i in startIndex..<objects.count {
            if let tracked = objects[i] as? any TrackedAnnotationObject {
                indexByTag[tracked.spatialTag] = i
            } else {
                customObjectIndices.append(i)
            }
        }
    }

    private func pushDelta(_ delta: AnnotationDelta) {
        undoStack.append(UndoEntry(delta: delta, pendingOffset: .zero))
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
        redoStack.removeAll(keepingCapacity: true)
    }

    private func sealPendingDragIfNeeded() {
        guard let pending = pendingDrag else { return }
        pendingDrag = nil
        AnnotationMutationTracker.unregisterActiveDrag(for: self)

        guard let lastIdx = undoStack.indices.last,
              case let .pendingDrag(sessionID) = undoStack[lastIdx].delta,
              sessionID == pending.sessionID else {
            return
        }

        var deltas: [AnnotationDelta] = []
        let totalCandidates = pending.beforeSnapshots.count + pending.customBeforeSnapshots.count
        if totalCandidates > 0 {
            deltas.reserveCapacity(totalCandidates)
            if pending.beforeSnapshots.count == 1 && pending.customBeforeSnapshots.isEmpty,
               let (idx, beforeSnap) = pending.beforeSnapshots.first,
               idx < objects.count {
                let afterSnap = ObjectSnapshot.capture(objects[idx])
                undoStack[lastIdx] = UndoEntry(
                    delta: .modified(index: idx, old: beforeSnap, new: afterSnap),
                    pendingOffset: .zero
                )
                return
            }

            let sortedTracked = pending.beforeSnapshots.keys.sorted()
            for idx in sortedTracked where idx < objects.count {
                guard let beforeSnap = pending.beforeSnapshots[idx] else { continue }
                let afterSnap = ObjectSnapshot.capture(objects[idx])
                deltas.append(.modified(index: idx, old: beforeSnap, new: afterSnap))
            }
            for entry in pending.customBeforeSnapshots where entry.index < objects.count {
                let afterSnap = ObjectSnapshot.capture(objects[entry.index])
                deltas.append(.modified(index: entry.index, old: entry.snapshot, new: afterSnap))
            }
        }

        if deltas.isEmpty {
            undoStack[lastIdx] = UndoEntry(delta: .noOp, pendingOffset: .zero)
        } else if deltas.count == 1 {
            undoStack[lastIdx] = UndoEntry(delta: deltas[0], pendingOffset: .zero)
        } else {
            undoStack[lastIdx] = UndoEntry(delta: .batch(deltas), pendingOffset: .zero)
        }
    }

    private static func clearCropAndUpdateSize(
        in delta: AnnotationDelta,
        newSize: CGSize
    ) -> AnnotationDelta {
        switch delta {
        case .cropRectChanged:
            return .cropRectChanged(old: nil, new: nil)
        case .imageReplaced:
            return .imageReplaced(oldSize: newSize, newSize: newSize, oldCropRect: nil)
        case let .batch(subdeltas):
            return .batch(subdeltas.map { clearCropAndUpdateSize(in: $0, newSize: newSize) })
        default:
            return delta
        }
    }
}
