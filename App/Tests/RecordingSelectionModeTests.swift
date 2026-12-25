import AppKit
import XCTest
@testable import Capso
import SharedKit

@MainActor
final class RecordingSelectionModeTests: XCTestCase {
    func testLetterShortcutsMapToEveryRecordingSelectionMode() {
        XCTAssertEqual(CaptureOverlayShortcutAction(keyCode: 0), .selectArea)
        XCTAssertEqual(CaptureOverlayShortcutAction(keyCode: 13), .selectWindow)
        XCTAssertEqual(CaptureOverlayShortcutAction(keyCode: 3), .selectFullScreen)
        XCTAssertEqual(CaptureOverlayShortcutAction(keyCode: 15), .reuseLastArea)
        XCTAssertNil(CaptureOverlayShortcutAction(keyCode: 12))
    }

    func testOverlayRoutesARecordingModeShortcutExactlyOnce() throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let screen = try XCTUnwrap(NSScreen.main)
        let window = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: true,
            presetsDisabled: true,
            allowsMultiWindowSelection: false
        )
        var requestedActions: [CaptureOverlayShortcutAction] = []
        window.onShortcutAction = { requestedActions.append($0) }

        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "w",
            charactersIgnoringModifiers: "w",
            isARepeat: false,
            keyCode: 13
        ))

        XCTAssertNil(window.handleLocalKeyEvent(event))
        XCTAssertEqual(requestedActions, [.selectWindow])
    }

    func testOverlayLeavesModifiedLetterShortcutsUntouched() throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let screen = try XCTUnwrap(NSScreen.main)
        let window = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: true,
            presetsDisabled: true,
            allowsMultiWindowSelection: false
        )
        var requestedActions: [CaptureOverlayShortcutAction] = []
        window.onShortcutAction = { requestedActions.append($0) }
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "w",
            charactersIgnoringModifiers: "w",
            isARepeat: false,
            keyCode: 13
        ))

        XCTAssertTrue(window.handleLocalKeyEvent(event) === event)
        XCTAssertTrue(requestedActions.isEmpty)
    }

    func testSpaceTogglesAreaModeToWindowInFocusedHUD() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        var requestedModes: [RecordingSelectionMode] = []
        let window = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: .area,
            canUseLastArea: false,
            onSelect: { requestedModes.append($0) },
            onCancel: {}
        )
        defer { window.close() }

        window.keyDown(with: try makeKeyEvent(" ", keyCode: 49, windowNumber: window.windowNumber))

        XCTAssertEqual(requestedModes, [.window])
    }

    func testEscapeArmsPhaseTransitionSwallowerAndIgnoresHeldRepeats() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        var cancelCount = 0
        let window = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: .area,
            canUseLastArea: false,
            onSelect: { _ in },
            onCancel: { cancelCount += 1 }
        )
        defer { window.close() }

        let escDown = try makeKeyEvent("\u{1B}", keyCode: 53, windowNumber: window.windowNumber)
        let escRepeat = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: true,
            keyCode: 53
        ))
        let escUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))

        window.keyDown(with: escDown)
        XCTAssertEqual(cancelCount, 1)
        XCTAssertTrue(EscapeKeyPressSwallower.shared.isSwallowing)
        XCTAssertNil(EscapeKeyPressSwallower.shared.handle(escRepeat))
        window.keyDown(with: escRepeat)
        XCTAssertEqual(cancelCount, 1)
        XCTAssertNil(EscapeKeyPressSwallower.shared.handle(escUp))
        XCTAssertFalse(EscapeKeyPressSwallower.shared.isSwallowing)
    }

    func testRepeatedSpaceCancelsPendingWindowModeRequest() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        var requestedModes: [RecordingSelectionMode] = []
        let window = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: .area,
            canUseLastArea: false,
            onSelect: { requestedModes.append($0) },
            onCancel: {}
        )
        defer { window.close() }
        let event = try makeKeyEvent(" ", keyCode: 49, windowNumber: window.windowNumber)

        window.keyDown(with: event)
        window.keyDown(with: event)

        XCTAssertEqual(requestedModes, [.window, .area])
    }

    func testHUDCanRestoreAreaAfterWindowEnumerationFailure() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        var requestedModes: [RecordingSelectionMode] = []
        let window = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: .area,
            canUseLastArea: false,
            onSelect: { requestedModes.append($0) },
            onCancel: {}
        )
        defer { window.close() }
        let event = try makeKeyEvent(" ", keyCode: 49, windowNumber: window.windowNumber)

        window.keyDown(with: event)
        window.setSelectedMode(.area)
        window.keyDown(with: event)

        XCTAssertEqual(requestedModes, [.window, .window])
    }

    func testWindowEnumerationFailurePreservesTheActiveOverlayMode() {
        XCTAssertEqual(
            RecordingCoordinator.windowEnumerationFallbackMode(activeMode: .area),
            .area
        )
        XCTAssertEqual(
            RecordingCoordinator.windowEnumerationFallbackMode(activeMode: .window),
            .window
        )
    }

    func testSelectedAreaIsRememberedWhenAutomaticReuseIsOff() throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer {
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        settings.rememberLastRecordingArea = false
        let screen = try XCTUnwrap(NSScreen.main)
        let rect = CGRect(x: 80, y: 90, width: 640, height: 360)
        let coordinator = RecordingCoordinator(settings: settings)

        coordinator.startRecordingFlow(withSelectedArea: rect, screen: screen)

        XCTAssertEqual(
            settings.lastRecordingArea,
            .area(rect: rect, screenID: screen.displayID)
        )
    }

    func testLastAreaShortcutWorksWithoutAutomaticReuse() async throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer {
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let screen = try XCTUnwrap(NSScreen.main)
        settings.rememberLastRecordingArea = false
        settings.lastRecordingArea = .area(
            rect: CGRect(x: 100, y: 120, width: 640, height: 360),
            screenID: screen.displayID
        )
        let coordinator = RecordingCoordinator(settings: settings)

        coordinator.startRecordingFlow()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(NSApp.windows.contains { $0 is RecordingToolbarWindow && $0.isVisible })
        let modeWindow = try XCTUnwrap(
            NSApp.windows.first { $0 is RecordingSelectionModeWindow && $0.isVisible }
                as? RecordingSelectionModeWindow
        )
        modeWindow.keyDown(with: try makeKeyEvent("r", keyCode: 15, windowNumber: modeWindow.windowNumber))

        XCTAssertTrue(NSApp.windows.contains { $0 is RecordingToolbarWindow && $0.isVisible })
    }

    func testFullScreenShortcutShowsRecordingToolbar() async throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer {
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let coordinator = RecordingCoordinator(settings: settings)

        coordinator.startRecordingFlow()
        try await Task.sleep(for: .milliseconds(250))
        let modeWindow = try XCTUnwrap(
            NSApp.windows.first { $0 is RecordingSelectionModeWindow && $0.isVisible }
                as? RecordingSelectionModeWindow
        )
        modeWindow.keyDown(with: try makeKeyEvent("f", keyCode: 3, windowNumber: modeWindow.windowNumber))

        XCTAssertTrue(NSApp.windows.contains { $0 is RecordingToolbarWindow && $0.isVisible })
    }

    func testDirectFullScreenRecordingSkipsSelectionAndShowsToolbar() async throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer {
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let coordinator = RecordingCoordinator(settings: settings)

        coordinator.startFullScreenRecordingFlow()
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertFalse(NSApp.windows.contains { $0 is RecordingSelectionModeWindow && $0.isVisible })
        XCTAssertFalse(NSApp.windows.contains { $0 is CaptureOverlayWindow && $0.isVisible })
        XCTAssertTrue(NSApp.windows.contains { $0 is RecordingToolbarWindow && $0.isVisible })
    }

    func testRepeatedRecordingShortcutKeepsTheCurrentSetup() async throws {
        let suite = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer {
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 50, y: 50, width: 460, height: 280), screen: try XCTUnwrap(NSScreen.main)
        )
        let setup = try XCTUnwrap(NSApp.windows.first { $0 is RecordingToolbarWindow && $0.isVisible })
        coordinator.startRecordingFlow()
        coordinator.startFullScreenRecordingFlow()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(setup.isVisible)
        XCTAssertEqual(NSApp.windows.filter { $0 is RecordingToolbarWindow && $0.isVisible }.count, 1)
        XCTAssertFalse(NSApp.windows.contains { $0 is CaptureOverlayWindow && $0.isVisible })
    }

    func testSelectionModeWindowShowDoesNotStealKeyFocusFromCaptureOverlay() throws {
        let suite = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let screen = try XCTUnwrap(NSScreen.main)

        let overlay = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: true,
            presetsDisabled: true,
            allowsMultiWindowSelection: false,
            smartSelection: .recording
        )
        let modeWindow = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: .area,
            canUseLastArea: false,
            onSelect: { _ in },
            onCancel: {}
        )
        defer {
            modeWindow.close()
            overlay.deactivate()
        }

        overlay.activate(mode: .area)
        let overlayWasKey = overlay.isKeyWindow
        modeWindow.show()

        XCTAssertTrue(modeWindow.isVisible)
        XCTAssertTrue(modeWindow.canBecomeKey)
        XCTAssertFalse(modeWindow.isKeyWindow)
        XCTAssertEqual(overlay.isKeyWindow, overlayWasKey)
        XCTAssertTrue(overlay.firstResponder === overlay.contentView)
    }

    func testRecordingSelectionFlowKeepsPointerOverlayFocusedForCenterLockAndShortcuts() async throws {
        let suite = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer {
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let coordinator = RecordingCoordinator(settings: settings)

        coordinator.startRecordingFlow()
        try await Task.sleep(for: .milliseconds(250))

        let modeWindow = try XCTUnwrap(
            NSApp.windows.first { $0 is RecordingSelectionModeWindow && $0.isVisible }
                as? RecordingSelectionModeWindow
        )
        let visibleOverlays = NSApp.windows.compactMap { $0 as? CaptureOverlayWindow }.filter(\.isVisible)
        let pointerOverlay = try XCTUnwrap(
            CaptureOverlayWindow.overlayToFocus(
                in: visibleOverlays,
                preferredDisplayID: CaptureOverlayWindow.screenUnderPointer?.displayID
            )
        )

        XCTAssertFalse(modeWindow.isKeyWindow)
        XCTAssertTrue(pointerOverlay.firstResponder === pointerOverlay.contentView)

        // Center-lock (Shift+C) routes through the active overlay's local key monitor.
        let overlayView = try XCTUnwrap(pointerOverlay.contentView as? CaptureOverlayView)
        let mouseDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 180, y: 140),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: pointerOverlay.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        let mouseDrag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 300, y: 200),
            modifierFlags: .shift,
            timestamp: 0,
            windowNumber: pointerOverlay.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        let shiftFlags = try XCTUnwrap(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: .shift,
            timestamp: 0,
            windowNumber: pointerOverlay.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 56
        ))
        let centerLockKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .shift,
            timestamp: 0,
            windowNumber: pointerOverlay.windowNumber,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))

        overlayView.mouseDown(with: mouseDown)
        overlayView.mouseDragged(with: mouseDrag)
        overlayView.handleFlagsChanged(shiftFlags)
        XCTAssertNil(pointerOverlay.handleLocalKeyEvent(centerLockKey))
        XCTAssertEqual(overlayView.selectionRect, CGRect(x: 60, y: 20, width: 240, height: 240))

        // Fullscreen shortcut ('f') also works through the key overlay.
        XCTAssertNil(pointerOverlay.handleLocalKeyEvent(
            try makeKeyEvent("f", keyCode: 3, windowNumber: pointerOverlay.windowNumber)
        ))
        XCTAssertTrue(NSApp.windows.contains { $0 is RecordingToolbarWindow && $0.isVisible })
    }

    private func makeKeyEvent(_ characters: String, keyCode: UInt16, windowNumber: Int) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func closeRecordingSelectionWindows() {
        for window in NSApp.windows where window is CaptureOverlayWindow
            || window is RecordingSelectionModeWindow
            || window is RecordingToolbarWindow {
            window.close()
        }
    }
}
