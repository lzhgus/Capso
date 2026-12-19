import Testing
@testable import EditorKit

@Suite("Project history")
struct ProjectHistoryTests {
    @Test("Undo and redo walk through recorded states")
    func undoRedo() {
        var history = ProjectHistory<Int>()
        #expect(!history.canUndo && !history.canRedo)
        history.record(previous: 0, current: 1)
        history.record(previous: 1, current: 2)

        #expect(history.undo(current: 2) == 1)
        #expect(history.undo(current: 1) == 0)
        #expect(history.undo(current: 0) == nil)
        #expect(!history.canUndo && history.canRedo)
        #expect(history.redo(current: 0) == 1)
        #expect(history.redo(current: 1) == 2)
        #expect(history.redo(current: 2) == nil)
        #expect(history.canUndo && !history.canRedo)
    }

    @Test("An edit that changes nothing is ignored and keeps redo")
    func noOp() {
        var history = ProjectHistory<Int>()
        history.record(previous: 0, current: 1)
        _ = history.undo(current: 1)
        history.record(previous: 0, current: 0)
        #expect(!history.canUndo)
        #expect(history.canRedo)
    }

    @Test("A new edit clears redo")
    func newEditClearsRedo() {
        var history = ProjectHistory<Int>()
        history.record(previous: 0, current: 1)
        _ = history.undo(current: 1)
        history.record(previous: 0, current: 5)
        #expect(!history.canRedo)
        #expect(history.undo(current: 5) == 0)
    }

    @Test("The oldest entries are dropped past the limit")
    func limit() {
        var history = ProjectHistory<Int>(maxEntries: 3)
        for value in 0..<10 { history.record(previous: value, current: value + 1) }
        #expect(history.undoStack == [7, 8, 9])
    }

    @Test("A transaction collapses its changes into one entry")
    func transaction() {
        var history = ProjectHistory<Int>()
        history.beginTransaction(current: 0)
        history.beginTransaction(current: 3)
        #expect(history.hasOpenTransaction)
        history.commitTransaction(current: 9)
        #expect(!history.hasOpenTransaction)
        #expect(history.undoStack == [0])
        history.commitTransaction(current: 12)
        #expect(history.undoStack == [0])
    }

    @Test("A transaction without a net change records nothing")
    func unchangedTransaction() {
        var history = ProjectHistory<Int>()
        history.beginTransaction(current: 4)
        history.commitTransaction(current: 4)
        #expect(!history.canUndo)
    }

    @Test("Undo commits an open transaction first")
    func undoInsideTransaction() {
        var history = ProjectHistory<Int>()
        history.record(previous: 0, current: 1)
        history.beginTransaction(current: 1)
        #expect(history.undo(current: 7) == 1)
        #expect(!history.hasOpenTransaction)
        #expect(history.redo(current: 1) == 7)
    }

    @Test("Clearing removes both stacks and the open transaction")
    func clear() {
        var history = ProjectHistory<Int>()
        history.record(previous: 0, current: 1)
        history.record(previous: 1, current: 2)
        _ = history.undo(current: 2)
        history.beginTransaction(current: 1)
        history.clear()
        #expect(!history.canUndo && !history.canRedo && !history.hasOpenTransaction)
    }
}
