// App/Tests/RecordingConsolidationTests.swift
import AppKit
import CameraKit
import RecordingKit
import ShareKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class RecordingConsolidationTests: XCTestCase {
    func testRecordingControlsWindowHostsMarkersWarningsAndInlineDiscardWithoutStealingFocus() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let recorder = ScreenRecorder()
        let window = RecordingControlsWindow(
            recordingFrame: CGRect(x: 200, y: 200, width: 400, height: 300),
            screen: screen,
            recorder: recorder,
            onStop: {},
            onRestart: {},
            onDelete: {}
        )
        defer { window.close() }

        XCTAssertEqual(window.sharingType, .none)
        XCTAssertFalse(window.canBecomeKey)
        XCTAssertFalse(window.canBecomeMain)
        let baseHeight = window.frame.height
        let baseMinY = window.frame.minY

        // Warning expands upward keeping bottom strip anchored
        window.showWarning(
            message: "Microphone muted",
            actions: [RecordingControlsWarningAction(title: "Ignore", isProminent: false, perform: {})]
        )
        XCTAssertNotNil(window.state.activeWarning)
        XCTAssertGreaterThan(window.frame.height, baseHeight)
        XCTAssertEqual(window.frame.minY, baseMinY, accuracy: 1.0)

        window.dismissWarning()
        XCTAssertNil(window.state.activeWarning)
        XCTAssertEqual(window.frame.height, baseHeight, accuracy: 1.0)

        // Inline discard confirmation replaces blocking modal NSAlert
        var confirmed = false
        var cancelled = false
        window.showDiscardConfirmation(
            for: .restart,
            onConfirm: { confirmed = true },
            onCancel: { cancelled = true }
        )
        XCTAssertEqual(window.state.pendingDiscard?.action, .restart)
        XCTAssertGreaterThan(window.frame.height, baseHeight)

        window.state.onCancelDiscard?()
        XCTAssertTrue(cancelled)
        XCTAssertFalse(confirmed)
        window.dismissDiscardConfirmation()
        XCTAssertNil(window.state.pendingDiscard)
        XCTAssertEqual(window.frame.height, baseHeight, accuracy: 1.0)
    }

    func testCameraMenuBuilderRespectsAllowsNoneAndCameraPiPExposesDeviceSelection() throws {
        let suite = "RecordingConsolidationTests.Camera.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)

        let fakeCameras = [
            CaptureDeviceDescriptor(id: "cam-1", name: "Studio Display Camera", isBuiltIn: true),
            CaptureDeviceDescriptor(id: "cam-2", name: "Continuity Camera", isBuiltIn: false, isContinuityCamera: true),
        ]

        var selectedID: String? = "unset"
        let builder = CameraMenuBuilder(settings: settings)
        builder.allowsNone = false
        builder.camerasOverride = fakeCameras
        builder.selectedCameraID = "cam-1"
        builder.onCameraSelected = { selectedID = $0 }
        let cameraOnlyMenu = builder.buildMenu()
        let titles = cameraOnlyMenu.items.map(\.title)
        XCTAssertFalse(titles.contains(String(localized: "None")))
        XCTAssertTrue(titles.contains("Studio Display Camera"))
        XCTAssertTrue(titles.contains("Continuity Camera"))

        let secondItem = try XCTUnwrap(cameraOnlyMenu.items.first { $0.title == "Continuity Camera" })
        _ = secondItem.target?.perform(secondItem.action, with: secondItem)
        XCTAssertEqual(selectedID, "cam-2")

        // CameraPiPWindow context menu now restores camera device selection
        let pip = CameraPiPWindow(cameraManager: CameraManager(), settings: settings)
        defer { pip.close() }
        var pipSelected: String? = "unset"
        pip.onCameraSelected = { pipSelected = $0 }
        let pipMenu = pip.makeContextMenu()
        XCTAssertTrue(pipMenu.items.map(\.title).contains(String(localized: "Camera").uppercased()))
        let noneItem = try XCTUnwrap(pipMenu.items.first { $0.title == String(localized: "None") })
        _ = noneItem.target?.perform(noneItem.action, with: noneItem)
        XCTAssertNil(pipSelected)
    }

    func testTeleprompterOpacityPersistsAndClamps() throws {
        let suite = "RecordingConsolidationTests.Teleprompter.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)

        let first = TeleprompterState(settings: settings, defaults: defaults)
        XCTAssertEqual(first.backgroundOpacity, TeleprompterState.defaultOpacity, accuracy: 0.001)

        first.backgroundOpacity = 0.52
        XCTAssertEqual(defaults.double(forKey: TeleprompterState.opacityDefaultsKey), 0.52, accuracy: 0.001)

        let reloaded = TeleprompterState(settings: settings, defaults: defaults)
        XCTAssertEqual(reloaded.backgroundOpacity, 0.52, accuracy: 0.001)

        reloaded.backgroundOpacity = 2.0
        XCTAssertEqual(reloaded.backgroundOpacity, TeleprompterState.opacityRange.upperBound, accuracy: 0.001)
    }

    func testCountdownWindowSupportsHoverClickCancelWithoutBecomingKey() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        var didCancel = false
        let countdown = CountdownWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 300, height: 200),
            screen: screen,
            onCancel: { didCancel = true }
        )
        defer { countdown.cancel() }

        XCTAssertFalse(countdown.ignoresMouseEvents)
        XCTAssertTrue(countdown.acceptsMouseMovedEvents)
        XCTAssertFalse(countdown.canBecomeKey)
        XCTAssertFalse(countdown.canBecomeMain)

        countdown.cancelByUserClick()
        XCTAssertTrue(didCancel)
    }

    func testRecordingPreviewWindowCardSizeParityAndUploadGuard() throws {
        let suite = "RecordingConsolidationTests.Preview.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessCardSize = .small

        let state = RecordingPreviewState()
        let window = RecordingPreviewWindow(
            thumbnail: nil,
            videoURL: nil,
            duration: "00:05",
            fileSize: "1.2 MB",
            state: state,
            settings: settings,
            supportsUpload: true
        )
        defer { window.close() }

        XCTAssertEqual(window.cardSize, .small)
        XCTAssertEqual(window.frame.size.width, QuickAccessCardSize.small.panelSize.width, accuracy: 1.0)

        // Closing is suppressed while an upload is in flight
        state.uploadState = .uploading
        window.requestClose()
        XCTAssertFalse(state.isConfirmingDiscard)

        // Once upload settles, closing asks for discard confirmation
        state.uploadState = .idle
        window.requestClose()
        XCTAssertTrue(state.isConfirmingDiscard)
    }
}
