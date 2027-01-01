import AppKit
import AVFoundation
import EditorKit
import XCTest
@testable import Capso

@MainActor
final class EditorSpeedSegmentTests: XCTestCase {
    private var dir: URL!
    private var video: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-speed-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        video = dir.appendingPathComponent("rec.mov")
        try Data("video".utf8).write(to: video)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeCoordinator(
        duration: TimeInterval = 60, camera: URL? = nil, target: EditorCoordinator.ProjectPersistenceTarget? = nil
    ) -> EditorCoordinator {
        EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                cameraVideoURL: camera,
                showsCursor: false,
                videoDuration: duration,
                videoSize: CGSize(width: 320, height: 240),
                recordingAreaSize: CGSize(width: 320, height: 240),
                backgroundStyle: BackgroundStyle(enabled: false),
                audioTracks: [AudioTrackMix(id: 0, label: "Audio", volume: 0.5)]
            ),
            outputFormat: .mp4,
            persistenceTarget: target
        )
    }

    private func speeds(_ coordinator: EditorCoordinator) -> [[TimeInterval]] {
        coordinator.project.effectSegments.speedSegments.map { [$0.startTime, $0.endTime] }
    }

    // MARK: - Undo

    func testEveryEditIsItsOwnUndoStep() throws {
        let coordinator = makeCoordinator()
        var states = [coordinator.project]
        coordinator.addSpeedSegment(at: 5)
        states.append(coordinator.project)
        let id = try XCTUnwrap(coordinator.selectedEffectSegmentID)
        XCTAssertEqual(coordinator.selectedEffectSegment?.payload, .speed(SpeedEffectPayload(rate: 2)))
        XCTAssertEqual(speeds(coordinator), [[5, 8]])

        coordinator.updateSpeedRate(id: id, rate: 0.5)
        states.append(coordinator.project)
        XCTAssertEqual(coordinator.project.effectiveDuration, 63)
        coordinator.updateSpeedMuteAudio(id: id, muteAudio: true)
        states.append(coordinator.project)
        XCTAssertEqual(
            coordinator.selectedEffectSegment?.payload, .speed(SpeedEffectPayload(rate: 0.5, muteAudio: true))
        )
        coordinator.removeEffectSegment(id: id)
        states.append(coordinator.project)
        XCTAssertNil(coordinator.selectedEffectSegmentID)

        for state in states.dropLast().reversed() {
            coordinator.undo()
            XCTAssertEqual(coordinator.project, state)
        }
        XCTAssertFalse(coordinator.canUndo)
        for state in states.dropFirst() {
            coordinator.redo()
            XCTAssertEqual(coordinator.project, state)
        }
        XCTAssertFalse(coordinator.canRedo)
    }

    func testRatesAreClamped() throws {
        let coordinator = makeCoordinator()
        coordinator.addSpeedSegment(at: 5)
        let id = try XCTUnwrap(coordinator.selectedEffectSegmentID)
        coordinator.updateSpeedRate(id: id, rate: 100)
        XCTAssertEqual(coordinator.selectedEffectSegment?.payload, .speed(SpeedEffectPayload(rate: 8)))
    }

    func testDeleteKeyRemovesTheSelection() throws {
        let coordinator = makeCoordinator()
        let window = RecordingEditorWindow(coordinator: coordinator)
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51
        ))
        coordinator.addSpeedSegment(at: 5)
        XCTAssertTrue(window.performKeyEquivalent(with: key))
        XCTAssertTrue(coordinator.project.effectSegments.isEmpty)
        coordinator.undo()
        XCTAssertFalse(window.performKeyEquivalent(with: key))
        XCTAssertEqual(coordinator.project.effectSegments.count, 1)
    }

    // MARK: - Overlaps

    func testNewSegmentsUseFreeSpace() {
        let coordinator = makeCoordinator(duration: 12)
        coordinator.addSpeedSegment(at: 4)
        coordinator.addSpeedSegment(at: 2)
        XCTAssertEqual(speeds(coordinator), [[2, 4], [4, 7]])
        // Inside a segment, and too close to the next one to fit.
        coordinator.addSpeedSegment(at: 3)
        XCTAssertEqual(speeds(coordinator), [[2, 4], [4, 7], [7, 10]])
        coordinator.addSpeedSegment(at: 1.8)
        XCTAssertEqual(speeds(coordinator), [[2, 4], [4, 7], [7, 10], [10, 12]])

        let full = coordinator.project
        coordinator.addSpeedSegment(at: 5)
        coordinator.addSpeedSegment(at: 11.9)
        XCTAssertEqual(coordinator.project, full)
        coordinator.addSpeedSegment(at: 0)
        XCTAssertEqual(speeds(coordinator).first, [0, 2])
    }

    func testDraggingStopsAtNeighbours() throws {
        let coordinator = makeCoordinator(duration: 30)
        for start in [2.0, 10, 20] { coordinator.addSpeedSegment(at: start) }
        let id = coordinator.project.effectSegments[1].id

        coordinator.moveEffectSegment(id: id, to: 0)
        XCTAssertEqual(speeds(coordinator), [[2, 5], [5, 8], [20, 23]])
        coordinator.moveEffectSegment(id: id, to: 29)
        XCTAssertEqual(speeds(coordinator), [[2, 5], [17, 20], [20, 23]])
        coordinator.resizeEffectSegment(id: id, newStart: 1)
        XCTAssertEqual(speeds(coordinator), [[2, 5], [5, 20], [20, 23]])
        coordinator.resizeEffectSegment(id: id, newEnd: 6)
        coordinator.resizeEffectSegment(id: id, newEnd: 40)
        XCTAssertEqual(speeds(coordinator), [[2, 5], [5, 20], [20, 23]])

        // Other effects may overlap them, and each other.
        coordinator.addZoomSegment(at: 5)
        coordinator.moveEffectSegment(id: try XCTUnwrap(coordinator.selectedEffectSegmentID), to: 1)
        XCTAssertEqual(coordinator.selectedEffectSegment?.startTime, 1)
    }

    // MARK: - Time display

    func testCurrentTimeFollowsTheSpeeds() throws {
        let coordinator = makeCoordinator(duration: 10)
        coordinator.addSpeedSegment(at: 2)
        coordinator.resizeEffectSegment(id: try XCTUnwrap(coordinator.selectedEffectSegmentID), newEnd: 6)
        coordinator.mutateProject { $0.trimRegions = [TrimRegion(startTime: 0, endTime: 1)] }
        for (time, expected) in [(1.0, 0.0), (2, 1), (4, 2), (6, 3), (10, 7)] {
            coordinator.seek(to: time)
            XCTAssertEqual(coordinator.effectiveCurrentTime, expected, accuracy: 1e-9)
        }
        XCTAssertEqual(coordinator.project.effectiveDuration, 7)
    }

    // MARK: - Persistence

    func testSpeedIsSavedToHistoryAndBundles() throws {
        let manifestURL = dir.appendingPathComponent("entry/project.json")
        let coordinator = makeCoordinator(target: .historyManifest(manifestURL))
        coordinator.addSpeedSegment(at: 5)
        let id = try XCTUnwrap(coordinator.selectedEffectSegmentID)
        coordinator.updateSpeedRate(id: id, rate: 1.25)
        coordinator.updateSpeedMuteAudio(id: id, muteAudio: true)
        XCTAssertTrue(coordinator.flushPendingProjectSave())
        let restored = try CapsoProjectBundle.loadManifest(
            from: manifestURL, rebindingVideoURL: video, cursorTelemetryURL: nil
        )
        XCTAssertEqual(restored.project.effectSegments, coordinator.project.effectSegments)

        let bundle = dir.appendingPathComponent("Speed.capso")
        try coordinator.saveProjectBundle(to: bundle)
        let saved = try CapsoProjectBundle.loadBundle(at: bundle).project
        XCTAssertEqual(saved.effectSegments, coordinator.project.effectSegments)
        XCTAssertEqual(saved.effectiveDuration, coordinator.project.effectiveDuration)
        XCTAssertTrue(saved.hasSpeedChanges)
    }

    // MARK: - Export and playback

    func testSpeedAloneChangesTheExport() async throws {
        try await writeMovie(to: video)
        let coordinator = makeCoordinator(duration: 3)
        coordinator.addSpeedSegment(at: 0)
        XCTAssertTrue(coordinator.project.hasSpeedChanges)
        XCTAssertTrue(coordinator.hasCompositingEffects)
        coordinator.updateSpeedLabel(id: try XCTUnwrap(coordinator.selectedEffectSegmentID), show: false)
        XCTAssertFalse(coordinator.hasCompositingEffects)
        let exported = try await coordinator.exportVideo(
            format: .mp4, quality: .maximum, destination: dir.appendingPathComponent("out.mp4")
        )
        let duration = try await AVURLAsset(url: exported).load(.duration).seconds
        XCTAssertEqual(duration, 1.5, accuracy: 0.1)
    }

    func testExportShowsLabelOnlyInsideSpeedSegment() async throws {
        try await writeMovie(to: video)
        let coordinator = makeCoordinator(duration: 3)
        defer { coordinator.closeEditor() }
        coordinator.addSpeedSegment(at: 0.5)
        let id = try XCTUnwrap(coordinator.selectedEffectSegmentID)
        coordinator.resizeEffectSegment(id: id, newEnd: 2.5)
        coordinator.updateSpeedLabel(id: id, show: false)
        XCTAssertFalse(coordinator.hasCompositingEffects)
        coordinator.undo()
        XCTAssertTrue(coordinator.hasCompositingEffects)
        let exported = try await coordinator.exportVideo(
            format: .mp4, quality: .maximum, destination: dir.appendingPathComponent("labeled.mp4")
        )
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: exported))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for (tick, visible) in [(1, false), (4, true), (7, false)] {
            let frame = try await generator.image(at: CMTime(value: Int64(tick), timescale: 4)).image
            let data = try XCTUnwrap(NSBitmapImageRep(cgImage: frame).colorAt(x: 306, y: 20))
            let rgb = try XCTUnwrap(data.usingColorSpace(.deviceRGB))
            XCTAssertEqual(rgb.redComponent < 0.35, visible, "tick \(tick): \(rgb)")
        }
    }

    func testPlaybackChangesSpeedAndMutes() async throws {
        try await writeMovie(to: video)
        let camera = dir.appendingPathComponent("face.mov")
        try FileManager.default.copyItem(at: video, to: camera)
        let coordinator = makeCoordinator(duration: 3, camera: camera)
        let cameraPlayer = try XCTUnwrap(coordinator.cameraPlayer)
        XCTAssertEqual(coordinator.playerItem.audioTimePitchAlgorithm, .spectral)
        coordinator.addSpeedSegment(at: 0.5)
        let id = try XCTUnwrap(coordinator.selectedEffectSegmentID)
        coordinator.resizeEffectSegment(id: id, newEnd: 2.3)
        coordinator.updateSpeedRate(id: id, rate: 4)
        coordinator.updateSpeedMuteAudio(id: id, muteAudio: true)
        try await waitUntil {
            coordinator.playerItem.status == .readyToPlay && cameraPlayer.currentItem?.status == .readyToPlay
        }

        let player = coordinator.player
        coordinator.play()
        try await waitUntil { player.rate == 1 && cameraPlayer.rate == 1 && !player.isMuted }
        try await waitUntil { player.rate == 4 && cameraPlayer.rate == 4 && player.isMuted }
        XCTAssertTrue((0.5...2.35).contains(coordinator.currentTime), "\(coordinator.currentTime)")
        try await waitUntil { player.rate == 1 && cameraPlayer.rate == 1 && !player.isMuted }
        XCTAssertGreaterThanOrEqual(coordinator.currentTime, 2.3)
        XCTAssertEqual(coordinator.project.audioTracks.first?.volume, 0.5)
        coordinator.pause()
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(cameraPlayer.rate, 0)

        // Starting inside the segment begins at its speed.
        coordinator.seek(to: 1)
        coordinator.play()
        try await waitUntil { coordinator.isPlaying }
        XCTAssertEqual(player.rate, 4)
        XCTAssertTrue(player.isMuted)
        coordinator.pause()
    }

    // MARK: - Helpers

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out")
    }

    /// Three seconds of grey.
    private func writeMovie(to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)), 0x80, CVPixelBufferGetDataSize(frame))
        CVPixelBufferUnlockBaseAddress(frame, [])
        for index in 0..<90 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            XCTAssertTrue(adaptor.append(frame, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}
