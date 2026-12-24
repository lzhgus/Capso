import AppKit
import CaptureKit
import XCTest
@testable import Capso
import SharedKit

@MainActor
final class CaptureOverlayInteractionTests: XCTestCase {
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

    func testDeactivateClosesWithoutFadeSoOverlayStaysOutOfCaptures() throws {
        let (settings, suite) = makeSettings()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let panel = CaptureOverlayWindow(
            screen: try XCTUnwrap(NSScreen.main), settings: settings, handlesGlobalKeyEvents: false
        )
        panel.deactivate()
        XCTAssertEqual(panel.animationBehavior, .none)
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
}
