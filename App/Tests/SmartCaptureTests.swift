import AppKit
@preconcurrency import AVFoundation
import EffectsKit
import ImageIO
import Observation
import os
@testable import RecordingKit
import CaptureKit
import KeyboardShortcuts
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class SmartCaptureTests: XCTestCase {
    func testFreshInstallBindsOnlyScreenshotAndRecording() throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var bindings: [KeyboardShortcuts.Name: KeyboardShortcuts.Shortcut] = [:]
        CaptureShortcuts.installIfNeeded(defaults: defaults, storedNames: []) { name, shortcut in
            bindings[name] = shortcut
        }
        XCTAssertEqual(bindings, [
            .captureAllInOne: .init(.one, modifiers: [.option, .shift]),
            .recordScreen: .init(.two, modifiers: [.option, .shift]),
        ])
    }

    func testUpgradeAndRelaunchNeverOverwriteCustomOrDisabledShortcuts() throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let custom = KeyboardShortcuts.Shortcut(.k, modifiers: [.option, .command])
        var bindings: [KeyboardShortcuts.Name: KeyboardShortcuts.Shortcut] = [.captureArea: custom]

        // The library includes explicitly disabled keys in storedNames.
        CaptureShortcuts.installIfNeeded(defaults: defaults, storedNames: [.captureArea, .recordScreen]) {
            bindings[$0] = $1
        }
        XCTAssertEqual(bindings, [.captureArea: custom])

        // The user removed every binding, including both new defaults.
        bindings.removeAll()
        CaptureShortcuts.installIfNeeded(defaults: defaults, storedNames: []) { bindings[$0] = $1 }
        XCTAssertTrue(bindings.isEmpty)

        defaults.removePersistentDomain(forName: suite)
        defaults.set(true, forKey: "shortcutsMigratedToOptionShift")
        CaptureShortcuts.installIfNeeded(defaults: defaults, storedNames: []) { bindings[$0] = $1 }
        XCTAssertTrue(bindings.isEmpty)
    }

    func testSmartClickSnapsScreenshotButTracksWindowForRecordingAndDragAlwaysSelectsArea() throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let screen = try XCTUnwrap(NSScreen.main)
        let bounds = CGDisplayBounds(screen.displayID)
        let candidate = WindowInfo(
            id: 88, title: "Window", appName: "Example",
            frame: CGRect(x: bounds.minX - 60, y: bounds.maxY - 310, width: 360, height: 240)
        )
        for kind in [SmartSelection.screenshot, .recording] {
            let window = CaptureOverlayWindow(
                screen: screen, settings: settings, handlesGlobalKeyEvents: true, smartSelection: kind
            )
            defer { window.deactivate() }
            let view = try XCTUnwrap(window.contentView as? CaptureOverlayView)
            window.setWindowSnapCandidates([candidate])
            var areas: [CGRect] = []
            var windows: [CGWindowID] = []
            window.onAreaSelected = { rect, _ in areas.append(rect) }
            window.onWindowSelected = { selected in
                windows.append(selected.id)
                XCTAssertEqual(selected.frame, candidate.frame)
            }
            func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 1,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
            }
            let start = CGPoint(x: 80, y: 90)
            let end = CGPoint(x: 280, y: 190)
            view.mouseDown(with: try mouse(.leftMouseDown, start))
            view.mouseUp(with: try mouse(.leftMouseUp, start))
            XCTAssertEqual(windows, kind == .recording ? [88] : [])
            XCTAssertEqual(areas, kind == .screenshot ? [CGRect(x: 0, y: 70, width: 300, height: 240)] : [])
            areas.removeAll()
            windows.removeAll()
            view.mouseDown(with: try mouse(.leftMouseDown, start))
            view.mouseDragged(with: try mouse(.leftMouseDragged, end))
            view.mouseUp(with: try mouse(.leftMouseUp, end))
            XCTAssertEqual(areas, [CGRect(x: 80, y: 90, width: 200, height: 100)])
            XCTAssertTrue(windows.isEmpty)
        }
    }

    func testFSelectsTheDisplayUnderThePointerWithoutTakingOverPresetKeys() throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) })
        let window = CaptureOverlayWindow(
            screen: NSScreen.screens.last ?? screen,
            settings: AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))),
            handlesGlobalKeyEvents: true, smartSelection: .screenshot
        )
        defer { window.deactivate() }
        var selections: [CGRect] = []
        window.onAreaSelected = { rect, target in
            XCTAssertEqual(target.displayID, screen.displayID)
            selections.append(rect)
        }
        func key(_ code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code
            ))
        }
        XCTAssertNotNil(window.handleLocalKeyEvent(try key(15)))
        XCTAssertNotNil(window.handleLocalKeyEvent(try key(3, flags: .command)))
        XCTAssertNil(window.handleLocalKeyEvent(try key(3)))
        XCTAssertEqual(selections, [CGRect(origin: .zero, size: screen.frame.size)])
    }

    func testQuickScreenshotCopiesTheFrozenSelectionAndCommandKeepsToolsAvailable() throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)
        defer { coordinator.dismissAllInOneForTesting() }
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = try XCTUnwrap(CGContext(
            data: nil, width: Int(screen.frame.width), height: Int(screen.frame.height),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage())
        let rect = CGRect(x: 40, y: 50, width: 360, height: 210)
        settings.playShutterSound = false
        XCTAssertFalse(settings.quickScreenshot)
        settings.quickScreenshot = true
        coordinator.finishSmartSelection(rect: rect, screen: screen, frozenImage: frame, modifiers: [])
        XCTAssertFalse(coordinator.isCaptureSelectionActive)
        let image = try XCTUnwrap(NSImage(pasteboard: pasteboard))
        XCTAssertEqual(image.representations.first?.pixelsWide, 360)
        XCTAssertEqual(image.representations.first?.pixelsHigh, 210)
        let originalChangeCount = pasteboard.changeCount
        coordinator.finishSmartSelection(rect: rect, screen: screen, frozenImage: frame, modifiers: .command)
        XCTAssertTrue(coordinator.isCaptureSelectionActive)
        XCTAssertEqual(pasteboard.changeCount, originalChangeCount)
    }

    func testBothLongCapturesReuseCurrentSelectionIncludingFullScreen() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let original = CGRect(x: 40, y: 50, width: 360, height: 210)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: original, screen: screen, presets: [.freeform], activePreset: .freeform
        )
        defer { toolbar.close() }
        var scroll: [CGRect] = []
        var subtitles: [CGRect] = []
        toolbar.onScrolling = { scroll.append($0) }
        toolbar.onSubtitles = { subtitles.append($0) }
        toolbar.startLongCapture(.scrolling)
        toolbar.startLongCapture(.subtitles)
        toolbar.selectFullScreen()
        toolbar.startLongCapture(.scrolling)
        toolbar.startLongCapture(.subtitles)
        let expected = [original, CGRect(origin: .zero, size: screen.frame.size)]
        XCTAssertEqual(scroll, expected)
        XCTAssertEqual(subtitles, expected)
    }

    func testLiveCopyNamesTheSelectionAndOnlyFrozenCopyOffersReturn() {
        let live = SelectionResultActions(hasCanvas: false, onPin: {}, onSave: {}, onCancel: {}, onCopy: {})
        let frozen = SelectionResultActions(hasCanvas: true, onPin: {}, onSave: {}, onCancel: {}, onCopy: {})
        XCTAssertEqual(live.copyTitle, String(localized: "Copy Live Selection"))
        XCTAssertEqual(frozen.copyTitle, String(localized: "Copy"))
        XCTAssertTrue(live.copyHelp.contains("⌘C"))
        XCTAssertTrue(live.copyHelp.contains("⌘⇧C"))
        XCTAssertFalse(live.copyHelp.contains("⏎"))
        XCTAssertTrue(frozen.copyHelp.contains("⏎"))
    }

    func testRecordingInputsDistinguishOffUnavailableAndEnabled() {
        for device in [RecordingInputControl.Device.microphone, .camera] {
            let missing = RecordingInputControl(device: device, available: false, enabled: true)
            let off = RecordingInputControl(device: device, available: true, enabled: false)
            let on = RecordingInputControl(device: device, available: true, enabled: true)
            XCTAssertFalse(missing.isOn)
            XCTAssertTrue(off.symbol.contains("slash"))
            XCTAssertTrue(on.isOn)
            XCTAssertEqual(Set([missing.help, off.help, on.help]).count, 3)
            XCTAssertEqual(Set([missing.symbol, off.symbol, on.symbol]).count, 3)
        }
    }

    func testDisconnectClearsStaleInputsAndRequiresCameraReselectionInCameraOnlyMode() throws {
        let suite = "RecordingDevices.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.recordingMicEnabled = true
        settings.recordingMicDeviceID = "mic"
        let state = RecordingToolbarState(
            settings: settings, isCameraOnly: true, initialCameraDeviceID: "camera", availableMicDeviceIDs: ["mic"]
        )
        XCTAssertTrue(state.canRecord)
        state.removeDisconnectedInputs(microphoneIDs: ["mic"], cameraIDs: ["camera"])
        XCTAssertTrue(state.request().micEnabled)
        state.removeDisconnectedInputs(microphoneIDs: ["other"], cameraIDs: ["new"])
        XCTAssertFalse(state.canRecord)
        XCTAssertEqual(state.recordingShortcutHelp(cameraAvailable: true), String(localized: "Select a camera to start recording."))
        XCTAssertEqual(state.recordingShortcutHelp(cameraAvailable: false), String(localized: "No Camera Found"))
        XCTAssertFalse(state.micEnabled)
        XCTAssertNil(state.selectedMicID)
        XCTAssertNil(state.selectedCameraID)
        XCTAssertFalse(state.cameraEnabled)
        XCTAssertTrue(settings.recordingMicEnabled)
        state.removeDisconnectedInputs(microphoneIDs: [], cameraIDs: ["new"])
        XCTAssertFalse(state.canRecord)
        state.selectedCameraID = "new"
        state.cameraEnabled = true
        XCTAssertTrue(state.canRecord)
        XCTAssertEqual(state.request().cameraDeviceID, "new")
        XCTAssertEqual(state.recordingShortcutHelp(cameraAvailable: true), String(localized: "Press Return to record the camera in MP4."))
        XCTAssertFalse(state.request().micEnabled)
        state.isCameraOnly = false
        state.removeDisconnectedInputs(microphoneIDs: [], cameraIDs: [])
        XCTAssertTrue(state.canRecord)
        XCTAssertFalse(state.request().cameraEnabled)
    }

    func testRecordingHelpMatchesTheCaptureModeAndSelectionUnits() throws {
        let suite = "CaptureModeHelp.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let setup = RecordingToolbarState(settings: settings, sourceSize: .init(width: 641, height: 359),
                                          availableMicDeviceIDs: [])
        setup.format = .mp4
        XCTAssertTrue(setup.recordingShortcutHelp(cameraAvailable: true).contains("GIF"))
        setup.format = .gif
        XCTAssertEqual(setup.recordingShortcutHelp(cameraAvailable: true), String(localized: "Press Return to record a silent GIF."))
        setup.format = .mp4
        setup.isCameraOnly = true
        setup.selectedCameraID = "camera"
        XCTAssertEqual(setup.request(forceGIF: true).profile.format, .mp4)
        XCTAssertFalse(setup.recordingShortcutHelp(cameraAvailable: true).contains("GIF"))
        XCTAssertTrue(CaptureDimensions.selection(setup.sourceSize).contains("641 × 359 pt"))
        XCTAssertTrue(CaptureDimensions.output(width: 1282, height: 718).contains("1282 × 718 px"))
    }

    func testReturnKeepsChosenRecordingOptionsAndOptionReturnUsesSilentGIF() throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let screen = try XCTUnwrap(NSScreen.main)
        let movie = RecordingProfile(format: .mp4, resolution: .hd720, fps: 24)
        let gif = RecordingProfile(format: .gif, resolution: .gif720, fps: 10)
        settings.saveRecordingProfile(gif)
        settings.saveRecordingProfile(movie)
        settings.recordingCompletion = .save
        settings.recordingSystemAudioEnabled = true

        for flags: NSEvent.ModifierFlags in [[], .option, []] {
            var requests: [RecordingRequest] = []
            let window = RecordingToolbarWindow(
                selectionRect: CGRect(x: 30, y: 40, width: 1600, height: 900),
                screen: screen, settings: settings, onRecord: { requests.append($0) },
                onCameraToggled: { _, _ in true }, onChangeArea: {}, onCancel: {}, onCameraSettingsChanged: {}
            )
            defer { window.close() }
            let expected = flags == .option || settings.recordingFormat == .gif ? gif : movie
            let key = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36
            ))
            window.keyDown(with: key)
            XCTAssertEqual(requests.count, 1)
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.profile, expected)
            XCTAssertEqual(request.completion, .save)
            XCTAssertEqual(request.systemAudioEnabled, expected.format == .mp4)
            XCTAssertFalse(request.micEnabled)
            XCTAssertTrue(settings.recordingSystemAudioEnabled)
        }
        XCTAssertEqual(settings.recordingFormat, .gif)
    }

    func testDirectSavePreservesTheSelectedVideoSizeAndFrameRateDespiteGlobalWebQuality() async throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.setExportLocation(directory)
        settings.exportQuality = .web
        let coordinator = RecordingCoordinator(settings: settings)
        let source = try EditorVideoFixture.make(timescale: 24, width: 1728, height: 1080)
        defer { try? FileManager.default.removeItem(at: source) }
        let result = RecordingResult(
            fileURL: source, duration: 0.25, format: .video, size: CGSize(width: 1440, height: 900)
        )
        let saved = await coordinator.finishRecording(result, cursorTelemetryURL: nil, completion: .save)
        let url = try XCTUnwrap(saved)
        XCTAssertEqual(url.pathExtension, "mp4")
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL)
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let size = try await track.load(.naturalSize)
        let fps = try await track.load(.nominalFrameRate)
        XCTAssertEqual(size, CGSize(width: 1728, height: 1080))
        XCTAssertEqual(fps, 24, accuracy: 0.1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(settings.exportQuality, .web)
    }

    func testDirectGIFKeepsTheSelectedSizeAndFrameTiming() async throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.setExportLocation(directory)
        settings.exportQuality = .web
        let coordinator = RecordingCoordinator(settings: settings)
        let source = try EditorVideoFixture.make(
            frames: (0..<12).map { (Int64($0), UInt8($0 * 20)) },
            timescale: 25, width: 1080, height: 540
        )
        defer { try? FileManager.default.removeItem(at: source) }
        let result = RecordingResult(
            fileURL: source, duration: 0.48, format: .gif, size: CGSize(width: 1440, height: 720)
        )
        let saved = await coordinator.finishRecording(result, cursorTelemetryURL: nil, completion: .save)
        let url = try XCTUnwrap(saved)
        XCTAssertEqual(url.pathExtension, "gif")
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(gif), 12)
        let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, 0, nil))
        XCTAssertEqual(frame.width, 1080)
        XCTAssertEqual(frame.height, 540)
        for index in 0..<CGImageSourceGetCount(gif) {
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any])
            let metadata = try XCTUnwrap(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            let delay = try XCTUnwrap(metadata[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            XCTAssertEqual(delay, 0.04, accuracy: 0.001)
        }
    }

    func testSlowerGIFRatesKeepTheSourceDurationIncludingTheLastFrame() async throws {
        for rate: Int32 in [10, 15, 20] {
            let suite = "SmartCaptureTests.\(UUID().uuidString)"
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            defer {
                UserDefaults.standard.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            settings.setExportLocation(directory)
            let source = try EditorVideoFixture.make(
                frames: (0..<Int(rate)).map { (Int64($0), UInt8($0 * 10)) }, timescale: rate
            )
            defer { try? FileManager.default.removeItem(at: source) }
            let result = RecordingResult(fileURL: source, duration: 1, format: .gif, size: CGSize(width: 160, height: 120))
            let saved = await RecordingCoordinator(settings: settings)
                .finishRecording(result, cursorTelemetryURL: nil, completion: .save)
            let url = try XCTUnwrap(saved)
            let gif = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetCount(gif), Int(rate))
            var seconds = 0.0
            for index in 0..<CGImageSourceGetCount(gif) {
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any])
                let metadata = try XCTUnwrap(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
                seconds += try XCTUnwrap(metadata[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            }
            XCTAssertEqual(seconds, 1, accuracy: 0.005, "\(rate) fps")
        }
    }

    func testFailedDirectSaveKeepsAPreviewForRetryEvenWithAutoClose() async throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let source = try EditorVideoFixture.make(timescale: 24)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: source)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.setExportLocation(source) // A regular file cannot contain a recording.
        settings.quickAccessAutoClose = true
        settings.quickAccessAutoCloseInterval = 0
        let coordinator = RecordingCoordinator(settings: settings)
        let result = RecordingResult(fileURL: source, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))
        let saved = await coordinator.finishRecording(result, cursorTelemetryURL: nil, completion: .save)
        XCTAssertNil(saved)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let preview = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RecordingPreviewWindow }.first { $0.isVisible })
        defer { preview.close() }
        XCTAssertEqual(preview.state.delivery.failed, .save)
        preview.requestClose()
        XCTAssertTrue(preview.state.isConfirmingDiscard)

        settings.setExportLocation(directory)
        preview.onSave?()
        preview.requestClose()
        XCTAssertTrue(preview.state.isSaving)
        XCTAssertFalse(preview.state.isConfirmingDiscard)
        preview.onDiscard?()
        XCTAssertEqual(coordinator.openPreviewCountForTesting, 1)
        for _ in 0..<100 where FileManager.default.fileExists(atPath: source.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.map(\.pathExtension), ["mp4"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testPreviewCopyPreservesSourceUntilSaveAsSucceeds() async throws {
        let suite = "RecordingPreviewCopy.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let source = try EditorVideoFixture.make()
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).mp4")
        settings.recordingAutoCopy = false
        settings.cloudShareAutoUploadEnabled = false
        settings.setExportLocation(source)
        let coordinator = RecordingCoordinator(settings: settings)
        var copies: [URL] = []
        coordinator.copyRecordingFile = { url in
            copies.append(url)
            return copies.count > 1
        }
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            for url in copies + [source, destination] { try? FileManager.default.removeItem(at: url) }
        }
        let result = RecordingResult(fileURL: source, duration: 0.4, format: .video, size: CGSize(width: 160, height: 120))
        _ = await coordinator.finishRecording(result, cursorTelemetryURL: nil, completion: .preview)
        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)
        defer { preview.close() }
        func waitForDelivery() async throws {
            for _ in 0..<200 where preview.state.isSaving {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(preview.state.isSaving)
        }

        preview.onCopy?()
        preview.onCopy?()
        try await waitForDelivery()
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(preview.state.delivery.failed, .copy)
        preview.onCopy?()
        try await waitForDelivery()
        XCTAssertEqual(copies.count, 2)
        XCTAssertEqual(preview.state.delivery.succeeded, .copy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(coordinator.recordingPreviewWindow === preview)

        preview.onSave?()
        try await waitForDelivery()
        XCTAssertEqual(preview.state.delivery.failed, .save)
        XCTAssertNotNil(preview.state.delivery.failureReason)
        let blocked = source.appendingPathComponent("chosen.mp4")
        var choices = 0
        coordinator.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            choices += 1
            if choices == 1 { return blocked }
            XCTAssertEqual(panel.nameFieldStringValue, blocked.lastPathComponent)
            return choices == 2 ? nil : destination
        })
        func retry() {
            preview.state.delivery.retry(
                copy: { XCTFail("Unexpected copy") }, save: { XCTFail("Unexpected default save") },
                saveAs: preview.onSaveAs
            )
        }
        preview.onSaveAs?()
        try await waitForDelivery()
        XCTAssertEqual(preview.state.delivery.failed, .save)
        retry()
        XCTAssertEqual(choices, 2)
        XCTAssertEqual(preview.state.delivery.failed, .save)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        try Data([0]).write(to: destination)
        retry()
        XCTAssertEqual(choices, 3)
        try await waitForDelivery()
        XCTAssertNil(coordinator.recordingPreviewWindow)
        XCTAssertGreaterThan(try Data(contentsOf: destination).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testDirectSaveNeverReplacesAnExistingRecording() async throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let source = try EditorVideoFixture.make(timescale: 24)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: source)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.setExportLocation(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date()
        let original = Data("existing recording".utf8)
        let existing = try (0..<10).map { second in
            let url = FileNaming.generateFileURL(
                in: directory, type: .recording, format: .mp4, date: now.addingTimeInterval(Double(second))
            )
            try original.write(to: url)
            return url
        }
        let result = RecordingResult(fileURL: source, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))
        let saved = await RecordingCoordinator(settings: settings)
            .finishRecording(result, cursorTelemetryURL: nil, completion: .save)
        let url = try XCTUnwrap(saved)
        XCTAssertEqual(url.pathExtension, "mp4")
        XCTAssertFalse(existing.contains(url))
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        for file in existing { XCTAssertEqual(try Data(contentsOf: file), original) }
        let contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(contents.count, existing.count + 1)
    }

    func testClosingRecordingEditorWithoutExportRequiresDiscardBeforeDeletingSourceAndTelemetry() async throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let source = try EditorVideoFixture.make(timescale: 24)
        let cursorURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(suite).cursor.json")
        try Data("{}".utf8).write(to: cursorURL)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: cursorURL)
        }

        let settings = AppSettings(defaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.openEditor(
            tempURL: source,
            cursorTelemetryURL: cursorURL,
            showsCursor: true,
            recordingAreaSize: CGSize(width: 160, height: 120),
            outputFormat: .mp4
        )

        let openDeadline = Date(timeIntervalSinceNow: 3)
        while coordinator.editorWindow == nil && Date() < openDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let window = try XCTUnwrap(coordinator.editorWindow)
        let editorCoordinator = try XCTUnwrap(coordinator.editorCoordinator)

        editorCoordinator.isExporting = true
        XCTAssertFalse(window.windowShouldClose(window))
        editorCoordinator.isExporting = false
        XCTAssertTrue(editorCoordinator.needsRecordingSave)
        XCTAssertFalse(window.windowShouldClose(window))
        let sheet = try XCTUnwrap(window.attachedSheet)
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        XCTAssertTrue(sheet.performKeyEquivalent(with: escape))
        for _ in 0..<100 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.windowShouldClose(window))
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertThirdButtonReturn)

        let cleanupDeadline = Date(timeIntervalSinceNow: 3)
        while (FileManager.default.fileExists(atPath: source.path)
            || FileManager.default.fileExists(atPath: cursorURL.path))
            && Date() < cleanupDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertNil(coordinator.editorWindow)
        XCTAssertNil(coordinator.editorCoordinator)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cursorURL.path))
    }

    func testOpeningSecondRecordingEditorPreservesFirstUnsavedRecording() async throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let firstSource = try EditorVideoFixture.make(timescale: 24)
        let secondSource = try EditorVideoFixture.make(timescale: 24)
        let firstCursor = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(suite)-1.cursor.json")
        let secondCursor = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(suite)-2.cursor.json")
        try Data("{}".utf8).write(to: firstCursor)
        try Data("{}".utf8).write(to: secondCursor)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: firstSource)
            try? FileManager.default.removeItem(at: secondSource)
            try? FileManager.default.removeItem(at: firstCursor)
            try? FileManager.default.removeItem(at: secondCursor)
        }

        let coordinator = RecordingCoordinator(settings: AppSettings(defaults: defaults))
        coordinator.openEditor(
            tempURL: firstSource,
            cursorTelemetryURL: firstCursor,
            showsCursor: true,
            recordingAreaSize: CGSize(width: 160, height: 120),
            outputFormat: .mp4
        )
        let firstDeadline = Date(timeIntervalSinceNow: 3)
        while coordinator.openEditorCountForTesting < 1 && Date() < firstDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let firstWindow = try XCTUnwrap(coordinator.editorWindow)

        coordinator.openEditor(
            tempURL: secondSource,
            cursorTelemetryURL: secondCursor,
            showsCursor: true,
            recordingAreaSize: CGSize(width: 160, height: 120),
            outputFormat: .mp4
        )
        let secondDeadline = Date(timeIntervalSinceNow: 3)
        while coordinator.openEditorCountForTesting < 2 && Date() < secondDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let secondWindow = try XCTUnwrap(coordinator.editorWindow)

        XCTAssertEqual(coordinator.openEditorCountForTesting, 2)
        XCTAssertTrue(firstWindow !== secondWindow)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstSource.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstCursor.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondSource.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondCursor.path))

        firstWindow.close()
        let firstCloseDeadline = Date(timeIntervalSinceNow: 3)
        while (FileManager.default.fileExists(atPath: firstSource.path)
            || FileManager.default.fileExists(atPath: firstCursor.path))
            && Date() < firstCloseDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(coordinator.openEditorCountForTesting, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstSource.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstCursor.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondSource.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondCursor.path))

        secondWindow.close()
        let secondCloseDeadline = Date(timeIntervalSinceNow: 3)
        while (FileManager.default.fileExists(atPath: secondSource.path)
            || FileManager.default.fileExists(atPath: secondCursor.path))
            && Date() < secondCloseDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(coordinator.openEditorCountForTesting, 0)
        XCTAssertNil(coordinator.editorWindow)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondSource.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondCursor.path))
    }

    func testClosingRecordingPreviewWaitsForAutomaticClipboardCopyBeforeDeletingSource() async throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let source = try EditorVideoFixture.make(timescale: 24)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
        }

        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        settings.recordingAutoCopy = false
        let coordinator = RecordingCoordinator(settings: settings)

        let result = RecordingResult(fileURL: source, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))
        _ = await coordinator.finishRecording(result, cursorTelemetryURL: nil, completion: .preview)
        let previewWindow = try XCTUnwrap(coordinator.recordingPreviewWindow)

        var releaseCopy: CheckedContinuation<Bool, Never>?
        let copyTask = Task<Bool, Never> {
            await withCheckedContinuation { continuation in
                releaseCopy = continuation
            }
        }
        let continuationDeadline = Date(timeIntervalSinceNow: 2)
        while releaseCopy == nil && Date() < continuationDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        coordinator.setAutomaticClipboardCopyTaskForTesting(copyTask, for: source)

        previewWindow.onClose?()
        XCTAssertTrue(previewWindow.state.isConfirmingDiscard)
        previewWindow.onDiscard?()
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: source.path),
            "Preview close must wait for in-flight automatic clipboard copy before deleting source"
        )

        releaseCopy?.resume(returning: true)
        let deleteDeadline = Date(timeIntervalSinceNow: 3)
        while FileManager.default.fileExists(atPath: source.path) && Date() < deleteDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testUnsavedRecordingPreviewsSurviveAutoCloseAndSubsequentRecordings() async throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let firstSource = try EditorVideoFixture.make(timescale: 24)
        let secondSource = try EditorVideoFixture.make(timescale: 24)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: firstSource)
            try? FileManager.default.removeItem(at: secondSource)
        }

        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = true
        settings.quickAccessAutoCloseInterval = 0
        settings.recordingAutoCopy = false
        let coordinator = RecordingCoordinator(settings: settings)

        let first = RecordingResult(fileURL: firstSource, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))
        _ = await coordinator.finishRecording(first, cursorTelemetryURL: nil, completion: .preview)
        let firstPreview = try XCTUnwrap(coordinator.recordingPreviewWindow)

        // Auto-close must not dismiss or delete an unsaved recording preview.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(coordinator.openPreviewCountForTesting, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstSource.path))

        // Completing a second recording must keep the first unsaved preview and its source intact.
        let second = RecordingResult(fileURL: secondSource, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))
        _ = await coordinator.finishRecording(second, cursorTelemetryURL: nil, completion: .preview)
        let secondPreview = try XCTUnwrap(coordinator.recordingPreviewWindow)

        XCTAssertFalse(firstPreview === secondPreview)
        XCTAssertEqual(coordinator.openPreviewCountForTesting, 2)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstSource.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondSource.path))

        firstPreview.onDiscard?()
        XCTAssertEqual(coordinator.openPreviewCountForTesting, 2, "Discard requires a confirmation")
        firstPreview.onClose?()
        XCTAssertTrue(firstPreview.state.isConfirmingDiscard)
        firstPreview.state.isConfirmingDiscard = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstSource.path))
        firstPreview.performClose(nil)
        XCTAssertTrue(firstPreview.state.isConfirmingDiscard)
        XCTAssertEqual(coordinator.openPreviewCountForTesting, 2)
        firstPreview.onDiscard?()
        let firstCloseDeadline = Date(timeIntervalSinceNow: 3)
        while FileManager.default.fileExists(atPath: firstSource.path) && Date() < firstCloseDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(coordinator.openPreviewCountForTesting, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstSource.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondSource.path))

        secondPreview.onClose?()
        secondPreview.onDiscard?()
        let secondDeadline = Date(timeIntervalSinceNow: 3)
        while FileManager.default.fileExists(atPath: secondSource.path) && Date() < secondDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(coordinator.openPreviewCountForTesting, 0)
        XCTAssertNil(coordinator.recordingPreviewWindow)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondSource.path))
    }

    func testOwnedRecordingIsProtectedUnlessTheCurrentVersionHasASavedVideo() async throws {
        let suite = "RecordingEditorClose.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let source = try EditorVideoFixture.make(timescale: 24)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).mp4")
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let recording = RecordingCoordinator(settings: settings)
        recording.openEditor(tempURL: source, cursorTelemetryURL: nil, showsCursor: false,
                             recordingAreaSize: CGSize(width: 160, height: 120), outputFormat: .mp4)
        for _ in 0..<100 where recording.editorWindow == nil { try await Task.sleep(for: .milliseconds(20)) }
        let window = try XCTUnwrap(recording.editorWindow)
        let editor = try XCTUnwrap(recording.editorCoordinator)
        defer { window.close() }

        editor.outputFormat = .m4a
        editor.saveExport(format: editor.videoSaveFormat, presentation: .init(schedule: { $0() }, chooseURL: { panel in
            XCTAssertEqual(panel.allowedContentTypes, [EditorOutputFormat.mp4.contentType])
            return nil
        })) {
            XCTFail("A cancelled save must not close the editor")
        }
        XCTAssertEqual(editor.outputFormat, .m4a)
        editor.outputFormat = .mp4
        XCTAssertTrue(editor.needsRecordingSave)
        do {
            _ = try await editor.exportVideo(format: .mp4, quality: .maximum, destination: destination,
                                             copyToClipboard: { _ in false })
            XCTFail("Failed clipboard writes must not announce success")
        } catch {
            XCTAssertEqual(error.localizedDescription, String(localized: "Copy failed"))
        }
        XCTAssertNil(editor.lastExportBanner)
        XCTAssertFalse(editor.isExporting)
        XCTAssertTrue(editor.needsRecordingSave)
        try FileManager.default.removeItem(at: destination)
        _ = try await editor.exportVideo(format: .mp4, quality: .maximum, destination: destination,
                                         copyToClipboard: { _ in true })
        XCTAssertEqual(editor.lastExportBanner?.copiedToClipboard, true)
        XCTAssertTrue(editor.needsRecordingSave)
        try FileManager.default.removeItem(at: destination)
        _ = try await editor.exportVideo(format: .mp4, quality: .maximum, destination: destination)
        editor.dismissExportBanner()
        XCTAssertTrue(window.windowShouldClose(window))
        let saved = editor.project
        editor.project.markers.append(.init(time: 0.1, label: "Marker"))
        XCTAssertTrue(editor.needsRecordingSave)
        editor.project = saved
        XCTAssertFalse(editor.needsRecordingSave)
        let savedBytes = try Data(contentsOf: destination)
        try Data(repeating: 0, count: savedBytes.count).write(to: destination, options: .atomic)
        XCTAssertTrue(editor.needsRecordingSave, "A different file at the same path must not authorize deleting this recording")
        _ = try await editor.exportVideo(format: .mp4, quality: .maximum, destination: destination)
        XCTAssertFalse(editor.needsRecordingSave)
        try Data().write(to: destination)
        XCTAssertTrue(editor.needsRecordingSave, "A truncated export is no longer a recoverable copy")
        try FileManager.default.removeItem(at: destination)
        XCTAssertTrue(editor.needsRecordingSave)
    }

    func testCancelledRestartWithAnEditingTeleprompterRestoresTheTakeAfterOneEscape() async throws {
        let suite = "RecordingCountdown.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.showCountdown = true
        settings.teleprompterText = ""
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false
        let source = try EditorVideoFixture.make()
        let recording = RecordingCoordinator(settings: settings)
        defer {
            recording.cancelPendingRecordingFlowForTesting()
            recording.hideRecordingUIForTesting()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
        }
        recording.startRecordingFlow(
            withSelectedArea: CGRect(x: 40, y: 40, width: 640, height: 360), screen: try XCTUnwrap(NSScreen.main)
        )
        let request = try XCTUnwrap(recording.toolbarWindowForTesting).toolbarState.request()
        recording.startRecorderForTesting = { _, _ in
            XCTFail("Escape should prevent the next recorder from starting")
            throw CancellationError()
        }
        recording.startRecordingForTesting(request)
        recording.cancelPendingRecordingFlowForTesting()
        recording.toggleTeleprompter()
        let result = RecordingResult(fileURL: source, duration: 0.4, format: .video, size: CGSize(width: 160, height: 120))
        recording.restartAfterStop(result, request: request)
        XCTAssertTrue(try XCTUnwrap(recording.teleprompterWindowForTesting).state.isEditing)
        recording.cancelPendingRecordingFlowForTesting()
        for _ in 0..<100 where recording.recordingPreviewWindow == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let preview = try XCTUnwrap(recording.recordingPreviewWindow)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        preview.requestClose()
        preview.onDiscard?()
    }

    func testFailedRestartRestoresAnEditorRecordingWithItsCursorPolicy() async throws {
        let suite = "RecordingRestartEditor.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.showCountdown = false
        settings.showCursor = true
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false
        let source = try EditorVideoFixture.make()
        let telemetry = source.appendingPathExtension("cursor.json")
        let track = CursorTelemetryData(
            recordingAreaWidth: 160, recordingAreaHeight: 120,
            events: [CursorEvent(timestamp: 0.1, x: 0.4, y: 0.5, type: .move)]
        )
        try JSONEncoder().encode(track).write(to: telemetry)
        let recording = RecordingCoordinator(settings: settings)
        defer {
            recording.editorWindow?.close()
            recording.hideRecordingUIForTesting()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: telemetry)
            try? FileManager.default.removeItem(at: source)
        }
        let request = RecordingRequest(
            profile: settings.recordingProfile(for: .mp4), completion: .edit,
            cameraEnabled: false, cameraDeviceID: nil, micEnabled: false,
            microphoneDeviceID: nil, systemAudioEnabled: false
        )
        recording.startRecorderForTesting = { config, _ in XCTAssertFalse(config.showCursor) }
        recording.startRecordingForTesting(request)
        await recording.recordingStartupTaskForTesting?.value
        XCTAssertNil(recording.cursorTelemetryForTesting, "An idle recorder must not monitor the user's input")
        let marker = recording.recordMarker(at: 0.1)
        settings.showCursor = false
        recording.startRecorderForTesting = { _, _ in throw RecordingError.writerFailedToStart }
        let result = RecordingResult(fileURL: source, duration: 0.4, format: .video, size: CGSize(width: 160, height: 120))
        recording.restartAfterStop(result, request: request, cursorTelemetryURL: telemetry)
        await recording.recordingStartupTaskForTesting?.value
        for _ in 0..<100 where recording.editorWindow == nil && recording.recordingPreviewWindow == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(recording.recordingPreviewWindow)
        let editor = try XCTUnwrap(recording.editorCoordinator)
        XCTAssertEqual(editor.project.sourceVideoURL, source)
        XCTAssertEqual(editor.project.cursorTelemetryURL, telemetry)
        XCTAssertEqual(editor.project.markers, [marker])
        await editor.waitForTelemetryReady()
        XCTAssertNotNil(editor.cursorOverlayProvider)
        XCTAssertTrue(editor.shouldRenderCursorOverlay)
        XCTAssertTrue(editor.needsRecordingSave)
    }

    func testDiscardAndRestartPreservesTelemetrySnapshotOnFailedRestart() async throws {
        let suite = "RecordingDiscardRestartSidecars.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.showCountdown = false
        settings.showCursor = true
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false
        let source = try EditorVideoFixture.make()
        let recording = RecordingCoordinator(settings: settings)
        defer {
            recording.editorWindow?.close()
            recording.hideRecordingUIForTesting()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
        }

        let request = RecordingRequest(
            profile: settings.recordingProfile(for: .mp4), completion: .edit,
            cameraEnabled: false, cameraDeviceID: nil, micEnabled: false,
            microphoneDeviceID: nil, systemAudioEnabled: false
        )
        let telemetry = CursorTelemetry(recordingRect: CGRect(x: 0, y: 0, width: 160, height: 120))
        telemetry.start()
        defer { telemetry.stop() }
        telemetry.recordKeystroke(label: "⌘K", isCommand: true)
        recording.cursorTelemetryForTesting = telemetry

        let result = RecordingResult(fileURL: source, duration: 0.4, format: .video, size: CGSize(width: 160, height: 120))
        recording.stopRecorderForTesting = { result }
        recording.startRecorderForTesting = { _, _ in throw RecordingError.writerFailedToStart }

        recording.executeConfirmedDiscard(.restart, request: request)

        for _ in 0..<150 where recording.editorCoordinator == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let editor = try XCTUnwrap(recording.editorCoordinator)
        let restoredTelemetryURL = try XCTUnwrap(
            editor.project.cursorTelemetryURL,
            "Failed restart must restore captured cursor/keystroke telemetry instead of discarding it"
        )
        defer { try? FileManager.default.removeItem(at: restoredTelemetryURL) }
        let loaded = try CursorTelemetry.load(from: restoredTelemetryURL)
        XCTAssertEqual(loaded.keystrokes?.map(\.label), ["⌘K"])
    }

    func testRecoverInterruptedRecordingWithSidecarsReopensEditorWithoutDeletingSidecars() async throws {
        let suite = "InterruptedRecoverySidecars.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        let source = try EditorVideoFixture.make()
        let camera = try EditorVideoFixture.make()
        let telemetryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-recovered-telemetry-\(UUID().uuidString).cursor.json")
        let track = CursorTelemetryData(
            recordingAreaWidth: 160,
            recordingAreaHeight: 120,
            events: [CursorEvent(timestamp: 0.1, x: 0.5, y: 0.5, type: .move)],
            keystrokes: [KeystrokeEvent(timestamp: 0.2, label: "⌘S", isCommand: true)]
        )
        try CursorTelemetry.save(track, to: telemetryURL)

        InterruptedRecording.mark(
            source,
            cursorTelemetryURL: telemetryURL,
            cameraVideoURL: camera,
            showsCursor: true,
            recordingAreaSize: CGSize(width: 160, height: 120),
            defaults: defaults
        )

        let recording = RecordingCoordinator(settings: settings)
        defer {
            recording.editorWindow?.close()
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: camera)
            try? FileManager.default.removeItem(at: telemetryURL)
        }

        recording.recoverInterruptedRecording(defaults: defaults)

        for _ in 0..<150 where recording.editorCoordinator == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let editor = try XCTUnwrap(recording.editorCoordinator)
        XCTAssertEqual(editor.project.sourceVideoURL, source)
        XCTAssertEqual(editor.project.cursorTelemetryURL, telemetryURL)
        XCTAssertEqual(editor.project.cameraVideoURL, camera)
        XCTAssertTrue(editor.project.cameraOverlay.enabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: telemetryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: camera.path))
    }

    func testRestoredPreviewKeepsItsDisplayWhenANewSelectionStarts() async throws {
        let screens = NSScreen.screens
        try XCTSkipUnless(screens.count >= 2, "Requires two displays.")
        let suite = "RecordingPreviewDisplay.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.showCountdown = true
        settings.quickAccessFollowsPointer = false
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false
        let source = try EditorVideoFixture.make()
        let recording = RecordingCoordinator(settings: settings)
        defer {
            recording.cancelPendingRecordingFlowForTesting()
            recording.hideRecordingUIForTesting()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
        }
        let rect = CGRect(x: 40, y: 40, width: 640, height: 360)
        recording.startRecordingFlow(withSelectedArea: rect, screen: screens[0])
        let request = try XCTUnwrap(recording.toolbarWindowForTesting).toolbarState.request()
        recording.cancelPendingRecordingFlowForTesting()
        let result = RecordingResult(fileURL: source, duration: 0.4, format: .video, size: CGSize(width: 160, height: 120))
        recording.restartAfterStop(result, request: request)
        recording.cancelPendingRecordingFlowForTesting()
        recording.startRecordingFlow(withSelectedArea: rect, screen: screens[1])
        guard case .displayArea(let id, _) = recording.selectedTargetForTesting else {
            return XCTFail("The second selection did not open")
        }
        XCTAssertEqual(id, screens[1].displayID)
        for _ in 0..<100 where recording.recordingPreviewWindow == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let preview = try XCTUnwrap(recording.recordingPreviewWindow)
        XCTAssertEqual(preview.targetScreen.displayID, screens[0].displayID)
        preview.requestClose()
        preview.onDiscard?()
    }

    func testRestartPreservesPreviousTakeUntilTheNewRecorderStarts() async throws {
        for outcome in ["failure", "cancel", "success"] {
            let suite = "RecordingRestart.\(UUID().uuidString)"
            let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            settings.showCountdown = outcome == "cancel"
            settings.recordingAutoCopy = false
            settings.cloudShareAutoUploadEnabled = false
            let source = try EditorVideoFixture.make(timescale: 24)
            let recording = RecordingCoordinator(settings: settings)
            defer {
                recording.hideRecordingUIForTesting()
                UserDefaults.standard.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: source)
            }
            recording.availableCameraDeviceIDsProviderForTesting = { ["mock-camera"] }
            recording.selectCameraOnlyForRecording()
            let request = try XCTUnwrap(recording.toolbarWindowForTesting).toolbarState.request()
            recording.startRecorderForTesting = { _, _ in }
            recording.startRecordingForTesting(request)
            if outcome == "cancel" {
                recording.cancelPendingRecordingFlowForTesting()
            } else {
                await recording.recordingStartupTaskForTesting?.value
            }
            recording.startRecorderForTesting = { _, _ in
                XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
                XCTAssertNotEqual(outcome, "cancel")
                if outcome == "failure" { throw CocoaError(.fileWriteUnknown) }
            }
            let result = RecordingResult(fileURL: source, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))
            recording.restartAfterStop(result, request: request)
            if outcome == "cancel" { recording.cancelPendingRecordingFlowForTesting() }
            await recording.recordingStartupTaskForTesting?.value
            if outcome == "success" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
                XCTAssertNil(recording.recordingPreviewWindow)
            } else {
                for _ in 0..<100 where recording.recordingPreviewWindow == nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let preview = try XCTUnwrap(recording.recordingPreviewWindow)
                XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
                preview.requestClose()
                preview.onDiscard?()
            }
        }
    }

    func testDiscardPromptsDefaultToKeepingTheRecording() {
        for action in [RecordingCoordinator.DiscardAction.restart, .delete] {
            let prompt = RecordingCoordinator.discardPrompt(for: action)
            XCTAssertEqual(prompt.action, action)
            XCTAssertEqual(prompt.cancelTitle, String(localized: "Cancel"))
            XCTAssertFalse(prompt.title.isEmpty)
            XCTAssertFalse(prompt.confirmTitle.isEmpty)
        }
    }

    func testToolbarRecordingChangesNotifyPreferencesViewModel() throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let viewModel = PreferencesViewModel(settings: settings, permissionManager: PermissionManager())

        let formatChanged = OSAllocatedUnfairLock(initialState: false)
        let completionChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = viewModel.recordingFormat
        } onChange: {
            formatChanged.withLock { $0 = true }
        }
        withObservationTracking {
            _ = viewModel.recordingCompletion
        } onChange: {
            completionChanged.withLock { $0 = true }
        }

        let state = RecordingToolbarState(settings: settings, availableMicDeviceIDs: [], defaultMicDeviceID: nil)
        state.format = .gif
        state.completion = .save
        _ = state.request()

        XCTAssertTrue(formatChanged.withLock { $0 })
        XCTAssertTrue(completionChanged.withLock { $0 })
        XCTAssertEqual(viewModel.recordingFormat, .gif)
        XCTAssertEqual(viewModel.recordingCompletion, .save)
    }

    func testFreshInstallIgnoresAppendSubtitleAndResetPreservesIt() throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var bindings: [KeyboardShortcuts.Name: KeyboardShortcuts.Shortcut] = [:]
        CaptureShortcuts.installIfNeeded(defaults: defaults, storedNames: [.appendSubtitle]) { name, shortcut in
            bindings[name] = shortcut
        }
        XCTAssertEqual(bindings, CaptureShortcuts.primary)

        let subtitleShortcut = KeyboardShortcuts.Shortcut(.return, modifiers: [.option, .shift])
        bindings[.appendSubtitle] = subtitleShortcut
        bindings[.captureArea] = .init(.k, modifiers: [.option, .command])
        CaptureShortcuts.applyTwoShortcuts { name, shortcut in
            bindings[name] = shortcut
        }
        XCTAssertEqual(bindings[.appendSubtitle], subtitleShortcut)
        XCTAssertNil(bindings[.captureArea])
        XCTAssertEqual(bindings[.captureAllInOne], CaptureShortcuts.primary[.captureAllInOne])
        XCTAssertEqual(bindings[.recordScreen], CaptureShortcuts.primary[.recordScreen])
    }

    func testRecordingToolbarStateRestoresMicWithoutMountingView() throws {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.recordingFormat = .gif
        settings.recordingMicEnabled = true
        settings.recordingMicDeviceID = "usb-mic"

        let state = RecordingToolbarState(
            settings: settings,
            availableMicDeviceIDs: ["built-in", "usb-mic"],
            defaultMicDeviceID: "built-in"
        )
        XCTAssertTrue(state.micEnabled)
        XCTAssertEqual(state.selectedMicID, "usb-mic")

        let gifRequest = state.request()
        XCTAssertFalse(gifRequest.micEnabled)
        XCTAssertNil(gifRequest.microphoneDeviceID)

        state.format = .mp4
        let mp4Request = state.request()
        XCTAssertTrue(mp4Request.micEnabled)
        XCTAssertEqual(mp4Request.microphoneDeviceID, "usb-mic")
    }
}
