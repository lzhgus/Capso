import AVFoundation
import EditorKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class EditorCameraTrackTests: XCTestCase {
    private var dir: URL!
    private var video: URL!
    private var camera: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-camera-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        video = dir.appendingPathComponent("rec.mov")
        camera = dir.appendingPathComponent("face.mov")
        try Data("video".utf8).write(to: video)
        try Data("camera".utf8).write(to: camera)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeCoordinator(
        hasCamera: Bool = true, target: EditorCoordinator.ProjectPersistenceTarget? = nil
    ) -> EditorCoordinator {
        EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                cameraVideoURL: hasCamera ? camera : nil,
                showsCursor: false,
                videoDuration: 1,
                videoSize: CGSize(width: 320, height: 240),
                recordingAreaSize: CGSize(width: 320, height: 240),
                backgroundStyle: BackgroundStyle(enabled: false)
            ),
            outputFormat: .mp4,
            persistenceTarget: target
        )
    }

    // MARK: - Undo

    func testSliderDragIsOneStepAndSwitchesAreOneEach() {
        let coordinator = makeCoordinator()
        let original = coordinator.project

        coordinator.beginEditTransaction()
        for size in stride(from: 0.22, through: 0.36, by: 0.01) {
            coordinator.updateProject { $0.cameraOverlay.sizeFraction = size }
        }
        coordinator.endEditTransaction()
        let resized = coordinator.project
        XCTAssertNotEqual(resized, original)

        coordinator.mutateProject { $0.cameraOverlay.mirrored.toggle() }
        coordinator.mutateProject { $0.cameraOverlay.position = .topLeft }
        let moved = coordinator.project

        coordinator.undo()
        XCTAssertEqual(coordinator.project.cameraOverlay.position, .bottomRight)
        coordinator.undo()
        XCTAssertEqual(coordinator.project, resized)
        coordinator.undo()
        XCTAssertEqual(coordinator.project, original)
        XCTAssertFalse(coordinator.canUndo)

        for _ in 0..<3 { coordinator.redo() }
        XCTAssertEqual(coordinator.project, moved)
        XCTAssertFalse(coordinator.canRedo)
    }

    // MARK: - Export path

    func testOnlyAVisibleCameraNeedsCompositing() {
        let coordinator = makeCoordinator()
        XCTAssertNotNil(coordinator.cameraPlayer)
        XCTAssertEqual(coordinator.cameraPlayer?.isMuted, true)
        XCTAssertTrue(coordinator.hasCompositingEffects)
        coordinator.mutateProject { $0.cameraOverlay.enabled = false }
        XCTAssertFalse(coordinator.hasCompositingEffects)

        let withoutCamera = makeCoordinator(hasCamera: false)
        XCTAssertTrue(withoutCamera.project.cameraOverlay.enabled)
        XCTAssertNil(withoutCamera.cameraPlayer)
        XCTAssertFalse(withoutCamera.hasCompositingEffects)
    }

    func testExportIncludesTheCameraWhenNothingElseNeedsCompositing() async throws {
        try await writeMovie(to: video, color: (0, 255, 0))
        try await writeMovie(to: camera, color: (255, 0, 0))
        let coordinator = makeCoordinator()
        coordinator.mutateProject {
            $0.cameraOverlay = CameraOverlayStyle(shape: .square, sizeFraction: 0.4, shadowEnabled: false)
        }

        for isVisible in [true, false] {
            coordinator.mutateProject { $0.cameraOverlay.enabled = isVisible }
            let exported = try await coordinator.exportVideo(
                format: .mp4, quality: .maximum, destination: dir.appendingPathComponent("\(isVisible).mp4")
            )
            let pixel = try await color(of: exported, x: 250, y: 160)
            XCTAssertGreaterThan(pixel[isVisible ? 0 : 1], 190, "\(pixel)")
            XCTAssertLessThan(pixel[isVisible ? 1 : 0], 80, "\(pixel)")
        }
    }

    // MARK: - Playback

    func testCameraFollowsThePlayhead() async throws {
        try await writeMovie(to: video, color: (0, 255, 0))
        try await writeMovie(to: camera, color: (255, 0, 0))
        let coordinator = makeCoordinator()
        let cameraPlayer = try XCTUnwrap(coordinator.cameraPlayer)
        try await waitUntil { cameraPlayer.currentItem?.status == .readyToPlay }

        coordinator.seek(to: 0.5)
        try await waitUntil { abs(cameraPlayer.currentTime().seconds - 0.5) < 0.01 }
        coordinator.play()
        try await waitUntil { cameraPlayer.rate > 0 && coordinator.player.rate > 0 }
        coordinator.pause()
        XCTAssertEqual(cameraPlayer.rate, 0)
    }

    func testCameraFollowsEditedAndSourcePlaybackAcrossJoins() async throws {
        if #available(macOS 26, *) { try await checkCamera(forceSource: false) }
        try await checkCamera(forceSource: true)
    }

    private func checkCamera(forceSource: Bool) async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 5)
        let face = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 4)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: face)
        }
        let size = CGSize(width: 160, height: 120)
        let editor = EditorCoordinator(project: RecordingProject(
            sourceVideoURL: source, cameraVideoURL: face, videoDuration: 5, videoSize: size,
            recordingAreaSize: size, trimRegions: [.init(startTime: 1.5, endTime: 2),
                                                   .init(startTime: 2.4, endTime: 3)]
        ), outputFormat: .mp4, forceSourcePlayback: forceSource)
        defer { editor.closeEditor() }
        let camera = try XCTUnwrap(editor.cameraPlayer)
        let original = try XCTUnwrap(camera.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        original.add(output)
        editor.play()
        try await waitUntil { editor.isPlaying && editor.currentTime > 1 }
        // Check the two clocks together after both joins, while the shorter
        // camera is still running. A source seek can take several callbacks.
        func waitForSyncAfterJoins() async throws {
            try await waitUntil {
                editor.currentTime > 3.2 && camera.rate > 0 && editor.player.rate > 0
                    && abs(camera.currentTime().seconds - editor.player.currentTime().seconds) <= 0.08
            }
        }
        if forceSource {
            try await waitForSyncAfterJoins()
            XCTAssertTrue(editor.playerItem.asset is AVURLAsset)
            XCTAssertTrue(camera.currentItem === original)
            XCTAssertTrue(camera.isMuted)
            XCTAssertTrue(original.outputs.contains(output))
            try await waitUntil { editor.currentTime > 4.3 && camera.rate == 0 }
            XCTAssertEqual(camera.rate, 0)
            XCTAssertEqual(camera.currentTime().seconds, 4, accuracy: 0.05)
            editor.pause()
            return
        }
        let item = try XCTUnwrap(camera.currentItem as? EditedPlayback)
        XCTAssertTrue(item.outputs.contains(output))
        XCTAssertTrue(camera.isMuted)
        XCTAssertEqual(item.kept, (editor.playerItem as? EditedPlayback)?.kept)
        XCTAssertEqual(item.timeline.totalDuration, 2.9, accuracy: 0.001)
        do {
            let observer = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemTimeJumped, object: item, queue: .main
            ) { _ in XCTFail("The composed camera should cross both joins without seeking") }
            defer { NotificationCenter.default.removeObserver(observer) }
            try await waitForSyncAfterJoins()
        }
        try await waitUntil { editor.currentTime > 4.3 && camera.rate == 0 }
        XCTAssertEqual(camera.currentTime().seconds, 2.9, accuracy: 0.01)
        XCTAssertEqual(camera.rate, 0)
        editor.pause()
        XCTAssertTrue(camera.currentItem === original)
        XCTAssertTrue(original.outputs.contains(output))
        try await waitUntil { abs(camera.currentTime().seconds - 3.95) < 0.01 }
    }

    // MARK: - Persistence

    func testBundlesCarryTheCamera() throws {
        let manifestURL = dir.appendingPathComponent("entry/project.json")
        let coordinator = makeCoordinator(target: .historyManifest(manifestURL))
        coordinator.mutateProject { $0.cameraOverlay.shape = .circle }
        XCTAssertTrue(coordinator.flushPendingProjectSave())
        let restored = try CapsoProjectBundle.loadManifest(
            from: manifestURL, rebindingVideoURL: video, cursorTelemetryURL: nil, cameraVideoURL: camera
        )
        XCTAssertEqual(restored.project.cameraOverlay, coordinator.project.cameraOverlay)

        let first = dir.appendingPathComponent("First.capso")
        try coordinator.saveProjectBundle(to: first)
        // From here on, only the package's own copies may be needed.
        try FileManager.default.removeItem(at: video)
        try FileManager.default.removeItem(at: camera)
        coordinator.mutateProject { $0.cameraOverlay.position = .topLeft }
        XCTAssertTrue(coordinator.saveCurrentProjectInPlace())

        let reopened = EditorCoordinator(
            project: try CapsoProjectBundle.loadBundle(at: first).project,
            outputFormat: .mp4, persistenceTarget: .projectBundle(first)
        )
        XCTAssertEqual(reopened.project.cameraOverlay, coordinator.project.cameraOverlay)
        let second = dir.appendingPathComponent("Second.capso")
        try reopened.saveProjectBundle(to: second)

        for bundle in [first, second] {
            let saved = try CapsoProjectBundle.loadBundle(at: bundle)
            XCTAssertEqual(saved.project.cameraOverlay.position, .topLeft)
            let savedCamera = try XCTUnwrap(saved.project.cameraVideoURL)
            XCTAssertEqual(savedCamera.path, bundle.appendingPathComponent("camera.mov").path)
            XCTAssertEqual(try Data(contentsOf: savedCamera), Data("camera".utf8))
        }
    }

    // MARK: - Defaults

    func testOverlayStartsLikeTheFloatingCamera() {
        let expected: [(CameraShape, CameraOverlayShape)] = [
            (.circle, .circle), (.square, .square), (.landscape, .roundedRect), (.portrait, .roundedRect),
        ]
        for (shape, overlayShape) in expected {
            let style = CameraOverlayStyle(cameraShape: shape, mirrored: false, enabled: true)
            XCTAssertEqual(style, CameraOverlayStyle(shape: overlayShape, mirrored: false))
        }
        XCTAssertFalse(CameraOverlayStyle(cameraShape: .circle, mirrored: true, enabled: false).enabled)
    }

    // MARK: - Helpers

    private func waitUntil(
        file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for camera playback", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// One second of a solid colour.
    private func writeMovie(to url: URL, color: (r: UInt8, g: UInt8, b: UInt8)) async throws {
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
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame))
        memset_pattern4(base, [color.b, color.g, color.r, 255], CVPixelBufferGetDataSize(frame))
        CVPixelBufferUnlockBaseAddress(frame, [])

        for index in 0..<30 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            XCTAssertTrue(adaptor.append(frame, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    /// RGB at a point measured from the top left.
    private func color(of url: URL, x: CGFloat, y: CGFloat) async throws -> [Int] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        let image = try await generator.image(at: CMTime(value: 1, timescale: 2)).image
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(
            x: -x, y: y - CGFloat(image.height), width: CGFloat(image.width), height: CGFloat(image.height)
        ))
        return pixel.prefix(3).map(Int.init)
    }
}
