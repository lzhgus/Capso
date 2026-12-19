// Packages/EditorKit/Sources/EditorKit/ProjectUndoStack.swift

import Foundation

/// Bounded immutable snapshot undo/redo stack for `RecordingProject`.
///
/// Supports drag-gesture coalescing (`beginCoalescedEdit()` / `commitCoalescedEdit(_:)`)
/// so continuous slider/handle drags collapse into a single undoable step.
public struct ProjectUndoStack: Sendable {
    /// Default maximum number of retained undo entries.
    public static let defaultCapacity: Int = 60

    /// Maximum number of retained undo entries.
    public let capacity: Int

    /// Most recent project snapshot (the active state), or `nil` if empty.
    public private(set) var current: RecordingProject?

    private var undoEntries: [RecordingProject]
    private var redoEntries: [RecordingProject]
    private var isCoalescingEdit: Bool
    private var coalescingBaseline: RecordingProject?

    /// Creates an empty undo stack with the given entry capacity (defaults to 60).
    public init(capacity: Int = ProjectUndoStack.defaultCapacity) {
        self.capacity = max(1, capacity)
        self.current = nil
        self.undoEntries = []
        self.redoEntries = []
        self.isCoalescingEdit = false
        self.coalescingBaseline = nil
    }

    /// Creates an undo stack seeded with `initialState` as the active project snapshot.
    public init(initialState: RecordingProject, capacity: Int = ProjectUndoStack.defaultCapacity) {
        self.capacity = max(1, capacity)
        self.current = initialState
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

    /// Number of stored undo snapshots.
    public var undoCount: Int {
        undoEntries.count
    }

    /// Number of stored redo snapshots.
    public var redoCount: Int {
        redoEntries.count
    }

    /// Whether a coalesced edit transaction (e.g. an active drag gesture) is currently open.
    public var isCoalescing: Bool {
        isCoalescingEdit
    }

    /// Records a new project snapshot.
    ///
    /// - When not coalescing: pushes the previous `current` onto the undo history (trimmed
    ///   to `capacity`), sets `current = snapshot`, and clears the redo stack.
    /// - When a coalesced edit is active: updates `current = snapshot` without pushing
    ///   intermediate entries to the undo history until `commitCoalescedEdit(_:)` is called.
    public mutating func record(_ snapshot: RecordingProject) {
        if isCoalescingEdit {
            current = snapshot
            return
        }

        if let previous = current {
            pushUndo(previous)
        }
        current = snapshot
        redoEntries.removeAll()
    }

    /// Records the state *before* a discrete edit mutates the project.
    /// Ignored while a coalesced edit transaction is active.
    public mutating func recordBeforeMutation(_ previousProject: RecordingProject) {
        guard !isCoalescingEdit else { return }
        pushUndo(previousProject)
        current = previousProject
        redoEntries.removeAll()
    }

    /// Begins a coalesced edit transaction (such as dragging a timeline handle or slider).
    ///
    /// Captures the current project snapshot as the single undo baseline. Nested or
    /// repeated calls while already coalescing preserve the original baseline.
    public mutating func beginCoalescedEdit() {
        guard !isCoalescingEdit else { return }
        isCoalescingEdit = true
        coalescingBaseline = current
    }

    /// Begins a coalesced edit transaction capturing an explicit pre-edit `baseline` snapshot.
    /// Subsequent `recordBeforeMutation` calls are ignored until `commitCoalescedEdit(changed:)`.
    public mutating func beginCoalescedEdit(_ baseline: RecordingProject) {
        guard !isCoalescingEdit else { return }
        isCoalescingEdit = true
        coalescingBaseline = baseline
        current = baseline
    }

    /// Commits the active coalesced edit transaction with `finalState`, recording at most
    /// one undo entry pointing back to the pre-edit baseline and clearing the redo stack.
    ///
    /// If called without a preceding `beginCoalescedEdit()`, behaves like `record(finalState)`.
    public mutating func commitCoalescedEdit(_ finalState: RecordingProject) {
        guard isCoalescingEdit else {
            record(finalState)
            return
        }

        let baseline = coalescingBaseline
        isCoalescingEdit = false
        coalescingBaseline = nil

        if let baseline {
            pushUndo(baseline)
        }
        current = finalState
        redoEntries.removeAll()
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
        } else {
            current = baseline
        }
    }

    /// Aborts an active coalesced edit and restores the pre-edit baseline snapshot without
    /// modifying the undo or redo stacks.
    @discardableResult
    public mutating func cancelCoalescedEdit() -> RecordingProject? {
        guard isCoalescingEdit else { return current }
        let baseline = coalescingBaseline
        isCoalescingEdit = false
        coalescingBaseline = nil
        current = baseline
        return baseline
    }

    /// Steps backward one snapshot, pushing the previous active state onto the redo stack.
    ///
    /// Returns the restored snapshot, or `nil` when `canUndo` is `false`.
    @discardableResult
    public mutating func undo() -> RecordingProject? {
        if isCoalescingEdit {
            isCoalescingEdit = false
            let baseline = coalescingBaseline
            coalescingBaseline = nil
            if let baseline {
                if let active = current {
                    if baseline != active {
                        redoEntries = [active]
                    } else {
                        redoEntries.append(active)
                    }
                }
                current = baseline
                return baseline
            }
        }

        guard let previous = undoEntries.popLast() else {
            return nil
        }
        if let active = current {
            redoEntries.append(active)
        }
        current = previous
        return previous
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
                current = baseline
                return baseline
            }
        }
        current = currentProject
        return undo()
    }

    /// Steps forward one snapshot from the redo stack, pushing the previous active state
    /// back onto the undo stack.
    ///
    /// Returns the restored snapshot, or `nil` when `canRedo` is `false`.
    @discardableResult
    public mutating func redo() -> RecordingProject? {
        if isCoalescingEdit {
            isCoalescingEdit = false
            coalescingBaseline = nil
        }

        guard let next = redoEntries.popLast() else {
            return nil
        }
        if let active = current {
            pushUndo(active)
        }
        current = next
        return next
    }

    /// Steps forward one snapshot using an externally managed `current` project state,
    /// pushing `current` onto the undo stack and returning the restored snapshot.
    @discardableResult
    public mutating func redo(current currentProject: RecordingProject) -> RecordingProject? {
        if isCoalescingEdit {
            _ = cancelCoalescedEdit()
        }
        current = currentProject
        return redo()
    }

    /// Replaces the active snapshot in-place without recording a new undo step.
    public mutating func replaceCurrent(_ snapshot: RecordingProject) {
        current = snapshot
    }

    /// Replaces the current snapshot and clears all undo/redo history and coalescing state.
    public mutating func reset(to state: RecordingProject) {
        current = state
        undoEntries.removeAll()
        redoEntries.removeAll()
        isCoalescingEdit = false
        coalescingBaseline = nil
    }

    /// Clears the current snapshot and all undo/redo history.
    public mutating func clear() {
        current = nil
        undoEntries.removeAll()
        redoEntries.removeAll()
        isCoalescingEdit = false
        coalescingBaseline = nil
    }

    private mutating func pushUndo(_ snapshot: RecordingProject) {
        undoEntries.append(snapshot)
        if undoEntries.count > capacity {
            undoEntries.removeFirst(undoEntries.count - capacity)
        }
    }
}
