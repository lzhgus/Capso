// Packages/EditorKit/Tests/EditorKitTests/ProjectUndoStackTests.swift

import CoreGraphics
import Foundation
import Observation
import os
import Testing
@testable import EditorKit

@Observable
fileprivate final class TestUndoCanvasSlice {
    var padding: Double
    init(_ padding: Double) { self.padding = padding }
}

@Observable
fileprivate final class TestUndoCaptionSlice {
    var subtitleCues: [SubtitleCue]
    init(_ subtitleCues: [SubtitleCue]) { self.subtitleCues = subtitleCues }
}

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
        stack.recordEdit(from: current, to: s1)
        current = s1
        stack.recordEdit(from: current, to: s2)
        current = s2

        // 1. Undo back to S1 (redo stack holds S2)
        let undoToS1 = stack.undo(current: current)
        current = try #require(undoToS1)
        #expect(current == s1)
        #expect(stack.canRedo)

        // 2. Begin coalesced drag from S1 and mutate cursorScale to 2.5 (unrelated field)
        stack.beginCoalescedEdit(current)
        current.cursorScale = 2.5
        #expect(stack.isCoalescing)

        // 3. Trigger redo while drag is still active
        let rawRedoResult = stack.redo(current: current)
        let redone = try #require(rawRedoResult)
        current = redone
        #expect(!stack.isCoalescing)
        // Redone state must be exact S2 with ZERO leaked drag mutation (cursorScale == 1.0, padding == 20).
        #expect(current == s2)
        #expect(current.cursorScale == 1.0)
        #expect(current.backgroundStyle.padding == 20)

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

        // 6. Same sequence when undo stack is initially empty (at S0) also restores S0 cleanly.
        var emptyHistoryStack = ProjectUndoStack(capacity: 10)
        var cur2 = s0
        emptyHistoryStack.recordEdit(from: cur2, to: s1)
        cur2 = s1
        let rawUndoS0 = emptyHistoryStack.undo(current: cur2)
        cur2 = try #require(rawUndoS0)
        #expect(cur2 == s0)
        #expect(!emptyHistoryStack.canUndo)

        emptyHistoryStack.beginCoalescedEdit(cur2)
        cur2.cursorScale = 3.0
        let rawRedoFromS0 = emptyHistoryStack.redo(current: cur2)
        cur2 = try #require(rawRedoFromS0)
        #expect(cur2 == s1)

        let rawUndoAfterRedoS0 = emptyHistoryStack.undo(current: cur2)
        cur2 = try #require(rawUndoAfterRedoS0)
        #expect(cur2 == s0)
        #expect(cur2.cursorScale == 1.0)
        #expect(!emptyHistoryStack.canUndo)
    }

    @Test("undo(current:) skips unchanged pre-mutation snapshot, pops prior real entry, and never pushes empty redo entry")
    func undoSkipsEmptyPendingSnapshotAndPopsPriorRealEntry() throws {
        let s0 = makeProject(trimEnd: 1.0)
        let s1 = makeProject(trimEnd: 2.0)

        var stack = ProjectUndoStack()
        var current = s0
        stack.recordEdit(from: current, to: s1)
        current = s1

        // Caller records a pre-mutation snapshot without mutating `current`.
        stack.recordBeforeMutation(current)
        #expect(stack.undoCount == 2)

        // Undo must discard the no-op snapshot and pop the real `s0` entry.
        let rawUndone = stack.undo(current: current)
        let undone = try #require(rawUndone)
        #expect(undone == s0)
        #expect(!stack.canUndo)
        #expect(stack.redoCount == 1)

        // When ONLY an unchanged pre-mutation snapshot exists, undo returns nil and pushes no redo entry.
        var singlePending = ProjectUndoStack()
        singlePending.recordBeforeMutation(s0)
        let singleUndo = singlePending.undo(current: s0)
        #expect(singleUndo == nil)
        #expect(!singlePending.canUndo)
        #expect(!singlePending.canRedo)
        #expect(singlePending.redoCount == 0)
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
        let emptyRedo = stack.redo(current: current)
        #expect(emptyRedo == nil)
        #expect(stack.isCoalescing)

        // Committing the drag still collapses into a single undo entry back to s0.
        let committed = stack.commitCoalescedEdit(current: current)
        #expect(committed)
        #expect(!stack.isCoalescing)
        let rawRestored = stack.undo(current: current)
        let restored = try #require(rawRestored)
        #expect(restored == s0)
    }

    @Test("Duplicate or unchanged pre-mutation snapshots never push phantom undo entries")
    func compactingUnchangedPendingSnapshotSkipsEmptyDeltas() throws {
        let project = makeProject(duration: 10, trimEnd: 1.0)
        var mutated = project
        mutated.backgroundStyle.padding = 42.0

        // 1. recordBeforeMutation followed by recordEdit(from:to:) with unchanged previousProject
        var stack1 = ProjectUndoStack()
        stack1.recordBeforeMutation(project)
        stack1.recordEdit(from: project, to: mutated)
        #expect(stack1.undoCount == 1)
        let rawU1 = stack1.undo(current: mutated)
        let u1 = try #require(rawU1)
        #expect(u1 == project)
        #expect(!stack1.canUndo)

        // 2. recordBeforeMutation followed by beginCoalescedEdit with identical baseline
        var stack2 = ProjectUndoStack()
        stack2.recordBeforeMutation(project)
        stack2.beginCoalescedEdit(project)
        let committed2 = stack2.commitCoalescedEdit(current: mutated)
        #expect(committed2)
        #expect(stack2.undoCount == 1)
        let rawU2 = stack2.undo(current: mutated)
        let u2 = try #require(rawU2)
        #expect(u2 == project)
        #expect(!stack2.canUndo)

        // 3. Duplicate recordBeforeMutation with identical snapshot deduplicates
        var stack3 = ProjectUndoStack()
        stack3.recordBeforeMutation(project)
        stack3.recordBeforeMutation(project)
        #expect(stack3.undoCount == 1)
    }

    // MARK: - Live-Path Regression Coverage (Migrated from ProjectDeltaUndoTests)

    private func makeFullBaseProject() -> RecordingProject {
        RecordingProject(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            sourceVideoURL: URL(fileURLWithPath: "/tmp/base-source.mov"),
            cursorTelemetryURL: nil,
            cameraVideoURL: nil,
            showsCursor: true,
            cursorScale: 1.0,
            videoDuration: 120.0,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 1920, height: 1080),
            trimRegions: [],
            zoomSegments: [],
            backgroundStyle: .default,
            cursorSmoothing: .smooth,
            hidesIdleCursor: true,
            markers: [],
            speedSegments: [],
            freezeFrameSegments: [],
            cropRect: nil,
            aspectRatio: .auto,
            deviceFrame: .none,
            cursorStyle: .default,
            audioMix: .default,
            subtitleCues: [],
            subtitleStyle: .default,
            motionBlur: .off,
            cameraOverlay: .default,
            audioTracks: [],
            normalizeAudio: false,
            keystrokeOverlay: .default,
            captions: [],
            captionStyle: .default,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            ownsSourceFile: true
        )
    }

    @Test("Mirror verifies every stored property of RecordingProject is covered by RecordingProject.isIdentical")
    func mirrorPropertyCoverageForIsIdentical() {
        let project = makeFullBaseProject()
        let projectLabels = Set(Mirror(reflecting: project).children.compactMap(\.label))
        let expectedProjectLabels: Set<String> = [
            "id", "sourceVideoURL", "cursorTelemetryURL", "cameraVideoURL",
            "showsCursor", "cursorScale", "videoDuration", "videoSize", "recordingAreaSize",
            "trimRegions", "effectSegments", "backgroundStyle", "cursorSmoothing",
            "hidesIdleCursor", "markers", "speedSegments", "freezeFrameSegments",
            "cropRect", "aspectRatio", "deviceFrame", "cursorStyle", "audioMix",
            "subtitleCues", "subtitleStyle", "motionBlur", "cameraOverlay",
            "audioTracks", "normalizeAudio", "keystrokeOverlay", "captions",
            "captionStyle", "createdAt", "ownsSourceFile"
        ]
        #expect(projectLabels == expectedProjectLabels)
    }

    @Test("Every stored property of RecordingProject and BackgroundStyle round-trips losslessly through ProjectUndoStack")
    func exhaustiveFieldRoundTrip() throws {
        let base = makeFullBaseProject()

        let mutations: [(name: String, mutate: (inout RecordingProject) -> Void)] = [
            ("id", { $0.id = UUID(uuidString: "00000000-0000-0000-0000-000000000099")! }),
            ("sourceVideoURL", { $0.sourceVideoURL = URL(fileURLWithPath: "/tmp/alt.mov") }),
            ("cursorTelemetryURL", { $0.cursorTelemetryURL = URL(fileURLWithPath: "/tmp/cursor.json") }),
            ("cameraVideoURL", { $0.cameraVideoURL = URL(fileURLWithPath: "/tmp/camera.mov") }),
            ("showsCursor", { $0.showsCursor = false }),
            ("cursorScale", { $0.cursorScale = 2.25 }),
            ("videoDuration", { $0.videoDuration = 245.5 }),
            ("videoSize", { $0.videoSize = CGSize(width: 3840, height: 2160) }),
            ("recordingAreaSize", { $0.recordingAreaSize = CGSize(width: 1440, height: 900) }),
            ("trimRegions", { $0.trimRegions = [TrimRegion(startTime: 2, endTime: 8)] }),
            ("effectSegments", {
                $0.effectSegments = [
                    RecordingEffectSegment(startTime: 5, endTime: 9, payload: .blur(BlurEffectPayload(radius: 24)))
                ]
            }),
            ("backgroundStyle.enabled", { $0.backgroundStyle.enabled = true }),
            ("backgroundStyle.colorType", { $0.backgroundStyle.colorType = .gradient }),
            ("backgroundStyle.solidColor", { $0.backgroundStyle.solidColor = .sage }),
            ("backgroundStyle.gradientFrom", { $0.backgroundStyle.gradientFrom = .clay }),
            ("backgroundStyle.gradientTo", { $0.backgroundStyle.gradientTo = .dusk }),
            ("backgroundStyle.gradientAngle", { $0.backgroundStyle.gradientAngle = 215.0 }),
            ("backgroundStyle.padding", { $0.backgroundStyle.padding = 64.0 }),
            ("backgroundStyle.cornerRadius", { $0.backgroundStyle.cornerRadius = 48.0 }),
            ("backgroundStyle.shadowEnabled", { $0.backgroundStyle.shadowEnabled = false }),
            ("backgroundStyle.shadowRadius", { $0.backgroundStyle.shadowRadius = 28.0 }),
            ("backgroundStyle.shadowOpacity", { $0.backgroundStyle.shadowOpacity = 0.85 }),
            ("backgroundStyle.aspectRatio", { $0.backgroundStyle.aspectRatio = .vertical9x16 }),
            ("cursorSmoothing", { $0.cursorSmoothing = .floaty }),
            ("hidesIdleCursor", { $0.hidesIdleCursor = false }),
            ("markers", { $0.markers = [RecordingMarker(time: 12.5, label: "Intro")] }),
            ("speedSegments", { $0.speedSegments = [SpeedSegment(startTime: 10, endTime: 20, rate: 2.5)] }),
            ("freezeFrameSegments", { $0.freezeFrameSegments = [FreezeFrameSegment(sourceTime: 15, duration: 2.0)] }),
            ("cropRect", { $0.cropRect = NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8) }),
            ("aspectRatio", { $0.aspectRatio = CanvasAspectRatio.presets.first { $0 != .auto }! }),
            ("deviceFrame", { $0.deviceFrame = DeviceFrameStyle(kind: .macOSWindow, appearance: .light, title: "Demo") }),
            ("cursorStyle", {
                var style = CursorStyleConfig.default
                style.scale = 1.8
                style.clickRippleEnabled = false
                $0.cursorStyle = style
            }),
            ("audioMix", {
                var mix = AudioMixSettings.default
                mix.systemVolume = 0.45
                mix.duckingEnabled = true
                $0.audioMix = mix
            }),
            ("subtitleCues", {
                $0.subtitleCues = [SubtitleCue(startTime: 1, endTime: 3, primaryText: "Hello", secondaryText: "你好")]
            }),
            ("subtitleStyle", {
                var style = SubtitleStyle.default
                style.enabled = true
                style.fontSize = 44
                $0.subtitleStyle = style
            }),
            ("motionBlur", { $0.motionBlur = .high }),
            ("cameraOverlay", {
                var overlay = CameraOverlayStyle.default
                overlay.enabled = true
                overlay.shape = .circle
                $0.cameraOverlay = overlay
            }),
            ("audioTracks", {
                $0.audioTracks = [AudioTrackMix(id: 0, label: "Mic", volume: 0.7, isMuted: true)]
            }),
            ("normalizeAudio", { $0.normalizeAudio = true }),
            ("keystrokeOverlay", {
                var overlay = KeystrokeOverlayStyle.default
                overlay.enabled.toggle()
                $0.keystrokeOverlay = overlay
            }),
            ("captions", {
                $0.captions = [CaptionCue(startTime: 2, endTime: 4, text: "Caption")]
            }),
            ("captionStyle", {
                var style = CaptionStyle.default
                style.enabled.toggle()
                $0.captionStyle = style
            }),
            ("createdAt", { $0.createdAt = Date(timeIntervalSince1970: 1_800_000_000) }),
            ("ownsSourceFile", { $0.ownsSourceFile = false })
        ]

        // 1. Every individual field mutation is detected by `isIdentical` and round-trips through `ProjectUndoStack`.
        for item in mutations {
            var edited = base
            item.mutate(&edited)
            #expect(!RecordingProject.isIdentical(base, edited), "Expected \(item.name) to differ")

            var stack = ProjectUndoStack()
            stack.recordEdit(from: base, to: edited)
            let rawUndone = stack.undo(current: edited)
            let undone = try #require(rawUndone)
            #expect(undone == base, "Undo failed for \(item.name)")
            let rawRedone = stack.redo(current: undone)
            let redone = try #require(rawRedone)
            #expect(redone == edited, "Redo failed for \(item.name)")
        }

        // 2. Multi-step sequential undo/redo across all 44 fields via `recordBeforeMutation`.
        var seqStack = ProjectUndoStack(capacity: 60)
        var history: [RecordingProject] = [base]
        var cur = base
        for item in mutations {
            seqStack.recordBeforeMutation(cur)
            item.mutate(&cur)
            history.append(cur)
        }
        for step in (0..<mutations.count).reversed() {
            let rawPrev = seqStack.undo(current: cur)
            cur = try #require(rawPrev)
            #expect(cur == history[step], "Sequential undo mismatch at step \(step)")
        }
        #expect(!seqStack.canUndo)
        for step in 1...mutations.count {
            let rawNext = seqStack.redo(current: cur)
            cur = try #require(rawNext)
            #expect(cur == history[step], "Sequential redo mismatch at step \(step)")
        }
        #expect(!seqStack.canRedo)
    }

    @Test("commitCoalescedEdit(current:) collapses drag into one step and preserves redo on no-op")
    func commitCoalescedEditCurrentNoOpPreservesRedo() throws {
        let initial = makeFullBaseProject()
        var current = initial
        var stack = ProjectUndoStack(capacity: 60)

        stack.beginCoalescedEdit(current)
        for step in 1...50 {
            current.backgroundStyle.padding = Double(step)
        }
        let committed = stack.commitCoalescedEdit(current: current)
        #expect(committed)
        #expect(stack.undoCount == 1)

        let rawUndone = stack.undo(current: current)
        let undone = try #require(rawUndone)
        #expect(undone == initial)
        #expect(stack.canRedo)

        // No-op coalesced edit pushes nothing and preserves redo
        stack.beginCoalescedEdit(undone)
        let committedNoOp = stack.commitCoalescedEdit(current: undone)
        #expect(!committedNoOp)
        #expect(stack.canRedo)
    }

    @Test("recordEdit ignores empty no-op edits and preserves redo history")
    func recordEditIgnoresNoOpAndPreservesRedo() throws {
        var current = makeFullBaseProject()
        var stack = ProjectUndoStack(capacity: 10)

        let p0 = current
        current.backgroundStyle.padding = 44
        stack.recordEdit(from: p0, to: current)
        #expect(stack.undoCount == 1)

        let rawUndone = stack.undo(current: current)
        current = try #require(rawUndone)
        #expect(!stack.canUndo)
        #expect(stack.canRedo)

        stack.recordEdit(from: current, to: current)
        #expect(!stack.canUndo)
        #expect(stack.undoCount == 0)
        #expect(stack.canRedo)
        #expect(stack.redoCount == 1)

        let rawRedone = stack.redo(current: current)
        current = try #require(rawRedone)
        #expect(current.backgroundStyle.padding == 44)
    }

    @Test("Reconciling undo/redo prevents duplicate audioTracks after out-of-band async track load (1-edit, 2-edit, and mid-drag)")
    func reconcilingUndoRedoPreservesAsyncLoadedAudioTracksWithoutDuplication() throws {
        let loadedTracks = [
            AudioTrackMix(id: 0, label: "System Audio", volume: 1.0, isMuted: false),
            AudioTrackMix(id: 1, label: "Microphone", volume: 1.0, isMuted: false)
        ]

        func undoReconciled(_ stack: inout ProjectUndoStack, current: RecordingProject) throws -> RecordingProject {
            let tracks = current.audioTracks
            let raw = stack.undo(current: current) { restored in
                if restored.audioTracks.isEmpty { restored.audioTracks = tracks }
            }
            return try #require(raw)
        }
        func redoReconciled(_ stack: inout ProjectUndoStack, current: RecordingProject) throws -> RecordingProject {
            let tracks = current.audioTracks
            let raw = stack.redo(current: current) { restored in
                if restored.audioTracks.isEmpty { restored.audioTracks = tracks }
            }
            return try #require(raw)
        }

        // 1. Single-edit sequence: recordBeforeMutation(empty tracks) -> async load -> undo -> redo
        do {
            var stack = ProjectUndoStack()
            var current = makeFullBaseProject()
            stack.recordBeforeMutation(current)
            current.trimRegions = [TrimRegion(startTime: 5, endTime: 10)]
            current.audioTracks = loadedTracks

            current = try undoReconciled(&stack, current: current)
            #expect(current.trimRegions.isEmpty)
            #expect(current.audioTracks == loadedTracks)

            current = try redoReconciled(&stack, current: current)
            #expect(current.trimRegions.count == 1)
            #expect(current.audioTracks == loadedTracks)

            current = try undoReconciled(&stack, current: current)
            #expect(current.audioTracks == loadedTracks)
            current = try redoReconciled(&stack, current: current)
            #expect(current.audioTracks == loadedTracks)
        }

        // 2. Two-edit sequence: edit #1 before async load -> async load -> edit #2 -> 2x undo -> 2x redo
        do {
            var stack = ProjectUndoStack()
            var current = makeFullBaseProject()
            stack.recordBeforeMutation(current)
            current.trimRegions = [TrimRegion(startTime: 5, endTime: 10)]
            current.audioTracks = loadedTracks

            stack.recordBeforeMutation(current)
            current.audioTracks[1].isMuted = true

            current = try undoReconciled(&stack, current: current)
            #expect(current.audioTracks == loadedTracks)
            #expect(current.trimRegions.count == 1)

            current = try undoReconciled(&stack, current: current)
            #expect(current.trimRegions.isEmpty)
            #expect(current.audioTracks == loadedTracks)
            #expect(!stack.canUndo)

            current = try redoReconciled(&stack, current: current)
            #expect(current.trimRegions.count == 1)
            #expect(current.audioTracks == loadedTracks)

            current = try redoReconciled(&stack, current: current)
            #expect(current.audioTracks.count == 2)
            #expect(current.audioTracks[0].isMuted == false)
            #expect(current.audioTracks[1].isMuted == true)
            #expect(!stack.canRedo)
        }

        // 3. Coalesced mid-drag edit across async track load -> undo -> redo
        do {
            var stack = ProjectUndoStack()
            var current = makeFullBaseProject()
            stack.beginCoalescedEdit(current)
            current.backgroundStyle.padding = 48
            current.audioTracks = loadedTracks

            current = try undoReconciled(&stack, current: current)
            #expect(current.backgroundStyle.padding == BackgroundStyle.default.padding)
            #expect(current.audioTracks == loadedTracks)

            current = try redoReconciled(&stack, current: current)
            #expect(current.backgroundStyle.padding == 48)
            #expect(current.audioTracks == loadedTracks)
        }
    }

    @Test("RecordingProject.isIdentical uses O(1) CoW storage checks on heavy projects")
    func coWIdentityCheckIsFastOnHeavyProject() {
        var heavy = makeFullBaseProject()
        heavy.subtitleCues = (0..<2_000).map { i in
            SubtitleCue(startTime: Double(i), endTime: Double(i) + 0.8, primaryText: "Cue #\(i)")
        }
        heavy.markers = (0..<500).map { RecordingMarker(time: Double($0) * 2, label: "M\($0)") }
        let copy = heavy

        let clock = ContinuousClock()
        let start = clock.now
        var matches = 0
        for _ in 0..<600 {
            if RecordingProject.isIdentical(heavy, copy) { matches += 1 }
        }
        let elapsed = start.duration(to: clock.now)
        let ms = Double(elapsed.components.seconds) * 1_000.0 + Double(elapsed.components.attoseconds) / 1e15
        #expect(matches == 600)
        #expect(ms < 5.0)
    }

    @Test("Undo/redo via CoW snapshots preserves granular @Observable slice isolation")
    func undoRedoPreservesSliceObservationIsolation() {
        var project = makeFullBaseProject()
        project.subtitleCues = (0..<500).map { SubtitleCue(startTime: Double($0), endTime: Double($0) + 0.5, primaryText: "C\($0)") }
        let canvas = TestUndoCanvasSlice(project.backgroundStyle.padding)
        let caption = TestUndoCaptionSlice(project.subtitleCues)

        func applyProject(_ next: RecordingProject) {
            let old = project
            project = next
            if old.backgroundStyle.padding != next.backgroundStyle.padding {
                canvas.padding = next.backgroundStyle.padding
            }
            if !RecordingProject.arraysShareStorage(old.subtitleCues, next.subtitleCues)
                && old.subtitleCues != next.subtitleCues {
                caption.subtitleCues = next.subtitleCues
            }
        }

        var stack = ProjectUndoStack()
        var updated = project
        updated.backgroundStyle.padding = 77.0
        stack.recordEdit(from: project, to: updated)
        applyProject(updated)

        let counts = OSAllocatedUnfairLock(initialState: (canvas: 0, caption: 0))
        withObservationTracking { _ = canvas.padding } onChange: { counts.withLock { $0.canvas += 1 } }
        withObservationTracking { _ = caption.subtitleCues.count } onChange: { counts.withLock { $0.caption += 1 } }
        if let restored = stack.undo(current: project) { applyProject(restored) }
        #expect(counts.withLock { $0.canvas == 1 && $0.caption == 0 })

        withObservationTracking { _ = canvas.padding } onChange: { counts.withLock { $0.canvas += 1 } }
        withObservationTracking { _ = caption.subtitleCues.count } onChange: { counts.withLock { $0.caption += 1 } }
        if let restored = stack.redo(current: project) { applyProject(restored) }
        #expect(counts.withLock { $0.canvas == 2 && $0.caption == 0 })
    }

    @Test("Localized edits on 2,000-cue subtitle track retain minimal patched memory across 60 undo/redo steps")
    func localizedSubtitleEditsRetainCompactMemoryAcrossSixtySteps() throws {
        var heavy = makeFullBaseProject()
        heavy.subtitleCues = (0..<2_000).map { i in
            let start = Double(i) * 1.5
            return SubtitleCue(
                startTime: start,
                endTime: start + 1.2,
                primaryText: "Subtitle cue #\(i) with spoken narration text.",
                secondaryText: "第 \(i) 条双语字幕"
            )
        }
        heavy.captions = (0..<200).map { i in
            CaptionCue(startTime: Double(i) * 5.0, endTime: Double(i) * 5.0 + 2.0, text: "Caption #\(i)")
        }

        // 1. Coalesced / direct edits retain zero full 2,000-cue arrays across 60 steps.
        var stack = ProjectUndoStack(capacity: 60)
        var current = heavy
        var expected: [RecordingProject] = [heavy]
        for step in 1...60 {
            stack.beginCoalescedEdit(current)
            current.subtitleCues[step * 10].primaryText = "Edited cue #\(step)"
            let committed = stack.commitCoalescedEdit(current: current)
            #expect(committed)
            expected.append(current)
        }

        let naiveBytes = 60 * 2_000 * MemoryLayout<SubtitleCue>.stride
        let retainedBytes = stack.estimatedRetainedLargeArrayBytes
        #expect(retainedBytes < naiveBytes / 50, "Expected compact patches (< \(naiveBytes / 50) B), got \(retainedBytes) B")

        for step in (0..<60).reversed() {
            let raw = stack.undo(current: current)
            current = try #require(raw)
            #expect(current == expected[step])
        }
        #expect(!stack.canUndo)
        #expect(stack.estimatedRetainedLargeArrayBytes < naiveBytes / 50)

        for step in 1...60 {
            let raw = stack.redo(current: current)
            current = try #require(raw)
            #expect(current == expected[step])
        }
        #expect(!stack.canRedo)

        // 2. recordBeforeMutation compacts prior tips so at most 1 tip array is retained.
        var seqStack = ProjectUndoStack(capacity: 60)
        var seqCur = heavy
        for step in 1...60 {
            seqStack.recordBeforeMutation(seqCur)
            seqCur.subtitleCues[step * 10].primaryText = "Seq edit #\(step)"
        }
        #expect(seqStack.estimatedRetainedLargeArrayBytes < naiveBytes / 20)
        for step in (0..<60).reversed() {
            let raw = seqStack.undo(current: seqCur)
            seqCur = try #require(raw)
            if step == 0 {
                #expect(seqCur == heavy)
            }
        }
    }

    @Test("rebaseHistory updates undo, redo, and coalescing snapshots without breaking compacted array patches")
    func rebaseHistoryUpdatesAllSnapshots() throws {
        var current = makeFullBaseProject()
        current.subtitleCues = (0..<100).map {
            SubtitleCue(startTime: Double($0), endTime: Double($0) + 0.5, primaryText: "Cue \($0)")
        }
        var stack = ProjectUndoStack(capacity: 10)

        // Step 1: edit subtitle cue
        let s0 = current
        current.subtitleCues[42].primaryText = "Updated 42"
        stack.recordEdit(from: s0, to: current)

        // Step 2: edit padding, then undo so redoEntries is populated
        let s1 = current
        current.backgroundStyle.padding = 48
        stack.recordEdit(from: s1, to: current)
        let rawToS1 = stack.undo(current: current)
        current = try #require(rawToS1)

        // Active coalesced drag on top
        stack.beginCoalescedEdit(current)
        current.cursorScale = 2.0

        // Rebase media URL and oriented video size across all history + coalescing baseline
        let newURL = URL(fileURLWithPath: "/tmp/bundle.capso/media.mov")
        let orientedSize = CGSize(width: 1080, height: 1920)
        let rebase: (inout RecordingProject) -> Void = { p in
            p.sourceVideoURL = newURL
            p.videoSize = orientedSize
        }
        rebase(&current)
        stack.rebaseHistory(rebase)

        // Undo mid-drag restores baseline with rebased URL & size
        let rawUndoDrag = stack.undo(current: current)
        current = try #require(rawUndoDrag)
        #expect(current.sourceVideoURL == newURL)
        #expect(current.videoSize == orientedSize)
        #expect(current.cursorScale == 1.0)
        #expect(current.subtitleCues[42].primaryText == "Updated 42")

        // Undo step 1 restores original cue text with rebased URL & size
        let rawUndoCue = stack.undo(current: current)
        current = try #require(rawUndoCue)
        #expect(current.sourceVideoURL == newURL)
        #expect(current.videoSize == orientedSize)
        #expect(current.subtitleCues[42].primaryText == "Cue 42")

        // Redo restores cue edit with rebased URL & size
        let rawRedoCue = stack.redo(current: current)
        current = try #require(rawRedoCue)
        #expect(current.sourceVideoURL == newURL)
        #expect(current.videoSize == orientedSize)
        #expect(current.subtitleCues[42].primaryText == "Updated 42")
    }
}
