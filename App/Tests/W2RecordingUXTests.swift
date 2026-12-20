import AppKit
import AVFoundation
import CaptureKit
import EditorKit
import ExportKit
import KeyboardShortcuts
import os
@testable import RecordingKit
import SharedKit
import ShareKit
import XCTest
@testable import Capso

@MainActor
final class W2RecordingUXTests: XCTestCase {

    // MARK: - 1. Interactive Selection Border Resize & Move

    func testSelectionBorderHitTestCornersEdgesRimAndClickThroughInterior() {
        let rect = CGRect(x: 100, y: 100, width: 400, height: 300)

        // 4 corners
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 400), selectionRect: rect), .resize(.topLeft))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 500, y: 400), selectionRect: rect), .resize(.topRight))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 500, y: 100), selectionRect: rect), .resize(.bottomRight))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 100), selectionRect: rect), .resize(.bottomLeft))

        // 4 edge midpoints
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 400), selectionRect: rect), .resize(.top))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 100), selectionRect: rect), .resize(.bottom))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 250), selectionRect: rect), .resize(.left))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 500, y: 250), selectionRect: rect), .resize(.right))

        // Border rim between corner and midpoint triggers move
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 200, y: 400), selectionRect: rect), .move)
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 180), selectionRect: rect), .move)

        // Interior stays click-through (nil)
        XCTAssertNil(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 250), selectionRect: rect))
        XCTAssertNil(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 150, y: 150), selectionRect: rect))
    }

    func testSelectionBorderDragResizeAndMoveClampToScreenBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let initial = CGRect(x: 100, y: 100, width: 400, height: 300)

        // Resize top-right outward
        let resized = SelectionBorderGeometry.applyDrag(
            target: .resize(.topRight),
            initialRect: initial,
            startPoint: CGPoint(x: 500, y: 400),
            currentPoint: CGPoint(x: 620, y: 480),
            bounds: bounds
        )
        XCTAssertEqual(resized, CGRect(x: 100, y: 100, width: 520, height: 380))

        // Resize below minimum clamps to minSelectionSize
        let tiny = SelectionBorderGeometry.applyDrag(
            target: .resize(.right),
            initialRect: initial,
            startPoint: CGPoint(x: 500, y: 250),
            currentPoint: CGPoint(x: 105, y: 250),
            bounds: bounds
        )
        XCTAssertEqual(tiny.width, SelectionBorderGeometry.minSelectionSize.width)

        // Move rim past screen edge clamps within bounds
        let moved = SelectionBorderGeometry.applyDrag(
            target: .move,
            initialRect: initial,
            startPoint: CGPoint(x: 200, y: 400),
            currentPoint: CGPoint(x: 1600, y: 1200),
            bounds: bounds
        )
        XCTAssertEqual(moved.maxX, bounds.maxX)
        XCTAssertEqual(moved.maxY, bounds.maxY)
        XCTAssertEqual(moved.size, initial.size)
    }

    func testSelectionBorderUpdateSyncsCoordinatorRectTargetAndToolbar() throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)

        let initialViewRect = CGRect(x: 100, y: 100, width: 400, height: 300)
        coordinator.startRecordingFlow(withSelectedArea: initialViewRect, screen: screen)

        let border = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertFalse(border.ignoresMouseEvents)
        XCTAssertFalse(border.canBecomeKey)
        XCTAssertFalse(border.canBecomeMain)
        XCTAssertFalse(border.hidesOnDeactivate)

        let updatedGlobalRect = CGRect(
            x: screen.frame.origin.x + 140,
            y: screen.frame.origin.y + 160,
            width: 640,
            height: 360
        )
        coordinator.handleInteractiveSelectionBorderChanged(updatedGlobalRect, on: screen, persistLastArea: true)

        XCTAssertEqual(toolbar.toolbarState.sourceSize, CGSize(width: 640, height: 360))
        XCTAssertEqual(coordinator.selectedRectForTesting.size, CGSize(width: 640, height: 360))
        XCTAssertEqual(
            coordinator.selectedTargetForTesting,
            .displayArea(displayID: screen.displayID, rect: coordinator.selectedRectForTesting)
        )
        XCTAssertEqual(
            settings.lastRecordingArea,
            .area(rect: CGRect(x: 140, y: 160, width: 640, height: 360), screenID: screen.displayID)
        )
    }

    // MARK: - 2. Camera-Only Mode & Teleprompter & Codec

    func testCameraOnlyModePresentAndShortcutRoutesToCameraOnlyTarget() throws {
        XCTAssertTrue(RecordingSelectionMode.allCases.contains(.cameraOnly))
        XCTAssertEqual(RecordingSelectionMode.cameraOnly.shortcut, "C")

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        var selectedModes: [RecordingSelectionMode] = []
        let modeWindow = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: .area,
            canUseLastArea: false,
            onSelect: { selectedModes.append($0) },
            onCancel: {}
        )
        defer { modeWindow.close() }

        let keyC = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: modeWindow.windowNumber,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))
        modeWindow.keyDown(with: keyC)
        XCTAssertEqual(selectedModes, [.cameraOnly])

        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.availableCameraDeviceIDsProviderForTesting = { ["mock-webcam-1", "mock-webcam-2"] }

        coordinator.selectCameraOnlyForRecording()

        XCTAssertEqual(coordinator.selectedTargetForTesting, .cameraOnly(deviceID: "mock-webcam-1"))
        XCTAssertNil(coordinator.selectionBorderWindowForTesting)
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertTrue(toolbar.toolbarState.isCameraOnly)
        XCTAssertEqual(toolbar.toolbarState.selectedCameraID, "mock-webcam-1")
        XCTAssertFalse(toolbar.toolbarState.systemAudioEnabled)
    }

    func testToolbarPersistsVideoCodecAndPassesCodecAndCameraOnlyTargetToRecorder() async throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false

        let state = RecordingToolbarState(
            settings: settings,
            availableMicDeviceIDs: [],
            defaultMicDeviceID: nil
        )
        let desiredCodec: VideoCodec = VideoCodec.hevc.isHardwareSupported ? .hevc : .h264
        state.codec = desiredCodec
        XCTAssertEqual(settings.recordingVideoCodec, desiredCodec)

        let req = state.request()
        XCTAssertEqual(req.codec, desiredCodec)

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.availableCameraDeviceIDsProviderForTesting = { ["studio-cam"] }
        coordinator.selectCameraOnlyForRecording()

        var capturedConfig: RecordingConfig?
        var capturedExcludes: [CGWindowID] = []
        coordinator.startRecorderForTesting = { config, excludeIDs in
            capturedConfig = config
            capturedExcludes = excludeIDs
        }

        coordinator.toggleTeleprompter()
        let teleprompter = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        XCTAssertEqual(teleprompter.sharingType, .none)

        let toolbarReq = try XCTUnwrap(coordinator.toolbarWindowForTesting).toolbarState.request()
        coordinator.startRecordingForTesting(toolbarReq)
        await coordinator.recordingStartupTaskForTesting?.value

        let config = try XCTUnwrap(capturedConfig)
        XCTAssertEqual(config.target, .cameraOnly(deviceID: "studio-cam"))
        XCTAssertEqual(config.codec, desiredCodec)
        XCTAssertFalse(config.captureSystemAudio)
        XCTAssertTrue(capturedExcludes.contains(CGWindowID(teleprompter.windowNumber)))
        coordinator.hideRecordingUIForTesting()
    }

    func testTeleprompterPersistenceSpacePauseResumeAndTopCenterSnap() async throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.teleprompterText = "Hello viewers, welcome to Capso."
        settings.teleprompterFontSize = 28
        settings.teleprompterSpeed = 60

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let window = TeleprompterWindow(screen: screen, settings: settings)
        defer { window.close() }

        XCTAssertEqual(window.sharingType, .none)
        XCTAssertEqual(window.minSize, TeleprompterWindow.minimumSize)
        for editing in [true, false] {
            window.state.isEditing = editing
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            window.setFrame(NSRect(x: 0, y: 0, width: 380, height: 1), display: true)
            XCTAssertEqual(window.contentMinSize, TeleprompterWindow.minimumSize)
            XCTAssertGreaterThanOrEqual(window.frame.height, TeleprompterWindow.minimumSize.height)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(window.contentView?.subviews.first).bounds.height, 150)
        }
        XCTAssertEqual(window.state.scriptText, "Hello viewers, welcome to Capso.")
        XCTAssertEqual(window.state.fontSize, 28)
        XCTAssertEqual(window.state.scrollSpeed, 60)
        XCTAssertFalse(window.state.isEditing)
        XCTAssertFalse(window.state.isScrolling)

        // Mutating state persists back to AppSettings
        window.state.scriptText = "Updated script line"
        window.state.fontSize = 32
        window.state.scrollSpeed = 80
        XCTAssertEqual(settings.teleprompterText, "Updated script line")
        XCTAssertEqual(settings.teleprompterFontSize, 32)
        XCTAssertEqual(settings.teleprompterSpeed, 80)

        // Space toggles scrolling when not editing
        let spaceEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: 49
        ))
        window.keyDown(with: spaceEvent)
        XCTAssertTrue(window.state.isScrolling)

        window.state.maxScrollOffset = 200
        window.state.advanceScroll(byDeltaTime: 1.0)
        XCTAssertEqual(window.state.scrollOffset, 80, accuracy: 0.01)

        // Space again pauses
        window.keyDown(with: spaceEvent)
        XCTAssertFalse(window.state.isScrolling)

        // Snap to top-center near webcam geometry
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 944)
        let snapped = TeleprompterWindow.topCenterFrame(size: NSSize(width: 540, height: 220), visibleFrame: visible)
        XCTAssertEqual(snapped.midX, visible.midX, accuracy: 0.5)
        XCTAssertEqual(snapped.maxY, visible.maxY - 6, accuracy: 0.5)
    }

    // MARK: - 3. Recording Markers (⌃⌥M)

    func testRapidMarkersKeepTheSameWindowAndContentSize() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let hud = RecordingMarkerHUDWindow(markerIndex: 1, timestamp: 0, anchorFrame: nil, screen: screen)
        defer { hud.close() }
        let host = try XCTUnwrap(hud.contentView)
        let frame = hud.frame
        for index in [2, 12, 123, 1234] {
            hud.update(markerIndex: index, timestamp: Double(index) * 5)
            hud.flash()
            await Task.yield()
            hud.layoutIfNeeded()
            XCTAssertTrue(host === hud.contentView)
            XCTAssertEqual(hud.frame, frame)
        }
    }

    func testRepeatedStopDoesNotClearTheTakeBeingFinalized() async throws {
        let suite = "Stopping.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let coordinator = RecordingCoordinator(settings: AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
        }
        let marker = coordinator.recordMarker(at: 1.25)
        coordinator.recorder.state = .stopping
        coordinator.stopRecording()
        await Task { @MainActor in }.value
        XCTAssertEqual(coordinator.recordedMarkers, [marker])
        XCTAssertNotNil(coordinator.markerHUDWindowForTesting)
    }

    func testRecordingMarkerShortcutDefaultAndMarkerCaptureFlow() async throws {
        XCTAssertEqual(
            KeyboardShortcuts.Name.addRecordingMarker.initialShortcut,
            KeyboardShortcuts.Shortcut(.m, modifiers: [.control, .option])
        )

        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let source = try EditorVideoFixture.make(timescale: 24)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
        }
        let settings = AppSettings(defaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)

        let m1 = coordinator.recordMarker(at: 1.25)
        let m2 = coordinator.recordMarker(at: 4.5)
        XCTAssertEqual(coordinator.recordedMarkers.count, 2)
        XCTAssertEqual(m1.time, 1.25, accuracy: 0.001)
        XCTAssertEqual(m2.time, 4.5, accuracy: 0.001)

        let hud = try XCTUnwrap(coordinator.markerHUDWindowForTesting)
        XCTAssertEqual(hud.sharingType, .none)
        XCTAssertTrue(hud.ignoresMouseEvents)

        let result = RecordingResult(fileURL: source, duration: 5.0, format: .video, size: CGSize(width: 160, height: 120))
        _ = await coordinator.finishRecording(
            result,
            cursorTelemetryURL: nil,
            completion: .edit,
            markers: coordinator.recordedMarkers
        )

        let deadline = Date(timeIntervalSinceNow: 3)
        while coordinator.editorCoordinator == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let editor = try XCTUnwrap(coordinator.editorCoordinator)
        XCTAssertEqual(editor.project.markers, [m1, m2])
        coordinator.editorWindow?.close()
        coordinator.hideRecordingUIForTesting()
    }

    // MARK: - 4. Recording Preview Playback & Open-in-Editor

    func testRecordingPreviewPlaybackToggleAndEditOpensEditorWithShowsCursorFalse() async throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let source = try EditorVideoFixture.make(timescale: 24)
        let cursorURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(suite).cursor.json")
        try Data("{}".utf8).write(to: cursorURL)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: cursorURL)
        }

        let settings = AppSettings(defaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)
        let marker = RecordingMarker(time: 0.1, label: "Marker 1")
        let result = RecordingResult(fileURL: source, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))

        _ = await coordinator.finishRecording(
            result,
            cursorTelemetryURL: cursorURL,
            completion: .preview,
            markers: [marker]
        )

        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)

        // Inline AVPlayer playback toggle
        XCTAssertFalse(preview.state.isPlaying)
        preview.state.togglePlayback(url: source)
        XCTAssertTrue(preview.state.isPlaying)
        XCTAssertNotNil(preview.state.player)
        preview.state.togglePlayback(url: source)
        XCTAssertFalse(preview.state.isPlaying)

        // Click Edit -> closes preview and opens editor with showsCursor == false + telemetry + markers
        preview.onEdit?()

        let deadline = Date(timeIntervalSinceNow: 3)
        while coordinator.editorCoordinator == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(coordinator.openPreviewCountForTesting, 0)
        let editor = try XCTUnwrap(coordinator.editorCoordinator)
        XCTAssertFalse(editor.project.showsCursor)
        XCTAssertEqual(editor.project.cursorTelemetryURL, cursorURL)
        XCTAssertEqual(editor.project.markers, [marker])
        XCTAssertTrue(editor.project.ownsSourceFile)
        XCTAssertTrue(editor.canAutoZoom)
        XCTAssertFalse(editor.shouldRenderCursorOverlay)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))

        coordinator.editorWindow?.close()
    }

    // MARK: - 5. Open Local Video

    func testSupportedLocalVideoFormatsAndNonDestructiveEditorClose() async throws {
        XCTAssertTrue(RecordingCoordinator.isSupportedLocalVideoURL(URL(fileURLWithPath: "/tmp/demo.mov")))
        XCTAssertTrue(RecordingCoordinator.isSupportedLocalVideoURL(URL(fileURLWithPath: "/tmp/demo.mp4")))
        XCTAssertTrue(RecordingCoordinator.isSupportedLocalVideoURL(URL(fileURLWithPath: "/tmp/demo.m4v")))
        XCTAssertTrue(RecordingCoordinator.isSupportedLocalVideoURL(URL(fileURLWithPath: "/tmp/DEMO.MP4")))
        XCTAssertFalse(RecordingCoordinator.isSupportedLocalVideoURL(URL(fileURLWithPath: "/tmp/photo.png")))
        XCTAssertFalse(RecordingCoordinator.isSupportedLocalVideoURL(URL(fileURLWithPath: "/tmp/notes.txt")))

        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let localVideo = try EditorVideoFixture.make(timescale: 24)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: localVideo)
        }

        let settings = AppSettings(defaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.openVideoPanelURLsProvider = { [localVideo] }

        coordinator.openVideoFileWithPanel()

        let openDeadline = Date(timeIntervalSinceNow: 3)
        while coordinator.editorCoordinator == nil && Date() < openDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let editor = try XCTUnwrap(coordinator.editorCoordinator)
        let editorWindow = try XCTUnwrap(coordinator.editorWindow)

        XCTAssertFalse(editor.project.ownsSourceFile)
        XCTAssertFalse(editor.needsRecordingSave)
        XCTAssertTrue(editorWindow.windowShouldClose(editorWindow))
        XCTAssertNil(editorWindow.attachedSheet)
        XCTAssertFalse(editor.project.showsCursor)
        XCTAssertEqual(editor.project.sourceVideoURL, localVideo)

        // Closing the editor MUST NEVER delete a local user video!
        editorWindow.close()
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertEqual(coordinator.openEditorCountForTesting, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: localVideo.path))
    }

    // MARK: - 6. Pause/Resume Telemetry Coordination & HEVC Export Preservation

    func testControlsPauseResumeRoutesThroughCoordinatorAndPausesCursorTelemetry() async throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.startRecorderForTesting = { [weak coordinator] _, _ in
            coordinator?.recorder.state = .recording
        }

        coordinator.startRecordingFlow(withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300), screen: screen)
        let request = try XCTUnwrap(coordinator.toolbarWindowForTesting).toolbarState.request()
        coordinator.startRecordingForTesting(request)
        await coordinator.recordingStartupTaskForTesting?.value

        let controls = try XCTUnwrap(coordinator.controlsWindowForTesting)
        let telemetry = try XCTUnwrap(coordinator.cursorTelemetryForTesting)
        XCTAssertEqual(coordinator.recorder.state, .recording)
        XCTAssertFalse(telemetry.isPaused)

        controls.onPauseForTesting()
        XCTAssertEqual(coordinator.recorder.state, .paused)
        XCTAssertTrue(telemetry.isPaused)

        controls.onResumeForTesting()
        XCTAssertEqual(coordinator.recorder.state, .recording)
        XCTAssertFalse(telemetry.isPaused)

        coordinator.recorder.state = .idle
        coordinator.hideRecordingUIForTesting()
    }

    func testExportOptionsPreserveHEVCCodecFromCurrentRequestAndSettings() async throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.recordingVideoCodec = .hevc

        let coordinator = RecordingCoordinator(settings: settings)
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).mp4")

        // Falls back to settings.recordingVideoCodec when no active request exists
        let settingsOptions = coordinator.makeExportOptions(format: .video, destination: dest)
        XCTAssertEqual(settingsOptions.codec, .hevc)

        // Uses currentRequest.codec when set, even if settings changed afterward
        coordinator.availableCameraDeviceIDsProviderForTesting = { ["studio-cam"] }
        coordinator.selectCameraOnlyForRecording()
        coordinator.startRecorderForTesting = { _, _ in }

        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        toolbar.toolbarState.codec = .hevc
        let req = toolbar.toolbarState.request()
        coordinator.startRecordingForTesting(req)
        await coordinator.recordingStartupTaskForTesting?.value

        settings.recordingVideoCodec = .h264
        let requestOptions = coordinator.makeExportOptions(format: .video, destination: dest)
        XCTAssertEqual(requestOptions.codec, .hevc)

        coordinator.hideRecordingUIForTesting()
    }

    // MARK: - 7. Performance Fixes (Single-Flight Export, Border Outset, Camera Menu, KeyPress HUD, Teleprompter)

    func testFinishRecordingSingleFlightExportsOnceAcrossSaveClipboardAndUpload() async throws {
        final class CountingShareDestination: ShareDestination, @unchecked Sendable {
            private let state = OSAllocatedUnfairLock<(uploads: Int, uploadedPaths: [String])>(initialState: (0, []))
            var uploadCount: Int { state.withLock { $0.uploads } }
            var uploadedPaths: [String] { state.withLock { $0.uploadedPaths } }

            func upload(file: URL, key: String, contentType: String) async throws -> URL {
                XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
                state.withLock {
                    $0.uploads += 1
                    $0.uploadedPaths.append(file.path)
                }
                return publicURL(for: key)
            }

            nonisolated func publicURL(for key: String) -> URL {
                URL(string: "https://share.example.com/\(key)")!
            }

            func delete(key: String) async throws {}
            func validateConfig() async throws {}
        }

        let suite = "W2RecordingUXTests.SingleFlight.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("source.mov")
        try Data("raw-recording-bytes".utf8).write(to: source)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(tempDir)
        settings.recordingAutoCopy = true
        settings.cloudShareAutoUploadEnabled = true

        let shareDest = CountingShareDestination()
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.shareCoordinator = ShareCoordinator(destination: shareDest)

        let exportCalls = OSAllocatedUnfairLock(initialState: 0)
        let exportedArtifactPaths = OSAllocatedUnfairLock<[String]>(initialState: [])
        coordinator.exportRecordingArtifact = { _, options, progress in
            exportCalls.withLock { $0 += 1 }
            try Data("exported-mp4-bytes".utf8).write(to: options.destination)
            exportedArtifactPaths.withLock { $0.append(options.destination.path) }
            progress?(1.0)
            return options.destination
        }

        var clipboardFilePath: String?
        coordinator.copyRecordingFile = { url in
            clipboardFilePath = url.path
            // Verify clipboard received its own independent file, never the shared staging artifact.
            let sharedPaths = exportedArtifactPaths.withLock { $0 }
            XCTAssertFalse(sharedPaths.contains(url.path))
            return FileManager.default.fileExists(atPath: url.path)
        }

        let result = RecordingResult(
            fileURL: source,
            duration: 2.0,
            format: .video,
            size: CGSize(width: 1280, height: 720)
        )
        let savedURL = await coordinator.finishRecording(
            result,
            cursorTelemetryURL: nil,
            completion: .save
        )

        let unwrappedSaved = try XCTUnwrap(savedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unwrappedSaved.path))
        XCTAssertEqual(exportCalls.withLock { $0 }, 1, "Save + auto-copy + auto-upload must share a single export")
        XCTAssertNotNil(clipboardFilePath)
        XCTAssertEqual(shareDest.uploadCount, 1)
        let sharedPath = try XCTUnwrap(exportedArtifactPaths.withLock { $0.first })
        XCTAssertFalse(shareDest.uploadedPaths.contains(sharedPath), "Upload must use an independent lease copy")
    }

    func testCameraMenuBuilderSkipsCameraSectionWhenSelectionHandlerIsNil() throws {
        let suite = "W2RecordingUXTests.CameraMenu.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)

        let builder = CameraMenuBuilder(settings: settings)
        builder.onCameraSelected = nil
        let menu = builder.buildMenu()

        let titles = menu.items.map(\.title)
        XCTAssertFalse(titles.contains(String(localized: "Camera").uppercased()))
        XCTAssertFalse(titles.contains(String(localized: "None")))
        XCTAssertTrue(titles.contains(String(localized: "Shape").uppercased()))
    }

    func testTeleprompterStateCachesHasReadableTextAndKeyPressOverlayDoesNotPolluteOffsetOnAutoLayout() throws {
        let suite = "W2RecordingUXTests.HUD.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.teleprompterText = "   \n\t  "

        let teleprompterState = TeleprompterState(settings: settings)
        XCTAssertFalse(teleprompterState.hasReadableText)
        XCTAssertTrue(teleprompterState.isEditing)

        teleprompterState.scriptText = "  Hello Capso  "
        XCTAssertTrue(teleprompterState.hasReadableText)

        teleprompterState.scriptText = "\n  "
        XCTAssertFalse(teleprompterState.hasReadableText)

        // KeyPressOverlayWindow programmatic layout should not overwrite user's saved offset
        // and long continuous input should wrap onto new bezels within capture width.
        settings.keyPressOverlayOffsetX = 0.25
        settings.keyPressOverlayOffsetY = 0.25
        let recordingFrame = CGRect(x: 0, y: 0, width: 320, height: 240)
        let hud = KeyPressOverlayWindow(settings: settings, recordingFrame: recordingFrame)
        defer { hud.hideAndClose() }

        for _ in 0..<40 {
            hud.appendChip("A", isCommand: false)
        }
        let bezelCount = hud.contentView?.subviews.count ?? 0
        XCTAssertGreaterThan(bezelCount, 1, "Rapid typing beyond single-line cap must wrap to a new bezel")
        XCTAssertLessThanOrEqual(hud.frame.width, recordingFrame.width)
        XCTAssertEqual(try XCTUnwrap(settings.keyPressOverlayOffsetX), 0.25, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(settings.keyPressOverlayOffsetY), 0.25, accuracy: 0.001)
    }

    // MARK: - Helpers

    private func closeAllRecordingWindows() {
        for window in NSApp.windows where window is CaptureOverlayWindow
            || window is RecordingSelectionModeWindow
            || window is RecordingToolbarWindow
            || window is SelectionBorderWindow
            || window is TeleprompterWindow
            || window is RecordingControlsWindow
            || window is RecordingMarkerHUDWindow
            || window is RecordingPreviewWindow
            || window is RecordingEditorWindow {
            window.close()
        }
    }
}
