import AVFoundation
import EditorKit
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

    // MARK: - Helpers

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
