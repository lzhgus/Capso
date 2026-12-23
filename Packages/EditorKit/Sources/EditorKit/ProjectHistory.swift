/// Undo/redo stacks of whole-state snapshots.
///
/// A transaction collapses a continuous edit, such as a drag, into one entry.
public struct ProjectHistory<State: Equatable & Sendable>: Sendable {
    public let maxEntries: Int
    private(set) var undoStack: [State] = []
    private(set) var redoStack: [State] = []
    private var transactionBaseline: State?

    public init(maxEntries: Int = 50) {
        self.maxEntries = max(1, maxEntries)
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var hasOpenTransaction: Bool { transactionBaseline != nil }

    public mutating func record(previous: State, current: State) {
        guard previous != current else { return }
        undoStack.append(previous)
        if undoStack.count > maxEntries {
            undoStack.removeFirst(undoStack.count - maxEntries)
        }
        redoStack.removeAll()
    }

    /// Does nothing when a transaction is already open.
    public mutating func beginTransaction(current: State) {
        guard transactionBaseline == nil else { return }
        transactionBaseline = current
    }

    public mutating func commitTransaction(current: State) {
        guard let baseline = transactionBaseline else { return }
        transactionBaseline = nil
        record(previous: baseline, current: current)
    }

    /// Returns the state to restore, or `nil` when there is nothing to undo.
    public mutating func undo(current: State) -> State? {
        commitTransaction(current: current)
        guard let previous = undoStack.popLast() else { return nil }
        redoStack.append(current)
        return previous
    }

    /// Returns the state to restore, or `nil` when there is nothing to redo.
    public mutating func redo(current: State) -> State? {
        commitTransaction(current: current)
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append(current)
        return next
    }

    public mutating func clear() {
        undoStack.removeAll()
        redoStack.removeAll()
        transactionBaseline = nil
    }
}

public extension ProjectHistory where State == RecordingProject {
    /// CoW-aware `record` helper for `RecordingProject` that avoids full-array equality scans
    /// when unchanged array fields share CoW buffer storage.
    mutating func recordFast(previous: RecordingProject, current: RecordingProject) {
        guard !ProjectDelta.isIdentical(previous, current) else { return }
        record(previous: previous, current: current)
    }
}
