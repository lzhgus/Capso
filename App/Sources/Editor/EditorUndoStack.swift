import EditorKit
import Foundation

/// Value-snapshot undo/redo stack for `RecordingProject` edits.
///
/// Mirrors the W4 `ProjectUndoStack` contract so W9 can either keep this stack
/// or forward directly to `EditorKit.ProjectUndoStack`. Supports up to `maxSteps`
/// snapshots and coalescing continuous drag/slider gestures into a single undo entry.
struct EditorUndoStack: Sendable {
    let maxSteps: Int

    private var undoSnapshots: [RecordingProject] = []
    private var redoSnapshots: [RecordingProject] = []
    private var coalescingBaseline: RecordingProject?

    init(maxSteps: Int = 60) {
        self.maxSteps = max(1, maxSteps)
    }

    var canUndo: Bool { !undoSnapshots.isEmpty }
    var canRedo: Bool { !redoSnapshots.isEmpty }
    var undoCount: Int { undoSnapshots.count }
    var redoCount: Int { redoSnapshots.count }
    var isCoalescing: Bool { coalescingBaseline != nil }

    /// Records the state *before* a discrete edit mutates the project.
    mutating func recordBeforeMutation(_ previousProject: RecordingProject) {
        guard coalescingBaseline == nil else { return }
        pushUndoSnapshot(previousProject)
    }

    /// Starts a coalesced edit session (e.g., slider drag or timeline segment drag).
    /// Subsequent mutations will not create individual undo entries until `commitCoalescedEdit`.
    mutating func beginCoalescedEdit(_ baseline: RecordingProject) {
        guard coalescingBaseline == nil else { return }
        coalescingBaseline = baseline
    }

    /// Finalizes an active coalesced edit, pushing the captured baseline as a single undo entry.
    mutating func commitCoalescedEdit(changed: Bool = true) {
        guard let baseline = coalescingBaseline else { return }
        coalescingBaseline = nil
        guard changed else { return }
        pushUndoSnapshot(baseline)
    }

    /// Cancels an active coalesced edit without pushing an undo entry.
    mutating func cancelCoalescedEdit() {
        coalescingBaseline = nil
    }

    /// Pops the previous snapshot and pushes `current` onto the redo stack.
    mutating func undo(current: RecordingProject) -> RecordingProject? {
        coalescingBaseline = nil
        guard let previous = undoSnapshots.popLast() else { return nil }
        redoSnapshots.append(current)
        if redoSnapshots.count > maxSteps {
            redoSnapshots.removeFirst(redoSnapshots.count - maxSteps)
        }
        return previous
    }

    /// Pops the next redo snapshot and pushes `current` onto the undo stack.
    mutating func redo(current: RecordingProject) -> RecordingProject? {
        coalescingBaseline = nil
        guard let next = redoSnapshots.popLast() else { return nil }
        undoSnapshots.append(current)
        if undoSnapshots.count > maxSteps {
            undoSnapshots.removeFirst(undoSnapshots.count - maxSteps)
        }
        return next
    }

    mutating func clear() {
        undoSnapshots.removeAll()
        redoSnapshots.removeAll()
        coalescingBaseline = nil
    }

    private mutating func pushUndoSnapshot(_ snapshot: RecordingProject) {
        undoSnapshots.append(snapshot)
        if undoSnapshots.count > maxSteps {
            undoSnapshots.removeFirst(undoSnapshots.count - maxSteps)
        }
        redoSnapshots.removeAll()
    }
}
