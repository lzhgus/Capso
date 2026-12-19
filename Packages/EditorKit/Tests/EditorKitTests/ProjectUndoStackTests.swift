// Packages/EditorKit/Tests/EditorKitTests/ProjectUndoStackTests.swift

import CoreGraphics
import Foundation
import Testing
@testable import EditorKit

@Suite("ProjectUndoStack")
struct ProjectUndoStackTests {

    private func makeProject(duration: TimeInterval = 10.0, trimEnd: TimeInterval? = nil) -> RecordingProject {
        RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/sample.mov"),
            videoDuration: duration,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 1920, height: 1080),
            trimRegions: trimEnd.map { [TrimRegion(startTime: 0, endTime: $0)] } ?? []
        )
    }

    @Test("Basic record, undo, redo, and branching clears redo history")
    func basicRecordUndoRedo() throws {
        let p0 = makeProject(trimEnd: nil)
        let p1 = makeProject(trimEnd: 1.0)
        let p2 = makeProject(trimEnd: 2.0)
        let p3 = makeProject(trimEnd: 3.0)

        var stack = ProjectUndoStack(initialState: p0)
        #expect(!stack.canUndo)
        #expect(!stack.canRedo)
        let initialUndo = stack.undo()
        let initialRedo = stack.redo()
        #expect(initialUndo == nil)
        #expect(initialRedo == nil)

        stack.record(p1)
        stack.record(p2)
        #expect(stack.canUndo)
        #expect(!stack.canRedo)
        #expect(stack.undoCount == 2)
        #expect(stack.current?.trimRegions.first?.endTime == 2.0)

        let rawU1 = stack.undo()
        let u1 = try #require(rawU1)
        #expect(u1.trimRegions.first?.endTime == 1.0)
        #expect(stack.canUndo)
        #expect(stack.canRedo)

        let rawU0 = stack.undo()
        let u0 = try #require(rawU0)
        #expect(u0.trimRegions.isEmpty)
        #expect(!stack.canUndo)
        #expect(stack.canRedo)

        let rawR1 = stack.redo()
        let r1 = try #require(rawR1)
        #expect(r1.trimRegions.first?.endTime == 1.0)
        #expect(stack.canUndo)
        #expect(stack.canRedo)

        // Recording a new branch clears redo stack.
        stack.record(p3)
        #expect(!stack.canRedo)
        #expect(stack.redoCount == 0)
        #expect(stack.current?.trimRegions.first?.endTime == 3.0)
    }

    @Test("Snapshots are immutable value copies unaffected by later caller mutations")
    func snapshotsAreImmutable() throws {
        var working = makeProject(trimEnd: 1.0)
        var stack = ProjectUndoStack(initialState: working)

        working.trimRegions = [TrimRegion(startTime: 0, endTime: 4.0)]
        stack.record(working)

        // Mutate caller copy after recording.
        working.trimRegions = [TrimRegion(startTime: 0, endTime: 9.0)]

        #expect(stack.current?.trimRegions.first?.endTime == 4.0)
        let rawRestored = stack.undo()
        let restored = try #require(rawRestored)
        #expect(restored.trimRegions.first?.endTime == 1.0)
    }

    @Test("Undo stack enforces default 60-entry cap by evicting oldest snapshots")
    func enforcesSixtyEntryCap() throws {
        let initial = makeProject(duration: 100.0, trimEnd: 0.0)
        var stack = ProjectUndoStack(initialState: initial)
        #expect(stack.capacity == 60)

        // Record 75 edits: trimEnd = 1 ... 75.
        for step in 1...75 {
            stack.record(makeProject(duration: 100.0, trimEnd: TimeInterval(step)))
        }

        #expect(stack.undoCount == 60)
        #expect(stack.current?.trimRegions.first?.endTime == 75.0)

        // Undo exactly 60 times -> should reach step 15 (steps 0..14 were evicted).
        var lastRestored: RecordingProject?
        for _ in 0..<60 {
            lastRestored = stack.undo()
            #expect(lastRestored != nil)
        }
        let oldestRemaining = try #require(lastRestored)
        #expect(oldestRemaining.trimRegions.first?.endTime == 15.0)
        #expect(!stack.canUndo)
        let exhausted = stack.undo()
        #expect(exhausted == nil)
        #expect(stack.redoCount == 60)
    }

    @Test("Coalesced drag gesture collapses many intermediate edits into a single undo step")
    func coalescedDragGesture() throws {
        let baseline = makeProject(trimEnd: 1.0)
        var stack = ProjectUndoStack(initialState: baseline)

        // Record one prior step so redo clearing can also be verified.
        stack.record(makeProject(trimEnd: 2.0))
        _ = stack.undo()
        #expect(stack.canRedo)

        stack.beginCoalescedEdit()
        #expect(stack.isCoalescing)

        // Nested beginCoalescedEdit must not overwrite the original baseline.
        stack.beginCoalescedEdit()

        for frame in 1...30 {
            stack.record(makeProject(trimEnd: 1.0 + Double(frame) * 0.1))
        }
        // Still no extra entries pushed while dragging.
        #expect(stack.undoCount == 0)

        let finalDragState = makeProject(trimEnd: 4.5)
        stack.commitCoalescedEdit(finalDragState)

        #expect(!stack.isCoalescing)
        #expect(stack.undoCount == 1)
        #expect(!stack.canRedo)
        #expect(stack.current?.trimRegions.first?.endTime == 4.5)

        let rawUndone = stack.undo()
        let undone = try #require(rawUndone)
        #expect(undone.trimRegions.first?.endTime == 1.0)
        #expect(!stack.canUndo)

        let rawRedone = stack.redo()
        let redone = try #require(rawRedone)
        #expect(redone.trimRegions.first?.endTime == 4.5)
    }

    @Test("Cancel coalesced edit restores baseline without altering history, and empty/reset/clear work")
    func cancelResetAndEmptyInit() throws {
        var stack = ProjectUndoStack()
        #expect(stack.current == nil)
        #expect(!stack.canUndo)

        let p0 = makeProject(trimEnd: 1.0)
        let p1 = makeProject(trimEnd: 2.0)
        stack.record(p0)
        #expect(!stack.canUndo) // first snapshot seeds current
        stack.record(p1)
        #expect(stack.undoCount == 1)

        stack.beginCoalescedEdit()
        stack.record(makeProject(trimEnd: 6.0))
        let rawCancelled = stack.cancelCoalescedEdit()
        let cancelled = try #require(rawCancelled)
        #expect(!stack.isCoalescing)
        #expect(cancelled.trimRegions.first?.endTime == 2.0)
        #expect(stack.undoCount == 1)

        // commitCoalescedEdit without begin falls back to record
        stack.commitCoalescedEdit(makeProject(trimEnd: 5.0))
        #expect(stack.undoCount == 2)

        stack.reset(to: p0)
        #expect(stack.undoCount == 0 && stack.redoCount == 0)
        #expect(stack.current?.trimRegions.first?.endTime == 1.0)

        stack.clear()
        #expect(stack.current == nil && !stack.canUndo && !stack.canRedo)
    }

    @Test("recordBeforeMutation, coalesced baseline editing, and external-current undo/redo")
    func recordBeforeMutationAndExternalCurrent() throws {
        let dummyURL = URL(fileURLWithPath: "/tmp/undo-external.mov")
        func makePadded(_ padding: Double) -> RecordingProject {
            var bg = BackgroundStyle.default
            bg.padding = padding
            return RecordingProject(
                sourceVideoURL: dummyURL,
                videoDuration: 10,
                videoSize: CGSize(width: 1920, height: 1080),
                recordingAreaSize: CGSize(width: 1920, height: 1080),
                backgroundStyle: bg
            )
        }

        var stack = ProjectUndoStack(capacity: 3)
        var current = makePadded(10)

        stack.recordBeforeMutation(current)
        current.backgroundStyle.padding = 20

        stack.recordBeforeMutation(current)
        current.backgroundStyle.padding = 30

        #expect(stack.undoCount == 2)
        #expect(!stack.canRedo)

        let undone1 = stack.undo(current: current)
        current = try #require(undone1)
        #expect(current.backgroundStyle.padding == 20)
        #expect(stack.canRedo)

        let redone1 = stack.redo(current: current)
        current = try #require(redone1)
        #expect(current.backgroundStyle.padding == 30)
        #expect(!stack.canRedo)

        // Coalesced edit collapses multiple mutations into 1 undo entry
        stack.beginCoalescedEdit(current)
        stack.recordBeforeMutation(current)
        current.backgroundStyle.padding = 35
        stack.recordBeforeMutation(current)
        current.backgroundStyle.padding = 45
        stack.commitCoalescedEdit(changed: true)

        #expect(stack.undoCount == 3)
        let undone2 = stack.undo(current: current)
        current = try #require(undone2)
        #expect(current.backgroundStyle.padding == 30)

        // Unchanged coalesced edit pushes no entry
        stack.beginCoalescedEdit(current)
        stack.commitCoalescedEdit(changed: false)
        #expect(stack.undoCount == 2)

        // Capacity eviction (capacity = 3)
        for step in 1...5 {
            stack.recordBeforeMutation(current)
            current.backgroundStyle.padding = Double(50 + step)
        }
        #expect(stack.undoCount == 3)
    }

    @Test("Mid-drag undo(current:) restores coalescingBaseline consistently with canUndo")
    func midDragUndoCurrentRestoresBaseline() throws {
        let dummyURL = URL(fileURLWithPath: "/tmp/undo-middrag.mov")
        func makePadded(_ padding: Double, id: UUID) -> RecordingProject {
            var bg = BackgroundStyle.default
            bg.padding = padding
            return RecordingProject(
                id: id,
                sourceVideoURL: dummyURL,
                videoDuration: 10,
                videoSize: CGSize(width: 1920, height: 1080),
                recordingAreaSize: CGSize(width: 1920, height: 1080),
                backgroundStyle: bg
            )
        }

        let projectID = UUID()
        var stack = ProjectUndoStack(capacity: 10)
        let baseline = makePadded(10, id: projectID)
        var current = baseline

        // 1. Empty undo stack + active coalesced drag where current diverged from baseline.
        stack.beginCoalescedEdit(baseline)
        #expect(stack.canUndo)
        current.backgroundStyle.padding = 42

        let restoredMidDrag = stack.undo(current: current)
        current = try #require(restoredMidDrag)
        #expect(!stack.isCoalescing)
        #expect(current.backgroundStyle.padding == 10)
        #expect(!stack.canUndo)
        #expect(stack.canRedo)

        // Redo restores the dragged value.
        let redoneMidDrag = stack.redo(current: current)
        current = try #require(redoneMidDrag)
        #expect(current.backgroundStyle.padding == 42)
        #expect(stack.undoCount == 1)

        // 2. Active coalesced edit where current has NOT changed falls back to stack undo.
        stack.beginCoalescedEdit(current)
        #expect(stack.canUndo)
        let fellBack = stack.undo(current: current)
        current = try #require(fellBack)
        #expect(!stack.isCoalescing)
        #expect(current.backgroundStyle.padding == 10)
        #expect(!stack.canUndo)
        #expect(stack.redoCount == 1)

        // 3. Diverged mid-drag undo(current:) replaces stale pre-drag redo history instead of appending.
        stack.beginCoalescedEdit(current)
        current.backgroundStyle.padding = 77
        let restoredAfterStaleRedo = stack.undo(current: current)
        current = try #require(restoredAfterStaleRedo)
        #expect(current.backgroundStyle.padding == 10)
        #expect(stack.redoCount == 1)

        let redoneNewBranch = stack.redo(current: current)
        current = try #require(redoneNewBranch)
        #expect(current.backgroundStyle.padding == 77)
        #expect(!stack.canRedo)

        // 4. Diverged mid-drag undo() (internal-current API) also replaces stale pre-drag redo history.
        var internalStack = ProjectUndoStack(initialState: makePadded(10, id: projectID))
        internalStack.record(makePadded(20, id: projectID))
        _ = internalStack.undo()
        #expect(internalStack.redoCount == 1)

        internalStack.beginCoalescedEdit()
        internalStack.record(makePadded(88, id: projectID))
        let rawInternalUndone = internalStack.undo()
        let internalUndone = try #require(rawInternalUndone)
        #expect(internalUndone.backgroundStyle.padding == 10)
        #expect(internalStack.redoCount == 1)
        let rawInternalRedone = internalStack.redo()
        let internalRedone = try #require(rawInternalRedone)
        #expect(internalRedone.backgroundStyle.padding == 88)
        #expect(!internalStack.canRedo)
    }
}
