import EditorKit
import Foundation

/// Value-snapshot undo/redo stack for `RecordingProject` edits, backed directly by
/// `EditorKit.ProjectUndoStack`.
///
/// Supports up to `maxSteps` snapshots and coalescing continuous drag/slider gestures
/// into a single undoable step.
struct EditorUndoStack: Sendable {
    private var core: ProjectUndoStack
    private var isExplicitCoalescing = false

    let maxSteps: Int

    init(maxSteps: Int = ProjectUndoStack.defaultCapacity) {
        let capacity = max(1, maxSteps)
        self.maxSteps = capacity
        self.core = ProjectUndoStack(capacity: capacity)
    }

    var canUndo: Bool { core.undoCount > 0 }
    var canRedo: Bool { core.canRedo }
    var undoCount: Int { core.undoCount }
    var redoCount: Int { core.redoCount }
    var isCoalescing: Bool { isExplicitCoalescing }

    /// Records the state *before* a discrete edit mutates the project.
    mutating func recordBeforeMutation(_ previousProject: RecordingProject) {
        guard !isExplicitCoalescing else { return }
        core.replaceCurrent(previousProject)
        core.record(previousProject)
    }

    /// Starts a coalesced edit session (e.g., slider drag or timeline segment drag).
    /// Subsequent mutations will not create individual undo entries until `commitCoalescedEdit`.
    mutating func beginCoalescedEdit(_ baseline: RecordingProject) {
        guard !isExplicitCoalescing else { return }
        isExplicitCoalescing = true
        core.replaceCurrent(baseline)
        core.beginCoalescedEdit()
    }

    /// Finalizes an active coalesced edit, pushing the captured baseline as a single undo entry.
    mutating func commitCoalescedEdit(changed: Bool = true) {
        guard isExplicitCoalescing else { return }
        isExplicitCoalescing = false
        if changed, let active = core.current {
            core.commitCoalescedEdit(active)
        } else {
            _ = core.cancelCoalescedEdit()
        }
    }

    /// Cancels an active coalesced edit without pushing an undo entry.
    mutating func cancelCoalescedEdit() {
        isExplicitCoalescing = false
        _ = core.cancelCoalescedEdit()
    }

    /// Pops the previous snapshot and pushes `current` onto the redo stack.
    mutating func undo(current: RecordingProject) -> RecordingProject? {
        if isExplicitCoalescing {
            isExplicitCoalescing = false
            _ = core.cancelCoalescedEdit()
        }
        core.replaceCurrent(current)
        return core.undo()
    }

    /// Pops the next redo snapshot and pushes `current` onto the undo stack.
    mutating func redo(current: RecordingProject) -> RecordingProject? {
        if isExplicitCoalescing {
            isExplicitCoalescing = false
            _ = core.cancelCoalescedEdit()
        }
        core.replaceCurrent(current)
        return core.redo()
    }

    mutating func clear() {
        isExplicitCoalescing = false
        core.clear()
    }
}
