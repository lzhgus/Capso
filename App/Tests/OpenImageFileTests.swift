import AppKit
import AVFoundation
import EditorKit
import UniformTypeIdentifiers
import XCTest
import SharedKit
@testable import Capso

@MainActor
final class OpenImageFileTests: XCTestCase {
    func testInfoPlistDeclaresImageDocumentTypes() throws {
        let types = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]]
        )
        let imageEntry = try XCTUnwrap(types.first { entry in
            (entry["LSItemContentTypes"] as? [String])?.contains("public.png") == true
        })

        let contentTypes = try XCTUnwrap(imageEntry["LSItemContentTypes"] as? [String])
        for expected in ["public.png", "public.jpeg", "public.heic", "public.tiff", "com.compuserve.gif"] {
            XCTAssertTrue(contentTypes.contains(expected), "missing \(expected)")
        }
        XCTAssertEqual(imageEntry["CFBundleTypeRole"] as? String, "Editor")
        XCTAssertEqual(imageEntry["LSHandlerRank"] as? String, "Alternate")
    }

    func testInfoPlistDeclaresVideoDocumentTypes() throws {
        let types = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]]
        )
        let videoEntry = try XCTUnwrap(types.first { entry in
            (entry["LSItemContentTypes"] as? [String])?.contains("public.mpeg-4") == true
        })

        let contentTypes = try XCTUnwrap(videoEntry["LSItemContentTypes"] as? [String])
        for expected in ["com.apple.quicktime-movie", "public.mpeg-4", "com.apple.m4v-video"] {
            XCTAssertTrue(contentTypes.contains(expected), "missing \(expected)")
        }
        XCTAssertEqual(videoEntry["CFBundleTypeRole"] as? String, "Editor")
        XCTAssertEqual(videoEntry["LSHandlerRank"] as? String, "Alternate")
    }

    func testInfoPlistDocumentTypesAreAcceptedBySharedKitReaders() throws {
        let types = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]]
        )
        var checkedUTIs: [String] = []
        for entry in types {
            let utis = try XCTUnwrap(entry["LSItemContentTypes"] as? [String])
            for utiIdentifier in utis {
                let utType = try XCTUnwrap(UTType(utiIdentifier), "Unknown UTI \(utiIdentifier)")
                let ext = try XCTUnwrap(utType.preferredFilenameExtension, "No extension for \(utiIdentifier)")
                let sampleURL = URL(fileURLWithPath: "/tmp/sample.\(ext)")
                let accepted = ImageFileReader.isSupported(sampleURL)
                    || ImageFileOpenRequest.isSupportedVideo(sampleURL)
                    || ext == CapsoProjectBundle.fileExtension
                XCTAssertTrue(accepted, "Info.plist UTI \(utiIdentifier) (.\(ext)) is not accepted by SharedKit")
                checkedUTIs.append(utiIdentifier)
            }
        }
        XCTAssertEqual(checkedUTIs.count, 9)
    }

    func testAutomationURLsSheetCoversEveryAutomationURLAction() throws {
        let urls = AutomationURLsSheetView.sections.flatMap(\.items).map(\.urlString)
        var seenActions: Set<AutomationURLAction> = []
        for rawURL in urls {
            let parsedURL = try XCTUnwrap(URL(string: rawURL), "Invalid URL in sheet: \(rawURL)")
            let action = try XCTUnwrap(
                AutomationURLAction(url: parsedURL),
                "Sheet URL does not parse to AutomationURLAction: \(rawURL)"
            )
            XCTAssertTrue(
                seenActions.insert(action).inserted,
                "Duplicate AutomationURLAction \(action) in AutomationURLsSheetView"
            )
        }
        let missing = Set(AutomationURLAction.allCases).subtracting(seenActions)
        XCTAssertTrue(missing.isEmpty, "AutomationURLsSheetView missing actions: \(missing)")
    }

    func testOpenVideoFilesReturnsFalseForUnsupportedOrMissingFiles() async throws {
        let suiteName = "OpenVideoFileTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        let recording = RecordingCoordinator(settings: settings)
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-missing-\(UUID().uuidString).mp4")
        let unsupported = try writeCorruptFile(extension: "txt")
        defer { try? FileManager.default.removeItem(at: unsupported) }

        let emptyResult = await recording.openVideoFilesAsync([])
        let badResult = await recording.openVideoFilesAsync([unsupported, missing])
        XCTAssertFalse(emptyResult)
        XCTAssertFalse(badResult)
        XCTAssertEqual(recording.openEditorCountForTesting, 0)
    }

    func testOpenVideoFilesRejectsDirectorySymlinkCorruptAndAudioOnlyFiles() async throws {
        let suiteName = "OpenVideoInvalidTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        let recording = RecordingCoordinator(settings: settings)
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("capso-video-invalid-\(UUID().uuidString)")
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            closeAllEditors(on: recording)
            try? fm.removeItem(at: tempRoot)
        }

        // 1. Directory disguised with .mp4 extension
        let dirAsMP4 = tempRoot.appendingPathComponent("folder.mp4")
        try fm.createDirectory(at: dirAsMP4, withIntermediateDirectories: true)

        // 2. Symlink pointing to that directory
        let dirSymlink = tempRoot.appendingPathComponent("dirlink.mp4")
        try fm.createSymbolicLink(at: dirSymlink, withDestinationURL: dirAsMP4)

        // 3. Broken symlink
        let brokenSymlink = tempRoot.appendingPathComponent("broken.mp4")
        try fm.createSymbolicLink(
            at: brokenSymlink,
            withDestinationURL: tempRoot.appendingPathComponent("nonexistent.mp4")
        )

        // 4. Corrupt .mp4 file
        let corruptMP4 = tempRoot.appendingPathComponent("corrupt.mp4")
        try Data([0x00, 0x01, 0x02, 0x03, 0xFF]).write(to: corruptMP4)

        // 5. Valid MP4 container with audio track only (0 video tracks)
        let audioOnlyMP4 = try await writeAudioOnlyMP4(in: tempRoot)

        XCTAssertFalse(recording.openLocalVideo(at: dirAsMP4))
        XCTAssertFalse(recording.openLocalVideo(at: dirSymlink))
        XCTAssertFalse(recording.openLocalVideo(at: brokenSymlink))

        let result = await recording.openVideoFilesAsync([
            dirAsMP4, dirSymlink, brokenSymlink, corruptMP4, audioOnlyMP4,
        ])
        XCTAssertFalse(result)
        XCTAssertEqual(recording.openEditorCountForTesting, 0)
    }

    func testOpenVideoFilesSkipsCorruptAndOpensFirstValidNonDestructively() async throws {
        let suiteName = "OpenVideoFallbackTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        let recording = RecordingCoordinator(settings: settings)
        let corruptMP4 = try writeCorruptFile(extension: "mp4")
        let validMOV = try EditorVideoFixture.make(timescale: 24)
        defer {
            closeAllEditors(on: recording)
            try? FileManager.default.removeItem(at: corruptMP4)
            try? FileManager.default.removeItem(at: validMOV)
        }

        let opened = await recording.openVideoFilesAsync([corruptMP4, validMOV])
        XCTAssertTrue(opened)
        XCTAssertEqual(recording.openEditorCountForTesting, 1)

        let editor = try XCTUnwrap(recording.editorCoordinator)
        XCTAssertEqual(editor.project.sourceVideoURL, validMOV)
        XCTAssertFalse(editor.project.ownsSourceFile)

        recording.editorWindow?.close()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recording.openEditorCountForTesting, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: validMOV.path))
    }

    func testAppDelegateColdLaunchDrainsSeparateVideoRequestsIndependently() async throws {
        let suiteName = "OpenVideoColdLaunchTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        settings.automationURLsEnabled = false
        settings.automationURLsAsked = true

        let appDelegate = AppDelegate(settings: settings)
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        let videoA = try EditorVideoFixture.make(timescale: 24)
        let videoB = try EditorVideoFixture.make(timescale: 24)
        defer {
            closeAllEditors(on: recording)
            try? FileManager.default.removeItem(at: videoA)
            try? FileManager.default.removeItem(at: videoB)
        }

        // Two separate Finder open events arrive before coordinators are ready
        appDelegate.application(NSApp, open: [videoA])
        appDelegate.application(NSApp, open: [videoB])
        XCTAssertEqual(recording.openEditorCountForTesting, 0)

        // Setting coordinators drains both queued batches independently
        appDelegate.setCoordinatorsForTesting(capture: capture, recording: recording)

        let deadline = Date(timeIntervalSinceNow: 5)
        while recording.openEditorCountForTesting < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(recording.openEditorCountForTesting, 2)
    }

    func testAppDelegateColdLaunchOpensAllQueuedProjectBundles() async throws {
        let suiteName = "OpenProjectBundleColdLaunchTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        settings.automationURLsEnabled = false
        settings.automationURLsAsked = true

        let appDelegate = AppDelegate(settings: settings)
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-open-bundles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let videoA = try EditorVideoFixture.make(timescale: 24)
        let videoB = try EditorVideoFixture.make(timescale: 24)
        let bundleA = dir.appendingPathComponent("First.capso")
        let bundleB = dir.appendingPathComponent("Second.capso")
        try CapsoProjectBundle.saveBundle(
            CapsoProjectManifest(
                outputFormat: "mp4",
                project: RecordingProject(
                    sourceVideoURL: videoA,
                    videoDuration: 1,
                    videoSize: CGSize(width: 160, height: 120),
                    recordingAreaSize: CGSize(width: 160, height: 120)
                )
            ),
            to: bundleA
        )
        try CapsoProjectBundle.saveBundle(
            CapsoProjectManifest(
                outputFormat: "mp4",
                project: RecordingProject(
                    sourceVideoURL: videoB,
                    videoDuration: 1,
                    videoSize: CGSize(width: 160, height: 120),
                    recordingAreaSize: CGSize(width: 160, height: 120)
                )
            ),
            to: bundleB
        )
        defer {
            closeAllEditors(on: recording)
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: videoA)
            try? FileManager.default.removeItem(at: videoB)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        // Multiple .capso packages opened together before startup finishes.
        appDelegate.application(NSApp, open: [bundleA, bundleB])
        XCTAssertEqual(recording.openEditorCountForTesting, 0)

        appDelegate.setCoordinatorsForTesting(capture: capture, recording: recording)
        XCTAssertEqual(recording.openEditorCountForTesting, 2)
    }

    func testMenuBarClickActionPickerExcludesUnsupportedHistoryAction() {
        XCTAssertFalse(MenuBarClickActionPicker.configurableActions.contains(.screenshotHistory))
        XCTAssertFalse(MenuBarClickActionPicker.configurableActions.contains(.showMenu))
        XCTAssertTrue(MenuBarClickActionPicker.configurableActions.contains(.allInOne))
        XCTAssertTrue(MenuBarClickActionPicker.configurableActions.contains(.captureArea))
        XCTAssertTrue(MenuBarClickActionPicker.configurableActions.contains(.preferences))
    }

    func testAppDelegateOpenRoutesMixedMediaBypassesAutomationConsentAndDispatchesNewURLs() async throws {
        let suiteName = "OpenMixedMediaTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        settings.automationURLsEnabled = false
        settings.automationURLsAsked = true

        let appDelegate = AppDelegate(settings: settings)
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        appDelegate.setCoordinatorsForTesting(capture: capture, recording: recording)

        let pngURL = try writePNG(width: 5, height: 4)
        let videoURL = try EditorVideoFixture.make(timescale: 24)
        var panelTriggeredCount = 0
        recording.openVideoPanelURLsProvider = {
            panelTriggeredCount += 1
            return []
        }
        defer {
            capture.annotationWindow?.close()
            closeAllEditors(on: recording)
            try? FileManager.default.removeItem(at: pngURL)
            try? FileManager.default.removeItem(at: videoURL)
        }

        // Mixed batch with automation disabled: image & video open; capso:// is blocked
        let openVideoURL = try XCTUnwrap(URL(string: "capso://grab/open-video"))
        appDelegate.application(NSApp, open: [pngURL, videoURL, openVideoURL])

        let deadline = Date(timeIntervalSinceNow: 5)
        while recording.openEditorCountForTesting < 1 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotNil(capture.annotationWindow)
        XCTAssertEqual(recording.openEditorCountForTesting, 1)
        XCTAssertEqual(panelTriggeredCount, 0)

        // Enabling automation allows capso://grab/open-video and capso://grab/toggle-pins
        settings.automationURLsEnabled = true
        appDelegate.application(NSApp, open: [openVideoURL])
        XCTAssertEqual(panelTriggeredCount, 1)

        // Toggle pins visibility via capso://grab/toggle-pins
        let togglePinsURL = try XCTUnwrap(URL(string: "capso://grab/toggle-pins"))
        let beforeHidden = capture.arePinsHidden
        appDelegate.application(NSApp, open: [togglePinsURL])
        // No active pins -> togglePinsVisibility is a no-op; verify route runs cleanly without crashing
        XCTAssertEqual(capture.arePinsHidden, beforeHidden)
    }

    func testMenuBarMoreCaptureToolsOmitsRedundantBaseModesAndKeepsUniqueEntries() throws {
        let suiteName = "MenuBarPlanATests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        settings.showMenuBarIcon = false
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        let ocr = OCRCoordinator(settings: settings)
        let translation = TranslationCoordinator(settings: settings)
        let cover = DesktopIconsCover()
        let controller = MenuBarController(
            settings: settings,
            captureCoordinator: capture,
            recordingCoordinator: recording,
            ocrCoordinator: ocr,
            translationCoordinator: translation,
            desktopIconsCover: cover,
            onShowPreferences: {}
        )

        let menu = controller.buildMenu()
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)

        // Strictly flat 1-level menu: zero submenus and no duplicate titles.
        XCTAssertTrue(menu.items.allSatisfy { $0.submenu == nil })
        XCTAssertEqual(Set(titles).count, titles.count)

        // Removed nested submenus and redundant base modes
        XCTAssertFalse(titles.contains(String(localized: "More Capture Tools")))
        XCTAssertFalse(titles.contains(String(localized: "Capture Area")))
        XCTAssertFalse(titles.contains(String(localized: "Capture Fullscreen")))
        XCTAssertFalse(titles.contains(String(localized: "Capture Window")))
        XCTAssertFalse(titles.contains(String(localized: "Record Full Screen")))

        // Retained flat 1-level canonical entries across Capture / Record / Open & Edit / Workspace
        XCTAssertEqual(titles, [
            String(localized: "Smart Screenshot"),
            String(localized: "Translate Text…"),
            String(localized: "Smart Recording"),
            String(localized: "Toggle Camera Overlay"),
            String(localized: "Edit Clipboard Image"),
            String(localized: "Open Image…"),
            String(localized: "Open Video / Project…"),
            String(localized: "Stitch Video Subtitles…"),
            String(localized: "Hide Desktop Icons"),
            String(localized: "Settings…"),
            String(localized: "Quit Capso"),
        ])
    }

    func testMenuBarToggleCameraOverlayShowsAndHidesPiPWithoutTogglingClickThrough() async throws {
        let suiteName = "MenuBarToggleCameraOverlayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        settings.showMenuBarIcon = false
        settings.cameraPiPClickThrough = false
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        recording.requestCameraAccessAndStartForTesting = {}
        let controller = MenuBarController(
            settings: settings,
            captureCoordinator: capture,
            recordingCoordinator: recording,
            ocrCoordinator: OCRCoordinator(settings: settings),
            translationCoordinator: TranslationCoordinator(settings: settings),
            desktopIconsCover: DesktopIconsCover(),
            onShowPreferences: {}
        )
        defer {
            if recording.isStandaloneCameraOverlayVisible {
                recording.toggleStandaloneCameraOverlay()
            }
        }

        let initialMenu = controller.buildMenu(defaults: defaults)
        let toggleItem = try XCTUnwrap(
            initialMenu.items.first { $0.title == String(localized: "Toggle Camera Overlay") }
        )
        XCTAssertEqual(toggleItem.state, .off)
        XCTAssertFalse(recording.isStandaloneCameraOverlayVisible)

        // Clicking Toggle Camera Overlay opens the standalone CameraPiPWindow and leaves click-through untouched.
        _ = toggleItem.target?.perform(toggleItem.action, with: toggleItem)
        let deadline = Date(timeIntervalSinceNow: 2)
        while !recording.isStandaloneCameraOverlayVisible && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(recording.isStandaloneCameraOverlayVisible)
        XCTAssertNotNil(recording.cameraPiPWindowForTesting)
        XCTAssertFalse(settings.cameraPiPClickThrough)

        let activeMenu = controller.buildMenu(defaults: defaults)
        let activeItem = try XCTUnwrap(
            activeMenu.items.first { $0.title == String(localized: "Toggle Camera Overlay") }
        )
        XCTAssertEqual(activeItem.state, .on)

        // Clicking Toggle Camera Overlay again dismisses the PiP window.
        _ = activeItem.target?.perform(activeItem.action, with: activeItem)
        XCTAssertFalse(recording.isStandaloneCameraOverlayVisible)
        XCTAssertNil(recording.cameraPiPWindowForTesting)
        XCTAssertFalse(settings.cameraPiPClickThrough)

        let closedMenu = controller.buildMenu(defaults: defaults)
        let closedItem = try XCTUnwrap(
            closedMenu.items.first { $0.title == String(localized: "Toggle Camera Overlay") }
        )
        XCTAssertEqual(closedItem.state, .off)
    }

    // MARK: - openImageFiles

    func testOpenImageFilesShowsAnnotationEditorForValidPNG() throws {
        let coordinator = makeCoordinator()
        let url = try writePNG(width: 4, height: 4)
        defer {
            try? FileManager.default.removeItem(at: url)
            coordinator.annotationWindow?.close()
        }

        let result = coordinator.openImageFiles([url])

        XCTAssertTrue(result)
        XCTAssertNotNil(coordinator.annotationWindow)
    }

    func testOpenImageFilesReturnsFalseForCorruptFile() throws {
        let coordinator = makeCoordinator()
        let url = try writeCorruptFile(extension: "png")
        defer { try? FileManager.default.removeItem(at: url) }

        let result = coordinator.openImageFiles([url])

        XCTAssertFalse(result)
        XCTAssertNil(coordinator.annotationWindow)
    }

    func testOpenImageFilesReturnsFalseForEmptyList() {
        let coordinator = makeCoordinator()

        let result = coordinator.openImageFiles([])

        XCTAssertFalse(result)
        XCTAssertNil(coordinator.annotationWindow)
    }

    func testOpenImageFilesOpensFirstLoadableAndSkipsRest() throws {
        let coordinator = makeCoordinator()
        let corrupt = try writeCorruptFile(extension: "png")
        let goodA = try writePNG(width: 7, height: 5)
        let goodB = try writePNG(width: 3, height: 3)
        defer {
            try? FileManager.default.removeItem(at: corrupt)
            try? FileManager.default.removeItem(at: goodA)
            try? FileManager.default.removeItem(at: goodB)
            coordinator.annotationWindow?.close()
        }

        let result = coordinator.openImageFiles([corrupt, goodA, goodB])

        XCTAssertTrue(result)
        let window = try XCTUnwrap(coordinator.annotationWindow)
        XCTAssertEqual(window.document.imageSize, CGSize(width: 7, height: 5))
    }

    func testOpenImageFilesWithPanelUsesInjectedProvider() throws {
        let coordinator = makeCoordinator()
        let url = try writePNG(width: 6, height: 6)
        defer {
            try? FileManager.default.removeItem(at: url)
            coordinator.annotationWindow?.close()
        }
        coordinator.openPanelURLsProvider = { [url] }

        coordinator.openImageFilesWithPanel()

        XCTAssertNotNil(coordinator.annotationWindow)
    }

    // MARK: - Helpers

    private func makeCoordinator() -> CaptureCoordinator {
        let suiteName = "OpenImageFileTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        return CaptureCoordinator(settings: settings)
    }

    private func makeTestImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func writePNG(width: Int, height: Int) throws -> URL {
        let image = try makeTestImage(width: width, height: height)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-openimage-\(UUID().uuidString)")
            .appendingPathExtension("png")
        let data = try XCTUnwrap(ImageUtilities.pngData(from: image))
        try data.write(to: url)
        return url
    }

    private func writeCorruptFile(extension ext: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-openimage-corrupt-\(UUID().uuidString)")
            .appendingPathExtension(ext)
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: url)
        return url
    }

    private func closeAllEditors(on recording: RecordingCoordinator) {
        while let window = recording.editorWindow {
            window.close()
        }
    }

    private func writeAudioOnlyMP4(in directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent("audio-only.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let frameCount: AVAudioFrameCount = 2_048
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        pcm.frameLength = frameCount
        if let samples = pcm.floatChannelData?[0] {
            for i in 0..<Int(frameCount) {
                samples[i] = sin(Float(i) * 0.05) * 0.2
            }
        }
        let byteCount = Int(frameCount) * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        XCTAssertEqual(blockStatus, noErr)
        let bb = try XCTUnwrap(blockBuffer)
        let ptr = try XCTUnwrap(pcm.floatChannelData?[0])
        XCTAssertEqual(
            CMBlockBufferReplaceDataBytes(with: ptr, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount),
            noErr
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: format.formatDescription,
            sampleCount: CMItemCount(frameCount),
            presentationTimeStamp: .zero,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        XCTAssertEqual(status, noErr)
        let buffer = try XCTUnwrap(sampleBuffer)
        XCTAssertTrue(input.append(buffer))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }
}
