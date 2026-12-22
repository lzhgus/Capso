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

    private struct Snapshot {
        let objects: [any AnnotationObject]
        let cropRect: CGRect?
        let imageSize: CGSize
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
        selectedObjectID = object.id
    }

    /// Adds several objects as a single undo step, leaving the selection as it is.
    public func addObjects(_ newObjects: [any AnnotationObject]) {
        guard !newObjects.isEmpty else { return }
        pushUndo()
        objects.append(contentsOf: newObjects)
    }

    /// Drops the rects an existing redaction already covers almost exactly
    /// (intersection over union of at least `threshold`).
    public func rectsNotYetRedacted(_ rects: [CGRect], threshold: CGFloat = 0.8) -> [CGRect] {
        let redacted = objects.compactMap { ($0 as? PixelateObject)?.rect }
        return rects.filter { rect in
            !redacted.contains { AnnotationGeometry.intersectionOverUnion($0, rect) >= threshold }
        }
    }

    public func removeObject(id: ObjectID) {
        pushUndo()
        objects.removeAll { $0.id == id }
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
        return objects.first { $0.id == id }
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
        guard let obj = objects.first(where: { $0.id == id }) else { return }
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
        // Undo must not bring objects back at coordinates of the previous image.
        undoStack = undoStack.map { shifted($0, by: objectOffset, imageSize: size) }
        redoStack = redoStack.map { shifted($0, by: objectOffset, imageSize: size) }
    }

    /// Moves the snapshot's own object copies in place.
    private func shifted(_ snapshot: Snapshot, by offset: CGSize, imageSize: CGSize) -> Snapshot {
        if offset != .zero {
            for object in snapshot.objects { object.move(by: offset) }
        }
        return Snapshot(objects: snapshot.objects, cropRect: nil, imageSize: imageSize)
    }

    private func currentSnapshot() -> Snapshot {
        Snapshot(objects: objects.map { $0.copy() }, cropRect: cropRect, imageSize: imageSize)
    }

    private func apply(_ snapshot: Snapshot) {
        objects = snapshot.objects
        cropRect = snapshot.cropRect
        imageSize = snapshot.imageSize
        selectedObjectID = nil
    }

    private func pushUndo() {
        undoStack.append(currentSnapshot())
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
        redoStack.removeAll()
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
