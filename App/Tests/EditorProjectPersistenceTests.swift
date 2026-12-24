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

    func testUndoAndRedoAfterSaveProjectBundlePreserveReboundMediaAndStickerURLs() throws {
        let origVideo = dir.appendingPathComponent("undo-orig.mov")
        let origCursor = dir.appendingPathComponent("undo-cursor.json")
        let origCamera = dir.appendingPathComponent("undo-camera.mov")
        let origSticker = dir.appendingPathComponent("undo-sticker.png")
        try Data("video".utf8).write(to: origVideo)
        try Data("{\"recordingAreaWidth\":160,\"recordingAreaHeight\":120,\"events\":[]}".utf8).write(to: origCursor)
        try Data("camera".utf8).write(to: origCamera)
        try Data("png".utf8).write(to: origSticker)

        let stickerID = UUID()
        var proj = RecordingProject(
            sourceVideoURL: origVideo,
            cursorTelemetryURL: origCursor,
            cameraVideoURL: origCamera,
            videoDuration: 10,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120),
            backgroundStyle: BackgroundStyle(enabled: true, padding: 16),
            cameraOverlay: CameraOverlayStyle(enabled: true)
        )
        proj.effectSegments = [
            RecordingEffectSegment(
                id: stickerID,
                startTime: 0,
                endTime: 2,
                payload: .sticker(StickerEffectPayload(assetIdentifier: "", customImagePath: origSticker.path))
            ),
        ]
        let coordinator = EditorCoordinator(project: proj, outputFormat: .mp4)
        defer { coordinator.closeEditor() }

        // Make two edits, undo one so BOTH undo and redo stacks are populated prior to Save As.
        coordinator.mutateProject { $0.backgroundStyle.padding = 48 }
        coordinator.mutateProject { $0.backgroundStyle.padding = 72 }
        coordinator.undo()
        XCTAssertEqual(coordinator.project.backgroundStyle.padding, 48)
        XCTAssertTrue(coordinator.canUndo)
        XCTAssertTrue(coordinator.canRedo)

        let bundle = dir.appendingPathComponent("ReboundUndo.capso")
        try coordinator.saveProjectBundle(to: bundle)

        // Delete every original external file so only the bundle copies remain.
        try FileManager.default.removeItem(at: origVideo)
        try FileManager.default.removeItem(at: origCursor)
        try FileManager.default.removeItem(at: origCamera)
        try FileManager.default.removeItem(at: origSticker)

        func assertBoundToBundle(context: String) throws {
            XCTAssertTrue(coordinator.project.sourceVideoURL.path.hasPrefix(bundle.path), context)
            XCTAssertTrue(FileManager.default.fileExists(atPath: coordinator.project.sourceVideoURL.path), context)
            let cursorURL = try XCTUnwrap(coordinator.project.cursorTelemetryURL, context)
            XCTAssertTrue(cursorURL.path.hasPrefix(bundle.path), context)
            XCTAssertTrue(FileManager.default.fileExists(atPath: cursorURL.path), context)
            let cameraURL = try XCTUnwrap(coordinator.project.cameraVideoURL, context)
            XCTAssertTrue(cameraURL.path.hasPrefix(bundle.path), context)
            XCTAssertTrue(FileManager.default.fileExists(atPath: cameraURL.path), context)
            guard case .sticker(let payload) = coordinator.project.effectSegments.first?.payload,
                  let stickerPath = payload.customImagePath else {
                XCTFail("Expected sticker payload (\(context))")
                return
            }
            XCTAssertTrue(stickerPath.hasPrefix(bundle.path), context)
            XCTAssertTrue(FileManager.default.fileExists(atPath: stickerPath), context)
        }

        try assertBoundToBundle(context: "after saveProjectBundle")

        // Undo back to pre-save padding=16: must keep ALL rebound bundle URLs & sticker path.
        coordinator.undo()
        XCTAssertEqual(coordinator.project.backgroundStyle.padding, 16)
        try assertBoundToBundle(context: "after undo")

        // Redo to padding=48 and padding=72: must keep ALL rebound bundle URLs & sticker path.
        coordinator.redo()
        XCTAssertEqual(coordinator.project.backgroundStyle.padding, 48)
        try assertBoundToBundle(context: "after first redo")

        coordinator.redo()
        XCTAssertEqual(coordinator.project.backgroundStyle.padding, 72)
        try assertBoundToBundle(context: "after second redo")
    }

    func testUndoAfterReplacingStickerImageAndSaveProjectBundlePreservesPriorImageA() throws {
        let origVideo = dir.appendingPathComponent("sticker-ab.mov")
        let stickerA = dir.appendingPathComponent("sticker-A.png")
        let stickerB = dir.appendingPathComponent("sticker-B.png")
        try Data("video".utf8).write(to: origVideo)
        try Data("png-A".utf8).write(to: stickerA)
        try Data("png-B".utf8).write(to: stickerB)

        let stickerID = UUID()
        var proj = RecordingProject(
            sourceVideoURL: origVideo,
            videoDuration: 10,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        proj.effectSegments = [
            RecordingEffectSegment(
                id: stickerID,
                startTime: 0,
                endTime: 2,
                payload: .sticker(StickerEffectPayload(assetIdentifier: "", customImagePath: stickerA.path))
            ),
        ]
        let coordinator = EditorCoordinator(project: proj, outputFormat: .mp4)
        defer { coordinator.closeEditor() }

        // Replace sticker image A with image B on the same segment UUID, then Save As bundle.
        coordinator.mutateProject { p in
            p.effectSegments[0].payload = .sticker(
                StickerEffectPayload(assetIdentifier: "", customImagePath: stickerB.path)
            )
        }
        let bundle = dir.appendingPathComponent("StickerAB.capso")
        try coordinator.saveProjectBundle(to: bundle)

        // Delete original B so only the bundle copy remains; keep A untouched.
        try FileManager.default.removeItem(at: stickerB)

        func currentStickerPath() -> String? {
            guard case .sticker(let payload) = coordinator.project.effectSegments.first?.payload else {
                return nil
            }
            return payload.customImagePath
        }

        let reboundB = try XCTUnwrap(currentStickerPath())
        XCTAssertTrue(reboundB.hasPrefix(bundle.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: reboundB))

        // Undo must restore distinct prior image A (NOT overwrite A with rebound B!).
        coordinator.undo()
        XCTAssertEqual(currentStickerPath(), stickerA.path)
        XCTAssertTrue(coordinator.project.sourceVideoURL.path.hasPrefix(bundle.path))

        // Redo must restore rebound bundle copy of image B.
        coordinator.redo()
        XCTAssertEqual(currentStickerPath(), reboundB)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reboundB))
    }

    func testTwoStickersSharingImageAKeepIndependentBundleFilesWhenSecondIsReplaced() throws {
        let origVideo = dir.appendingPathComponent("shared-stickers.mov")
        let stickerA = dir.appendingPathComponent("shared-A.png")
        let stickerB = dir.appendingPathComponent("shared-B.png")
        try Data("video".utf8).write(to: origVideo)
        try Data("png-A".utf8).write(to: stickerA)
        try Data("png-B".utf8).write(to: stickerB)

        let id1 = UUID()
        let id2 = UUID()
        var proj = RecordingProject(
            sourceVideoURL: origVideo,
            videoDuration: 10,
            videoSize: CGSize(width: 160, height: 120),
            recordingAreaSize: CGSize(width: 160, height: 120)
        )
        proj.effectSegments = [
            RecordingEffectSegment(
                id: id1,
                startTime: 0,
                endTime: 2,
                payload: .sticker(StickerEffectPayload(assetIdentifier: "", customImagePath: stickerA.path))
            ),
            RecordingEffectSegment(
                id: id2,
                startTime: 3,
                endTime: 5,
                payload: .sticker(StickerEffectPayload(assetIdentifier: "", customImagePath: stickerA.path))
            ),
        ]
        let coordinator = EditorCoordinator(project: proj, outputFormat: .mp4)
        defer { coordinator.closeEditor() }

        let bundle = dir.appendingPathComponent("TwoStickers.capso")
        try coordinator.saveProjectBundle(to: bundle)

        func stickerPath(for id: UUID, in project: RecordingProject) -> String? {
            guard let seg = project.effectSegments.first(where: { $0.id == id }),
                  case .sticker(let payload) = seg.payload else {
                return nil
            }
            return payload.customImagePath
        }

        let path1 = try XCTUnwrap(stickerPath(for: id1, in: coordinator.project))
        let path2 = try XCTUnwrap(stickerPath(for: id2, in: coordinator.project))
        XCTAssertNotEqual(path1, path2, "Distinct sticker segments sharing image A must bind to independent bundle files")
        XCTAssertTrue(path1.contains(id1.uuidString))
        XCTAssertTrue(path2.contains(id2.uuidString))

        // Replace second sticker with image B and save in place.
        coordinator.mutateProject { p in
            guard let idx = p.effectSegments.firstIndex(where: { $0.id == id2 }) else { return }
            p.effectSegments[idx].payload = .sticker(
                StickerEffectPayload(assetIdentifier: "", customImagePath: stickerB.path)
            )
        }
        XCTAssertTrue(coordinator.saveCurrentProjectInPlace())

        let reloaded = try CapsoProjectBundle.loadBundle(at: bundle).project
        let reloaded1 = try XCTUnwrap(stickerPath(for: id1, in: reloaded))
        let reloaded2 = try XCTUnwrap(stickerPath(for: id2, in: reloaded))
        XCTAssertNotEqual(reloaded1, reloaded2)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: reloaded1)), Data("png-A".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: reloaded2)), Data("png-B".utf8))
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
