import AVFoundation
import EditorKit
import ExportKit
import Observation
import os
import XCTest
@testable import Capso

@MainActor
final class EditorUndoRedoTests: XCTestCase {
    private func makeCoordinator(
        source: URL = URL(fileURLWithPath: "/nonexistent.mov"),
        trimRegions: [TrimRegion] = [],
        audioTracks: [AudioTrackMix] = [
            AudioTrackMix(id: 0, label: "System Audio"),
            AudioTrackMix(id: 1, label: "Microphone"),
        ]
    ) -> EditorCoordinator {
        EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: source,
                videoDuration: 60,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                trimRegions: trimRegions,
                audioTracks: audioTracks
            ),
            outputFormat: .mp4
        )
    }

    func testDiscreteEditsUndoAndRedoOneAtATime() {
        let coordinator = makeCoordinator()
        let original = coordinator.project
        XCTAssertFalse(coordinator.canUndo)
        XCTAssertFalse(coordinator.canRedo)

        coordinator.mutateProject { $0.backgroundStyle.enabled.toggle() }
        let toggled = coordinator.project
        coordinator.addZoomSegment(at: 5)
        let zoomed = coordinator.project

        coordinator.undo()
        XCTAssertEqual(coordinator.project, toggled)
        coordinator.undo()
        XCTAssertEqual(coordinator.project, original)
        XCTAssertFalse(coordinator.canUndo)

        coordinator.redo()
        coordinator.redo()
        XCTAssertEqual(coordinator.project, zoomed)
        XCTAssertFalse(coordinator.canRedo)
    }

    func testAspectRatioAndGradientPresetUndoAndRedo() {
        let coordinator = makeCoordinator()
        coordinator.mutateProject { $0.backgroundStyle.enabled = true }
        let original = coordinator.project
        let originalSize = coordinator.exportOutputSize
        let originalEstimate = coordinator.estimatedExportSizeText

        coordinator.mutateProject { $0.backgroundStyle.aspectRatio = .vertical9x16 }
        let vertical = coordinator.project
        XCTAssertEqual(coordinator.exportOutputSize, CGSize(width: 200, height: 356))
        XCTAssertNotEqual(coordinator.exportOutputSize, originalSize)

        coordinator.mutateProject {
            $0.backgroundStyle.gradientFrom = BackgroundGradientPreset.ocean.from
            $0.backgroundStyle.gradientTo = BackgroundGradientPreset.ocean.to
            $0.backgroundStyle.gradientAngle = BackgroundGradientPreset.ocean.angle
        }
        let gradient = coordinator.project
        XCTAssertTrue(BackgroundGradientPreset.ocean.matches(gradient.backgroundStyle))

        coordinator.undo()
        XCTAssertEqual(coordinator.project, vertical)
        coordinator.undo()
        XCTAssertEqual(coordinator.project, original)
        XCTAssertEqual(coordinator.exportOutputSize, originalSize)
        XCTAssertEqual(coordinator.estimatedExportSizeText, originalEstimate)
        coordinator.redo()
        coordinator.redo()
        XCTAssertEqual(coordinator.project, gradient)
    }

    func testEstimatedSizeFollowsTheAspectRatio() {
        let coordinator = EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: URL(fileURLWithPath: "/nonexistent.mov"), videoDuration: 60,
                videoSize: CGSize(width: 1280, height: 800), recordingAreaSize: CGSize(width: 1280, height: 800)
            ),
            outputFormat: .mp4
        )
        coordinator.mutateProject { $0.backgroundStyle.enabled = true }
        var estimates = Set<String>()
        for ratio in [VideoAspectRatio.widescreen16x9, .square1x1, .vertical9x16] {
            coordinator.mutateProject { $0.backgroundStyle.aspectRatio = ratio }
            estimates.insert(coordinator.estimatedExportSizeText)
        }
        XCTAssertEqual(estimates.count, 3)
    }

    func testUnchangedEditIsNotRecorded() {
        let coordinator = makeCoordinator()
        coordinator.mutateProject { $0.showsCursor = $0.showsCursor }
        coordinator.setAudioTrackMuted(id: 99, isMuted: true)
        XCTAssertFalse(coordinator.canUndo)
    }

    func testNewEditClearsRedo() {
        let coordinator = makeCoordinator()
        coordinator.addCut(at: 5)
        coordinator.undo()
        XCTAssertTrue(coordinator.canRedo)
        coordinator.addCut(at: 10)
        XCTAssertFalse(coordinator.canRedo)
    }

    func testDragIsOneStep() throws {
        let coordinator = makeCoordinator()
        coordinator.addZoomSegment(at: 5)
        let before = coordinator.project
        let id = try XCTUnwrap(coordinator.selectedEffectSegmentID)

        for start in stride(from: 6.0, through: 20, by: 1) {
            coordinator.beginEditTransaction()
            coordinator.moveEffectSegment(id: id, to: start)
        }
        coordinator.endEditTransaction()
        XCTAssertEqual(coordinator.project.effectSegments.first?.startTime, 20)

        coordinator.undo()
        XCTAssertEqual(coordinator.project, before)
        coordinator.undo()
        XCTAssertFalse(coordinator.canUndo)
    }

    func testTrimHandleDraggedBackIsNotRecorded() {
        let coordinator = makeCoordinator(trimRegions: [
            TrimRegion(startTime: 0, endTime: 5), TrimRegion(startTime: 50, endTime: 60),
        ])
        coordinator.beginEditTransaction()
        coordinator.setHeadTrim(to: 8)
        coordinator.setHeadTrim(to: 5)
        coordinator.endEditTransaction()
        XCTAssertFalse(coordinator.canUndo)

        coordinator.beginEditTransaction()
        coordinator.setTailTrim(to: 40)
        coordinator.endEditTransaction()
        XCTAssertEqual(coordinator.effectiveEndTime, 40)
        coordinator.undo()
        XCTAssertEqual(coordinator.effectiveEndTime, 50)
    }

    func testCursorSizeDragIsOneStep() {
        let coordinator = makeCoordinator()
        coordinator.beginEditTransaction()
        for scale in stride(from: 1.1, through: 2.0, by: 0.1) {
            coordinator.updateProject { $0.cursorScale = scale }
        }
        coordinator.updateProject { $0.cursorScale = 2 }
        coordinator.endEditTransaction()

        coordinator.undo()
        XCTAssertEqual(coordinator.project.cursorScale, 1)
        XCTAssertFalse(coordinator.canUndo)
        coordinator.redo()
        XCTAssertEqual(coordinator.project.cursorScale, 2)
        XCTAssertFalse(coordinator.canRedo)
    }

    func testUndoDuringADragRestoresItsStart() throws {
        let coordinator = makeCoordinator()
        coordinator.addCut(at: 5)
        let before = coordinator.project
        let id = try XCTUnwrap(coordinator.selectedCutRegionID)

        coordinator.beginEditTransaction()
        coordinator.moveCutRegion(id: id, to: 20)
        coordinator.undo()
        XCTAssertEqual(coordinator.project, before)
        XCTAssertTrue(coordinator.canRedo)
    }

    func testZoomLevelOutsideAGestureIsItsOwnStep() throws {
        let coordinator = makeCoordinator()
        coordinator.addZoomSegment(at: 5)
        let id = try XCTUnwrap(coordinator.selectedEffectSegmentID)
        coordinator.setZoomLevel(id: id, level: 2)
        coordinator.setZoomLevel(id: id, level: 3)

        coordinator.undo()
        XCTAssertEqual(coordinator.selectedZoomSegment?.zoomLevel, 2)
        coordinator.undo()
        XCTAssertEqual(coordinator.selectedZoomSegment?.zoomLevel, 1.5)
    }

    func testColorPanelChangesAreOneStepUntilAnotherEdit() {
        let coordinator = makeCoordinator()
        let original = coordinator.project
        coordinator.setBackgroundColorFromPanel(CodableColor(red: 0.1, green: 0, blue: 0))
        coordinator.setBackgroundColorFromPanel(CodableColor(red: 0.9, green: 0, blue: 0))
        let colored = coordinator.project

        // The panel is still open when a slider is dragged.
        coordinator.beginEditTransaction()
        coordinator.updateProject { $0.backgroundStyle.padding = 60 }
        coordinator.updateProject { $0.backgroundStyle.padding = 70 }
        coordinator.endEditTransaction()
        coordinator.setBackgroundColorFromPanel(CodableColor(red: 0, green: 0.5, blue: 0))

        coordinator.undo()
        XCTAssertEqual(coordinator.project.backgroundStyle.padding, 70)
        coordinator.undo()
        XCTAssertEqual(coordinator.project, colored)
        coordinator.undo()
        XCTAssertEqual(coordinator.project, original)
        XCTAssertFalse(coordinator.canUndo)
    }

    func testUndoingAnAddedRegionClearsItsSelection() {
        let coordinator = makeCoordinator()
        coordinator.addCut(at: 5)
        XCTAssertNotNil(coordinator.selectedCutRegionID)
        coordinator.undo()
        XCTAssertNil(coordinator.selectedCutRegionID)

        coordinator.addBlurEffect(at: 5)
        XCTAssertNotNil(coordinator.selectedEffectSegmentID)
        coordinator.undo()
        XCTAssertNil(coordinator.selectedEffectSegmentID)
    }

    func testRestoringACutMovesThePlayheadOutOfIt() {
        let coordinator = makeCoordinator()
        coordinator.addCut(at: 5)
        coordinator.undo()
        coordinator.seek(to: 5.5)
        coordinator.redo()
        XCTAssertEqual(coordinator.currentTime, 6)
    }

    func testMuteAndVolumeUndo() {
        let coordinator = makeCoordinator()
        coordinator.setAudioTrackMuted(id: 1, isMuted: true)
        coordinator.beginEditTransaction()
        coordinator.setAudioTrackVolume(id: 0, volume: 0.6)
        coordinator.setAudioTrackVolume(id: 0, volume: 0.25)
        coordinator.endEditTransaction()

        XCTAssertEqual(coordinator.project.audioTracks.map(\.effectiveVolume), [0.25, 0])
        coordinator.undo()
        XCTAssertEqual(coordinator.project.audioTracks.map(\.effectiveVolume), [1, 0])
        coordinator.undo()
        XCTAssertEqual(coordinator.project.audioTracks.map(\.effectiveVolume), [1, 1])
        XCTAssertFalse(coordinator.canUndo)
    }

    func testMotionBlurLevelsUndoOneAtATime() {
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.project.motionBlur, .off)
        coordinator.mutateProject { $0.motionBlur = .low }
        coordinator.mutateProject { $0.motionBlur = .high }
        coordinator.mutateProject { $0.motionBlur = .high }

        coordinator.undo()
        XCTAssertEqual(coordinator.project.motionBlur, .low)
        coordinator.undo()
        XCTAssertEqual(coordinator.project.motionBlur, .off)
        XCTAssertFalse(coordinator.canUndo)
        coordinator.redo()
        coordinator.redo()
        XCTAssertEqual(coordinator.project.motionBlur, .high)
    }

    func testHistoryIsUnavailableWhileExporting() {
        let coordinator = makeCoordinator()
        coordinator.addCut(at: 5)
        coordinator.addCut(at: 10)
        coordinator.undo()
        let project = coordinator.project

        coordinator.isExporting = true
        XCTAssertFalse(coordinator.canUndo)
        XCTAssertFalse(coordinator.canRedo)
        coordinator.undo()
        coordinator.redo()
        XCTAssertEqual(coordinator.project, project)

        coordinator.isExporting = false
        XCTAssertTrue(coordinator.canUndo)
        XCTAssertTrue(coordinator.canRedo)
    }

    func testWindowShortcuts() throws {
        let coordinator = makeCoordinator()
        let window = RecordingEditorWindow(coordinator: coordinator)
        coordinator.addCut(at: 5)
        let edited = coordinator.project

        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent("z", .command)))
        XCTAssertTrue(coordinator.project.trimRegions.isEmpty)
        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent("Z", [.command, .shift])))
        XCTAssertEqual(coordinator.project, edited)
    }

    func testSourceAudioTracksLoadWithoutAnUndoStepAndDriveThePlayer() async throws {
        let source = try await makeTwoTrackAudio()
        defer { try? FileManager.default.removeItem(at: source) }
        let coordinator = makeCoordinator(source: source, audioTracks: [])
        coordinator.addCut(at: 5)

        for _ in 0..<500 where coordinator.project.audioTracks.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(coordinator.project.audioTracks.map(\.label), ["System Audio", "Microphone"])
        XCTAssertNil(coordinator.playerItem.audioMix)

        coordinator.setAudioTrackMuted(id: 1, isMuted: true)
        XCTAssertEqual(try playerVolumes(coordinator), [1, 0])
        coordinator.undo()
        XCTAssertNil(coordinator.playerItem.audioMix)

        // The cut predates the tracks; undoing it must not drop them.
        coordinator.undo()
        XCTAssertFalse(coordinator.canUndo)
        XCTAssertEqual(coordinator.project.audioTracks.count, 2)
    }

    func testFallbackAudioLabels() {
        XCTAssertEqual(EditorCoordinator.fallbackAudioLabel(index: 0, count: 1), "Audio")
        XCTAssertEqual(EditorCoordinator.fallbackAudioLabel(index: 1, count: 2), "Microphone")
        XCTAssertEqual(EditorCoordinator.fallbackAudioLabel(index: 2, count: 3), "Audio Track 3")
    }

    func testUndoAfterAsyncOrientationLoadPreservesCorrectedVideoDimensions() async throws {
        // 160x120 coded track rotated 90° -> oriented display size 120x160.
        let rotatedTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 120, ty: 0)
        let source = try await makeRotatedVideo(width: 160, height: 120, transform: rotatedTransform)
        defer { try? FileManager.default.removeItem(at: source) }

        let coordinator = EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: source,
                showsCursor: false,
                videoDuration: 1,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                backgroundStyle: BackgroundStyle(enabled: true, padding: 12)
            ),
            outputFormat: .mp4
        )
        defer { coordinator.closeEditor() }

        // Perform an edit immediately BEFORE async orientation resolution completes.
        coordinator.mutateProject { $0.backgroundStyle.padding = 44 }

        // Wait for startTimelineMediaLoad to resolve preferredTransform and update dimensions.
        for _ in 0..<500 where coordinator.project.videoSize != CGSize(width: 120, height: 160) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(coordinator.project.videoSize, CGSize(width: 120, height: 160))
        XCTAssertEqual(coordinator.project.recordingAreaSize, CGSize(width: 120, height: 160))

        // Undoing the pre-orientation edit must restore padding=12 while keeping 120x160 dimensions.
        coordinator.undo()
        XCTAssertEqual(coordinator.project.backgroundStyle.padding, 12)
        XCTAssertEqual(coordinator.project.videoSize, CGSize(width: 120, height: 160))
        XCTAssertEqual(coordinator.project.recordingAreaSize, CGSize(width: 120, height: 160))

        // Redoing must likewise preserve the oriented dimensions.
        coordinator.redo()
        XCTAssertEqual(coordinator.project.backgroundStyle.padding, 44)
        XCTAssertEqual(coordinator.project.videoSize, CGSize(width: 120, height: 160))
        XCTAssertEqual(coordinator.project.recordingAreaSize, CGSize(width: 120, height: 160))
    }

    func testEditorCoordinatorSlicesIsolateObservationsAcrossAllSixDomainsAndUndoRedo() {
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/nonexistent.mov"),
            videoDuration: 120,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 1920, height: 1080),
            backgroundStyle: BackgroundStyle(enabled: true, padding: 16),
            subtitleCues: [
                SubtitleCue(startTime: 0, endTime: 2, primaryText: "Initial cue", secondaryText: "初始")
            ],
            audioTracks: [
                AudioTrackMix(id: 0, label: "System Audio"),
                AudioTrackMix(id: 1, label: "Microphone"),
            ]
        )

        struct Counts: Sendable {
            var canvas = 0
            var rootBackgroundEnabled = 0
            var timeline = 0
            var audio = 0
            var caption = 0
            var playback = 0
            var cursor = 0
            var total: Int { canvas + timeline + audio + caption + playback + cursor }
        }

        func observeAll(
            on coordinator: EditorCoordinator,
            into counter: OSAllocatedUnfairLock<Counts>,
            mutate: () -> Void
        ) {
            withObservationTracking { _ = coordinator.canvasSlice.backgroundStyle.padding } onChange: {
                counter.withLock { $0.canvas += 1 }
            }
            withObservationTracking { _ = coordinator.canvasSlice.backgroundEnabled } onChange: {
                counter.withLock { $0.rootBackgroundEnabled += 1 }
            }
            withObservationTracking {
                _ = coordinator.timelineSlice.markers.count + coordinator.timelineSlice.trimRegions.count
            } onChange: {
                counter.withLock { $0.timeline += 1 }
            }
            withObservationTracking { _ = coordinator.audioSlice.audioMix.systemVolume } onChange: {
                counter.withLock { $0.audio += 1 }
            }
            withObservationTracking { _ = coordinator.captionSlice.subtitleCues.first?.primaryText } onChange: {
                counter.withLock { $0.caption += 1 }
            }
            withObservationTracking {
                _ = coordinator.playbackSlice.duration + coordinator.playbackSlice.currentTime
            } onChange: {
                counter.withLock { $0.playback += 1 }
            }
            withObservationTracking { _ = coordinator.cursorSlice.cursorScale } onChange: {
                counter.withLock { $0.cursor += 1 }
            }
            mutate()
        }

        let ticks = 10

        // 1. Canvas padding drag: only canvasSlice invalidates; root backgroundEnabled + 5 other slices stay silent.
        do {
            let coordinator = EditorCoordinator(project: project, outputFormat: .mp4)
            defer { coordinator.closeEditor() }
            let counter = OSAllocatedUnfairLock(initialState: Counts())
            for step in 1...ticks {
                observeAll(on: coordinator, into: counter) {
                    coordinator.project.backgroundStyle.padding = Double(20 + step)
                }
            }
            let c = counter.withLock { $0 }
            XCTAssertEqual(c.canvas, ticks)
            XCTAssertEqual(c.rootBackgroundEnabled, 0)
            XCTAssertEqual(c.total, ticks)
        }

        // 2. Timeline marker edits: only timelineSlice invalidates.
        do {
            let coordinator = EditorCoordinator(project: project, outputFormat: .mp4)
            defer { coordinator.closeEditor() }
            let counter = OSAllocatedUnfairLock(initialState: Counts())
            for step in 1...ticks {
                observeAll(on: coordinator, into: counter) {
                    coordinator.project.markers.append(RecordingMarker(time: Double(step), label: "M\(step)"))
                }
            }
            let c = counter.withLock { $0 }
            XCTAssertEqual(c.timeline, ticks)
            XCTAssertEqual(c.total, ticks)
        }

        // 3. Audio volume edits: only audioSlice invalidates.
        do {
            let coordinator = EditorCoordinator(project: project, outputFormat: .mp4)
            defer { coordinator.closeEditor() }
            let counter = OSAllocatedUnfairLock(initialState: Counts())
            for step in 1...ticks {
                observeAll(on: coordinator, into: counter) {
                    coordinator.project.audioMix.systemVolume = Double(step) / Double(ticks)
                }
            }
            let c = counter.withLock { $0 }
            XCTAssertEqual(c.audio, ticks)
            XCTAssertEqual(c.total, ticks)
        }

        // 4. Caption / subtitle edits: only captionSlice invalidates.
        do {
            let coordinator = EditorCoordinator(project: project, outputFormat: .mp4)
            defer { coordinator.closeEditor() }
            let counter = OSAllocatedUnfairLock(initialState: Counts())
            for step in 1...ticks {
                observeAll(on: coordinator, into: counter) {
                    coordinator.project.subtitleCues[0].primaryText = "Line \(step)"
                }
            }
            let c = counter.withLock { $0 }
            XCTAssertEqual(c.caption, ticks)
            XCTAssertEqual(c.total, ticks)
        }

        // 5. Playback scrub: only playbackSlice invalidates.
        do {
            let coordinator = EditorCoordinator(project: project, outputFormat: .mp4)
            defer { coordinator.closeEditor() }
            let counter = OSAllocatedUnfairLock(initialState: Counts())
            for step in 1...ticks {
                observeAll(on: coordinator, into: counter) {
                    coordinator.playbackSlice.currentTime = Double(step) * 0.5
                }
            }
            let c = counter.withLock { $0 }
            XCTAssertEqual(c.playback, ticks)
            XCTAssertEqual(c.total, ticks)
        }

        // 6. Cursor scale edits: only cursorSlice invalidates.
        do {
            let coordinator = EditorCoordinator(project: project, outputFormat: .mp4)
            defer { coordinator.closeEditor() }
            let counter = OSAllocatedUnfairLock(initialState: Counts())
            for step in 1...ticks {
                observeAll(on: coordinator, into: counter) {
                    coordinator.project.cursorScale = 1.0 + Double(step) * 0.05
                }
            }
            let c = counter.withLock { $0 }
            XCTAssertEqual(c.cursor, ticks)
            XCTAssertEqual(c.total, ticks)
        }

        // 7. Undo & Redo of a canvas edit invalidates ONLY canvasSlice (zero cross-domain leaks).
        do {
            let coordinator = EditorCoordinator(project: project, outputFormat: .mp4)
            defer { coordinator.closeEditor() }
            coordinator.mutateProject { $0.backgroundStyle.padding = 77 }

            let undoCounter = OSAllocatedUnfairLock(initialState: Counts())
            observeAll(on: coordinator, into: undoCounter) {
                coordinator.undo()
            }
            let u = undoCounter.withLock { $0 }
            XCTAssertEqual(u.canvas, 1)
            XCTAssertEqual(u.rootBackgroundEnabled, 0)
            XCTAssertEqual(u.total, 1)

            let redoCounter = OSAllocatedUnfairLock(initialState: Counts())
            observeAll(on: coordinator, into: redoCounter) {
                coordinator.redo()
            }
            let r = redoCounter.withLock { $0 }
            XCTAssertEqual(r.canvas, 1)
            XCTAssertEqual(r.rootBackgroundEnabled, 0)
            XCTAssertEqual(r.total, 1)
        }
    }

    // MARK: - Helpers

    private func makeRotatedVideo(
        width: Int,
        height: Int,
        transform: CGAffineTransform
    ) async throws -> URL {
        let movie = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-undo-rot-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: movie, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
        let buffer = try XCTUnwrap(pb)
        for frame in 0..<4 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return movie
    }

    func testTimelineDragUndoGroupCommitsCleanlyBeforeSubsequentEdit() throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        coordinator.addZoomSegment(at: 5)
        let id = try XCTUnwrap(coordinator.selectedEffectSegmentID)

        // Simulate a timeline drag using `.timelineDrag` owner without leaking an open gesture transaction.
        coordinator.beginUndoGroup(owner: .timelineDrag)
        for start in stride(from: 6.0, through: 15.0, by: 3.0) {
            coordinator.moveEffectSegment(id: id, to: start)
        }
        coordinator.commitUndoGroup(owner: .timelineDrag)

        // A subsequent discrete edit must be its own undo step rather than merging into the drag.
        coordinator.setZoomLevel(id: id, level: 2.5)
        XCTAssertEqual(coordinator.project.effectSegments.first?.startTime, 15)
        if case .zoom(let payload) = coordinator.project.effectSegments.first?.payload {
            XCTAssertEqual(payload.zoomLevel, 2.5)
        } else {
            XCTFail("Expected zoom segment")
        }

        // First undo reverts only the zoom level change, leaving the dragged position intact.
        coordinator.undo()
        XCTAssertEqual(coordinator.project.effectSegments.first?.startTime, 15)
        if case .zoom(let payload) = coordinator.project.effectSegments.first?.payload {
            XCTAssertEqual(payload.zoomLevel, 1.5)
        } else {
            XCTFail("Expected zoom segment")
        }

        // Second undo reverts the entire timeline drag in a single step back to 5s.
        coordinator.undo()
        XCTAssertEqual(coordinator.project.effectSegments.first?.startTime, 5)
    }

    func testStaleExportCallbacksAreIgnoredAfterReplacementOrCancellation() async {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        var handledCount = 0
        var targetCount = 0
        var waitingContinuation: CheckedContinuation<Void, Never>?
        let onHandled: @MainActor () -> Void = {
            handledCount += 1
            if let continuation = waitingContinuation, handledCount >= targetCount {
                waitingContinuation = nil
                continuation.resume()
            }
        }

        func waitForTotalCallbacks(_ expectedTotal: Int) async {
            if handledCount >= expectedTotal { return }
            targetCount = expectedTotal
            await withCheckedContinuation { continuation in
                if handledCount >= expectedTotal {
                    continuation.resume()
                } else {
                    waitingContinuation = continuation
                }
            }
        }

        let sessionA = coordinator.beginExportCallbackSession()
        let callbacksA = coordinator.makeExportCallbacks(sessionToken: sessionA, onCallbackHandled: onHandled)

        callbacksA.progress(0.4)
        callbacksA.status(ExportStatus(stage: .encoding, fractionCompleted: 0.45))
        await waitForTotalCallbacks(2)
        XCTAssertEqual(coordinator.exportProgress, 0.45, accuracy: 1e-6)
        XCTAssertEqual(coordinator.exportStatusMessage, ExportStage.encoding.userDescription)

        // Start replacement export session B; stale callbacks from A must be ignored.
        let sessionB = coordinator.beginExportCallbackSession()
        let callbacksB = coordinator.makeExportCallbacks(sessionToken: sessionB, onCallbackHandled: onHandled)
        callbacksB.progress(0.1)
        callbacksB.status(ExportStatus(stage: .preparing, fractionCompleted: 0.1))
        callbacksA.progress(0.95)
        callbacksA.status(ExportStatus(stage: .finalizing, fractionCompleted: 0.99))
        await waitForTotalCallbacks(6)

        XCTAssertEqual(coordinator.exportProgress, 0.1, accuracy: 1e-6)
        XCTAssertEqual(coordinator.exportStatusMessage, ExportStage.preparing.userDescription)

        // Cancelling invalidates session B as well.
        coordinator.cancelExport()
        callbacksB.progress(0.8)
        callbacksB.status(ExportStatus(stage: .finalizing, fractionCompleted: 0.9))
        await waitForTotalCallbacks(8)

        XCTAssertEqual(coordinator.exportProgress, 0.1, accuracy: 1e-6)
        XCTAssertEqual(coordinator.exportStatusMessage, ExportStage.preparing.userDescription)
    }

    func testMovedSegmentRangeClampsMalformedReversedRangesAtBothBoundaries() throws {
        // Malformed reversed range (start > end) at the lower boundary (newStart < 0).
        let atStart = try XCTUnwrap(
            EditorCoordinator.movedSegmentRange(
                start: 10,
                end: 4,
                to: -5,
                bounds: (lower: 0, upper: 60)
            )
        )
        XCTAssertEqual(atStart.start, 0, accuracy: 1e-9)
        XCTAssertEqual(atStart.end, 0, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(atStart.end, atStart.start)

        // Malformed reversed range at the upper boundary (newStart > upper).
        let atEnd = try XCTUnwrap(
            EditorCoordinator.movedSegmentRange(
                start: 10,
                end: 4,
                to: 75,
                bounds: (lower: 0, upper: 60)
            )
        )
        XCTAssertEqual(atEnd.start, 60, accuracy: 1e-9)
        XCTAssertEqual(atEnd.end, 60, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(atEnd.end, atEnd.start)
    }

    private func playerVolumes(_ coordinator: EditorCoordinator) throws -> [Float] {
        try XCTUnwrap(coordinator.playerItem.audioMix).inputParameters.map { parameters in
            var start: Float = -1, end: Float = -1
            var range = CMTimeRange.zero
            _ = parameters.getVolumeRamp(for: .zero, startVolume: &start, endVolume: &end, timeRange: &range)
            return start
        }
    }

    private func keyEvent(_ characters: String, _ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: 6
        ))
    }

    /// A movie with two untitled, silent audio tracks.
    private func makeTwoTrackAudio() async throws -> URL {
        let folder = FileManager.default.temporaryDirectory
        let wav = folder.appendingPathComponent("capso-undo-\(UUID().uuidString).wav")
        let movie = folder.appendingPathComponent("capso-undo-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: wav) }

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        do {
            let file = try AVAudioFile(forWriting: wav, settings: format.settings)
            try file.write(from: buffer)
        }

        let asset = AVURLAsset(url: wav)
        let loadedTracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(loadedTracks.first)
        let range = try await track.load(.timeRange)
        let composition = AVMutableComposition()
        for _ in 0..<2 {
            let copy = try XCTUnwrap(composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
            ))
            try copy.insertTimeRange(range, of: track, at: .zero)
        }
        let session = try XCTUnwrap(AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetPassthrough
        ))
        try await session.export(to: movie, as: .mov)
        return movie
    }
}
