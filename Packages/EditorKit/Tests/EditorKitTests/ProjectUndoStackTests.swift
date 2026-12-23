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

    @Test("Redo during active coalesced drag applies delta to baseline without leaking partial drag edits")
    func redoDuringActiveCoalescedDragPreservesHistory() throws {
        let dummyURL = URL(fileURLWithPath: "/tmp/undo-redo-drag.mov")
        let projectID = UUID()
        func makeProject(padding: Double, cursorScale: Double = 1.0) -> RecordingProject {
            var bg = BackgroundStyle.default
            bg.padding = padding
            return RecordingProject(
                id: projectID,
                sourceVideoURL: dummyURL,
                cursorScale: cursorScale,
                videoDuration: 10,
                videoSize: CGSize(width: 1920, height: 1080),
                recordingAreaSize: CGSize(width: 1920, height: 1080),
                backgroundStyle: bg
            )
        }

        // History chain: S0 (pad=5, scale=1.0) -> S1 (pad=10, scale=1.0) -> S2 (pad=20, scale=1.0)
        var stack = ProjectUndoStack(capacity: 10)
        let s0 = makeProject(padding: 5, cursorScale: 1.0)
        let s1 = makeProject(padding: 10, cursorScale: 1.0)
        let s2 = makeProject(padding: 20, cursorScale: 1.0)

        var current = s0
        stack.recordDelta(from: current, to: s1)
        current = s1
        stack.recordDelta(from: current, to: s2)
        current = s2

        // 1. Undo back to S1 (redo stack holds S1 -> S2)
        let undoToS1 = stack.undo(current: current)
        current = try #require(undoToS1)
        #expect(current == s1)
        #expect(stack.canRedo)

        // 2. Begin coalesced drag from S1 and mutate cursorScale to 2.5 (unrelated field)
        stack.beginCoalescedEdit(current)
        current.cursorScale = 2.5
        #expect(stack.isCoalescing)

        // 3. Trigger redo while drag is still active
        let rawRedoResult = stack.redoWithDelta(current: current)
        let redoResult = try #require(rawRedoResult)
        current = redoResult.project
        #expect(!stack.isCoalescing)
        // Redone state must be exact S2 with ZERO leaked drag mutation (cursorScale == 1.0, padding == 20).
        #expect(current == s2)
        #expect(current.cursorScale == 1.0)
        #expect(current.backgroundStyle.padding == 20)
        // Returned delta must cover both canvas (padding) and cursor (cursorScale) transitions from pre-redo state.
        #expect(redoResult.delta.changedSections.contains(.canvas))
        #expect(redoResult.delta.changedSections.contains(.cursor))

        // 4. Undo after redo cleanly restores pre-drag baseProject (S1) with ZERO leaked partial drag state.
        let undoAfterRedo = stack.undo(current: current)
        current = try #require(undoAfterRedo)
        #expect(current == s1)
        #expect(current.cursorScale == 1.0)
        #expect(current.backgroundStyle.padding == 10)

        // 5. Second undo cleanly restores original S0 with ZERO leaked drag edits.
        let undoToS0 = stack.undo(current: current)
        current = try #require(undoToS0)
        #expect(current == s0)
        #expect(current.cursorScale == 1.0)
        #expect(current.backgroundStyle.padding == 5)
        #expect(!stack.canUndo)

        // 6. Same sequence when undoDeltas is initially empty (at S0) also restores S0 cleanly.
        var emptyHistoryStack = ProjectUndoStack(capacity: 10)
        var cur2 = s0
        emptyHistoryStack.recordDelta(from: cur2, to: s1)
        cur2 = s1
        let rawUndoS0 = emptyHistoryStack.undo(current: cur2)
        cur2 = try #require(rawUndoS0)
        #expect(cur2 == s0)
        #expect(!emptyHistoryStack.canUndo)

        emptyHistoryStack.beginCoalescedEdit(cur2)
        cur2.cursorScale = 3.0
        let rawRedoFromS0 = emptyHistoryStack.redoWithDelta(current: cur2)
        let redoFromS0 = try #require(rawRedoFromS0)
        cur2 = redoFromS0.project
        #expect(cur2 == s1)
        #expect(redoFromS0.delta.changedSections.contains(.canvas))
        #expect(redoFromS0.delta.changedSections.contains(.cursor))

        let rawUndoAfterRedoS0 = emptyHistoryStack.undo(current: cur2)
        cur2 = try #require(rawUndoAfterRedoS0)
        #expect(cur2 == s0)
        #expect(cur2.cursorScale == 1.0)
        #expect(!emptyHistoryStack.canUndo)
    }

    @Test("undo(current:) skips unchanged pendingUndoSnapshot, pops prior real entry, and never pushes empty redo delta")
    func undoSkipsEmptyPendingSnapshotAndPopsPriorRealEntry() throws {
        let s0 = makeProject(trimEnd: 1.0)
        let s1 = makeProject(trimEnd: 2.0)

        var stack = ProjectUndoStack()
        var current = s0
        stack.recordDelta(from: current, to: s1)
        current = s1

        // Caller records a pre-mutation snapshot without mutating `current`.
        stack.recordBeforeMutation(current)
        #expect(stack.hasPendingSnapshot)

        // Undo must discard the no-op pending snapshot and pop the real `s0 -> s1` entry.
        let rawUndone = stack.undo(current: current)
        let undone = try #require(rawUndone)
        #expect(undone == s0)
        #expect(!stack.hasPendingSnapshot)
        #expect(!stack.canUndo)
        #expect(stack.retainedRedoDeltas.count == 1)
        #expect(stack.retainedRedoDeltas.allSatisfy { !$0.isEmpty })

        // When ONLY an unchanged pending snapshot exists, undo returns nil and pushes no redo delta.
        var singlePending = ProjectUndoStack()
        singlePending.recordBeforeMutation(s0)
        let singleUndo = singlePending.undo(current: s0)
        #expect(singleUndo == nil)
        #expect(!singlePending.hasPendingSnapshot)
        #expect(!singlePending.canRedo)
        #expect(singlePending.retainedRedoDeltas.isEmpty)
    }

    @Test("Redo on empty redo stack during active coalesced drag preserves coalescing baseline")
    func redoOnEmptyStackPreservesActiveCoalescedDrag() throws {
        let s0 = makeProject(trimEnd: 1.0)
        var current = s0
        var stack = ProjectUndoStack()

        stack.beginCoalescedEdit(current)
        current.trimRegions = [TrimRegion(startTime: 0, endTime: 4.5)]
        #expect(stack.isCoalescing)
        #expect(!stack.canRedo)

        // Pressing Redo with nothing on redo stack must be a no-op and keep coalescing intact.
        let emptyRedo1 = stack.redo(current: current)
        let emptyRedo2 = stack.redoWithDelta(current: current)
        #expect(emptyRedo1 == nil)
        #expect(emptyRedo2 == nil)
        #expect(stack.isCoalescing)

        // Committing the drag still collapses into a single undo entry back to s0.
        stack.commitCoalescedEdit(current: current)
        #expect(!stack.isCoalescing)
        let rawRestored = stack.undo(current: current)
        let restored = try #require(rawRestored)
        #expect(restored == s0)
    }

    @Test("Compacting unchanged pendingUndoSnapshot never pushes phantom empty deltas")
    func compactingUnchangedPendingSnapshotSkipsEmptyDeltas() throws {
        let project = makeProject(duration: 10, trimEnd: 1.0)
        var mutated = project
        mutated.backgroundStyle.padding = 42.0

        // 1. recordBeforeMutation followed by recordDelta(from:to:) with unchanged previousProject
        var stack1 = ProjectUndoStack()
        stack1.recordBeforeMutation(project)
        stack1.recordDelta(from: project, to: mutated)
        #expect(stack1.retainedUndoDeltas.count == 1)
        #expect(stack1.retainedUndoDeltas.allSatisfy { !$0.isEmpty })

        // 2. recordBeforeMutation followed by recordDelta(_:previousProject:) with unchanged previousProject
        var stack2 = ProjectUndoStack()
        stack2.recordBeforeMutation(project)
        let delta = ProjectDelta.diff(from: project, to: mutated)
        stack2.recordDelta(delta, previousProject: project)
        #expect(stack2.retainedUndoDeltas.count == 1)
        #expect(stack2.retainedUndoDeltas.allSatisfy { !$0.isEmpty })

        // 3. recordBeforeMutation followed by beginCoalescedEdit with identical baseline
        var stack3 = ProjectUndoStack()
        stack3.recordBeforeMutation(project)
        stack3.beginCoalescedEdit(project)
        #expect(stack3.retainedUndoDeltas.isEmpty)
        stack3.commitCoalescedEdit(current: mutated)
        #expect(stack3.retainedUndoDeltas.count == 1)
        #expect(stack3.retainedUndoDeltas.allSatisfy { !$0.isEmpty })

        // 4. Duplicate recordBeforeMutation with identical snapshot never pushes an empty delta
        var stack4 = ProjectUndoStack()
        stack4.recordBeforeMutation(project)
        stack4.recordBeforeMutation(project)
        #expect(stack4.retainedUndoDeltas.isEmpty)
        #expect(stack4.hasPendingSnapshot)
    }
}
