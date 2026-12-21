// Packages/EditorKit/Sources/EditorKit/ProjectUndoStack.swift

import Foundation

/// Bounded immutable snapshot undo/redo stack for `RecordingProject`.
///
/// Supports drag-gesture coalescing (`beginCoalescedEdit(_:)` / `commitCoalescedEdit(changed:)`)
/// so continuous slider/handle drags collapse into a single undoable step.
public struct ProjectUndoStack: Sendable {
    /// Default maximum number of retained undo entries.
    public static let defaultCapacity: Int = 60

    /// Maximum number of retained undo entries.
    public let capacity: Int

    private var undoEntries: [RecordingProject]
    private var redoEntries: [RecordingProject]
    private var isCoalescingEdit: Bool
    private var coalescingBaseline: RecordingProject?

    /// Creates an empty undo stack with the given entry capacity (defaults to 60).
    public init(capacity: Int = ProjectUndoStack.defaultCapacity) {
        self.capacity = max(1, capacity)
        self.undoEntries = []
        self.redoEntries = []
        self.isCoalescingEdit = false
        self.coalescingBaseline = nil
    }

    /// Whether an undo step is available.
    public var canUndo: Bool {
        !undoEntries.isEmpty || (isCoalescingEdit && coalescingBaseline != nil)
    }

    /// Whether a redo step is available.
    public var canRedo: Bool {
        !redoEntries.isEmpty
    }

    /// Whether a coalesced edit transaction (e.g. an active drag gesture) is currently open.
    public var isCoalescing: Bool {
        isCoalescingEdit
    }

    /// Records the state *before* a discrete edit mutates the project.
    /// Ignored while a coalesced edit transaction is active.
    public mutating func recordBeforeMutation(_ previousProject: RecordingProject) {
        guard !isCoalescingEdit else { return }
        pushUndo(previousProject)
        redoEntries.removeAll()
    }

    /// Begins a coalesced edit transaction capturing an explicit pre-edit `baseline` snapshot.
    /// Subsequent `recordBeforeMutation` calls are ignored until `commitCoalescedEdit(changed:)`.
    public mutating func beginCoalescedEdit(_ baseline: RecordingProject) {
        guard !isCoalescingEdit else { return }
        isCoalescingEdit = true
        coalescingBaseline = baseline
    }

    /// Finalizes an active coalesced edit started with `beginCoalescedEdit(_:)`.
    /// When `changed` is `true`, pushes the captured baseline as a single undo step and clears redo history.
    /// When `changed` is `false`, discards the coalesced edit without pushing an undo entry.
    public mutating func commitCoalescedEdit(changed: Bool = true) {
        guard isCoalescingEdit else { return }
        let baseline = coalescingBaseline
        isCoalescingEdit = false
        coalescingBaseline = nil

        if changed, let baseline {
            pushUndo(baseline)
            redoEntries.removeAll()
        }
    }

    /// Aborts an active coalesced edit and returns the pre-edit baseline snapshot without
    /// modifying the undo or redo stacks.
    @discardableResult
    public mutating func cancelCoalescedEdit() -> RecordingProject? {
        guard isCoalescingEdit else { return nil }
        let baseline = coalescingBaseline
        isCoalescingEdit = false
        coalescingBaseline = nil
        return baseline
    }

    /// Steps backward one snapshot using an externally managed `current` project state,
    /// pushing `current` onto the redo stack and returning the restored snapshot.
    ///
    /// When a coalesced edit is active, restores `coalescingBaseline` if `currentProject`
    /// has diverged from it (clearing coalescing state and replacing any stale pre-drag redo
    /// history with `[currentProject]`); otherwise clears coalescing state and falls back to
    /// popping from the undo stack.
    @discardableResult
    public mutating func undo(current currentProject: RecordingProject) -> RecordingProject? {
        if isCoalescingEdit {
            isCoalescingEdit = false
            let baseline = coalescingBaseline
            coalescingBaseline = nil
            if let baseline, baseline != currentProject {
                redoEntries = [currentProject]
                return baseline
            }
        }
        guard let previous = undoEntries.popLast() else {
            return nil
        }
        redoEntries.append(currentProject)
        return previous
    }

    /// Steps forward one snapshot using an externally managed `current` project state,
    /// pushing `current` onto the undo stack and returning the restored snapshot.
    @discardableResult
    public mutating func redo(current currentProject: RecordingProject) -> RecordingProject? {
        if isCoalescingEdit {
            _ = cancelCoalescedEdit()
        }
        guard let next = redoEntries.popLast() else {
            return nil
        }
        pushUndo(currentProject)
        return next
    }

    private mutating func pushUndo(_ snapshot: RecordingProject) {
        undoEntries.append(snapshot)
        if undoEntries.count > capacity {
            undoEntries.removeFirst(undoEntries.count - capacity)
        }
    }
}
