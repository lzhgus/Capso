import EditorKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class EditorProjectPersistenceTests: XCTestCase {
    private var dir: URL!
    private var video: URL!
    private var manifestURL: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-project-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        video = dir.appendingPathComponent("rec.mov")
        manifestURL = dir.appendingPathComponent("entry/project.json")
        try Data("video".utf8).write(to: video)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeCoordinator(
        target: EditorCoordinator.ProjectPersistenceTarget? = nil
    ) -> EditorCoordinator {
        EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                videoDuration: 60,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                audioTracks: [
                    AudioTrackMix(id: 0, label: "System Audio"),
                    AudioTrackMix(id: 1, label: "Microphone"),
                ],
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            outputFormat: .mp4,
            persistenceTarget: target
        )
    }

    private func makeHistoryCoordinator() -> EditorCoordinator {
        makeCoordinator(target: .historyManifest(manifestURL))
    }

    private func loadHistoryManifest() throws -> CapsoProjectManifest {
        try CapsoProjectBundle.loadManifest(
            from: manifestURL, rebindingVideoURL: video, cursorTelemetryURL: nil
        )
    }

    private func edit(_ coordinator: EditorCoordinator) {
        coordinator.addCut(at: 5)
        coordinator.addBlurEffect(at: 10)
        coordinator.mutateProject { $0.backgroundStyle.enabled = true }
        coordinator.setAudioTrackVolume(id: 0, volume: 0.3)
        coordinator.setAudioTrackMuted(id: 1, isMuted: true)
        coordinator.exportQuality = .web
        coordinator.videoCodec = .hevc
    }

    // MARK: - History

    func testFlushSavesEveryEditToHistory() throws {
        let coordinator = makeHistoryCoordinator()
        edit(coordinator)
        XCTAssertTrue(coordinator.flushPendingProjectSave())

        let loaded = try loadHistoryManifest()
        XCTAssertEqual(loaded.project, coordinator.project)
        XCTAssertEqual(loaded.exportQualityRawValue, "web")
        XCTAssertEqual(loaded.videoCodecRawValue, "hevc")
        XCTAssertEqual(loaded.outputFormat, "mp4")
    }

    func testOpeningWithoutEditingWritesNothing() {
        let coordinator = makeHistoryCoordinator()
        coordinator.flushPendingProjectSave()
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL.path))
    }

    func testEditsAndUndoAreSavedAutomatically() async throws {
        let coordinator = makeHistoryCoordinator()
        coordinator.addCut(at: 5)
        try await waitUntil { (try? self.loadHistoryManifest().project.trimRegions.count) == 1 }
        coordinator.undo()
        try await waitUntil { (try? self.loadHistoryManifest().project.trimRegions.count) == 0 }
        coordinator.exportQuality = .social
        try await waitUntil { (try? self.loadHistoryManifest().exportQualityRawValue) == "social" }
    }

    func testClosingTheWindowSavesTheLastEdit() throws {
        let coordinator = makeHistoryCoordinator()
        let window = RecordingEditorWindow(coordinator: coordinator)
        coordinator.addCut(at: 5)
        window.close()
        XCTAssertEqual(try loadHistoryManifest().project, coordinator.project)
    }

    func testMotionBlurIsSavedToHistoryAndBundles() throws {
        let coordinator = makeHistoryCoordinator()
        coordinator.mutateProject { $0.motionBlur = .medium }
        XCTAssertTrue(coordinator.flushPendingProjectSave())
        XCTAssertEqual(try loadHistoryManifest().project.motionBlur, .medium)

        let bundle = dir.appendingPathComponent("Blur.capso")
        try coordinator.saveProjectBundle(to: bundle)
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: bundle).project.motionBlur, .medium)

        coordinator.mutateProject { $0.motionBlur = .high }
        XCTAssertTrue(coordinator.saveCurrentProjectInPlace())
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: bundle).project.motionBlur, .high)
    }

    func testAspectRatioAndGradientAreSavedToHistoryAndBundles() throws {
        let coordinator = makeHistoryCoordinator()
        coordinator.mutateProject {
            $0.backgroundStyle.enabled = true
            $0.backgroundStyle.colorType = .gradient
            $0.backgroundStyle.aspectRatio = .portrait4x5
            $0.backgroundStyle.gradientFrom = BackgroundGradientPreset.forest.from
            $0.backgroundStyle.gradientTo = BackgroundGradientPreset.forest.to
            $0.backgroundStyle.gradientAngle = BackgroundGradientPreset.forest.angle
        }
        XCTAssertTrue(coordinator.flushPendingProjectSave())
        XCTAssertEqual(try loadHistoryManifest().project.backgroundStyle, coordinator.project.backgroundStyle)

        let bundle = dir.appendingPathComponent("Ratio.capso")
        try coordinator.saveProjectBundle(to: bundle)
        let loaded = try CapsoProjectBundle.loadBundle(at: bundle).project.backgroundStyle
        XCTAssertEqual(loaded.aspectRatio, .portrait4x5)
        XCTAssertTrue(BackgroundGradientPreset.forest.matches(loaded))
    }

    // MARK: - Project bundles

    func testCursorSizeIsSavedToHistoryAndBundles() throws {
        let coordinator = makeHistoryCoordinator()
        coordinator.mutateProject { $0.cursorScale = 1.8 }
        XCTAssertTrue(coordinator.flushPendingProjectSave())
        XCTAssertEqual(try loadHistoryManifest().project.cursorScale, 1.8)

        let bundle = dir.appendingPathComponent("Cursor.capso")
        try coordinator.saveProjectBundle(to: bundle)
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: bundle).project.cursorScale, 1.8)
    }

    func testSavingABundleRedirectsLaterEditsToIt() throws {
        let coordinator = makeHistoryCoordinator()
        let window = RecordingEditorWindow(coordinator: coordinator)
        XCTAssertFalse(coordinator.saveCurrentProjectInPlace())
        edit(coordinator)

        let bundle = dir.appendingPathComponent("Demo.capso")
        try coordinator.saveProjectBundle(to: bundle)
        XCTAssertEqual(coordinator.persistenceTarget, .projectBundle(bundle))
        XCTAssertEqual(coordinator.projectBundleURL, bundle)
        XCTAssertEqual(window.title, "Demo.capso")
        XCTAssertNotNil(coordinator.projectSaveStatusText)

        // Would fail if saving again had to copy the original video.
        try FileManager.default.removeItem(at: video)
        coordinator.addCut(at: 20)
        XCTAssertTrue(coordinator.saveCurrentProjectInPlace())

        let loaded = try CapsoProjectBundle.loadBundle(at: bundle)
        XCTAssertEqual(loaded.project.trimRegions, coordinator.project.trimRegions)
        XCTAssertEqual(loaded.project.trimRegions.count, 2)
        XCTAssertEqual(loaded.project.effectSegments, coordinator.project.effectSegments)
        XCTAssertEqual(loaded.mediaFileName, "media.mov")
        XCTAssertEqual(try loadHistoryManifest().project.trimRegions.count, 1)
    }

    func testReopenedBundleSavesInPlaceAndAsACopy() throws {
        let first = dir.appendingPathComponent("First.capso")
        try makeCoordinator().saveProjectBundle(to: first)
        let manifest = try CapsoProjectBundle.loadBundle(at: first)

        let coordinator = EditorCoordinator(
            project: manifest.project, outputFormat: .mp4, persistenceTarget: .projectBundle(first)
        )
        coordinator.addCut(at: 5)
        XCTAssertTrue(coordinator.flushPendingProjectSave())

        let second = dir.appendingPathComponent("Second.capso")
        try coordinator.saveProjectBundle(to: second)
        coordinator.addCut(at: 20)
        XCTAssertTrue(coordinator.flushPendingProjectSave())

        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: first).project.trimRegions.count, 1)
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: second).project.trimRegions.count, 2)
    }

    func testClosingReopenedProjectBundlePreservesBundleMedia() throws {
        let cursor = dir.appendingPathComponent("cursor.json")
        let camera = dir.appendingPathComponent("camera.mov")
        try Data("{\"recordingAreaWidth\":160,\"recordingAreaHeight\":120,\"events\":[]}".utf8).write(to: cursor)
        try Data("camera".utf8).write(to: camera)

        let sourceCoordinator = EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                cursorTelemetryURL: cursor,
                cameraVideoURL: camera,
                videoDuration: 10,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120)
            ),
            outputFormat: .mp4
        )
        let bundle = dir.appendingPathComponent("Preserved.capso")
        try sourceCoordinator.saveProjectBundle(to: bundle)

        let loaded = try CapsoProjectBundle.loadBundle(at: bundle)
        XCTAssertFalse(loaded.project.ownsSourceFile, "Loaded .capso bundle media must never be marked disposable")

        let suite = "EditorProjectPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let recordingCoordinator = RecordingCoordinator(settings: AppSettings(defaults: defaults))
        recordingCoordinator.openProjectBundle(at: bundle)
        let openedEditor = try XCTUnwrap(recordingCoordinator.editorCoordinator)
        let openedWindow = try XCTUnwrap(recordingCoordinator.editorWindow)
        XCTAssertFalse(openedEditor.project.ownsSourceFile)

        // Closing the reopened editor must leave every file inside the saved .capso bundle intact.
        openedWindow.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let bundleVideo = loaded.project.sourceVideoURL
        let bundleCursor = try XCTUnwrap(loaded.project.cursorTelemetryURL)
        let bundleCamera = try XCTUnwrap(loaded.project.cameraVideoURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleVideo.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleCursor.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleCamera.path))
    }

    func testSubtitleTextOnlyEditFlushesToProjectBundleOnClose() throws {
        let cue = SubtitleCue(startTime: 0.5, endTime: 2.0, primaryText: "Hello", secondaryText: "你好")
        let initial = makeCoordinator()
        initial.project.subtitleCues = [cue]
        let bundle = dir.appendingPathComponent("Subtitles.capso")
        try initial.saveProjectBundle(to: bundle)

        let loaded = try CapsoProjectBundle.loadBundle(at: bundle)
        let reopened = EditorCoordinator(
            project: loaded.project,
            outputFormat: .mp4,
            persistenceTarget: .projectBundle(bundle)
        )
        defer { reopened.closeEditor() }

        reopened.updateSubtitleCueText(id: cue.id, primaryText: "Updated", secondaryText: .some("已更新"))
        reopened.flushPendingProjectSave()

        let reloaded = try CapsoProjectBundle.loadBundle(at: bundle)
        XCTAssertEqual(reloaded.project.subtitleCues.first?.primaryText, "Updated")
        XCTAssertEqual(reloaded.project.subtitleCues.first?.secondaryText, "已更新")
    }

    func testReopenedRotatedProjectBundleResolvesPreferredTransform() async throws {
        let rotatedTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 120, ty: 0)
        let fixture = try await DualAudioFixture.make(
            audioTrackCount: 0,
            durationSeconds: 1,
            width: 160,
            height: 120,
            transform: rotatedTransform
        )
        let rotatedVideo = dir.appendingPathComponent("rotated.mov")
        try FileManager.default.moveItem(at: fixture, to: rotatedVideo)

        let initial = EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: rotatedVideo,
                showsCursor: false,
                videoDuration: 1,
                videoSize: CGSize(width: 120, height: 160),
                recordingAreaSize: CGSize(width: 120, height: 160),
                backgroundStyle: BackgroundStyle(enabled: false),
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            outputFormat: .mp4,
            videoPreferredTransform: rotatedTransform
        )
        defer { initial.closeEditor() }

        let bundle = dir.appendingPathComponent("Rotated.capso")
        try initial.saveProjectBundle(to: bundle)

        let suite = "EditorProjectPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let recordingCoordinator = RecordingCoordinator(settings: AppSettings(defaults: defaults))
        recordingCoordinator.openProjectBundle(at: bundle)
        let reopenedCoordinator = try XCTUnwrap(recordingCoordinator.editorCoordinator)
        let reopenedWindow = try XCTUnwrap(recordingCoordinator.editorWindow)
        defer { reopenedWindow.close() }

        try await waitUntil { reopenedCoordinator.videoPreferredTransform != .identity }
        XCTAssertEqual(reopenedCoordinator.videoPreferredTransform.a, rotatedTransform.a, accuracy: 0.001)
        XCTAssertEqual(reopenedCoordinator.videoPreferredTransform.b, rotatedTransform.b, accuracy: 0.001)
        XCTAssertEqual(reopenedCoordinator.videoPreferredTransform.c, rotatedTransform.c, accuracy: 0.001)
        XCTAssertEqual(reopenedCoordinator.videoPreferredTransform.d, rotatedTransform.d, accuracy: 0.001)
    }

    func testExportSucceedsFromSavedBundleAfterOriginalMediaAndPreviousBundleAreDeleted() async throws {
        let origVideo = dir.appendingPathComponent("orig.mov")
        let origCamera = dir.appendingPathComponent("orig-camera.mov")
        let origSticker = dir.appendingPathComponent("orig-sticker.png")
        let vFixture = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 1, width: 160, height: 120)
        let cFixture = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 1, width: 160, height: 120)
        try FileManager.default.moveItem(at: vFixture, to: origVideo)
        try FileManager.default.moveItem(at: cFixture, to: origCamera)
        let img = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.systemRed.setFill()
            rect.fill()
            return true
        }
        let pngData = try XCTUnwrap(
            img.tiffRepresentation
                .flatMap(NSBitmapImageRep.init(data:))
                .flatMap { $0.representation(using: .png, properties: [:]) }
        )
        try pngData.write(to: origSticker)

        let stickerID = UUID()
        var proj = RecordingProject(
            sourceVideoURL: origVideo,
            cameraVideoURL: origCamera,
            showsCursor: false,
            videoDuration: 1,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            backgroundStyle: BackgroundStyle(enabled: false),
            cameraOverlay: CameraOverlayStyle(enabled: true),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        proj.effectSegments = [
            RecordingEffectSegment(
                id: stickerID,
                startTime: 0,
                endTime: 1,
                payload: .sticker(StickerEffectPayload(assetIdentifier: "", customImagePath: origSticker.path))
            ),
        ]
        let coordinator = EditorCoordinator(project: proj, outputFormat: .mp4)
        defer { coordinator.closeEditor() }

        let firstBundle = dir.appendingPathComponent("First.capso")
        let secondBundle = dir.appendingPathComponent("Second.capso")
        try coordinator.saveProjectBundle(to: firstBundle)
        try coordinator.saveProjectBundle(to: secondBundle)

        // Delete original media, external sticker, AND first bundle while editor remains open.
        try FileManager.default.removeItem(at: origVideo)
        try FileManager.default.removeItem(at: origCamera)
        try FileManager.default.removeItem(at: origSticker)
        try FileManager.default.removeItem(at: firstBundle)

        XCTAssertTrue(coordinator.project.sourceVideoURL.path.hasPrefix(secondBundle.path))
        XCTAssertTrue(try XCTUnwrap(coordinator.project.cameraVideoURL).path.hasPrefix(secondBundle.path))
        if case .sticker(let payload) = coordinator.project.effectSegments.first?.payload {
            XCTAssertTrue(try XCTUnwrap(payload.customImagePath).hasPrefix(secondBundle.path))
        } else {
            XCTFail("Expected sticker segment")
        }

        let exportedMP4 = dir.appendingPathComponent("exported.mp4")
        let resultURL = try await coordinator.exportVideo(
            format: .mp4,
            quality: .maximum,
            destination: exportedMP4
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: resultURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: resultURL.path)
        XCTAssertGreaterThan((attrs[.size] as? Int) ?? 0, 0)
    }

    func testDeletedBundleIsNotRecreatedButCanBeSavedAgain() throws {
        let coordinator = makeCoordinator()
        let bundle = dir.appendingPathComponent("Demo.capso")
        try coordinator.saveProjectBundle(to: bundle)
        try FileManager.default.removeItem(at: bundle)

        coordinator.addCut(at: 5)
        XCTAssertFalse(coordinator.saveCurrentProjectInPlace())
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))

        try coordinator.saveProjectBundle(to: bundle)
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: bundle).project.trimRegions.count, 1)
    }

    func testEditorReturnsToTheFrontAfterTheSavePanel() throws {
        let coordinator = makeCoordinator()
        let editor = RecordingEditorWindow(coordinator: coordinator)
        let other = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        other.isReleasedWhenClosed = false
        defer {
            editor.close()
            other.close()
        }
        let bundle = dir.appendingPathComponent("Demo.capso")

        for choice in [nil, bundle] {
            editor.makeKeyAndOrderFront(nil)
            coordinator.presentSaveProjectPanel(using: SavePanelPresentation(
                schedule: { $0() },
                chooseURL: { _ in
                    other.makeKeyAndOrderFront(nil)
                    XCTAssertEqual(self.frontmost(of: [editor, other]), other)
                    return choice
                }
            ))
            XCTAssertEqual(frontmost(of: [editor, other]), editor)
        }
        XCTAssertEqual(coordinator.projectBundleURL, bundle)
    }

    // MARK: - Undo

    func testOpenTransactionCanBeUndone() {
        let coordinator = makeCoordinator()
        let original = coordinator.project
        XCTAssertFalse(coordinator.canUndo)

        coordinator.beginEditTransaction(for: .colorPanel)
        XCTAssertTrue(coordinator.canUndo)
        coordinator.setBackgroundColorFromPanel(.white)
        coordinator.undo()
        XCTAssertEqual(coordinator.project, original)
        XCTAssertFalse(coordinator.canUndo)
    }

    /// `orderedIndex` ignores panels, and the editor is one.
    private func frontmost(of windows: [NSWindow]) -> NSWindow? {
        NSWindow.windowNumbers(options: [])?.lazy
            .compactMap { number in windows.first { $0.windowNumber == number.intValue } }
            .first
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out")
    }
}
