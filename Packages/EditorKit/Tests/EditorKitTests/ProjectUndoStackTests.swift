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

    @Test("Basic recordBeforeMutation, undo, redo, and branching clears redo history")
    func basicRecordUndoRedo() throws {
        var current = makeProject(trimEnd: nil)
        let p1 = makeProject(trimEnd: 1.0)
        let p2 = makeProject(trimEnd: 2.0)
        let p3 = makeProject(trimEnd: 3.0)

        var stack = ProjectUndoStack()
        #expect(!stack.canUndo)
        #expect(!stack.canRedo)
        let initialUndo = stack.undo(current: current)
        let initialRedo = stack.redo(current: current)
        #expect(initialUndo == nil)
        #expect(initialRedo == nil)

        stack.recordBeforeMutation(current)
        current = p1
        stack.recordBeforeMutation(current)
        current = p2
        #expect(stack.canUndo)
        #expect(!stack.canRedo)

        let u1 = stack.undo(current: current)
        current = try #require(u1)
        #expect(current.trimRegions.first?.endTime == 1.0)
        #expect(stack.canUndo)
        #expect(stack.canRedo)

        let u0 = stack.undo(current: current)
        current = try #require(u0)
        #expect(current.trimRegions.isEmpty)
        #expect(!stack.canUndo)
        #expect(stack.canRedo)

        let r1 = stack.redo(current: current)
        current = try #require(r1)
        #expect(current.trimRegions.first?.endTime == 1.0)
        #expect(stack.canUndo)
        #expect(stack.canRedo)

        // Recording a new branch clears redo stack.
        stack.recordBeforeMutation(current)
        current = p3
        #expect(!stack.canRedo)
        #expect(stack.canUndo)
        let noRedo = stack.redo(current: current)
        #expect(noRedo == nil)
    }

    @Test("Snapshots are immutable value copies unaffected by later caller mutations")
    func snapshotsAreImmutable() throws {
        var working = makeProject(trimEnd: 1.0)
        var stack = ProjectUndoStack()

        stack.recordBeforeMutation(working)
        working.trimRegions = [TrimRegion(startTime: 0, endTime: 4.0)]

        // Mutate caller copy after recording.
        var mutated = working
        mutated.trimRegions = [TrimRegion(startTime: 0, endTime: 9.0)]

        let rawRestored = stack.undo(current: mutated)
        let restored = try #require(rawRestored)
        #expect(restored.trimRegions.first?.endTime == 1.0)
    }

    @Test("Undo stack enforces default 60-entry cap by evicting oldest snapshots")
    func enforcesSixtyEntryCap() throws {
        var current = makeProject(duration: 100.0, trimEnd: 0.0)
        var stack = ProjectUndoStack()
        #expect(stack.capacity == 60)

        // Record 75 edits: trimEnd = 1 ... 75.
        for step in 1...75 {
            stack.recordBeforeMutation(current)
            current = makeProject(duration: 100.0, trimEnd: TimeInterval(step))
        }

        // Undo exactly 60 times -> should reach step 15 (steps 0..14 were evicted).
        for _ in 0..<60 {
            let prev = stack.undo(current: current)
            current = try #require(prev)
        }
        #expect(current.trimRegions.first?.endTime == 15.0)
        #expect(!stack.canUndo)
        let exhausted = stack.undo(current: current)
        #expect(exhausted == nil)

        // Redo all 60 steps back to 75.
        for _ in 0..<60 {
            let next = stack.redo(current: current)
            current = try #require(next)
        }
        #expect(current.trimRegions.first?.endTime == 75.0)
        #expect(!stack.canRedo)
    }

    @Test("Coalesced drag gesture collapses many intermediate edits into a single undo step")
    func coalescedDragGesture() throws {
        var current = makeProject(trimEnd: 1.0)
        var stack = ProjectUndoStack()

        // Record one prior step so redo clearing can also be verified.
        stack.recordBeforeMutation(current)
        current = makeProject(trimEnd: 2.0)
        let priorUndo = stack.undo(current: current)
        current = try #require(priorUndo)
        #expect(stack.canRedo)

        stack.beginCoalescedEdit(current)
        #expect(stack.isCoalescing)

        // Nested beginCoalescedEdit must not overwrite the original baseline.
        stack.beginCoalescedEdit(makeProject(trimEnd: 9.9))

        for frame in 1...30 {
            stack.recordBeforeMutation(current)
            current = makeProject(trimEnd: 1.0 + Double(frame) * 0.1)
        }

        current = makeProject(trimEnd: 4.5)
        stack.commitCoalescedEdit(changed: true)

        #expect(!stack.isCoalescing)
        #expect(!stack.canRedo)

        let rawUndone = stack.undo(current: current)
        current = try #require(rawUndone)
        #expect(current.trimRegions.first?.endTime == 1.0)
        #expect(!stack.canUndo)

        let rawRedone = stack.redo(current: current)
        current = try #require(rawRedone)
        #expect(current.trimRegions.first?.endTime == 4.5)
    }

    @Test("Cancel coalesced edit restores baseline without altering history")
    func cancelCoalescedEditRestoresBaseline() throws {
        var stack = ProjectUndoStack()
        #expect(!stack.canUndo)
        let emptyCancel = stack.cancelCoalescedEdit()
        #expect(emptyCancel == nil)

        let p0 = makeProject(trimEnd: 1.0)
        var current = p0
        stack.recordBeforeMutation(current)
        current = makeProject(trimEnd: 2.0)
        #expect(stack.canUndo)

        stack.beginCoalescedEdit(current)
        current = makeProject(trimEnd: 6.0)
        let rawCancelled = stack.cancelCoalescedEdit()
        let cancelled = try #require(rawCancelled)
        #expect(!stack.isCoalescing)
        #expect(cancelled.trimRegions.first?.endTime == 2.0)

        // Prior undo entry remains intact.
        let rawUndone = stack.undo(current: cancelled)
        let undone = try #require(rawUndone)
        #expect(undone.trimRegions.first?.endTime == 1.0)
        #expect(!stack.canUndo)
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

        #expect(stack.canUndo)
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

        let undone2 = stack.undo(current: current)
        current = try #require(undone2)
        #expect(current.backgroundStyle.padding == 30)

        // Unchanged coalesced edit pushes no entry
        stack.beginCoalescedEdit(current)
        stack.commitCoalescedEdit(changed: false)

        // Capacity eviction (capacity = 3)
        for step in 1...5 {
            stack.recordBeforeMutation(current)
            current.backgroundStyle.padding = Double(50 + step)
        }
        var undoSteps = 0
        while let prev = stack.undo(current: current) {
            current = prev
            undoSteps += 1
        }
        #expect(undoSteps == 3)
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
        #expect(stack.canUndo)

        // 2. Active coalesced edit where current has NOT changed falls back to stack undo.
        stack.beginCoalescedEdit(current)
        #expect(stack.canUndo)
        let fellBack = stack.undo(current: current)
        current = try #require(fellBack)
        #expect(!stack.isCoalescing)
        #expect(current.backgroundStyle.padding == 10)
        #expect(!stack.canUndo)
        #expect(stack.canRedo)

        // 3. Diverged mid-drag undo(current:) replaces stale pre-drag redo history instead of appending.
        stack.beginCoalescedEdit(current)
        current.backgroundStyle.padding = 77
        let restoredAfterStaleRedo = stack.undo(current: current)
        current = try #require(restoredAfterStaleRedo)
        #expect(current.backgroundStyle.padding == 10)
        #expect(stack.canRedo)

        let redoneNewBranch = stack.redo(current: current)
        current = try #require(redoneNewBranch)
        #expect(current.backgroundStyle.padding == 77)
        #expect(!stack.canRedo)
    }
}
