import AppKit
import AVFoundation
@testable import CameraKit
import CaptureKit
import EditorKit
@testable import EffectsKit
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
        // Teleprompter sets `sharingType = .none`, AND must remain in `excludeWindowIDs`
        // so `SCContentFilter(excludingWindows:)` explicitly excludes it whenever ScreenCaptureKit
        // lists it (while `ScreenRecorder.retryableExcludedWindowIDs` skips futile startup retries).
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

    func testRapidMarkersKeepTheSameWindowAndStripAnchor() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let recorder = ScreenRecorder()
        let controls = RecordingControlsWindow(
            recordingFrame: CGRect(x: 200, y: 200, width: 400, height: 300),
            screen: screen,
            recorder: recorder,
            onStop: {},
            onRestart: {},
            onDelete: {}
        )
        defer { controls.close() }
        let host = try XCTUnwrap(controls.contentView)
        let initialMinY = controls.frame.minY
        for index in [2, 12, 123, 1234] {
            controls.flashMarker(index: index, timestamp: Double(index) * 5)
            await Task.yield()
            controls.layoutIfNeeded()
            XCTAssertTrue(host === controls.contentView)
            XCTAssertEqual(controls.state.activeMarker?.index, index)
            XCTAssertEqual(controls.frame.minY, initialMinY, accuracy: 1.0)
            XCTAssertGreaterThan(controls.frame.height, RecordingControlsWindow.stripHeight)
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
        XCTAssertFalse(telemetry.debugIsPaused)

        controls.onPauseForTesting()
        XCTAssertEqual(coordinator.recorder.state, .paused)
        XCTAssertTrue(telemetry.debugIsPaused)

        controls.onResumeForTesting()
        XCTAssertEqual(coordinator.recorder.state, .recording)
        XCTAssertFalse(telemetry.debugIsPaused)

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

        // Falls back to settings.recordingVideoCodec when no active request exists
        XCTAssertEqual(coordinator.resolvedExportCodec(), .hevc)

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
        XCTAssertEqual(coordinator.resolvedExportCodec(), .hevc)
        XCTAssertEqual(coordinator.resolvedExportCodec(override: .h264), .h264)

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

        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let suite = "W2RecordingUXTests.SingleFlight.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        let clipboardDir = tempDir.appendingPathComponent("clipboard", isDirectory: true)
        let uploadLeaseDir = tempDir.appendingPathComponent("upload-leases", isDirectory: true)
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
        coordinator.clipboardExportDirectory = clipboardDir
        coordinator.uploadLeaseDirectory = uploadLeaseDir

        let exportCalls = OSAllocatedUnfairLock(initialState: 0)
        let exportedArtifactPaths = OSAllocatedUnfairLock<[String]>(initialState: [])
        coordinator.exportRecordingArtifact = { _, options, progress in
            exportCalls.withLock { $0 += 1 }
            try Data("exported-mp4-bytes".utf8).write(to: options.destination)
            exportedArtifactPaths.withLock { $0.append(options.destination.path) }
            progress?(1.0)
            return options.destination
        }

        var clipboardEvents: [String] = []
        var clipboardFilePath: String?
        coordinator.copyRecordingFile = { url in
            clipboardFilePath = url.path
            clipboardEvents.append("file:\(url.lastPathComponent)")
            // Verify clipboard received its own independent file inside test temp dir, never the shared staging artifact.
            XCTAssertTrue(url.path.hasPrefix(clipboardDir.path))
            let sharedPaths = exportedArtifactPaths.withLock { $0 }
            XCTAssertFalse(sharedPaths.contains(url.path))
            return FileManager.default.fileExists(atPath: url.path)
        }
        coordinator.copyCloudShareURL = { url in
            clipboardEvents.append("url:\(url.absoluteString)")
        }
        coordinator.uploadRecordingFile = { shareCoordinator, fileURL, contentType in
            try await shareCoordinator.destination.upload(
                file: fileURL,
                key: "singleflight.mp4",
                contentType: contentType
            )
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
        await coordinator.waitForAutomaticUploadNetworkTaskForTesting(for: source)

        let unwrappedSaved = try XCTUnwrap(savedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unwrappedSaved.path))
        XCTAssertEqual(exportCalls.withLock { $0 }, 1, "Save + auto-copy + auto-upload must share a single export")
        XCTAssertNotNil(clipboardFilePath)
        XCTAssertEqual(shareDest.uploadCount, 1)
        let sharedPath = try XCTUnwrap(exportedArtifactPaths.withLock { $0.first })
        let uploadedPath = try XCTUnwrap(shareDest.uploadedPaths.first)
        XCTAssertFalse(shareDest.uploadedPaths.contains(sharedPath), "Upload must use an independent lease copy")
        XCTAssertTrue(uploadedPath.hasPrefix(uploadLeaseDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: uploadedPath), "Upload lease must be cleaned up after upload")
        XCTAssertEqual(clipboardEvents.count, 2)
        XCTAssertTrue(clipboardEvents[0].hasPrefix("file:"))
        XCTAssertEqual(clipboardEvents[1], "url:https://share.example.com/singleflight.mp4")
        XCTAssertEqual(
            NSPasteboard.general.changeCount,
            initialPasteboardChangeCount,
            "Unit tests must never touch the developer's real system clipboard"
        )
    }

    // MARK: - 8. Cross-Review Fixes (STD-4, STD-5, STD-7, ARCH-3, ARCH-4, ARCH-5, ARCH-7, ARCH-15, Teleprompter Debounce)

    func testEscapeMonitorSuppressesHeldRepeatsUntilKeyUpAndTimeoutAndRespectsModals() async throws {
        var cancelCount = 0
        var modalActive = false
        var escapeHeld = true

        let monitor = RecordingEscapeMonitor {
            cancelCount += 1
        }
        monitor.isModalOrSheetActive = { modalActive }
        monitor.isEscapeKeyStillPressed = { escapeHeld }
        monitor.repeatSuppressionTimeout = 0.15
        monitor.repeatSuppressionPollInterval = 0.03

        // 1. STD-5: Active modal window or attached sheet always receives Escape.
        monitor.start()
        modalActive = true
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: false),
            .passThrough
        )
        await Task.yield()
        XCTAssertEqual(cancelCount, 0)
        XCTAssertFalse(monitor.suppressingHeldEscape)

        // 2. STD-4: Consuming Escape arms held-repeat suppression across stop() until keyUp.
        modalActive = false
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: false),
            .consumeAndCancel
        )
        XCTAssertTrue(monitor.suppressingHeldEscape)
        await Task.yield()
        XCTAssertEqual(cancelCount, 1)

        // Transition phase: stop() ends active routing, but keeps repeat suppression alive while ESC is held.
        monitor.stop()
        XCTAssertFalse(monitor.isRoutingActive)
        XCTAssertTrue(monitor.suppressingHeldEscape)

        // Held autorepeats MUST be swallowed and MUST NOT trigger another cancellation.
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: true),
            .swallow
        )
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: true),
            .swallow
        )
        await Task.yield()
        XCTAssertEqual(cancelCount, 1)

        // Matching keyUp disarms suppression and is swallowed; subsequent fresh ESC passes through.
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: false, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: false),
            .swallow
        )
        XCTAssertFalse(monitor.suppressingHeldEscape)
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: false),
            .passThrough
        )

        // 3. Safety timeout disarms suppression if keyUp is ever lost.
        monitor.start()
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: false),
            .consumeAndCancel
        )
        monitor.stop()
        XCTAssertTrue(monitor.suppressingHeldEscape)
        escapeHeld = false
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(monitor.suppressingHeldEscape)
    }

    func testPreflightConfirmationPausesEscapeRoutingAndCountdownResumesPriority() throws {
        let suite = "W2RecordingUXTests.PreflightEsc.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = true

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.startRecordingFlow(withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300), screen: screen)
        XCTAssertTrue(coordinator.escapeMonitorForTesting.isRoutingActive)

        // Open teleprompter in edit mode so we can verify countdown still takes Escape priority over it.
        coordinator.toggleTeleprompter()
        let teleprompter = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        teleprompter.state.isEditing = true

        var routingDuringDiskCheck: Bool?
        var routingDuringInputCheck: Bool?
        coordinator.preflightLowDiskConfirmationForTesting = { [weak coordinator] in
            routingDuringDiskCheck = coordinator?.escapeMonitorForTesting.isRoutingActive
            return true
        }
        coordinator.preflightKeyPressPermissionForTesting = { [weak coordinator] in
            routingDuringInputCheck = coordinator?.escapeMonitorForTesting.isRoutingActive
            return .continueWithoutOverlay
        }

        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        let request = toolbar.toolbarState.request()
        coordinator.startRecordingForTesting(request)

        XCTAssertEqual(routingDuringDiskCheck, false, "Escape routing must be paused during low-disk confirmation")
        XCTAssertEqual(routingDuringInputCheck, false, "Escape routing must be paused during Input Monitoring confirmation")
        XCTAssertTrue(
            coordinator.escapeMonitorForTesting.isRoutingActive,
            "Escape routing must resume once entering countdown"
        )

        // Pressing Escape during countdown cancels the countdown first instead of merely exiting teleprompter editing.
        coordinator.cancelPendingRecordingFlowForTesting()
        XCTAssertFalse(coordinator.escapeMonitorForTesting.isRoutingActive)
        XCTAssertNil(coordinator.selectedTargetForTesting)
    }

    func testStopRecordingFreezesDeliveryConfigurationBeforeAwaitingRecorderStop() async throws {
        final class RecordingShareDestination: ShareDestination, @unchecked Sendable {
            let tag: String
            private let uploadsLock = OSAllocatedUnfairLock(initialState: 0)
            var uploadCount: Int { uploadsLock.withLock { $0 } }

            init(tag: String) { self.tag = tag }
            func upload(file: URL, key: String, contentType: String) async throws -> URL {
                uploadsLock.withLock { $0 += 1 }
                return publicURL(for: key)
            }
            nonisolated func publicURL(for key: String) -> URL {
                URL(string: "https://\(tag).example.com/\(key)")!
            }
            func delete(key: String) async throws {}
            func validateConfig() async throws {}
        }

        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let suite = "W2RecordingUXTests.FrozenStop.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        let dirBefore = tempDir.appendingPathComponent("before", isDirectory: true)
        let dirAfter = tempDir.appendingPathComponent("after", isDirectory: true)
        let clipboardDir = tempDir.appendingPathComponent("clipboard", isDirectory: true)
        let uploadLeaseDir = tempDir.appendingPathComponent("leases", isDirectory: true)
        try FileManager.default.createDirectory(at: dirBefore, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirAfter, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("source.mov")
        try Data("mov-bytes".utf8).write(to: source)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(dirBefore)
        settings.recordingCompletion = .save
        settings.recordingVideoCodec = .hevc
        settings.recordingAutoCopy = true
        settings.cloudShareAutoUploadEnabled = true

        let shareBefore = RecordingShareDestination(tag: "before")
        let shareAfter = RecordingShareDestination(tag: "after")
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.shareCoordinator = ShareCoordinator(destination: shareBefore)
        coordinator.clipboardExportDirectory = clipboardDir
        coordinator.uploadLeaseDirectory = uploadLeaseDir

        let exportedCodecs = OSAllocatedUnfairLock<[VideoCodec]>(initialState: [])
        coordinator.exportRecordingArtifact = { _, options, progress in
            exportedCodecs.withLock { $0.append(options.codec) }
            try Data("exported".utf8).write(to: options.destination)
            progress?(1.0)
            return options.destination
        }
        var copiedFiles: [URL] = []
        var copiedURLs: [URL] = []
        coordinator.copyRecordingFile = { url in
            copiedFiles.append(url)
            return true
        }
        coordinator.copyCloudShareURL = { url in
            copiedURLs.append(url)
        }
        coordinator.uploadRecordingFile = { shareCoordinator, fileURL, contentType in
            try await shareCoordinator.destination.upload(
                file: fileURL,
                key: "frozen.mp4",
                contentType: contentType
            )
        }

        var resumeStop: CheckedContinuation<RecordingResult, Error>?
        coordinator.stopRecorderForTesting = {
            try await withCheckedThrowingContinuation { continuation in
                resumeStop = continuation
            }
        }

        var afterStopCalled = false
        coordinator.stopRecording {
            afterStopCalled = true
        }

        // Wait until stopActiveRecording is suspended inside stopRecorderForTesting().
        let waitDeadline = Date(timeIntervalSinceNow: 2.0)
        while resumeStop == nil && Date() < waitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(resumeStop)

        // Mutate every delivery setting and shareCoordinator WHILE stopRecording() is awaiting writer finalization.
        settings.setExportLocation(dirAfter)
        settings.recordingCompletion = .preview
        settings.recordingVideoCodec = .h264
        settings.recordingAutoCopy = false
        settings.cloudShareAutoUploadEnabled = false
        coordinator.shareCoordinator = ShareCoordinator(destination: shareAfter)

        resumeStop?.resume(returning: RecordingResult(
            fileURL: source,
            duration: 1.5,
            format: .video,
            size: CGSize(width: 640, height: 360)
        ))

        let finishDeadline = Date(timeIntervalSinceNow: 3.0)
        while !afterStopCalled && Date() < finishDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(afterStopCalled)
        await coordinator.waitForAutomaticUploadNetworkTaskForTesting(for: source)

        // Verify ALL delivery outputs used the pre-stop frozen configuration!
        let savedBeforeFiles = try FileManager.default.contentsOfDirectory(atPath: dirBefore.path)
        let savedAfterFiles = try FileManager.default.contentsOfDirectory(atPath: dirAfter.path)
        XCTAssertEqual(savedBeforeFiles.count, 1, "Saved recording must land in pre-stop frozen exportLocation")
        XCTAssertTrue(savedAfterFiles.isEmpty)
        XCTAssertEqual(exportedCodecs.withLock { $0 }, [.hevc])
        XCTAssertEqual(copiedFiles.count, 1, "Pre-stop auto-copy must still run")
        XCTAssertEqual(shareBefore.uploadCount, 1, "Pre-stop shareCoordinator must receive upload")
        XCTAssertEqual(shareAfter.uploadCount, 0, "Post-stop shareCoordinator must NOT receive upload")
        XCTAssertEqual(copiedURLs.map(\.absoluteString), ["https://before.example.com/frozen.mp4"])
        XCTAssertEqual(NSPasteboard.general.changeCount, initialPasteboardChangeCount)
    }

    func testSlowNetworkUploadDoesNotBlockDirectSaveOrSourceCleanup() async throws {
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let suite = "W2RecordingUXTests.DecoupledUpload.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        let uploadLeaseDir = tempDir.appendingPathComponent("leases", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("source.mov")
        try Data("raw-recording".utf8).write(to: source)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(tempDir)
        settings.recordingAutoCopy = false
        settings.cloudShareAutoUploadEnabled = true

        final class DummyDestination: ShareDestination, @unchecked Sendable {
            func upload(file: URL, key: String, contentType: String) async throws -> URL {
                publicURL(for: key)
            }
            nonisolated func publicURL(for key: String) -> URL {
                URL(string: "https://slow.example.com/\(key)")!
            }
            func delete(key: String) async throws {}
            func validateConfig() async throws {}
        }

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.shareCoordinator = ShareCoordinator(destination: DummyDestination())
        coordinator.uploadLeaseDirectory = uploadLeaseDir
        coordinator.exportRecordingArtifact = { _, options, progress in
            try Data("exported-mp4".utf8).write(to: options.destination)
            progress?(1.0)
            return options.destination
        }

        var uploadStarted = false
        var uploadedLeaseURL: URL?
        var resumeUpload: CheckedContinuation<URL, Error>?
        coordinator.uploadRecordingFile = { _, fileURL, _ in
            uploadStarted = true
            uploadedLeaseURL = fileURL
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
            return try await withCheckedThrowingContinuation { continuation in
                resumeUpload = continuation
            }
        }

        let result = RecordingResult(
            fileURL: source,
            duration: 1.0,
            format: .video,
            size: CGSize(width: 640, height: 360)
        )
        // Direct save MUST complete immediately without waiting for `resumeUpload`.
        let savedURL = await coordinator.finishRecording(result, cursorTelemetryURL: nil, completion: .save)
        let unwrappedSaved = try XCTUnwrap(savedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unwrappedSaved.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: source.path),
            "Source MOV must be deleted as soon as upload lease is ready, even while network upload is still in flight"
        )

        // Wait briefly for Phase 2 network task to enter uploadRecordingFile.
        let deadline = Date(timeIntervalSinceNow: 2.0)
        while !uploadStarted && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(uploadStarted)
        let leaseURL = try XCTUnwrap(uploadedLeaseURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: leaseURL.path))

        // Unblock slow network upload and verify lease cleanup.
        resumeUpload?.resume(returning: URL(string: "https://slow.example.com/done.mp4")!)
        await coordinator.waitForAutomaticUploadNetworkTaskForTesting(for: source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leaseURL.path))
        XCTAssertEqual(NSPasteboard.general.changeCount, initialPasteboardChangeCount)
    }

    func testDeliverySessionCopiesOffMainThreadHoldsLeaseOnInvalidateAndMulticastsProgress() async throws {
        let suite = "W2RecordingUXTests.DeliverySession.\(UUID().uuidString)"
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("source.mov")
        try Data("source-bytes".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Verify cloneOrCopyItemAsync executes off MainActor (ARCH-4).
        let asyncDest = tempDir.appendingPathComponent("cloned.mov")
        try await RecordingDeliverySession.cloneOrCopyItemAsync(from: source, to: asyncDest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: asyncDest.path))

        // 2. Verify multicast progress forwarding + invalidate cancels in-flight exports before deleting staging dir (ARCH-15).
        let exportEntered = OSAllocatedUnfairLock(initialState: false)
        let exportCancelled = OSAllocatedUnfairLock(initialState: false)
        let releaseExport = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)

        let progressSession = RecordingDeliverySession(
            sourceURL: source,
            exporter: { _, options, progress in
                exportEntered.withLock { $0 = true }
                await withCheckedContinuation { continuation in
                    releaseExport.withLock { $0 = continuation }
                }
                progress?(0.25)
                progress?(0.75)
                try Data("shared-mp4".utf8).write(to: options.destination)
                progress?(1.0)
                return options.destination
            }
        )

        let progressA = OSAllocatedUnfairLock<[Double]>(initialState: [])
        let progressB = OSAllocatedUnfairLock<[Double]>(initialState: [])

        let callerA = Task {
            try await progressSession.sharedArtifactURL(format: .video, codec: .h264) { value in
                progressA.withLock { $0.append(value) }
            }
        }
        let enteredDeadline = Date(timeIntervalSinceNow: 2.0)
        while !exportEntered.withLock({ $0 }) && Date() < enteredDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let callerB = Task {
            try await progressSession.sharedArtifactURL(format: .video, codec: .h264) { value in
                progressB.withLock { $0.append(value) }
            }
        }
        await Task.yield()
        releaseExport.withLock { $0 }?.resume()

        func waitForStagingDirectoryRemoval(_ directory: URL) async throws {
            let deadline = Date(timeIntervalSinceNow: 2.0)
            while FileManager.default.fileExists(atPath: directory.path) && Date() < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        let urlA = try await callerA.value
        let urlB = try await callerB.value
        XCTAssertEqual(urlA, urlB)
        XCTAssertEqual(progressA.withLock { $0 }, [0.25, 0.75, 1.0])
        XCTAssertEqual(progressB.withLock { $0 }, [0.25, 0.75, 1.0], "Coalesced caller must receive multicast progress updates")
        progressSession.invalidate()
        try await waitForStagingDirectoryRemoval(progressSession.stagingDirectoryForTesting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: progressSession.stagingDirectoryForTesting.path))

        // 3. Verify invalidate() cancels in-flight task AND waits for completion before removing stagingDirectory,
        // and verify materializeSharedArtifact holds staging lease across off-main copy.
        let copyEntered = OSAllocatedUnfairLock(initialState: false)
        let copyRanOnMain = OSAllocatedUnfairLock(initialState: true)
        let releaseCopy = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)

        let leaseSession = RecordingDeliverySession(
            sourceURL: source,
            exporter: { _, options, _ in
                try Data("artifact".utf8).write(to: options.destination)
                return options.destination
            },
            fileCopier: { src, dst in
                try await Task.detached(priority: .userInitiated) {
                    copyRanOnMain.withLock { $0 = Thread.isMainThread }
                    copyEntered.withLock { $0 = true }
                    await withCheckedContinuation { continuation in
                        releaseCopy.withLock { $0 = continuation }
                    }
                    // Staging artifact MUST still exist while copy lease is active!
                    XCTAssertTrue(FileManager.default.fileExists(atPath: src.path))
                    try RecordingDeliverySession.cloneOrCopyItem(from: src, to: dst)
                }.value
            }
        )

        let materializedDest = tempDir.appendingPathComponent("materialized.mp4")
        let materializeTask = Task {
            try await leaseSession.materializeSharedArtifact(
                format: .video,
                codec: .h264,
                to: materializedDest,
                progress: nil
            )
        }
        let copyDeadline = Date(timeIntervalSinceNow: 2.0)
        while !copyEntered.withLock({ $0 }) && Date() < copyDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(copyRanOnMain.withLock { $0 }, "Artifact copy must run off MainActor")

        // Call invalidate() while copy lease is active: staging directory MUST stay alive until copy finishes.
        leaseSession.invalidate()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(FileManager.default.fileExists(atPath: leaseSession.stagingDirectoryForTesting.path))

        releaseCopy.withLock { $0 }?.resume()
        try await materializeTask.value
        try await waitForStagingDirectoryRemoval(leaseSession.stagingDirectoryForTesting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: materializedDest.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: leaseSession.stagingDirectoryForTesting.path))

        // 4. Verify invalidate() cancels an in-flight export and waits for it before deleting staging directory.
        let cancelExportStarted = OSAllocatedUnfairLock(initialState: false)
        let cancelSession = RecordingDeliverySession(
            sourceURL: source,
            exporter: { _, options, _ in
                cancelExportStarted.withLock { $0 = true }
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    exportCancelled.withLock { $0 = true }
                    throw error
                }
                return options.destination
            }
        )
        let inFlightExport = Task {
            try await cancelSession.sharedArtifactURL(format: .video, codec: .h264, progress: nil)
        }
        let cancelStartDeadline = Date(timeIntervalSinceNow: 2.0)
        while !cancelExportStarted.withLock({ $0 }) && Date() < cancelStartDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        cancelSession.invalidate()
        _ = await inFlightExport.result
        try await waitForStagingDirectoryRemoval(cancelSession.stagingDirectoryForTesting)
        XCTAssertTrue(exportCancelled.withLock { $0 }, "invalidate() must cancel in-flight export tasks")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelSession.stagingDirectoryForTesting.path))
    }

    func testEditPathCleansClipboardCopyTaskAndEvictsDeliverySessionOnCompletion() async throws {
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let suite = "W2RecordingUXTests.EditCleanup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        let clipboardDir = tempDir.appendingPathComponent("clipboard", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let source = try EditorVideoFixture.make(timescale: 24)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
            try? FileManager.default.removeItem(at: source)
        }

        let settings = AppSettings(defaults: defaults)
        settings.recordingAutoCopy = true
        settings.cloudShareAutoUploadEnabled = false

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.clipboardExportDirectory = clipboardDir
        coordinator.exportRecordingArtifact = { _, options, progress in
            try Data("exported-edit-clip".utf8).write(to: options.destination)
            progress?(1.0)
            return options.destination
        }
        coordinator.copyRecordingFile = { url in
            FileManager.default.fileExists(atPath: url.path)
        }

        let result = RecordingResult(
            fileURL: source,
            duration: 0.5,
            format: .video,
            size: CGSize(width: 160, height: 120)
        )
        _ = await coordinator.finishRecording(result, cursorTelemetryURL: nil, completion: .edit)
        let stagingDir = coordinator.deliverySessionForTesting(for: source)?.stagingDirectoryForTesting
        await coordinator.waitForAutomaticClipboardCopyTaskForTesting(for: source)
        // Allow main-actor defer cleanup to settle.
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(
            coordinator.hasAutomaticClipboardCopyTaskForTesting(for: source),
            "Completed clipboard copy task handle must be cleared via defer"
        )
        XCTAssertTrue(
            coordinator.hasAutomaticClipboardCopyStateForTesting(for: source),
            "Completed clipboard copy state remains available for reuse"
        )
        XCTAssertFalse(
            coordinator.hasDeliverySessionForTesting(for: source),
            "Edit path must evict delivery session once background copy completes so staging directory does not linger"
        )
        if let stagingDir {
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
        }
        XCTAssertEqual(NSPasteboard.general.changeCount, initialPasteboardChangeCount)
    }

    func testToolbarStatePicksUpSwitchedSystemDefaultMicrophoneFromDeviceCatalog() async throws {
        let suite = "W2RecordingUXTests.DefaultMicSwitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.recordingMicEnabled = true
        settings.recordingMicDeviceID = nil

        let activeDefaultMic = OSAllocatedUnfairLock<String?>(initialState: "mic-A")
        let catalog = CaptureDeviceCatalog(
            notificationCenter: NotificationCenter(),
            defaultMicrophoneIDProvider: { activeDefaultMic.withLock { $0 } }
        ) {
            CaptureDeviceSnapshot(
                microphones: [
                    CaptureDeviceDescriptor(id: "mic-A", name: "Built-in", isBuiltIn: true),
                    CaptureDeviceDescriptor(id: "mic-B", name: "USB Mic", isBuiltIn: false),
                ],
                defaultMicrophoneID: activeDefaultMic.withLock { $0 },
                cameras: [],
                camerasIncludingContinuity: []
            )
        }

        // Prime the stub catalog cache before constructing RecordingToolbarState.
        _ = await catalog.snapshotAsync()

        let firstToolbarState = RecordingToolbarState(settings: settings, deviceCatalog: catalog)
        XCTAssertEqual(firstToolbarState.selectedMicID, "mic-A")

        // Switch system default mic without unplugging anything.
        activeDefaultMic.withLock { $0 = "mic-B" }
        let secondToolbarState = RecordingToolbarState(settings: settings, deviceCatalog: catalog)
        XCTAssertEqual(secondToolbarState.selectedMicID, "mic-B")
    }

    func testTeleprompterDebouncesScriptPersistenceWhileEditingAndFlushesOnExitAndClose() async throws {
        let suite = "W2RecordingUXTests.TeleprompterDebounce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.teleprompterText = "Initial"

        // 1. Debounces rapid edits while editing, then commits immediately when exiting edit mode.
        let state = TeleprompterState(settings: settings, scriptPersistenceDebounceInterval: 0.25)
        state.isEditing = true
        state.scriptText = "Draft 1"
        state.scriptText = "Draft 2"
        state.scriptText = "Final Draft"
        XCTAssertEqual(settings.teleprompterText, "Initial", "Rapid keystrokes while editing must be debounced")

        state.isEditing = false
        XCTAssertEqual(settings.teleprompterText, "Final Draft", "Exiting editing must flush script immediately")

        // 2. Debounce timer commits automatically if user stays in edit mode.
        state.isEditing = true
        state.scriptText = "Auto Flushed Draft"
        XCTAssertEqual(settings.teleprompterText, "Final Draft")
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(settings.teleprompterText, "Auto Flushed Draft")

        // 3. Closing TeleprompterWindow flushes pending edits immediately.
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let window = TeleprompterWindow(screen: screen, settings: settings)
        window.state.isEditing = true
        window.state.scriptText = "Saved On Close"
        XCTAssertEqual(settings.teleprompterText, "Auto Flushed Draft")
        window.close()
        XCTAssertEqual(settings.teleprompterText, "Saved On Close")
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

    // MARK: - 9. P0 #3 & #4 Regression Coverage (Active Discard Escape, IME Pass-Through, Change Area Draft, Camera Only Teleprompter)

    func testEscapeDismissesActiveRecordingDiscardConfirmationAndResumesRecording() async throws {
        let suite = "W2RecordingUXTests.DiscardEsc.\(UUID().uuidString)"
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
        let discardMonitor = coordinator.discardConfirmationEscapeMonitorForTesting
        discardMonitor.isModalOrSheetActive = { false }
        discardMonitor.isIMEComposing = { false }
        XCTAssertFalse(discardMonitor.isRoutingActive)
        XCTAssertEqual(coordinator.recorder.state, .recording)

        // Opening discard confirmation pauses recording and activates the scoped Escape monitor.
        coordinator.confirmDiscardForTesting(.restart)
        XCTAssertEqual(coordinator.recorder.state, .paused)
        XCTAssertNotNil(controls.state.pendingDiscard)
        XCTAssertTrue(discardMonitor.isRoutingActive)
        XCTAssertFalse(coordinator.shouldAllowCameraPiPPresentationEscape())

        // Pressing Escape dismisses the confirmation bar, stops routing, keeps held-repeat suppression,
        // and resumes the paused recording.
        XCTAssertEqual(
            discardMonitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: false
            ),
            .consumeAndCancel
        )
        await Task.yield()

        XCTAssertNil(controls.state.pendingDiscard)
        XCTAssertEqual(coordinator.recorder.state, .recording)
        XCTAssertFalse(discardMonitor.isRoutingActive)
        XCTAssertTrue(discardMonitor.suppressingHeldEscape)
        XCTAssertFalse(coordinator.shouldAllowCameraPiPPresentationEscape())

        // Held repeat is swallowed; keyUp disarms suppression and restores PiP presentation Escape eligibility.
        XCTAssertEqual(
            discardMonitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: true
            ),
            .swallow
        )
        XCTAssertEqual(
            discardMonitor.handleKeyEvent(
                isKeyDown: false,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: false
            ),
            .swallow
        )
        XCTAssertFalse(discardMonitor.suppressingHeldEscape)
        XCTAssertTrue(coordinator.shouldAllowCameraPiPPresentationEscape())

        // Tearing down recording UI while confirmation is active stops the scoped Escape monitor cleanly.
        coordinator.confirmDiscardForTesting(.delete)
        XCTAssertTrue(discardMonitor.isRoutingActive)
        coordinator.recorder.state = .idle
        coordinator.hideRecordingUIForTesting()
        XCTAssertFalse(discardMonitor.isRoutingActive)
    }

    func testEscapeMonitorPassesThroughWhileIMEHasMarkedText() async throws {
        var cancelCount = 0
        var imeComposing = true
        let monitor = RecordingEscapeMonitor {
            cancelCount += 1
        }
        monitor.isModalOrSheetActive = { false }
        monitor.isIMEComposing = { imeComposing }
        monitor.start()
        defer { monitor.stop() }

        // While CJK IME composition is active (hasMarkedText() == true), Escape passes through untouched.
        XCTAssertEqual(
            monitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            monitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: true
            ),
            .passThrough
        )
        await Task.yield()
        XCTAssertEqual(cancelCount, 0)
        XCTAssertFalse(monitor.suppressingHeldEscape)

        // Once composition commits or cancels (hasMarkedText() == false), Escape resumes normal routing.
        imeComposing = false
        XCTAssertEqual(
            monitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: false
            ),
            .consumeAndCancel
        )
        await Task.yield()
        XCTAssertEqual(cancelCount, 1)

        // Verify the default NSTextInputClient check accurately detects marked text on an NSTextView.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        window.contentView = textView
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(textView))
        textView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue((window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true)
        if window.isKeyWindow {
            let defaultMonitor = RecordingEscapeMonitor {}
            XCTAssertTrue(defaultMonitor.isIMEComposing())
        }
        textView.unmarkText()
        XCTAssertFalse((window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true)
    }

    func testChangeAreaPreservesUnsavedToolbarStateAndCameraOnlyKeepsTeleprompter() throws {
        let suite = "W2RecordingUXTests.ChangeAreaDraft.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.recordingFormat = .mp4
        settings.recordingCompletion = .preview
        settings.recordingSystemAudioEnabled = true

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.availableCameraDeviceIDsProviderForTesting = { ["mock-webcam-1"] }
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300),
            screen: screen
        )
        let initialToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        let customVideoProfile = RecordingProfile(format: .mp4, resolution: .hd720, fps: 24)
        let customGIFProfile = RecordingProfile(format: .gif, resolution: .gif720, fps: 10)
        initialToolbar.toolbarState.format = .mp4
        initialToolbar.toolbarState.profile = customVideoProfile
        initialToolbar.toolbarState.systemAudioEnabled = false
        initialToolbar.toolbarState.format = .gif
        initialToolbar.toolbarState.profile = customGIFProfile
        initialToolbar.toolbarState.completion = .save

        // Unsaved edits must not have been written back to AppSettings yet.
        XCTAssertEqual(settings.recordingFormat, .mp4)
        XCTAssertEqual(settings.recordingCompletion, .preview)
        XCTAssertTrue(settings.recordingSystemAudioEnabled)

        // Change Area tears down and rebuilds the toolbar while preserving unsaved edits.
        coordinator.triggerChangeAreaForTesting()
        let overlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        overlay.onAreaSelected?(CGRect(x: 140, y: 120, width: 520, height: 340), screen)

        let rebuiltToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertEqual(rebuiltToolbar.toolbarState.format, .gif)
        XCTAssertEqual(rebuiltToolbar.toolbarState.profile, customGIFProfile)
        XCTAssertEqual(rebuiltToolbar.toolbarState.completion, .save)
        XCTAssertFalse(rebuiltToolbar.toolbarState.systemAudioEnabled)
        rebuiltToolbar.toolbarState.format = .mp4
        XCTAssertEqual(rebuiltToolbar.toolbarState.profile, customVideoProfile)
        rebuiltToolbar.toolbarState.format = .gif

        // Open Teleprompter (with readable text so it starts in reading mode), then switch to Camera Only:
        // Teleprompter must stay open and unsaved draft preserved.
        settings.teleprompterText = "Camera-only teleprompter script"
        coordinator.toggleTeleprompter()
        let teleprompter = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        XCTAssertFalse(teleprompter.state.isEditing)
        coordinator.triggerChangeAreaForTesting()
        coordinator.selectCameraOnlyForRecording()

        XCTAssertTrue(coordinator.teleprompterWindowForTesting === teleprompter)
        let cameraOnlyToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertTrue(cameraOnlyToolbar.toolbarState.isCameraOnly)
        XCTAssertTrue(cameraOnlyToolbar.toolbarState.teleprompterEnabled)
        XCTAssertEqual(cameraOnlyToolbar.toolbarState.format, .mp4)
        XCTAssertEqual(cameraOnlyToolbar.toolbarState.profile, customVideoProfile)
        XCTAssertEqual(cameraOnlyToolbar.toolbarState.completion, .save)

        // Switching back from Camera Only to Area restores the non-camera-only GIF & system-audio choices.
        coordinator.triggerChangeAreaForTesting()
        let backToAreaOverlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        backToAreaOverlay.onAreaSelected?(CGRect(x: 160, y: 140, width: 480, height: 320), screen)
        let restoredAreaToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertEqual(restoredAreaToolbar.toolbarState.format, .gif)
        XCTAssertEqual(restoredAreaToolbar.toolbarState.profile, customGIFProfile)
        XCTAssertFalse(restoredAreaToolbar.toolbarState.systemAudioEnabled)

        // Cancelling discards the unsaved draft so a fresh flow reads defaults from AppSettings.
        coordinator.cancelPendingRecordingFlowForTesting()
        XCTAssertNil(coordinator.toolbarWindowForTesting)
        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300),
            screen: screen
        )
        let freshToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertEqual(freshToolbar.toolbarState.format, .mp4)
        XCTAssertEqual(freshToolbar.toolbarState.completion, .preview)
        XCTAssertTrue(freshToolbar.toolbarState.systemAudioEnabled)
    }

    // MARK: - Helpers

    private func closeAllRecordingWindows() {
        for window in NSApp.windows where window is CaptureOverlayWindow
            || window is RecordingSelectionModeWindow
            || window is RecordingToolbarWindow
            || window is StageSelectionFrameWindow
            || window is TeleprompterWindow
            || window is RecordingControlsWindow
            || window is RecordingPreviewWindow
            || window is RecordingEditorWindow {
            window.close()
        }
    }
}
