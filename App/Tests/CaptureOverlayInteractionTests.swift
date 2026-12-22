import AppKit
import CaptureKit
import QuartzCore
import Synchronization
import XCTest
@testable import Capso
import SharedKit

@MainActor
final class CaptureOverlayInteractionTests: XCTestCase {
    func testDismissedOverlayReleasesItsViewWhileWindowLookupIsPending() throws {
        let (settings, suite) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let screen = try XCTUnwrap(NSScreen.main)
        weak var dismissedWindow: CaptureOverlayWindow?
        weak var dismissedView: CaptureOverlayView?
        let callback = try autoreleasepool {
            let window = CaptureOverlayWindow(
                screen: screen, settings: settings, handlesGlobalKeyEvents: false,
                smartSelection: .recording
            )
            let view = try XCTUnwrap(window.contentView as? CaptureOverlayView)
            dismissedWindow = window
            dismissedView = view
            // Stay on the main actor until after dismissal so the lookup cannot finish first.
            CaptureOverlayWindow.attachWindowSnapCandidates(to: [window], excluding: []) { [] }
            window.deactivate()
            return try XCTUnwrap(view.onWindowSelected)
        }
        withExtendedLifetime(callback) {
            XCTAssertNil(dismissedWindow)
            XCTAssertNil(dismissedView)
        }
    }

    func testSpaceSwitchesTheExistingOverlayAndIgnoresRepeatAndDrag() throws {
        let (settings, suite) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let panel = CaptureOverlayWindow(
            screen: try XCTUnwrap(NSScreen.main), settings: settings, handlesGlobalKeyEvents: true
        )
        defer { panel.deactivate() }
        let view = try XCTUnwrap(panel.contentView as? CaptureOverlayView)
        var toggles = 0
        panel.onSpaceToggle = { [weak panel] in
            guard let panel else { return }
            toggles += 1
            switch panel.selectionMode {
            case .area: panel.switchSelectionMode(to: .windowSelection([]))
            case .windowSelection: panel.switchSelectionMode(to: .area)
            }
        }
        let space = try makeKeyEvent(keyCode: 49, characters: " ", modifierFlags: [])
        panel.handleGlobalKeyEvent(space)
        guard case .windowSelection = panel.selectionMode else { return XCTFail("Expected window mode") }
        let repeated = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: true, keyCode: 49
        ))
        XCTAssertNil(panel.handleLocalKeyEvent(repeated))
        XCTAssertEqual(toggles, 1)
        view.keyDown(with: space)
        guard case .area = panel.selectionMode else { return XCTFail("Expected area mode") }
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: CGPoint(x: 30, y: 30)))
        panel.handleGlobalKeyEvent(space)
        XCTAssertEqual(toggles, 2)
        XCTAssertTrue(panel.isDraggingSelection)
    }
    func testEscapeEventClearsMultiSelectionWithoutCancellingOtherDisplayOverlay() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let screen = try XCTUnwrap(NSScreen.main)
        let firstWindow = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: true
        )
        let secondWindow = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: false
        )
        let firstView = try XCTUnwrap(firstWindow.contentView as? CaptureOverlayView)
        let secondView = try XCTUnwrap(secondWindow.contentView as? CaptureOverlayView)

        firstView.setMode(.windowSelection([]))
        secondView.setMode(.windowSelection([]))
        NotificationCenter.default.post(
            name: .multiWindowSelectionChanged,
            object: self,
            userInfo: ["windowIDs": [NSNumber(value: CGWindowID(42))]]
        )

        var cancellationCount = 0
        firstWindow.onCancelled = { cancellationCount += 1 }
        secondWindow.onCancelled = { cancellationCount += 1 }

        let firstEscape = try makeEscapeEvent(windowNumber: firstWindow.windowNumber)
        XCTAssertNil(firstWindow.handleLocalKeyEvent(firstEscape))
        XCTAssertTrue(secondWindow.handleLocalKeyEvent(firstEscape) === firstEscape)
        XCTAssertEqual(cancellationCount, 0)

        let secondEscape = try makeEscapeEvent(windowNumber: secondWindow.windowNumber)
        XCTAssertNil(secondWindow.handleLocalKeyEvent(secondEscape))
        XCTAssertEqual(cancellationCount, 1)
    }

    func testInstalledKeyMonitorConsumesEscapeThatCancels() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let window = CaptureOverlayWindow(
            screen: try XCTUnwrap(NSScreen.main),
            settings: settings,
            handlesGlobalKeyEvents: true
        )
        var cancellationCount = 0
        window.onCancelled = { cancellationCount += 1 }

        let handler = window.makeLocalKeyMonitorHandler()
        let escape = try makeEscapeEvent(windowNumber: window.windowNumber)

        // A non-nil result lets AppKit keep dispatching Escape after the
        // overlay has closed, which plays the error sound (#356).
        XCTAssertNil(handler(escape))
        XCTAssertEqual(cancellationCount, 1)

        // The rest of the press is swallowed; its keyUp ends that.
        let swallower = EscapeKeyPressSwallower.shared
        XCTAssertTrue(swallower.isSwallowing)
        XCTAssertNil(swallower.handle(try makeEscapeEvent(windowNumber: 0, type: .keyUp)))
        XCTAssertFalse(swallower.isSwallowing)
    }

    func testInstalledKeyMonitorConsumesEscapeThatClearsMultiSelection() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let window = CaptureOverlayWindow(
            screen: try XCTUnwrap(NSScreen.main),
            settings: settings,
            handlesGlobalKeyEvents: true
        )
        let view = try XCTUnwrap(window.contentView as? CaptureOverlayView)
        view.setMode(.windowSelection([]))
        NotificationCenter.default.post(
            name: .multiWindowSelectionChanged,
            object: self,
            userInfo: ["windowIDs": [NSNumber(value: CGWindowID(42))]]
        )
        var cancellationCount = 0
        window.onCancelled = { cancellationCount += 1 }

        // Consumed, so the view does not see the same Escape again and cancel
        // the whole capture right after clearing the selection.
        XCTAssertNil(window.makeLocalKeyMonitorHandler()(
            try makeEscapeEvent(windowNumber: window.windowNumber)
        ))
        XCTAssertEqual(cancellationCount, 0)
        XCTAssertFalse(EscapeKeyPressSwallower.shared.isSwallowing)
    }

    func testGlobalEscapeUsesOneOwnerWhenNoOverlayIsKey() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let screen = try XCTUnwrap(NSScreen.main)
        let firstWindow = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: true
        )
        let secondWindow = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: false
        )
        let firstView = try XCTUnwrap(firstWindow.contentView as? CaptureOverlayView)
        let secondView = try XCTUnwrap(secondWindow.contentView as? CaptureOverlayView)

        firstView.setMode(.windowSelection([]))
        secondView.setMode(.windowSelection([]))
        NotificationCenter.default.post(
            name: .multiWindowSelectionChanged,
            object: self,
            userInfo: ["windowIDs": [NSNumber(value: CGWindowID(42))]]
        )

        var cancellationCount = 0
        firstWindow.onCancelled = { cancellationCount += 1 }
        secondWindow.onCancelled = { cancellationCount += 1 }

        XCTAssertFalse(firstWindow.isKeyWindow)
        XCTAssertFalse(secondWindow.isKeyWindow)

        let escape = try makeEscapeEvent(windowNumber: 0)
        firstWindow.handleGlobalKeyEvent(escape)
        secondWindow.handleGlobalKeyEvent(escape)
        XCTAssertEqual(cancellationCount, 0)

        firstWindow.handleGlobalKeyEvent(escape)
        secondWindow.handleGlobalKeyEvent(escape)
        XCTAssertEqual(cancellationCount, 1)
    }

    func testGlobalShiftReleaseConfirmsSelectionWhenNoOverlayIsKey() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let screen = try XCTUnwrap(NSScreen.main)
        let firstWindow = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: true
        )
        let secondWindow = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: false
        )
        let firstView = try XCTUnwrap(firstWindow.contentView as? CaptureOverlayView)
        let secondView = try XCTUnwrap(secondWindow.contentView as? CaptureOverlayView)

        firstView.setMode(.windowSelection([]))
        secondView.setMode(.windowSelection([]))
        NotificationCenter.default.post(
            name: .multiWindowSelectionChanged,
            object: self,
            userInfo: [
                "windowIDs": [
                    NSNumber(value: CGWindowID(42)),
                    NSNumber(value: CGWindowID(43))
                ]
            ]
        )

        var capturedSelections: [[CGWindowID]] = []
        firstWindow.onWindowsSelected = { capturedSelections.append($0) }
        secondWindow.onWindowsSelected = { capturedSelections.append($0) }

        XCTAssertFalse(firstWindow.isKeyWindow)
        XCTAssertFalse(secondWindow.isKeyWindow)

        let commandChanged = try makeFlagsChangedEvent(modifierFlags: .command, keyCode: 55)
        firstWindow.handleGlobalFlagsChanged(commandChanged)
        secondWindow.handleGlobalFlagsChanged(commandChanged)
        XCTAssertTrue(capturedSelections.isEmpty)

        let shiftReleased = try makeFlagsChangedEvent(modifierFlags: [])
        firstWindow.handleGlobalFlagsChanged(shiftReleased)
        secondWindow.handleGlobalFlagsChanged(shiftReleased)

        XCTAssertEqual(capturedSelections, [[42, 43]])
    }

    func testRecordingWindowSelectionTreatsShiftClickAsSingleSelection() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let screen = try XCTUnwrap(NSScreen.main)
        let hostWindow = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let view = CaptureOverlayView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            settings: settings,
            safeAreaTopInset: 0,
            presetsDisabled: true,
            allowsMultiWindowSelection: false
        )
        hostWindow.contentView = view
        view.setMode(.windowSelection([]))

        var selectedWindowID: CGWindowID?
        view.onWindowSelected = { selectedWindowID = $0 }
        view.handleWindowClick(42, modifierFlags: .shift)

        XCTAssertEqual(selectedWindowID, 42)
        XCTAssertFalse(view.handleEscapeKey(), "Shift-click must not leave recording in multi-select state")
    }

    func testSingleShiftSelectionUsesSingleWindowCallback() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = CaptureOverlayView(
            frame: NSRect(origin: .zero, size: NSSize(width: 100, height: 100)),
            settings: settings,
            safeAreaTopInset: 0
        )
        view.setMode(.windowSelection([]))

        var selectedWindowID: CGWindowID?
        var selectedWindowIDs: [CGWindowID]?
        view.onWindowSelected = { selectedWindowID = $0 }
        view.onWindowsSelected = { selectedWindowIDs = $0 }

        view.handleWindowClick(42, modifierFlags: .shift)
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: []))

        XCTAssertEqual(selectedWindowID, 42)
        XCTAssertNil(selectedWindowIDs)
    }

    // MARK: - Shift square lock

    func testShiftPressedBeforeFirstDragKeepsSelectionAnchoredAtPressPoint() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.flagsChanged(with: try makeFlagsChangedEvent(modifierFlags: .shift))

        // Nothing has moved yet, so the square lock must resolve to an empty
        // selection at the press point — not jump toward the screen origin.
        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 0, height: 0))
    }

    func testShiftDuringDragSquaresSelectionFromLastPointerLocation() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 200)))
        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 120, height: 60))

        view.flagsChanged(with: try makeFlagsChangedEvent(modifierFlags: .shift))
        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 120, height: 120))

        view.flagsChanged(with: try makeFlagsChangedEvent(modifierFlags: []))
        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 120, height: 60))
    }

    func testSecondDragDoesNotReusePreviousDragEndpoint() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 400, y: 300)))
        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: NSPoint(x: 400, y: 300)))

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 100)))
        view.flagsChanged(with: try makeFlagsChangedEvent(modifierFlags: .shift))

        XCTAssertEqual(view.selectionRect, CGRect(x: 100, y: 100, width: 0, height: 0))
    }

    func testFlagsMonitorPathAppliesSquareLockWhenViewIsNotFirstResponder() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings, allowsMultiWindowSelection: false)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 200)))

        // The window's local flags monitor calls handleFlagsChanged directly,
        // bypassing the view's flagsChanged responder path.
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))

        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 120, height: 120))
    }

    func testShiftPlusCDuringDragCentersSelectionOnClick() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 200)))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 120, height: 120))

        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        XCTAssertEqual(view.selectionRect, CGRect(x: 60, y: 20, width: 240, height: 240))
    }

    func testReleasingCRestoresCornerAnchoredSquare() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 200), modifierFlags: .shift))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        XCTAssertEqual(view.selectionRect, CGRect(x: 60, y: 20, width: 240, height: 240))

        view.handleCenterLockKeyEvent(try makeKeyEvent(
            type: .keyUp,
            keyCode: 8,
            characters: "c",
            modifierFlags: .shift
        ))
        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 120, height: 120))
    }

    func testReleasingShiftRestoresFreeDragWhileCIsHeld() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 200)))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: []))

        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 120, height: 60))
    }

    func testCWithoutShiftDoesNotCenter() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 200)))
        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: []))

        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 120, height: 60))
    }

    func testCommandShiftCDoesNotCenter() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 200)))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        view.handleCenterLockKeyEvent(try makeKeyEvent(
            keyCode: 8,
            characters: "c",
            modifierFlags: [.command, .shift]
        ))

        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 120, height: 120))
    }

    func testCustomCenterLockKeyIsHonored() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }
        settings.squareCenterLockShortcut = SquareCenterLockShortcut(keyCode: 7, displayCharacter: "X")

        let view = makeAreaOverlayView(settings: settings)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 200)))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        XCTAssertEqual(view.selectionRect, CGRect(x: 180, y: 140, width: 120, height: 120))

        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 7, characters: "x", modifierFlags: .shift))
        XCTAssertEqual(view.selectionRect, CGRect(x: 60, y: 20, width: 240, height: 240))
    }

    func testCenterLockKeyIsIgnoredInWindowSelectionMode() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        view.setMode(.windowSelection([]))
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 180, y: 140)))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))

        XCTAssertEqual(view.selectionRect, .zero)
    }

    func testAllInOneShiftPlusCCreateCentersOnClick() throws {
        let (view, previews) = makeAllInOneOverlayView(activePreset: .freeform)

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 50, y: 50)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 90, y: 70)))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        XCTAssertEqual(try XCTUnwrap(previews.last), CGRect(x: 50, y: 50, width: 40, height: 40))

        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        XCTAssertEqual(try XCTUnwrap(previews.last), CGRect(x: 10, y: 10, width: 80, height: 80))
    }

    func testAllInOneResizeIgnoresCenterLockKey() throws {
        let (view, previews) = makeAllInOneOverlayView(activePreset: .freeform)

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 500, y: 360)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 560, y: 420), modifierFlags: .shift))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        let squared = try XCTUnwrap(previews.last)

        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        XCTAssertEqual(previews.last, squared)
    }

    func testAllInOneMoveIgnoresCenterLockKey() throws {
        let (view, previews) = makeAllInOneOverlayView(activePreset: .freeform)

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 350, y: 260)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 370, y: 280)))
        let moved = try XCTUnwrap(previews.last)
        XCTAssertEqual(moved.size, CGSize(width: 300, height: 200))

        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        view.handleCenterLockKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        XCTAssertEqual(previews.last, moved)
    }

    func testAllInOneShiftBeforeFirstDragCreatesSquareAtPressPoint() throws {
        let (view, previews) = makeAllInOneOverlayView(activePreset: .freeform)

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 120, y: 100)))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))

        // No movement yet, so the square collapses to the minimum size anchored
        // at the press point instead of being derived from `.zero`.
        XCTAssertEqual(try XCTUnwrap(previews.last), CGRect(x: 120, y: 100, width: 24, height: 24))
    }

    func testAllInOneShiftBeforeFirstDragKeepsFixedSizeSelectionCentered() throws {
        let (view, previews) = makeAllInOneOverlayView(
            activePreset: .fixedSize(width: 200, height: 100, name: nil)
        )

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 700, y: 500)))
        let centered = try XCTUnwrap(previews.last)
        XCTAssertEqual(centered, CGRect(x: 600, y: 450, width: 200, height: 100))

        // Shift before the first drag must not move the fixed-size selection.
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))
        XCTAssertEqual(previews.last, centered)
    }

    func testAllInOneSecondDragDoesNotReusePreviousDragEndpoint() throws {
        let (view, previews) = makeAllInOneOverlayView(activePreset: .freeform)

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 120, y: 100)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 400, y: 300)))
        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: NSPoint(x: 400, y: 300)))

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 200, y: 450)))
        view.handleFlagsChanged(try makeFlagsChangedEvent(modifierFlags: .shift))

        // A minimum square at the new press point — the previous drag's endpoint
        // (400, 300) must not size this one.
        XCTAssertEqual(try XCTUnwrap(previews.last), CGRect(x: 200, y: 426, width: 24, height: 24))
    }

    func testAllInOneAnnotationModePassesThroughDragsStartingInsideNearEdge() throws {
        let (view, _) = makeAllInOneOverlayView(activePreset: .freeform)
        view.passesThroughSelectionBody = true

        // Selection rect is (200, 160, 300, 200): top edge y = 360.
        // A point 10pt inside the top edge belongs to the annotation canvas…
        XCTAssertFalse(view.wantsMouseEvents(at: CGPoint(x: 350, y: 350)))
        // …so does the selection body…
        XCTAssertFalse(view.wantsMouseEvents(at: CGPoint(x: 350, y: 260)))
        // …while pressing right on the border still resizes…
        XCTAssertTrue(view.wantsMouseEvents(at: CGPoint(x: 350, y: 358)))
        // …including the inner half of the drawn handle dot (radius 3.5pt)…
        XCTAssertTrue(view.wantsMouseEvents(at: CGPoint(x: 350, y: 356.5)))
        // …and the outside reach stays generous.
        XCTAssertTrue(view.wantsMouseEvents(at: CGPoint(x: 350, y: 370)))
    }

    func testAllInOneAnnotationModeKeepsCapturingUntilMouseUpDuringResize() throws {
        let (view, _) = makeAllInOneOverlayView(activePreset: .freeform)
        view.passesThroughSelectionBody = true

        // Grab the top edge right on the border.
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 350, y: 358)))

        // Mid-drag the pointer may stray far from the edge (min-size clamping,
        // fast movement); the overlay must keep capturing or it loses mouseUp.
        XCTAssertTrue(view.wantsMouseEvents(at: CGPoint(x: 350, y: 200)))
        XCTAssertTrue(view.wantsMouseEvents(at: CGPoint(x: 60, y: 500)))

        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: NSPoint(x: 350, y: 330)))

        // After the gesture ends, pass-through behavior is restored.
        XCTAssertFalse(view.wantsMouseEvents(at: CGPoint(x: 350, y: 260)))
    }

    func testAllInOneAnnotationModeDragInsideNearEdgeDoesNotResizeSelection() throws {
        let (view, previews) = makeAllInOneOverlayView(activePreset: .freeform)
        view.passesThroughSelectionBody = true

        // Starting 10pt inside the top edge must not begin a resize; if the
        // event is delivered directly it moves the selection instead of
        // shrinking it.
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 350, y: 350)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 360, y: 340)))

        XCTAssertEqual(try XCTUnwrap(previews.last), CGRect(x: 210, y: 150, width: 300, height: 200))
    }

    func testAllInOneAnnotationModeDragOnBorderStillResizesSelection() throws {
        let (view, previews) = makeAllInOneOverlayView(activePreset: .freeform)
        view.passesThroughSelectionBody = true

        // Pressing within 3pt of the border (inside) still grabs the top edge.
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 350, y: 358)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 350, y: 330)))

        XCTAssertEqual(try XCTUnwrap(previews.last), CGRect(x: 200, y: 160, width: 300, height: 170))
    }

    // MARK: - Magnifier

    func testTabTogglesColorFormatWhileAiming() throws {
        let (view, settings, suite) = try makeMagnifierView()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let tab = try makeKeyEvent(keyCode: 48, characters: "\t", modifierFlags: [])

        XCTAssertFalse(view.handleMagnifierKeyEvent(tab), "No pointer on this display yet")
        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: NSPoint(x: 300, y: 400)))
        XCTAssertFalse(view.handleMagnifierKeyEvent(try makeKeyEvent(keyCode: 48, characters: "\t", modifierFlags: .shift)))
        XCTAssertEqual(settings.magnifierColorFormat, "hex")

        XCTAssertTrue(view.handleMagnifierKeyEvent(tab))
        XCTAssertEqual(AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))).magnifierColorFormat, "rgb")
        view.keyDown(with: tab)
        XCTAssertEqual(settings.magnifierColorFormat, "hex")
    }

    func testCommandCCopiesTheColorUnderTheCursor() throws {
        let (view, settings, suite) = try makeMagnifierView()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        view.pasteboard = pasteboard
        var picked: [String] = []
        view.onColorPicked = { value, color in
            picked.append(value)
            XCTAssertEqual(color.redComponent, 30.0 / 255, accuracy: 0.001)
        }
        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: NSPoint(x: 300, y: 400)))

        XCTAssertTrue(view.handleMagnifierKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .command)))
        XCTAssertEqual(pasteboard.string(forType: .string), "#1E293B")

        settings.magnifierColorFormat = "rgb"
        XCTAssertTrue(view.handleMagnifierKeyEvent(
            try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: [.command, .shift])
        ))
        XCTAssertEqual(pasteboard.string(forType: .string), "rgb(30, 41, 59)")
        XCTAssertEqual(picked, ["#1E293B", "rgb(30, 41, 59)"])
    }

    func testMagnifierLeavesOtherKeysAlone() throws {
        let (view, _, suite) = try makeMagnifierView()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        view.onColorPicked = { _, _ in XCTFail("Must not pick a color") }
        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: NSPoint(x: 300, y: 400)))

        for (keyCode, characters) in [(UInt16(8), "c"), (15, "r"), (49, " "), (53, "\u{1B}")] {
            XCTAssertFalse(view.handleMagnifierKeyEvent(
                try makeKeyEvent(keyCode: keyCode, characters: characters, modifierFlags: [])
            ), characters)
        }
        view.keyDown(with: try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: []))
    }

    func testMagnifierKeysAreInactiveWhenTheMagnifierIsHidden() throws {
        let (view, settings, suite) = try makeMagnifierView()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let keys = [
            try makeKeyEvent(keyCode: 48, characters: "\t", modifierFlags: []),
            try makeKeyEvent(keyCode: 8, characters: "c", modifierFlags: .command),
        ]
        func assertInactive(_ message: String) {
            for key in keys { XCTAssertFalse(view.handleMagnifierKeyEvent(key), message) }
        }
        let move = try makeMouseEvent(.mouseMoved, at: NSPoint(x: 300, y: 400))
        view.mouseMoved(with: move)

        settings.showMagnifier = false
        assertInactive("setting off")
        settings.showMagnifier = true

        let image = view.frozenBackground
        view.frozenBackground = nil
        assertInactive("live desktop")
        view.frozenBackground = image

        view.setMode(.windowSelection([]))
        assertInactive("window mode")
        view.setMode(.area)

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 100)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 300)))
        assertInactive("dragging")
    }

    func testColorKeysGoToTheOverlayUnderThePointer() throws {
        let (settings, suite) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let screen = try XCTUnwrap(NSScreen.main)
        let overlays = [true, false].map {
            CaptureOverlayWindow(screen: screen, settings: settings, handlesGlobalKeyEvents: $0)
        }
        let image = try makeSolidImage()
        overlays.forEach { $0.setFrozenBackground(image) }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let pointerView = try XCTUnwrap(overlays[0].contentView as? CaptureOverlayView)
        pointerView.pasteboard = pasteboard
        pointerView.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: NSPoint(x: 50, y: 50)))
        var picked: [String] = []
        overlays[0].onColorPicked = { value, _ in picked.append(value) }
        overlays[1].onColorPicked = { _, _ in XCTFail("The pointer is on the other overlay") }

        // The second overlay is the key one.
        let tab = try makeKeyEvent(
            keyCode: 48, characters: "\t", modifierFlags: [], windowNumber: overlays[1].windowNumber
        )
        XCTAssertTrue(overlays[1].handleLocalKeyEvent(tab) === tab)
        XCTAssertNil(overlays[0].handleLocalKeyEvent(tab))
        XCTAssertEqual(settings.magnifierColorFormat, "rgb")

        let copy = try makeKeyEvent(
            keyCode: 8, characters: "c", modifierFlags: .command, windowNumber: overlays[1].windowNumber
        )
        XCTAssertTrue(overlays[1].handleLocalKeyEvent(copy) === copy)
        XCTAssertNil(overlays[0].handleLocalKeyEvent(copy))
        XCTAssertEqual(picked, ["rgb(30, 41, 59)"])

        // Keys typed in an unrelated window stay there.
        let other = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        let foreign = try makeKeyEvent(keyCode: 48, characters: "\t", modifierFlags: [], windowNumber: other.windowNumber)
        XCTAssertTrue(overlays[0].handleLocalKeyEvent(foreign) === foreign)
    }

    func testMagnifierIsDrawnWhileAimingAndDragging() throws {
        let (view, settings, suite) = try makeMagnifierView()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        /// Alpha just inside the top-left cell of the loupe for a cursor at (300, 400).
        func loupeAlpha() throws -> CGFloat {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
            let loupe = view.magnifierFrame(at: NSPoint(x: 300, y: 400))
            let point = CGPoint(x: loupe.minX + 11, y: view.bounds.height - loupe.maxY + 11)
            return try XCTUnwrap(
                bitmap.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))
            ).alphaComponent
        }

        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: NSPoint(x: 300, y: 400)))
        XCTAssertEqual(try loupeAlpha(), 1, accuracy: 0.01)
        settings.showMagnifier = false
        XCTAssertEqual(try loupeAlpha(), 0.38, accuracy: 0.01)
        settings.showMagnifier = true

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 500)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 400)))
        XCTAssertEqual(try loupeAlpha(), 1, accuracy: 0.01)
    }

    func testMagnifierStaysOffTheSelectionAndItsSizeLabelWhileDragging() throws {
        let (view, _, suite) = try makeMagnifierView()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        func assertClear(from start: NSPoint, to end: NSPoint) throws {
            view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: start))
            view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: end))
            let frame = view.magnifierFrame(at: end)
            let label = view.dimensionLabelFrame(for: view.selectionRect)
            XCTAssertFalse(frame.intersects(view.selectionRect), "selection, \(start) to \(end)")
            XCTAssertFalse(frame.intersects(label), "size label, \(start) to \(end)")
            XCTAssertTrue(view.bounds.contains(frame), "\(start) to \(end)")
            view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: end))
        }

        let center = NSPoint(x: 400, y: 300)
        // The second size is narrower than its label.
        for (width, height) in [(CGFloat(150), CGFloat(100)), (10, 60)] {
            for (dx, dy) in [(width, -height), (width, height), (-width, height), (-width, -height)] {
                try assertClear(from: center, to: NSPoint(x: center.x + dx, y: center.y + dy))
            }
        }
        // One display edge in the way: right, left, bottom, top.
        try assertClear(from: NSPoint(x: 600, y: 400), to: NSPoint(x: 780, y: 300))
        try assertClear(from: NSPoint(x: 200, y: 400), to: NSPoint(x: 20, y: 300))
        try assertClear(from: NSPoint(x: 300, y: 200), to: NSPoint(x: 450, y: 20))
        try assertClear(from: NSPoint(x: 300, y: 400), to: NSPoint(x: 450, y: 580))
    }

    private func makeMagnifierView() throws -> (CaptureOverlayView, AppSettings, String) {
        let (settings, suite) = makeSettings()
        let view = makeAreaOverlayView(settings: settings)
        view.frozenBackground = try makeSolidImage()
        return (view, settings, suite)
    }

    /// Every pixel is #1E293B.
    private func makeSolidImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 160, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(NSColor(srgbRed: 30 / 255, green: 41 / 255, blue: 59 / 255, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeAreaOverlayView(
        settings: AppSettings,
        allowsMultiWindowSelection: Bool = true
    ) -> CaptureOverlayView {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let view = CaptureOverlayView(
            frame: frame,
            settings: settings,
            safeAreaTopInset: 0,
            allowsMultiWindowSelection: allowsMultiWindowSelection
        )
        let hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView = view
        view.setMode(.area)
        return view
    }

    func testSpaceLetsTheSelectionBodyBeGrabbedWhileAnnotating() {
        let (view, _) = makeAllInOneOverlayView(activePreset: .freeform)
        view.passesThroughSelectionBody = true
        let body = CGPoint(x: 350, y: 260)

        XCTAssertFalse(view.wantsMouseEvents(at: body))
        view.isSpaceHeld = true
        XCTAssertTrue(view.wantsMouseEvents(at: body))
        view.isSpaceHeld = false
        XCTAssertFalse(view.wantsMouseEvents(at: body))
    }

    // MARK: - Multi-display key focus & SelfTimerHUD Esc handling

    func testMultiDisplayOverlayFocusTargetsPointerDisplayInsteadOfLastDisplay() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let screen = try XCTUnwrap(NSScreen.main)
        let firstDisplayID: CGDirectDisplayID = 101
        let secondDisplayID: CGDirectDisplayID = 202
        let first = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: true,
            displayID: firstDisplayID
        )
        let second = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: false,
            displayID: secondDisplayID
        )
        defer {
            first.deactivate()
            second.deactivate()
        }

        first.activate(mode: .area, makeKey: true)
        let firstWasKey = first.isKeyWindow
        second.activate(mode: .area, makeKey: false)
        XCTAssertFalse(second.isKeyWindow)
        XCTAssertEqual(first.isKeyWindow, firstWasKey)

        // Focus can move to the second display and then back to the first display.
        let focusedSecond = CaptureOverlayWindow.focusOverlayUnderPointer(
            [first, second],
            preferredDisplayID: secondDisplayID
        )
        XCTAssertTrue(focusedSecond === second)
        XCTAssertFalse(first.isKeyWindow)
        if NSApp.keyWindow != nil {
            XCTAssertTrue(second.isKeyWindow)
        }

        let focusedFirst = CaptureOverlayWindow.focusOverlayUnderPointer(
            [first, second],
            preferredDisplayID: firstDisplayID
        )
        XCTAssertTrue(focusedFirst === first)
        XCTAssertTrue(first.firstResponder === first.contentView)
        XCTAssertFalse(second.isKeyWindow)
        if NSApp.keyWindow != nil {
            XCTAssertTrue(first.isKeyWindow)
        }

        // Unknown display falls back to the first overlay rather than the last.
        let fallback = CaptureOverlayWindow.overlayToFocus(
            in: [first, second],
            preferredDisplayID: 999
        )
        XCTAssertTrue(fallback === first)
    }

    func testSelfTimerHUDCancelsOnGlobalEscapeWithoutBecomingKey() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let hud = SelfTimerHUD()
        defer { hud.dismiss() }

        var cancelCount = 0
        hud.show(
            on: screen,
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            duration: 5,
            playTickSound: false,
            savedPosition: nil,
            persistPosition: { _ in },
            onComplete: {},
            onCancel: { cancelCount += 1 }
        )

        XCTAssertTrue(hud.isShowing)
        XCTAssertEqual(hud.panelCanBecomeKey, false)
        XCTAssertTrue(hud.hasLocalKeyMonitor)
        XCTAssertTrue(hud.hasGlobalKeyMonitor)

        // Non-Escape key does not cancel.
        let letterEvent = try makeKeyEvent(keyCode: 0, characters: "a", modifierFlags: [])
        hud.handleGlobalKeyEvent(letterEvent)
        XCTAssertTrue(hud.isShowing)
        XCTAssertEqual(cancelCount, 0)

        // Global Escape cancels immediately, strips both monitors, and is idempotent.
        let escape = try makeEscapeEvent(windowNumber: 0)
        hud.handleGlobalKeyEvent(escape)
        XCTAssertFalse(hud.hasLocalKeyMonitor)
        XCTAssertFalse(hud.hasGlobalKeyMonitor)
        hud.handleGlobalKeyEvent(escape)

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(cancelCount, 1)
        XCTAssertFalse(hud.isShowing)
    }

    func testSelfTimerHUDLocalEscapeConsumesEventAndDismissCleansMonitors() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let hud = SelfTimerHUD()
        defer { hud.dismiss() }

        var cancelCount = 0
        hud.show(
            on: screen,
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            duration: 5,
            playTickSound: false,
            savedPosition: nil,
            persistPosition: { _ in },
            onComplete: {},
            onCancel: { cancelCount += 1 }
        )

        let letterEvent = try makeKeyEvent(keyCode: 0, characters: "a", modifierFlags: [])
        XCTAssertTrue(hud.handleLocalKeyEvent(letterEvent) === letterEvent)
        XCTAssertEqual(cancelCount, 0)

        let escape = try makeEscapeEvent(windowNumber: 0)
        XCTAssertNil(hud.handleLocalKeyEvent(escape))
        XCTAssertFalse(hud.hasLocalKeyMonitor)
        XCTAssertFalse(hud.hasGlobalKeyMonitor)

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(cancelCount, 1)

        // External dismiss tears down monitors without firing onCancel.
        hud.show(
            on: screen,
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            duration: 5,
            playTickSound: false,
            savedPosition: nil,
            persistPosition: { _ in },
            onComplete: {},
            onCancel: { cancelCount += 1 }
        )
        XCTAssertTrue(hud.hasLocalKeyMonitor)
        hud.dismiss()
        XCTAssertFalse(hud.isShowing)
        XCTAssertFalse(hud.hasLocalKeyMonitor)
        XCTAssertFalse(hud.hasGlobalKeyMonitor)
        XCTAssertEqual(cancelCount, 1)
    }

    func testSelfTimerHUDDismissDuringCancelFadeOutDoesNotFireSupersededOnCancel() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let hud = SelfTimerHUD()
        defer { hud.dismiss() }

        var cancelCount = 0
        hud.show(
            on: screen,
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            duration: 5,
            playTickSound: false,
            savedPosition: nil,
            persistPosition: { _ in },
            onComplete: {},
            onCancel: { cancelCount += 1 }
        )

        let escape = try makeEscapeEvent(windowNumber: 0)
        XCTAssertNil(hud.handleLocalKeyEvent(escape))

        // External dismiss during the 160ms cancel fade-out must suppress the superseded onCancel.
        hud.dismiss()
        XCTAssertFalse(hud.isShowing)

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(cancelCount, 0)
        XCTAssertFalse(hud.isShowing)
    }

    func testSelfTimerHUDNewShowDuringCancelFadeOutDoesNotFireSupersededOnCancel() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let hud = SelfTimerHUD()
        defer { hud.dismiss() }

        var firstCancelCount = 0
        var secondCancelCount = 0
        hud.show(
            on: screen,
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            duration: 5,
            playTickSound: false,
            savedPosition: nil,
            persistPosition: { _ in },
            onComplete: {},
            onCancel: { firstCancelCount += 1 }
        )

        let escape = try makeEscapeEvent(windowNumber: 0)
        hud.handleGlobalKeyEvent(escape)

        // Starting a fresh countdown while the prior one is fading out must not
        // fire the superseded onCancel or tear down the new HUD.
        hud.show(
            on: screen,
            selectionRect: CGRect(x: 120, y: 120, width: 220, height: 160),
            duration: 5,
            playTickSound: false,
            savedPosition: nil,
            persistPosition: { _ in },
            onComplete: {},
            onCancel: { secondCancelCount += 1 }
        )

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(firstCancelCount, 0)
        XCTAssertEqual(secondCancelCount, 0)
        XCTAssertTrue(hud.isShowing)
        XCTAssertTrue(hud.hasLocalKeyMonitor)
        XCTAssertTrue(hud.hasGlobalKeyMonitor)

        // Cancelling the second HUD still fires only its own callback.
        XCTAssertNil(hud.handleLocalKeyEvent(escape))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(firstCancelCount, 0)
        XCTAssertEqual(secondCancelCount, 1)
        XCTAssertFalse(hud.isShowing)
    }

    // MARK: - GPU CALayer Composition & Caching

    func testGPULayerTreeInitializationDisablesImplicitAnimationsAndBackingStore() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        XCTAssertTrue(view.wantsLayer)
        XCTAssertTrue(view.wantsUpdateLayer)
        XCTAssertEqual(view.layerContentsRedrawPolicy, .never)

        let rootLayer = try XCTUnwrap(view.layer)
        let sublayers = try XCTUnwrap(rootLayer.sublayers)
        XCTAssertTrue(sublayers.contains(where: { $0 === view.backdropLayer }))
        XCTAssertTrue(sublayers.contains(where: { $0 === view.windowHighlightsContainerLayer }))
        XCTAssertTrue(sublayers.contains(where: { $0 === view.selectionInnerBorderLayer }))
        XCTAssertTrue(sublayers.contains(where: { $0 === view.selectionFrameLayer }))
        XCTAssertTrue(sublayers.contains(where: { $0 === view.dimensionLabelLayer }))
        XCTAssertTrue(sublayers.contains(where: { $0 === view.windowLabelLayer }))
        XCTAssertTrue(sublayers.contains(where: { $0 === view.reticleLayer }))
        XCTAssertTrue(sublayers.contains(where: { $0 === view.coordinateLabelLayer }))
        XCTAssertTrue(sublayers.contains(where: { $0 === view.presetBadgeLayer }))
        XCTAssertTrue(sublayers.contains(where: { $0 === view.bottomHintBadgeLayer }))

        XCTAssertFalse(view.backdropLayer is CAShapeLayer, "Backdrop must use GPU strip CALayers instead of a full-screen CAShapeLayer")
        XCTAssertEqual(view.backdropStripLayers.count, 4)
        XCTAssertEqual(view.backdropCornerLayers.count, 4)
        XCTAssertEqual(view.reticleLayer.sublayers?.count, 8)
        XCTAssertTrue(view.reticleLayer.actions?["position"] is NSNull)
        XCTAssertTrue(view.backdropLayer.actions?["frame"] is NSNull)
        XCTAssertTrue(view.selectionFrameLayer.actions?["shadowPath"] is NSNull)
    }

    func testSelectionDragUpdatesEvenOddBackdropCutoutAndHollowHardwareShadowPath() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 150, y: 120)))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 350, y: 280)))

        XCTAssertFalse(view.selectionFrameLayer.isHidden)
        XCTAssertFalse(view.selectionInnerBorderLayer.isHidden)
        XCTAssertFalse(view.dimensionLabelLayer.isHidden)
        XCTAssertNil(view.dimensionLabelLayer.contents, "Dimension HUD must use GPU pill + CATextLayer rather than bitmap contents")
        XCTAssertEqual(view.selectionFrameLayer.borderWidth, 1.5)
        XCTAssertGreaterThan(view.selectionFrameLayer.shadowOpacity, 0)
        XCTAssertGreaterThan(view.selectionFrameLayer.shadowRadius, 0)

        XCTAssertFalse(
            view.isBackdropDimmed(at: CGPoint(x: 250, y: 200)),
            "Selection interior must be punched out of the dimmed backdrop"
        )
        XCTAssertTrue(
            view.isBackdropDimmed(at: CGPoint(x: 40, y: 40)),
            "Area outside the selection must stay dimmed"
        )
        XCTAssertTrue(view.backdropCornerLayers.allSatisfy(\.isHidden))

        let shadowPath = try XCTUnwrap(view.selectionFrameLayer.shadowPath)
        let shadowBounds = view.selectionFrameLayer.bounds
        XCTAssertFalse(
            shadowPath.contains(CGPoint(x: shadowBounds.midX, y: shadowBounds.midY), using: .winding),
            "Hollow shadowPath must keep the selection interior unshadowed"
        )
        XCTAssertTrue(
            shadowPath.contains(CGPoint(x: shadowBounds.midX, y: 0.75), using: .winding),
            "Hollow shadowPath must cover the 1.5pt selection border strip"
        )
        XCTAssertEqual(view.reticleLayer.position, CGPoint(x: 350, y: 280))

        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: NSPoint(x: 350, y: 280)))
        XCTAssertTrue(view.selectionFrameLayer.isHidden)
        XCTAssertTrue(view.selectionInnerBorderLayer.isHidden)
        XCTAssertTrue(view.isBackdropDimmed(at: CGPoint(x: 250, y: 200)))
    }

    func testStaticBadgesAreCachedAcrossHighFrequencyMouseMoved() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let view = CaptureOverlayView(
            frame: frame,
            settings: settings,
            safeAreaTopInset: 0,
            smartSelection: .screenshot
        )
        let hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView = view
        view.setMode(.area)

        XCTAssertFalse(view.presetBadgeLayer.isHidden)
        XCTAssertFalse(view.bottomHintBadgeLayer.isHidden)
        let initialPresetRenders = view.presetBadgeRenderCount
        let initialBottomHintRenders = view.bottomHintBadgeRenderCount
        defer { view.restoreCursorIfNeeded() }
        XCTAssertEqual(initialPresetRenders, 1)
        XCTAssertEqual(initialBottomHintRenders, 1)

        // Simulate 60 high-frequency cursor moves; static badges must stay cached.
        for step in 0..<60 {
            let pt = NSPoint(x: 100 + CGFloat(step) * 5, y: 120 + CGFloat(step) * 3)
            view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: pt))
        }

        XCTAssertEqual(view.presetBadgeRenderCount, initialPresetRenders)
        XCTAssertEqual(view.bottomHintBadgeRenderCount, initialBottomHintRenders)
        XCTAssertFalse(view.reticleLayer.isHidden)
        XCTAssertEqual(view.reticleLayer.position, CGPoint(x: 100 + 59 * 5, y: 120 + 59 * 3))
        XCTAssertFalse(view.coordinateLabelLayer.isHidden)
        XCTAssertNil(view.coordinateLabelLayer.contents, "Coordinate HUD must use static CALayer pill + CATextLayer without bitmap allocations")

        // Cycling preset with R invalidates and re-renders only the preset badge cache.
        view.keyDown(with: try makeKeyEvent(keyCode: 15, characters: "r", modifierFlags: []))
        XCTAssertEqual(view.presetBadgeRenderCount, initialPresetRenders + 1)
        XCTAssertEqual(view.bottomHintBadgeRenderCount, initialBottomHintRenders)
    }

    func testOnlyTheBuiltInSquarePresetTranslatesItsName() throws {
        let (settings, suite) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let builtIn = CapturePreset.aspectRatio(width: 1, height: 1, name: "Square")
        let customRatio = CapturePreset.aspectRatio(width: 7, height: 3, name: "Square")
        let customSize = CapturePreset.fixedSize(width: 800, height: 450, name: "Square")
        settings.capturePreset = builtIn
        settings.hiddenBuiltinPresets = [builtIn]
        settings.customCapturePresets = [customRatio, customSize, builtIn]
        XCTAssertEqual(settings.visiblePresetChoices.suffix(3).map(\.localizedDisplayName), [
            "7:3 (Square)", "800 × 450 pt (Square)", "1:1 (Square)"
        ])
        XCTAssertEqual(settings.capturePresetChoice.localizedDisplayName, "1:1 (Square)")

        settings.hiddenBuiltinPresets = Set(CapturePreset.allBuiltins).subtracting([.freeform, builtIn])
        settings.customCapturePresets = [builtIn]
        let choices = settings.visiblePresetChoices.filter { $0.preset == builtIn }
        XCTAssertEqual(choices.map(\.localizedDisplayName), ["1:1 (\(String(localized: "Square")))", "1:1 (Square)"])
        XCTAssertEqual(Set(choices.map(\.id)).count, 2)

        settings.capturePresetChoice = try XCTUnwrap(choices.first)
        let view = makeAreaOverlayView(settings: settings)
        defer { view.restoreCursorIfNeeded() }
        let initialRenders = view.presetBadgeRenderCount
        view.keyDown(with: try makeKeyEvent(keyCode: 15, characters: "r", modifierFlags: []))
        XCTAssertEqual(settings.capturePresetChoice, choices.last)
        XCTAssertEqual(settings.capturePresetChoice.localizedDisplayName, "1:1 (Square)")
        XCTAssertEqual(view.presetBadgeRenderCount, initialRenders + 1)
        view.keyDown(with: try makeKeyEvent(keyCode: 15, characters: "r", modifierFlags: [.shift]))
        XCTAssertEqual(settings.capturePresetChoice, choices.first)
        XCTAssertEqual(view.presetBadgeRenderCount, initialRenders + 2)
    }

    func testRemovingADuplicatePresetKeepsMenuOrderAndTheSelectedOccurrence() throws {
        let (settings, suite) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let preferences = PreferencesViewModel(settings: settings, permissionManager: PermissionManager())
        let first = CapturePreset.aspectRatio(width: 3, height: 4, name: "Portrait")
        let middle = CapturePreset.aspectRatio(width: 2, height: 1, name: "Wide")
        let next = CapturePreset.aspectRatio(width: 7, height: 3, name: "Cinema")
        preferences.customCapturePresets = [first, middle, first]
        preferences.removeCustomCapturePreset(at: 2, matching: first)
        XCTAssertEqual(preferences.customCapturePresets, [first, middle])

        preferences.customCapturePresets = [next, first, middle, first, next]
        settings.capturePresetChoice = try XCTUnwrap(settings.visiblePresetChoices.dropLast().last)
        preferences.removeCustomCapturePreset(at: 0, matching: next)
        let restored = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(restored.capturePresetChoice, restored.visiblePresetChoices.dropLast().last)
        let view = makeAreaOverlayView(settings: restored)
        defer { view.restoreCursorIfNeeded() }
        view.keyDown(with: try makeKeyEvent(keyCode: 15, characters: "r", modifierFlags: []))
        XCTAssertEqual(restored.capturePreset, next)
        preferences.removeCustomCapturePreset(at: 3, matching: next)
        XCTAssertEqual(restored.capturePreset, .freeform)
    }

    func testFixedPresetUsesPointsWhileTheCropUsesDisplayPixels() throws {
        let size = CapturePreset.fixedSize(width: 201, height: 101, name: nil)
        let (view, previews) = makeAllInOneOverlayView(activePreset: size)
        let point = NSPoint(x: 650.5, y: 475.5)
        let previousCursor = NSCursor.current
        defer { previousCursor.set() }
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: point))
        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: point))
        let rect = try XCTUnwrap(previews.last)
        XCTAssertEqual(rect.size, CGSize(width: 201, height: 101))
        XCTAssertEqual(size.localizedDisplayName(isBuiltIn: false), "201 × 101 pt")
        for scale in [1, 2] {
            let crop = CaptureDisplayGeometry.frozenImageCropRect(
                screenLocalRect: rect, screenSize: view.bounds.size,
                imageSize: CGSize(width: view.bounds.width * CGFloat(scale), height: view.bounds.height * CGFloat(scale))
            )
            XCTAssertEqual(crop.size, CGSize(width: 201 * scale, height: 101 * scale))
        }
    }

    func testFixedSizePresetPreviewReusesDimensionLabelCacheAcrossMouseMoves() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }
        settings.capturePreset = .fixedSize(width: 240, height: 160, name: "Card")

        let view = makeAreaOverlayView(settings: settings)
        let initialPresetRenders = view.presetBadgeRenderCount

        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: NSPoint(x: 300, y: 260)))
        XCTAssertEqual(view.dimensionLabelRenderCount, 1)
        let firstLabelOrigin = view.dimensionLabelLayer.frame.origin
        let initialShadowPath = try XCTUnwrap(view.selectionFrameLayer.shadowPath)

        for offset in 1...20 {
            let pt = NSPoint(x: 300 + CGFloat(offset) * 4, y: 260 + CGFloat(offset) * 2)
            view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: pt))
        }

        XCTAssertEqual(view.dimensionLabelRenderCount, 1)
        XCTAssertEqual(view.presetBadgeRenderCount, initialPresetRenders)
        XCTAssertNotEqual(view.dimensionLabelLayer.frame.origin, firstLabelOrigin)
        XCTAssertTrue(view.reticleLayer.isHidden)
        XCTAssertFalse(view.selectionFrameLayer.isHidden)
        XCTAssertTrue(view.selectionFrameLayer.shadowPath === initialShadowPath, "Fixed-size translation must reuse cached shadowPath")

        let lastCenter = CGPoint(x: 380, y: 300)
        XCTAssertFalse(view.isBackdropDimmed(at: lastCenter))
        XCTAssertTrue(view.isBackdropDimmed(at: CGPoint(x: 10, y: 10)))
    }

    func testWindowSelectionAndOverlappingMultiSelectUpdateBackdropAndHighlights() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let screen = try XCTUnwrap(NSScreen.main)
        let displayBounds = CGDisplayBounds(screen.displayID)
        let firstWindow = WindowInfo(
            id: 101,
            title: "First",
            appName: "Capso",
            frame: CGRect(
                x: displayBounds.minX + 100,
                y: displayBounds.maxY - 360,
                width: 260,
                height: 200
            )
        )
        let secondWindow = WindowInfo(
            id: 202,
            title: "Second",
            appName: "Capso",
            frame: CGRect(
                x: displayBounds.minX + 220,
                y: displayBounds.maxY - 300,
                width: 260,
                height: 200
            )
        )

        let overlayWindow = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: false
        )
        defer { overlayWindow.deactivate() }
        let view = try XCTUnwrap(overlayWindow.contentView as? CaptureOverlayView)
        view.setMode(.windowSelection([firstWindow, secondWindow]))

        // Hover inside firstWindow (view-local y = displayBounds.height - (localTopLeftY + height) = 160...360).
        let firstPoint = NSPoint(x: 150, y: 240)
        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: firstPoint))
        XCTAssertFalse(view.windowLabelLayer.isHidden)
        XCTAssertEqual(view.windowLabelRenderCount, 1)
        XCTAssertFalse(view.isBackdropDimmed(at: firstPoint))
        let firstHighlight = try XCTUnwrap(view.windowHighlightSublayers.first)
        XCTAssertFalse(firstHighlight is CAShapeLayer, "Window highlights must be plain rect-sized GPU CALayers")
        XCTAssertEqual(firstHighlight.frame.size, CGSize(width: 260, height: 200))
        XCTAssertEqual(firstHighlight.borderWidth, 3.0)
        XCTAssertEqual(firstHighlight.cornerRadius, 10.0)

        // Moving inside the same window must not re-render the cached window label.
        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: NSPoint(x: 165, y: 250)))
        XCTAssertEqual(view.windowLabelRenderCount, 1)

        // Sweeping to secondWindow then back to firstWindow hits the bounded window label cache.
        let secondOnlyPoint = NSPoint(x: 420, y: 180)
        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: secondOnlyPoint))
        XCTAssertEqual(view.windowLabelRenderCount, 2)
        view.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: firstPoint))
        XCTAssertEqual(view.windowLabelRenderCount, 2, "Revisiting a previously hovered window must reuse its cached label image")

        // Multi-select both overlapping windows and verify the overlap stays punched out.
        let hintRendersBeforeSelect = view.bottomHintBadgeRenderCount
        view.handleWindowClick(firstWindow.id, modifierFlags: .shift)
        view.handleWindowClick(secondWindow.id, modifierFlags: .shift)
        XCTAssertGreaterThan(view.bottomHintBadgeRenderCount, hintRendersBeforeSelect)

        let overlapPoint = CGPoint(x: 280, y: 220)
        XCTAssertFalse(
            view.isBackdropDimmed(at: overlapPoint),
            "Overlapping multi-selected windows must stay punched out"
        )
        XCTAssertTrue(view.isBackdropDimmed(at: CGPoint(x: 10, y: 10)))
        XCTAssertNotNil(
            view.multiWindowMaskLayerForTesting.contents,
            "Multi-window alpha mask must produce a valid CGImage using a supported Quartz pixel format"
        )
    }

    func testBackingScaleSyncsContentsScaleAcrossLayerTree() throws {
        let (settings, defaultsSuiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName) }

        let view = makeAreaOverlayView(settings: settings)
        let expectedScale = max(view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, 1.0)
        XCTAssertEqual(view.backdropLayer.contentsScale, expectedScale)
        XCTAssertEqual(view.selectionFrameLayer.contentsScale, expectedScale)
        XCTAssertEqual(view.reticleLayer.contentsScale, expectedScale)
        XCTAssertEqual(view.presetBadgeLayer.contentsScale, expectedScale)
        XCTAssertEqual(view.bottomHintBadgeLayer.contentsScale, expectedScale)
    }

    /// Hosts the all-in-one selection overlay and records every live preview it
    /// publishes, which is how the window observes selection changes.
    private func makeAllInOneOverlayView(
        activePreset: CapturePreset
    ) -> (AllInOneSelectionOverlayView, PreviewRecorder) {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let view = AllInOneSelectionOverlayView(
            frame: frame,
            selectionRect: CGRect(x: 200, y: 160, width: 300, height: 200),
            minSelectionSize: CGSize(width: 24, height: 24),
            activePreset: activePreset
        )
        let hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView = view

        let recorder = PreviewRecorder()
        view.onSelectionPreviewChanged = { recorder.rects.append($0) }
        return (view, recorder)
    }

    @MainActor
    private final class PreviewRecorder {
        var rects: [CGRect] = []
        var last: CGRect? { rects.last }
    }

    private func makeMouseEvent(
        _ type: NSEvent.EventType,
        at location: NSPoint,
        modifierFlags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    func testAreaDimmingCanBeDisabledWithoutChangingWindowSelection() throws {
        let (settings, suite) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        XCTAssertTrue(settings.dimScreenWhileSelecting)
        settings.dimScreenWhileSelecting = false
        let stored = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertFalse(stored.dimScreenWhileSelecting)
        let view = CaptureOverlayView(frame: NSRect(x: 0, y: 0, width: 100, height: 100),
                                      settings: stored, safeAreaTopInset: 0, presetsDisabled: true)
        func backdropAlpha() throws -> CGFloat {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.colorAt(x: 5, y: 5)).alphaComponent
        }
        XCTAssertEqual(try backdropAlpha(), 0.38, accuracy: 0.01)
        view.dimAreaSelection = stored.dimScreenWhileSelecting
        XCTAssertLessThan(try backdropAlpha(), 0.01)
        view.setMode(.windowSelection([]))
        XCTAssertEqual(try backdropAlpha(), 0.3, accuracy: 0.01)
    }

    private func makeSettings() -> (AppSettings, String) {
        let suiteName = "CaptureOverlayInteractionTests.\(UUID().uuidString)"
        return (AppSettings(defaults: UserDefaults(suiteName: suiteName)!), suiteName)
    }

    private func makeEscapeEvent(windowNumber: Int, type: NSEvent.EventType = .keyDown) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
    }

    private func makeFlagsChangedEvent(
        modifierFlags: NSEvent.ModifierFlags,
        keyCode: UInt16 = 56
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func makeKeyEvent(
        type: NSEvent.EventType = .keyDown,
        keyCode: UInt16,
        characters: String,
        modifierFlags: NSEvent.ModifierFlags,
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    // MARK: - P2-Capture-3: Idempotent event monitor installation and single-remove ownership

    func testCaptureOverlayWindowEventMonitorsAreIdempotentAndRemovedExactlyOnce() async throws {
        let (settings, suiteName) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        var nextTokenID = 0
        var activeTokens = Set<Int>()
        var duplicateRemoveCount = 0
        var capturedGlobalKeyHandler: ((NSEvent) -> Void)?

        let registrar = EventMonitorRegistrar(
            addGlobal: { mask, handler in
                nextTokenID += 1
                activeTokens.insert(nextTokenID)
                if mask.contains(.keyDown) {
                    capturedGlobalKeyHandler = handler
                }
                return nextTokenID
            },
            addLocal: { _, _ in
                nextTokenID += 1
                activeTokens.insert(nextTokenID)
                return nextTokenID
            },
            remove: { token in
                guard let id = token as? Int else { return }
                if activeTokens.remove(id) == nil {
                    duplicateRemoveCount += 1
                }
            }
        )

        let screen = try XCTUnwrap(NSScreen.main)
        let window = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: true
        )
        window.eventMonitorRegistrar = registrar

        var cancelCount = 0
        window.onCancelled = { cancelCount += 1 }

        // Repeated activate() must remove prior monitors before reinstalling.
        window.activate(mode: .area, makeKey: false)
        let baselineCount = activeTokens.count
        XCTAssertEqual(baselineCount, 4)

        let firstGlobalHandler = try XCTUnwrap(capturedGlobalKeyHandler)
        window.activate(mode: .area, makeKey: false)
        XCTAssertEqual(activeTokens.count, baselineCount)
        XCTAssertEqual(duplicateRemoveCount, 0)

        // lockForHandoff -> deactivate -> deactivate must remove each token at most once.
        window.lockForHandoff()
        XCTAssertTrue(activeTokens.isEmpty)
        window.deactivate()
        window.deactivate()
        XCTAssertEqual(duplicateRemoveCount, 0)

        // Late queued global Escape callback from an ended session must not fire onCancelled.
        firstGlobalHandler(try makeEscapeEvent(windowNumber: 0))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(cancelCount, 0)
    }

    func testAllInOneToolbarWindowEventMonitorsAreIdempotentAndRemovedExactlyOnce() throws {
        var nextTokenID = 0
        var activeTokens = Set<Int>()
        var duplicateRemoveCount = 0

        let registrar = EventMonitorRegistrar(
            addGlobal: { _, _ in
                nextTokenID += 1
                activeTokens.insert(nextTokenID)
                return nextTokenID
            },
            addLocal: { _, _ in
                nextTokenID += 1
                activeTokens.insert(nextTokenID)
                return nextTokenID
            },
            remove: { token in
                guard let id = token as? Int else { return }
                if activeTokens.remove(id) == nil {
                    duplicateRemoveCount += 1
                }
            }
        )

        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: nil
        )
        toolbar.eventMonitorRegistrar = registrar
        defer { toolbar.close() }

        toolbar.show()
        let activeAfterFirstShow = activeTokens.count
        XCTAssertEqual(activeAfterFirstShow, 3)

        // Repeated show() closes previous session and keeps monitor count constant.
        toolbar.show()
        XCTAssertEqual(activeTokens.count, activeAfterFirstShow)
        XCTAssertEqual(duplicateRemoveCount, 0)

        toolbar.setInteractionEnabled(false)
        XCTAssertTrue(activeTokens.isEmpty)

        toolbar.close()
        toolbar.close()
        XCTAssertTrue(activeTokens.isEmpty)
        XCTAssertEqual(duplicateRemoveCount, 0)
    }

    func testAllInOneToolbarSuppressesEscapeAndReturnRepeatsAcrossPhaseTransitions() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try XCTUnwrap(CGContext(
            data: nil,
            width: max(1, Int(screen.frame.width)),
            height: max(1, Int(screen.frame.height)),
            bitsPerComponent: 8,
            bytesPerRow: max(1, Int(screen.frame.width)) * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage())

        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 220, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        defer {
            toolbar.close()
            _ = EscapeKeyPressSwallower.shared.handle(try! makeEscapeEvent(windowNumber: 0, type: .keyUp))
        }

        var cancelCount = 0
        var copyCount = 0
        toolbar.onCancel = { cancelCount += 1 }
        toolbar.onCopyRendered = { _, _ in copyCount += 1 }
        toolbar.onCopy = { _ in copyCount += 1 }
        toolbar.show()

        let overlayWindowNumber = try XCTUnwrap(toolbar.selectionOverlayWindow?.windowNumber)
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)

        // 1. Holding Escape while exiting text editing must NOT cancel the capture on autorepeats.
        session.handleTextEditingStarted(fontSize: 18, hasFill: false, hasOutline: false, hasStroke: false)
        let escDown = try makeKeyEvent(type: .keyDown, keyCode: 53, characters: "\u{1B}", windowNumber: overlayWindowNumber, isARepeat: false)
        XCTAssertNil(toolbar.handleKeyboardEvent(escDown))
        XCTAssertEqual(cancelCount, 0)

        // Text editing finishes; held Escape repeat arrives -> must be swallowed without calling onCancel.
        session.handleTextEditingEnded()
        let escRepeat = try makeKeyEvent(type: .keyDown, keyCode: 53, characters: "\u{1B}", windowNumber: overlayWindowNumber, isARepeat: true)
        XCTAssertNil(toolbar.handleKeyboardEvent(escRepeat))
        XCTAssertEqual(cancelCount, 0)

        // keyUp ends suppression; a fresh Escape press cancels once and arms EscapeKeyPressSwallower.
        let escUp = try makeKeyEvent(type: .keyUp, keyCode: 53, characters: "\u{1B}", windowNumber: overlayWindowNumber, isARepeat: false)
        XCTAssertNil(toolbar.handleKeyboardEvent(escUp))

        let freshEscDown = try makeKeyEvent(type: .keyDown, keyCode: 53, characters: "\u{1B}", windowNumber: overlayWindowNumber, isARepeat: false)
        XCTAssertNil(toolbar.handleKeyboardEvent(freshEscDown))
        XCTAssertEqual(cancelCount, 1)
        XCTAssertTrue(EscapeKeyPressSwallower.shared.isSwallowing)
        XCTAssertNil(EscapeKeyPressSwallower.shared.handle(try makeKeyEvent(type: .keyUp, keyCode: 53, characters: "\u{1B}", windowNumber: 0, isARepeat: false)))
        XCTAssertFalse(EscapeKeyPressSwallower.shared.isSwallowing)
        // Release Escape on toolbar so consumedPhaseKeys clears too.
        XCTAssertNil(toolbar.handleKeyboardEvent(escUp))

        // 2. Holding Return to copy/finish must fire once and swallow repeats until keyUp.
        let returnDown = try makeKeyEvent(type: .keyDown, keyCode: 36, characters: "\r", windowNumber: overlayWindowNumber, isARepeat: false)
        XCTAssertNil(toolbar.handleKeyboardEvent(returnDown))
        XCTAssertTrue(EscapeKeyPressSwallower.shared.isSwallowing)

        let returnRepeat = try makeKeyEvent(type: .keyDown, keyCode: 36, characters: "\r", windowNumber: overlayWindowNumber, isARepeat: true)
        XCTAssertNil(toolbar.handleKeyboardEvent(returnRepeat))
        XCTAssertNil(EscapeKeyPressSwallower.shared.handle(returnRepeat))

        for _ in 0..<50 where copyCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(copyCount, 1)

        // Allow any stray repeat render to settle if a bug allowed it through.
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(copyCount, 1)

        let returnUp = try makeKeyEvent(type: .keyUp, keyCode: 36, characters: "\r", windowNumber: overlayWindowNumber, isARepeat: false)
        XCTAssertNil(toolbar.handleKeyboardEvent(returnUp))
        XCTAssertNil(EscapeKeyPressSwallower.shared.handle(returnUp))
        XCTAssertFalse(EscapeKeyPressSwallower.shared.isSwallowing)
    }

    func testOwnedEventMonitorDeinitRemovesResidualMonitorOnceIncludingOffMainThread() async throws {
        // 1. Deallocating on main thread without invalidate() removes once.
        var mainThreadRemoveCount = 0
        do {
            let monitor = OwnedEventMonitor(token: "main-token") { _ in
                XCTAssertTrue(Thread.isMainThread)
                mainThreadRemoveCount += 1
            }
            XCTAssertTrue(monitor.isActive)
        }
        XCTAssertEqual(mainThreadRemoveCount, 1)

        // 2. Explicit invalidate() followed by deinit still removes at most once.
        var explicitRemoveCount = 0
        do {
            let monitor = OwnedEventMonitor(token: "explicit-token") { _ in
                explicitRemoveCount += 1
            }
            monitor.invalidate()
            XCTAssertFalse(monitor.isActive)
            monitor.invalidate()
        }
        XCTAssertEqual(explicitRemoveCount, 1)

        // 3. Deallocating off main thread dispatches removal to main thread exactly once.
        let expectation = expectation(description: "off-main deinit removes monitor on main thread")
        let removeState = Mutex<(count: Int, onMainThread: Bool)>((0, false))
        await Task.detached(priority: .utility) {
            XCTAssertFalse(Thread.isMainThread)
            let monitor = OwnedEventMonitor(token: "bg-token") { _ in
                let isMain = Thread.isMainThread
                removeState.withLock {
                    $0.count += 1
                    $0.onMainThread = isMain
                }
                expectation.fulfill()
            }
            XCTAssertTrue(monitor.isActive)
        }.value
        await fulfillment(of: [expectation], timeout: 2.0)
        let result = removeState.withLock { $0 }
        XCTAssertEqual(result.count, 1)
        XCTAssertTrue(result.onMainThread)
    }

    private func makeKeyEvent(
        type: NSEvent.EventType,
        keyCode: UInt16,
        characters: String,
        windowNumber: Int,
        isARepeat: Bool
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: isARepeat,
            keyCode: keyCode
        ))
    }
}
