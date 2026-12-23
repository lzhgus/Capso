// Packages/EditorKit/Tests/EditorKitTests/ProjectDeltaUndoTests.swift

import CoreGraphics
import Foundation
import Observation
import os
import Testing
@testable import EditorKit

/// BEFORE baseline: monolithic `@Observable` store mirroring the pre-refactor `EditorCoordinator.project`
/// where every view (canvas, timeline, audio, caption, playback, cursor) reads `store.project.*`.
@Observable
fileprivate final class MonolithicProjectStore {
    var project: RecordingProject
    var currentTime: TimeInterval = 0

    init(project: RecordingProject) {
        self.project = project
    }
}

/// AFTER model: granular `@Observable` domain slices synced surgically via CoW field diffs,
/// mirroring `EditorCoordinator`'s `canvasSlice`, `timelineSlice`, `audioSlice`, `captionSlice`,
/// `playbackSlice`, and `cursorSlice`.
@Observable
fileprivate final class TestCanvasSlice {
    var backgroundStyle: BackgroundStyle
    var backgroundEnabled: Bool
    init(project: RecordingProject) {
        self.backgroundStyle = project.backgroundStyle
        self.backgroundEnabled = project.backgroundStyle.enabled
    }
}

@Observable
fileprivate final class TestTimelineSlice {
    var trimRegions: [TrimRegion]
    var markers: [RecordingMarker]
    var effectSegments: [RecordingEffectSegment]
    init(project: RecordingProject) {
        self.trimRegions = project.trimRegions
        self.markers = project.markers
        self.effectSegments = project.effectSegments
    }
}

@Observable
fileprivate final class TestAudioSlice {
    var audioMix: AudioMixSettings
    var normalizeAudio: Bool
    init(project: RecordingProject) {
        self.audioMix = project.audioMix
        self.normalizeAudio = project.normalizeAudio
    }
}

@Observable
fileprivate final class TestCaptionSlice {
    var subtitleCues: [SubtitleCue]
    var subtitleStyle: SubtitleStyle
    var captions: [CaptionCue]
    init(project: RecordingProject) {
        self.subtitleCues = project.subtitleCues
        self.subtitleStyle = project.subtitleStyle
        self.captions = project.captions
    }
}

@Observable
fileprivate final class TestPlaybackSlice {
    var currentTime: TimeInterval = 0
    var duration: TimeInterval
    init(duration: TimeInterval) { self.duration = duration }
}

@Observable
fileprivate final class TestCursorSlice {
    var showsCursor: Bool
    var cursorScale: Double
    var cursorSmoothing: CursorSmoothingConfig
    init(project: RecordingProject) {
        self.showsCursor = project.showsCursor
        self.cursorScale = project.cursorScale
        self.cursorSmoothing = project.cursorSmoothing
    }
}

fileprivate final class SlicedProjectStore {
    let canvasSlice: TestCanvasSlice
    let timelineSlice: TestTimelineSlice
    let audioSlice: TestAudioSlice
    let captionSlice: TestCaptionSlice
    let playbackSlice: TestPlaybackSlice
    let cursorSlice: TestCursorSlice

    var project: RecordingProject {
        didSet {
            if oldValue.backgroundStyle != project.backgroundStyle {
                canvasSlice.backgroundStyle = project.backgroundStyle
                if canvasSlice.backgroundEnabled != project.backgroundStyle.enabled {
                    canvasSlice.backgroundEnabled = project.backgroundStyle.enabled
                }
            }
            if !RecordingProject.arraysShareStorage(oldValue.trimRegions, project.trimRegions)
                && oldValue.trimRegions != project.trimRegions {
                timelineSlice.trimRegions = project.trimRegions
            }
            if !RecordingProject.arraysShareStorage(oldValue.markers, project.markers)
                && oldValue.markers != project.markers {
                timelineSlice.markers = project.markers
            }
            if !RecordingProject.arraysShareStorage(oldValue.effectSegments, project.effectSegments)
                && oldValue.effectSegments != project.effectSegments {
                timelineSlice.effectSegments = project.effectSegments
            }
            if oldValue.audioMix != project.audioMix {
                audioSlice.audioMix = project.audioMix
            }
            if oldValue.normalizeAudio != project.normalizeAudio {
                audioSlice.normalizeAudio = project.normalizeAudio
            }
            if !RecordingProject.arraysShareStorage(oldValue.subtitleCues, project.subtitleCues)
                && oldValue.subtitleCues != project.subtitleCues {
                captionSlice.subtitleCues = project.subtitleCues
            }
            if oldValue.subtitleStyle != project.subtitleStyle {
                captionSlice.subtitleStyle = project.subtitleStyle
            }
            if !RecordingProject.arraysShareStorage(oldValue.captions, project.captions)
                && oldValue.captions != project.captions {
                captionSlice.captions = project.captions
            }
            if oldValue.videoDuration != project.videoDuration {
                playbackSlice.duration = project.videoDuration
            }
            if oldValue.showsCursor != project.showsCursor {
                cursorSlice.showsCursor = project.showsCursor
            }
            if oldValue.cursorScale != project.cursorScale {
                cursorSlice.cursorScale = project.cursorScale
            }
            if oldValue.cursorSmoothing != project.cursorSmoothing {
                cursorSlice.cursorSmoothing = project.cursorSmoothing
            }
        }
    }

    init(project: RecordingProject) {
        self.project = project
        self.canvasSlice = TestCanvasSlice(project: project)
        self.timelineSlice = TestTimelineSlice(project: project)
        self.audioSlice = TestAudioSlice(project: project)
        self.captionSlice = TestCaptionSlice(project: project)
        self.playbackSlice = TestPlaybackSlice(duration: project.videoDuration)
        self.cursorSlice = TestCursorSlice(project: project)
    }
}

fileprivate final class SliceInvalidationCounter: Sendable {
    struct Snapshot: Sendable {
        var canvas = 0
        var timeline = 0
        var audio = 0
        var caption = 0
        var playback = 0
        var cursor = 0
        var rootEnabled = 0

        var total: Int { canvas + timeline + audio + caption + playback + cursor }
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())

    func incCanvas() { state.withLock { $0.canvas += 1 } }
    func incTimeline() { state.withLock { $0.timeline += 1 } }
    func incAudio() { state.withLock { $0.audio += 1 } }
    func incCaption() { state.withLock { $0.caption += 1 } }
    func incPlayback() { state.withLock { $0.playback += 1 } }
    func incCursor() { state.withLock { $0.cursor += 1 } }
    func incRootEnabled() { state.withLock { $0.rootEnabled += 1 } }

    var snapshot: Snapshot { state.withLock { $0 } }
}

@Suite("ProjectDelta & Structural Delta Undo")
struct ProjectDeltaUndoTests {

    private func makeBaseProject() -> RecordingProject {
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

    private func makeHeavyProject(
        subtitleCount: Int = 2_000,
        markerCount: Int = 500,
        effectCount: Int = 200,
        captionCount: Int = 200
    ) -> RecordingProject {
        var project = makeBaseProject()
        project.videoDuration = 3600.0
        project.subtitleCues = (0..<subtitleCount).map { i in
            let start = Double(i) * 1.5
            return SubtitleCue(
                startTime: start,
                endTime: start + 1.2,
                primaryText: "Subtitle cue #\(i) with realistic spoken narration text for heavy project testing.",
                secondaryText: "第 \(i) 条双语字幕内容用于结构化增量撤销测试。"
            )
        }
        project.markers = (0..<markerCount).map { i in
            RecordingMarker(time: Double(i) * 6.0, label: "Chapter \(i)")
        }
        project.effectSegments = (0..<effectCount).map { i in
            let start = Double(i) * 12.0
            return RecordingEffectSegment(
                startTime: start,
                endTime: start + 3.0,
                payload: .zoom(ZoomEffectPayload(zoomLevel: 1.5 + Double(i % 4) * 0.25))
            )
        }
        project.captions = (0..<captionCount).map { i in
            let start = Double(i) * 10.0
            return CaptionCue(startTime: start, endTime: start + 2.5, text: "Caption line \(i)")
        }
        project.trimRegions = (0..<25).map { i in
            let start = Double(i) * 100.0
            return TrimRegion(startTime: start, endTime: start + 4.0)
        }
        project.audioTracks = [
            AudioTrackMix(id: 0, label: "System Audio", volume: 0.9, isMuted: false),
            AudioTrackMix(id: 1, label: "Microphone", volume: 1.0, isMuted: false)
        ]
        return project
    }

    // MARK: - Mirror Schema Exhaustiveness

    @Test("Mirror verifies every stored property of RecordingProject and BackgroundStyle is accounted for")
    func mirrorPropertyCoverageIsExhaustive() {
        let project = makeBaseProject()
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

        let bgLabels = Set(Mirror(reflecting: BackgroundStyle.default).children.compactMap(\.label))
        let expectedBGLabels: Set<String> = [
            "enabled", "colorType", "solidColor", "gradientFrom", "gradientTo",
            "gradientAngle", "padding", "cornerRadius", "shadowEnabled",
            "shadowRadius", "shadowOpacity", "aspectRatio"
        ]
        #expect(bgLabels == expectedBGLabels)
    }

    // MARK: - Exhaustive Single-Field & All-Field Round-Trip Parity

    @Test("Every stored property of RecordingProject and BackgroundStyle round-trips losslessly through ProjectDelta and ProjectUndoStack")
    func exhaustiveFieldRoundTrip() throws {
        let base = makeBaseProject()

        let mutations: [(name: String, expectedSection: ProjectSection, mutate: (inout RecordingProject) -> Void)] = [
            ("id", .metadata, { $0.id = UUID(uuidString: "00000000-0000-0000-0000-000000000099")! }),
            ("sourceVideoURL", .metadata, { $0.sourceVideoURL = URL(fileURLWithPath: "/tmp/alt.mov") }),
            ("cursorTelemetryURL", .cursor, { $0.cursorTelemetryURL = URL(fileURLWithPath: "/tmp/cursor.json") }),
            ("cameraVideoURL", .camera, { $0.cameraVideoURL = URL(fileURLWithPath: "/tmp/camera.mov") }),
            ("showsCursor", .cursor, { $0.showsCursor = false }),
            ("cursorScale", .cursor, { $0.cursorScale = 2.25 }),
            ("videoDuration", .timeline, { $0.videoDuration = 245.5 }),
            ("videoSize", .canvas, { $0.videoSize = CGSize(width: 3840, height: 2160) }),
            ("recordingAreaSize", .canvas, { $0.recordingAreaSize = CGSize(width: 1440, height: 900) }),
            ("trimRegions", .timeline, { $0.trimRegions = [TrimRegion(startTime: 2, endTime: 8)] }),
            ("effectSegments", .timeline, {
                $0.effectSegments = [
                    RecordingEffectSegment(startTime: 5, endTime: 9, payload: .blur(BlurEffectPayload(radius: 24)))
                ]
            }),
            ("backgroundStyle.enabled", .canvas, { $0.backgroundStyle.enabled = true }),
            ("backgroundStyle.colorType", .canvas, { $0.backgroundStyle.colorType = .gradient }),
            ("backgroundStyle.solidColor", .canvas, { $0.backgroundStyle.solidColor = .sage }),
            ("backgroundStyle.gradientFrom", .canvas, { $0.backgroundStyle.gradientFrom = .clay }),
            ("backgroundStyle.gradientTo", .canvas, { $0.backgroundStyle.gradientTo = .dusk }),
            ("backgroundStyle.gradientAngle", .canvas, { $0.backgroundStyle.gradientAngle = 215.0 }),
            ("backgroundStyle.padding", .canvas, { $0.backgroundStyle.padding = 64.0 }),
            ("backgroundStyle.cornerRadius", .canvas, { $0.backgroundStyle.cornerRadius = 48.0 }),
            ("backgroundStyle.shadowEnabled", .canvas, { $0.backgroundStyle.shadowEnabled = false }),
            ("backgroundStyle.shadowRadius", .canvas, { $0.backgroundStyle.shadowRadius = 28.0 }),
            ("backgroundStyle.shadowOpacity", .canvas, { $0.backgroundStyle.shadowOpacity = 0.85 }),
            ("backgroundStyle.aspectRatio", .canvas, { $0.backgroundStyle.aspectRatio = .vertical9x16 }),
            ("cursorSmoothing", .cursor, { $0.cursorSmoothing = .floaty }),
            ("hidesIdleCursor", .cursor, { $0.hidesIdleCursor = false }),
            ("markers", .timeline, { $0.markers = [RecordingMarker(time: 12.5, label: "Intro")] }),
            ("speedSegments", .timeline, { $0.speedSegments = [SpeedSegment(startTime: 10, endTime: 20, rate: 2.5)] }),
            ("freezeFrameSegments", .timeline, { $0.freezeFrameSegments = [FreezeFrameSegment(sourceTime: 15, duration: 2.0)] }),
            ("cropRect", .canvas, { $0.cropRect = NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8) }),
            ("aspectRatio", .canvas, { $0.aspectRatio = CanvasAspectRatio.presets.first { $0 != .auto }! }),
            ("deviceFrame", .canvas, { $0.deviceFrame = DeviceFrameStyle(kind: .macOSWindow, appearance: .light, title: "Demo") }),
            ("cursorStyle", .cursor, {
                var style = CursorStyleConfig.default
                style.scale = 1.8
                style.clickRippleEnabled = false
                $0.cursorStyle = style
            }),
            ("audioMix", .audio, {
                var mix = AudioMixSettings.default
                mix.systemVolume = 0.45
                mix.duckingEnabled = true
                $0.audioMix = mix
            }),
            ("subtitleCues", .captions, {
                $0.subtitleCues = [SubtitleCue(startTime: 1, endTime: 3, primaryText: "Hello", secondaryText: "你好")]
            }),
            ("subtitleStyle", .captions, {
                var style = SubtitleStyle.default
                style.enabled = true
                style.fontSize = 44
                $0.subtitleStyle = style
            }),
            ("motionBlur", .canvas, { $0.motionBlur = .high }),
            ("cameraOverlay", .camera, {
                var overlay = CameraOverlayStyle.default
                overlay.enabled = true
                overlay.shape = .circle
                $0.cameraOverlay = overlay
            }),
            ("audioTracks", .audio, {
                $0.audioTracks = [AudioTrackMix(id: 0, label: "Mic", volume: 0.7, isMuted: true)]
            }),
            ("normalizeAudio", .audio, { $0.normalizeAudio = true }),
            ("keystrokeOverlay", .keystrokes, {
                var overlay = KeystrokeOverlayStyle.default
                overlay.enabled.toggle()
                $0.keystrokeOverlay = overlay
            }),
            ("captions", .captions, {
                $0.captions = [CaptionCue(startTime: 2, endTime: 4, text: "Caption")]
            }),
            ("captionStyle", .captions, {
                var style = CaptionStyle.default
                style.enabled.toggle()
                $0.captionStyle = style
            }),
            ("createdAt", .metadata, { $0.createdAt = Date(timeIntervalSince1970: 1_800_000_000) }),
            ("ownsSourceFile", .metadata, { $0.ownsSourceFile = false })
        ]

        // 1. Every individual field mutation round-trips cleanly with changeCount == 1
        var allMutated = base
        for item in mutations {
            var edited = base
            item.mutate(&edited)
            item.mutate(&allMutated)

            #expect(!ProjectDelta.isIdentical(base, edited), "Expected \(item.name) to differ")
            let delta = ProjectDelta.diff(from: base, to: edited)
            #expect(delta.changeCount == 1, "Expected 1 change for \(item.name), got \(delta.changeCount)")
            #expect(delta.changedSections == item.expectedSection, "Wrong section for \(item.name)")

            #expect(delta.applyingForward(to: base) == edited, "Forward failed for \(item.name)")
            #expect(delta.applyingBackward(to: edited) == base, "Backward failed for \(item.name)")
            #expect(delta.inverted().applyingForward(to: edited) == base, "Inverted failed for \(item.name)")

            // Also verify through ProjectUndoStack (both recordBeforeMutation and recordDelta)
            var stack = ProjectUndoStack()
            stack.recordDelta(from: base, to: edited)
            let rawUndone = stack.undo(current: edited)
            let undone = try #require(rawUndone)
            #expect(undone == base, "Undo failed for \(item.name)")
            let rawRedone = stack.redo(current: undone)
            let redone = try #require(rawRedone)
            #expect(redone == edited, "Redo failed for \(item.name)")
        }

        // 2. Simultaneous mutation of ALL 44 fields (33 properties, 12 BackgroundStyle subfields)
        let combinedDelta = ProjectDelta.diff(from: base, to: allMutated)
        #expect(combinedDelta.changeCount == mutations.count)
        #expect(combinedDelta.applyingForward(to: base) == allMutated)
        #expect(combinedDelta.applyingBackward(to: allMutated) == base)

        // 3. Multi-step undo/redo across all mutations sequentially via recordBeforeMutation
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

    // MARK: - ArraySlicePatch Compactness

    @Test("ArraySlicePatch retains only the mutated subrange for inserts, updates, and deletes in 2,000-element arrays")
    func arraySlicePatchCompactness() {
        let project = makeHeavyProject(subtitleCount: 2_000, markerCount: 500, effectCount: 200)

        // Single-cue text edit in the middle of 2,000 cues
        var editedCue = project
        editedCue.subtitleCues[1000].primaryText = "Updated cue #1000"
        let cueDelta = ProjectDelta.diff(from: project, to: editedCue)
        #expect(cueDelta.changeCount == 1)
        #expect(cueDelta.changedSections == .captions)
        #expect(cueDelta.applyingForward(to: project) == editedCue)
        #expect(cueDelta.applyingBackward(to: editedCue) == project)
        // Patch should retain only 2 cues (old + new), NOT 2,000 cues!
        #expect(cueDelta.estimatedRetainedBytes < 1_024)

        // Append 1 marker to 500 markers
        var addedMarker = project
        addedMarker.markers.append(RecordingMarker(time: 3001.0, label: "Outro"))
        let markerDelta = ProjectDelta.diff(from: project, to: addedMarker)
        #expect(markerDelta.applyingForward(to: project) == addedMarker)
        #expect(markerDelta.applyingBackward(to: addedMarker) == project)
        #expect(markerDelta.estimatedRetainedBytes < 512)

        // Delete 1 effect segment from head of 200 segments
        var removedEffect = project
        removedEffect.effectSegments.removeFirst()
        let effectDelta = ProjectDelta.diff(from: project, to: removedEffect)
        #expect(effectDelta.applyingForward(to: project) == removedEffect)
        #expect(effectDelta.applyingBackward(to: removedEffect) == project)
        #expect(effectDelta.estimatedRetainedBytes < 1_024)
    }

    @Test("Scalar edit delta (padding) is inline ~24 bytes with zero retained array elements")
    func scalarDeltaMemoryFootprint() throws {
        var current = makeHeavyProject(subtitleCount: 2_000, markerCount: 500, effectCount: 200)
        var stack = ProjectUndoStack(capacity: 60)

        for step in 1...60 {
            let prev = current
            current.backgroundStyle.padding = Double(step)
            stack.recordDelta(from: prev, to: current)
        }

        #expect(stack.undoCount == 60)
        #expect(!stack.hasPendingSnapshot)
        #expect(MemoryLayout<ProjectDelta>.stride <= 32)
        // 60 scalar padding deltas should be ~1.4 KB total (24 bytes each)!
        #expect(stack.estimatedRetainedDeltaBytes <= 60 * 32)

        // Undo all 60 steps and verify exact restoration
        for step in (0..<60).reversed() {
            let rawResult = stack.undoWithDelta(current: current)
            let result = try #require(rawResult)
            #expect(result.delta.changedSections == .canvas)
            #expect(result.delta.changeCount == 1)
            current = result.project
            #expect(current.backgroundStyle.padding == (step == 0 ? BackgroundStyle.default.padding : Double(step)))
        }
        #expect(!stack.canUndo)
        #expect(stack.redoCount == 60)
    }

    @Test("commitCoalescedEdit(current:) compacts drag directly into a single delta with zero retained snapshot")
    func commitCoalescedEditDirectDelta() throws {
        let initial = makeHeavyProject(subtitleCount: 2_000, markerCount: 500, effectCount: 200)
        var current = initial
        var stack = ProjectUndoStack(capacity: 60)

        stack.beginCoalescedEdit(current)
        for step in 1...50 {
            current.backgroundStyle.padding = Double(step)
        }
        let rawDelta = stack.commitCoalescedEdit(current: current)
        let delta = try #require(rawDelta)
        #expect(delta.changeCount == 1)
        #expect(delta.changedSections == .canvas)
        #expect(!stack.hasPendingSnapshot)
        #expect(stack.undoCount == 1)

        // No-op coalesced edit pushes nothing and preserves redo
        let rawUndone = stack.undo(current: current)
        let undone = try #require(rawUndone)
        #expect(undone == initial)
        #expect(stack.canRedo)

        stack.beginCoalescedEdit(undone)
        let noOp = stack.commitCoalescedEdit(current: undone)
        #expect(noOp == nil)
        #expect(stack.canRedo)
    }

    @Test("recordDelta ignores empty no-op deltas and preserves redo history")
    func recordDeltaIgnoresEmptyNoOp() throws {
        var current = makeBaseProject()
        var stack = ProjectUndoStack(capacity: 10)

        let p0 = current
        current.backgroundStyle.padding = 44
        stack.recordDelta(from: p0, to: current)
        #expect(stack.undoCount == 1)

        // Undo so redo history is populated
        let rawUndone = stack.undo(current: current)
        current = try #require(rawUndone)
        #expect(!stack.canUndo)
        #expect(stack.canRedo)

        // No-op recordDelta(from:to:) and recordDelta(.empty, previousProject:) must not push or clear redo
        stack.recordDelta(from: current, to: current)
        stack.recordDelta(.empty, previousProject: current)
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

        // Helper mimicking EditorCoordinator.undo/redo audioTracks reconciliation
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

        // 1. Single-edit sequence: recordBeforeMutation(empty tracks) -> async load -> undo -> redo -> undo -> redo
        do {
            var stack = ProjectUndoStack()
            var current = makeBaseProject() // audioTracks == []
            stack.recordBeforeMutation(current)
            current.trimRegions = [TrimRegion(startTime: 5, endTime: 10)]

            // Async loadSourceProperties populates audioTracks without recording undo
            current.audioTracks = loadedTracks

            current = try undoReconciled(&stack, current: current)
            #expect(current.trimRegions.isEmpty)
            #expect(current.audioTracks == loadedTracks)

            current = try redoReconciled(&stack, current: current)
            #expect(current.trimRegions.count == 1)
            #expect(current.audioTracks == loadedTracks)

            // Repeated undo/redo cycle must remain idempotent with zero duplication
            current = try undoReconciled(&stack, current: current)
            #expect(current.audioTracks == loadedTracks)
            current = try redoReconciled(&stack, current: current)
            #expect(current.audioTracks == loadedTracks)
        }

        // 2. Two-edit sequence: edit #1 before async load -> async load -> edit #2 -> 2x undo -> 2x redo
        do {
            var stack = ProjectUndoStack()
            var current = makeBaseProject() // audioTracks == []
            stack.recordBeforeMutation(current)
            current.trimRegions = [TrimRegion(startTime: 5, endTime: 10)]

            // Async loadSourceProperties populates audioTracks without recording undo
            current.audioTracks = loadedTracks

            // Edit #2 compacts pending snapshot (empty tracks) against current (populated tracks)
            stack.recordBeforeMutation(current)
            current.audioTracks[1].isMuted = true

            // Undo edit #2 (unmute)
            current = try undoReconciled(&stack, current: current)
            #expect(current.audioTracks == loadedTracks)
            #expect(current.trimRegions.count == 1)

            // Undo edit #1 (remove cut) — reconcile preserves loadedTracks and rewrites redo delta
            current = try undoReconciled(&stack, current: current)
            #expect(current.trimRegions.isEmpty)
            #expect(current.audioTracks == loadedTracks)
            #expect(!stack.canUndo)

            // Redo edit #1 — must NOT duplicate loadedTracks into [t0, t1, t0, t1]!
            current = try redoReconciled(&stack, current: current)
            #expect(current.trimRegions.count == 1)
            #expect(current.audioTracks == loadedTracks)

            // Redo edit #2 — restores mute cleanly
            current = try redoReconciled(&stack, current: current)
            #expect(current.audioTracks.count == 2)
            #expect(current.audioTracks[0].isMuted == false)
            #expect(current.audioTracks[1].isMuted == true)
            #expect(!stack.canRedo)
        }

        // 3. Coalesced mid-drag edit across async track load -> undo -> redo
        do {
            var stack = ProjectUndoStack()
            var current = makeBaseProject()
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

    // MARK: - Honest BEFORE vs AFTER Benchmark

    /// Exact pre-refactor snapshot-based undo stack used as the honest BEFORE baseline.
    private struct LegacySnapshotUndoStack {
        let capacity: Int
        private var undoEntries: [RecordingProject] = []
        private var redoEntries: [RecordingProject] = []
        private var isCoalescingEdit = false
        private var coalescingBaseline: RecordingProject?

        init(capacity: Int = 60) { self.capacity = max(1, capacity) }

        mutating func recordBeforeMutation(_ previous: RecordingProject) {
            guard !isCoalescingEdit else { return }
            undoEntries.append(previous)
            if undoEntries.count > capacity { undoEntries.removeFirst(undoEntries.count - capacity) }
            redoEntries.removeAll()
        }

        mutating func beginCoalescedEdit(_ baseline: RecordingProject) {
            guard !isCoalescingEdit else { return }
            isCoalescingEdit = true
            coalescingBaseline = baseline
        }

        mutating func commitCoalescedEdit(current: RecordingProject) {
            guard isCoalescingEdit else { return }
            let baseline = coalescingBaseline
            isCoalescingEdit = false
            coalescingBaseline = nil
            if let baseline, baseline != current {
                undoEntries.append(baseline)
                if undoEntries.count > capacity { undoEntries.removeFirst(undoEntries.count - capacity) }
                redoEntries.removeAll()
            }
        }

        mutating func undo(current: RecordingProject) -> RecordingProject? {
            guard let prev = undoEntries.popLast() else { return nil }
            redoEntries.append(current)
            return prev
        }

        mutating func redo(current: RecordingProject) -> RecordingProject? {
            guard let next = redoEntries.popLast() else { return nil }
            undoEntries.append(current)
            return next
        }

        var retainedSnapshotCount: Int { undoEntries.count + redoEntries.count }
        var retainedSubtitleCueSlots: Int {
            undoEntries.reduce(0) { $0 + $1.subtitleCues.count }
                + redoEntries.reduce(0) { $0 + $1.subtitleCues.count }
        }
        var estimatedBytesForDistinctArrayBuffers: Int {
            // Counts unique Backing Array buffers retained across snapshots + struct headers
            var seenCuePtrs = Set<UnsafeRawPointer>()
            var cueElems = 0
            var seenMarkerPtrs = Set<UnsafeRawPointer>()
            var markerElems = 0
            var seenEffectPtrs = Set<UnsafeRawPointer>()
            var effectElems = 0
            for snap in undoEntries + redoEntries {
                snap.subtitleCues.withUnsafeBufferPointer { buf in
                    if let p = buf.baseAddress, seenCuePtrs.insert(UnsafeRawPointer(p)).inserted {
                        cueElems += buf.count
                    }
                }
                snap.markers.withUnsafeBufferPointer { buf in
                    if let p = buf.baseAddress, seenMarkerPtrs.insert(UnsafeRawPointer(p)).inserted {
                        markerElems += buf.count
                    }
                }
                snap.effectSegments.withUnsafeBufferPointer { buf in
                    if let p = buf.baseAddress, seenEffectPtrs.insert(UnsafeRawPointer(p)).inserted {
                        effectElems += buf.count
                    }
                }
            }
            return (undoEntries.count + redoEntries.count) * MemoryLayout<RecordingProject>.stride
                + cueElems * MemoryLayout<SubtitleCue>.stride
                + markerElems * MemoryLayout<RecordingMarker>.stride
                + effectElems * MemoryLayout<RecordingEffectSegment>.stride
        }
    }

    private static func medianMillis(warmup: Int = 2, iterations: Int = 9, _ body: () -> Int) -> Double {
        var sink = 0
        for _ in 0..<warmup { sink &+= body() }
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let start = clock.now
            sink &+= body()
            let elapsed = start.duration(to: clock.now)
            let ms = Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1e15
            samples.append(ms)
        }
        withExtendedLifetime(sink) {}
        samples.sort()
        return samples[samples.count / 2]
    }

    @Test("Benchmark BEFORE vs AFTER: Heavy project (2,000 subtitles, 500 markers, 200 effects) delta undo vs full snapshots")
    func benchmarkDeltaUndoBeforeVsAfter() {
        let heavy = makeHeavyProject(subtitleCount: 2_000, markerCount: 500, effectCount: 200, captionCount: 200)

        // Scenario 1: 60 coalesced padding slider drags (equality check + push + 60 undo + 60 redo)
        var legacyPaddingBytes = 0
        let beforePaddingMs = Self.medianMillis {
            var stack = LegacySnapshotUndoStack(capacity: 60)
            var cur = heavy
            for step in 1...60 {
                stack.beginCoalescedEdit(cur)
                cur.backgroundStyle.padding = Double(step)
                stack.commitCoalescedEdit(current: cur)
            }
            legacyPaddingBytes = stack.estimatedBytesForDistinctArrayBuffers
            for _ in 0..<60 { if let p = stack.undo(current: cur) { cur = p } }
            for _ in 0..<60 { if let n = stack.redo(current: cur) { cur = n } }
            return Int(cur.backgroundStyle.padding)
        }

        var deltaPaddingBytes = 0
        let afterPaddingMs = Self.medianMillis {
            var stack = ProjectUndoStack(capacity: 60)
            var cur = heavy
            for step in 1...60 {
                stack.beginCoalescedEdit(cur)
                cur.backgroundStyle.padding = Double(step)
                _ = stack.commitCoalescedEdit(current: cur)
            }
            deltaPaddingBytes = stack.estimatedRetainedDeltaBytes
            for _ in 0..<60 { if let p = stack.undo(current: cur) { cur = p } }
            for _ in 0..<60 { if let n = stack.redo(current: cur) { cur = n } }
            return Int(cur.backgroundStyle.padding)
        }

        // Scenario 2: 60 single-cue edits on a 2,000-cue subtitle track (push + 60 undo + 60 redo)
        var legacyCueBytes = 0
        let beforeCueMs = Self.medianMillis {
            var stack = LegacySnapshotUndoStack(capacity: 60)
            var cur = heavy
            for step in 1...60 {
                stack.beginCoalescedEdit(cur)
                cur.subtitleCues[step * 10].primaryText = "Edited subtitle #\(step)"
                stack.commitCoalescedEdit(current: cur)
            }
            legacyCueBytes = stack.estimatedBytesForDistinctArrayBuffers
            for _ in 0..<60 { if let p = stack.undo(current: cur) { cur = p } }
            for _ in 0..<60 { if let n = stack.redo(current: cur) { cur = n } }
            return cur.subtitleCues.count
        }

        var deltaCueBytes = 0
        let afterCueMs = Self.medianMillis {
            var stack = ProjectUndoStack(capacity: 60)
            var cur = heavy
            for step in 1...60 {
                stack.beginCoalescedEdit(cur)
                cur.subtitleCues[step * 10].primaryText = "Edited subtitle #\(step)"
                _ = stack.commitCoalescedEdit(current: cur)
            }
            deltaCueBytes = stack.estimatedRetainedDeltaBytes
            for _ in 0..<60 { if let p = stack.undo(current: cur) { cur = p } }
            for _ in 0..<60 { if let n = stack.redo(current: cur) { cur = n } }
            return cur.subtitleCues.count
        }

        // Scenario 3: 600 no-op / dirty checks (10s @ 60Hz) on unchanged heavy project
        let sameCopy = heavy
        let beforeEqMs = Self.medianMillis {
            var count = 0
            for _ in 0..<600 {
                if heavy == sameCopy { count += 1 }
            }
            return count
        }
        let afterEqMs = Self.medianMillis {
            var count = 0
            for _ in 0..<600 {
                if ProjectDelta.isIdentical(heavy, sameCopy) { count += 1 }
            }
            return count
        }

        print(String(
            format: "[BENCH][DeltaUndo] 60x Padding push+undo+redo: BEFORE=%.3f ms (%d B) | AFTER=%.3f ms (%d B) | speedup=%.2fx, mem=%.1fx smaller",
            beforePaddingMs, legacyPaddingBytes, afterPaddingMs, deltaPaddingBytes,
            beforePaddingMs / max(afterPaddingMs, 0.0001),
            Double(legacyPaddingBytes) / Double(max(deltaPaddingBytes, 1))
        ))
        print(String(
            format: "[BENCH][DeltaUndo] 60x SubtitleCue edit+undo+redo (2k cues): BEFORE=%.3f ms (%d B) | AFTER=%.3f ms (%d B) | mem=%.1fx smaller",
            beforeCueMs, legacyCueBytes, afterCueMs, deltaCueBytes,
            Double(legacyCueBytes) / Double(max(deltaCueBytes, 1))
        ))
        print(String(
            format: "[BENCH][DeltaUndo] 600x Identity check (2k cues/500 markers/200 effects): BEFORE(==)=%.3f ms | AFTER(CoW)=%.3f ms | speedup=%.2fx",
            beforeEqMs, afterEqMs, beforeEqMs / max(afterEqMs, 0.0001)
        ))

        #expect(deltaPaddingBytes < legacyPaddingBytes / 10)
        #expect(deltaCueBytes < legacyCueBytes / 50)
        // Even in debug (-Onone), CoW identity check must complete well under 5ms for 600 checks.
        #expect(afterEqMs < 5.0)
    }

    // MARK: - Granular @Observable Slice Isolation Verification & Benchmark

    @Test("Benchmark BEFORE vs AFTER: withObservationTracking proves 0 cross-domain invalidations during padding/audio/timeline/caption/cursor/playback mutations and undo/redo")
    func benchmarkSliceObservationIsolation() throws {
        let heavy = makeHeavyProject(subtitleCount: 2_000, markerCount: 500, effectCount: 200, captionCount: 200)
        let ticks = 60

        // --- BEFORE: Monolithic store during 60x padding drag ---
        let mono = MonolithicProjectStore(project: heavy)
        let beforeCounter = SliceInvalidationCounter()
        for step in 1...ticks {
            withObservationTracking { _ = mono.project.backgroundStyle.padding } onChange: { beforeCounter.incCanvas() }
            withObservationTracking { _ = mono.project.markers.count + mono.project.trimRegions.count } onChange: { beforeCounter.incTimeline() }
            withObservationTracking { _ = mono.project.audioMix.systemVolume } onChange: { beforeCounter.incAudio() }
            withObservationTracking { _ = mono.project.subtitleCues.count } onChange: { beforeCounter.incCaption() }
            withObservationTracking { _ = mono.project.videoDuration + mono.currentTime } onChange: { beforeCounter.incPlayback() }
            withObservationTracking { _ = mono.project.cursorScale } onChange: { beforeCounter.incCursor() }

            mono.project.backgroundStyle.padding = Double(step)
        }
        let beforePadding = beforeCounter.snapshot

        // --- AFTER: Granular slices during 60x padding drag ---
        let sliced = SlicedProjectStore(project: heavy)
        let afterCounter = SliceInvalidationCounter()
        for step in 1...ticks {
            withObservationTracking { _ = sliced.canvasSlice.backgroundStyle.padding } onChange: { afterCounter.incCanvas() }
            withObservationTracking { _ = sliced.canvasSlice.backgroundEnabled } onChange: { afterCounter.incRootEnabled() }
            withObservationTracking { _ = sliced.timelineSlice.markers.count + sliced.timelineSlice.trimRegions.count } onChange: { afterCounter.incTimeline() }
            withObservationTracking { _ = sliced.audioSlice.audioMix.systemVolume } onChange: { afterCounter.incAudio() }
            withObservationTracking { _ = sliced.captionSlice.subtitleCues.count } onChange: { afterCounter.incCaption() }
            withObservationTracking { _ = sliced.playbackSlice.duration + sliced.playbackSlice.currentTime } onChange: { afterCounter.incPlayback() }
            withObservationTracking { _ = sliced.cursorSlice.cursorScale } onChange: { afterCounter.incCursor() }

            sliced.project.backgroundStyle.padding = Double(step)
        }
        let afterPadding = afterCounter.snapshot

        // Verify BEFORE invalidated ALL 6 views on every single tick (360 total, 300 wasted)
        #expect(beforePadding.canvas == ticks)
        #expect(beforePadding.timeline == ticks)
        #expect(beforePadding.audio == ticks)
        #expect(beforePadding.caption == ticks)
        #expect(beforePadding.playback == ticks)
        #expect(beforePadding.cursor == ticks)

        // Verify AFTER invalidated ONLY canvas (60 total, 0 wasted across all 5 unrelated slices + 0 root enabled!)
        #expect(afterPadding.canvas == ticks)
        #expect(afterPadding.rootEnabled == 0)
        #expect(afterPadding.timeline == 0)
        #expect(afterPadding.audio == 0)
        #expect(afterPadding.caption == 0)
        #expect(afterPadding.playback == 0)
        #expect(afterPadding.cursor == 0)

        // --- Cross-domain verification across ALL 6 mutation categories ---
        // Each scenario uses a fresh SlicedProjectStore so armed one-shot observers from one
        // scenario cannot fire during a later unrelated scenario's mutations.
        func observeAll(
            on store: SlicedProjectStore,
            _ counter: SliceInvalidationCounter,
            mutate: () -> Void
        ) {
            withObservationTracking { _ = store.canvasSlice.backgroundStyle.padding } onChange: { counter.incCanvas() }
            withObservationTracking { _ = store.timelineSlice.markers.count } onChange: { counter.incTimeline() }
            withObservationTracking { _ = store.audioSlice.audioMix.systemVolume } onChange: { counter.incAudio() }
            withObservationTracking { _ = store.captionSlice.subtitleCues.first?.primaryText } onChange: { counter.incCaption() }
            withObservationTracking { _ = store.playbackSlice.currentTime } onChange: { counter.incPlayback() }
            withObservationTracking { _ = store.cursorSlice.cursorScale } onChange: { counter.incCursor() }
            mutate()
        }

        let audioStore = SlicedProjectStore(project: heavy)
        let audioDrag = SliceInvalidationCounter()
        for step in 1...ticks {
            observeAll(on: audioStore, audioDrag) { audioStore.project.audioMix.systemVolume = Double(step) / 60.0 }
        }

        let markerStore = SlicedProjectStore(project: heavy)
        let markerEdit = SliceInvalidationCounter()
        for step in 1...ticks {
            observeAll(on: markerStore, markerEdit) { markerStore.project.markers.append(RecordingMarker(time: Double(step), label: "M\(step)")) }
        }

        let captionStore = SlicedProjectStore(project: heavy)
        let captionEdit = SliceInvalidationCounter()
        for step in 1...ticks {
            observeAll(on: captionStore, captionEdit) { captionStore.project.subtitleCues[0].primaryText = "Line \(step)" }
        }

        let cursorStore = SlicedProjectStore(project: heavy)
        let cursorDrag = SliceInvalidationCounter()
        for step in 1...ticks {
            observeAll(on: cursorStore, cursorDrag) { cursorStore.project.cursorScale = 1.0 + Double(step) * 0.02 }
        }

        let playbackStore = SlicedProjectStore(project: heavy)
        let playbackScrub = SliceInvalidationCounter()
        for step in 1...ticks {
            observeAll(on: playbackStore, playbackScrub) { playbackStore.playbackSlice.currentTime = Double(step) * 0.1 }
        }

        #expect(audioDrag.snapshot.audio == ticks && audioDrag.snapshot.total == ticks)
        #expect(markerEdit.snapshot.timeline == ticks && markerEdit.snapshot.total == ticks)
        #expect(captionEdit.snapshot.caption == ticks && captionEdit.snapshot.total == ticks)
        #expect(cursorDrag.snapshot.cursor == ticks && cursorDrag.snapshot.total == ticks)
        #expect(playbackScrub.snapshot.playback == ticks && playbackScrub.snapshot.total == ticks)

        // --- Verify Undo/Redo via ProjectUndoStack invalidates ONLY the undone slice ---
        let undoStore = SlicedProjectStore(project: heavy)
        var undoStack = ProjectUndoStack()
        let beforeUndoProject = undoStore.project
        var updated = beforeUndoProject
        updated.backgroundStyle.padding = 77.0
        undoStack.recordDelta(from: beforeUndoProject, to: updated)
        undoStore.project = updated

        let undoCounter = SliceInvalidationCounter()
        observeAll(on: undoStore, undoCounter) {
            if let restored = undoStack.undo(current: undoStore.project) {
                undoStore.project = restored
            }
        }
        #expect(undoCounter.snapshot.canvas == 1)
        #expect(undoCounter.snapshot.total == 1)

        let redoCounter = SliceInvalidationCounter()
        observeAll(on: undoStore, redoCounter) {
            if let restored = undoStack.redo(current: undoStore.project) {
                undoStore.project = restored
            }
        }
        #expect(redoCounter.snapshot.canvas == 1)
        #expect(redoCounter.snapshot.total == 1)

        print(String(
            format: "[BENCH][ObservationSlices] 60x Padding drag across 6 views: BEFORE=%d invalidations (300 wasted, 100%% cross-domain) | AFTER=%d invalidations (0 wasted, 0%% cross-domain) | %.1fx reduction",
            beforePadding.total, afterPadding.total,
            Double(beforePadding.total) / Double(max(afterPadding.total, 1))
        ))
    }
}
