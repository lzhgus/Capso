import AppKit
import ShareKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

final class AppSupportHelpersTests: XCTestCase {

    // MARK: - CenterLockKeyTracker

    func testCenterLockKeyTrackerTogglesAndIgnoresRepeatsAndChords() {
        var tracker = CenterLockKeyTracker()
        let shortcut = SquareCenterLockShortcut.default

        // Non-matching key is ignored.
        let wrongKey = tracker.handle(
            keyCode: shortcut.keyCode + 1,
            isKeyUp: false,
            isRepeat: false,
            modifiers: [],
            shortcut: shortcut
        )
        XCTAssertEqual(wrongKey, .init(consumed: false, shouldUpdateGeometry: false))
        XCTAssertFalse(tracker.isHeld)

        // Modified chord (⌘C) is not consumed so copy still works.
        let cmdChord = tracker.handle(
            keyCode: shortcut.keyCode,
            isKeyUp: false,
            isRepeat: false,
            modifiers: [.command],
            shortcut: shortcut
        )
        XCTAssertEqual(cmdChord, .init(consumed: false, shouldUpdateGeometry: false))
        XCTAssertFalse(tracker.isHeld)

        // Key down activates hold.
        let down = tracker.handle(
            keyCode: shortcut.keyCode,
            isKeyUp: false,
            isRepeat: false,
            modifiers: [.shift],
            shortcut: shortcut
        )
        XCTAssertEqual(down, .init(consumed: true, shouldUpdateGeometry: true))
        XCTAssertTrue(tracker.isHeld)

        // Key repeat is ignored.
        let rep = tracker.handle(
            keyCode: shortcut.keyCode,
            isKeyUp: false,
            isRepeat: true,
            modifiers: [.shift],
            shortcut: shortcut
        )
        XCTAssertEqual(rep, .init(consumed: false, shouldUpdateGeometry: false))
        XCTAssertTrue(tracker.isHeld)

        // Key up clears hold.
        let up = tracker.handle(
            keyCode: shortcut.keyCode,
            isKeyUp: true,
            isRepeat: false,
            modifiers: [.shift],
            shortcut: shortcut
        )
        XCTAssertEqual(up, .init(consumed: true, shouldUpdateGeometry: true))
        XCTAssertFalse(tracker.isHeld)
    }

    func testCenterLockKeyTrackerRequireShiftOrDragMode() {
        var tracker = CenterLockKeyTracker()
        let shortcut = SquareCenterLockShortcut.default

        // Plain press without Shift or drag does not consume.
        let plain = tracker.handle(
            keyCode: shortcut.keyCode,
            isKeyUp: false,
            isRepeat: false,
            modifiers: [],
            shortcut: shortcut,
            requireShiftOrDrag: true,
            isActiveDrag: false
        )
        XCTAssertEqual(plain, .init(consumed: false, shouldUpdateGeometry: false))
        XCTAssertFalse(tracker.isHeld)

        // Press during active drag consumes and engages.
        let duringDrag = tracker.handle(
            keyCode: shortcut.keyCode,
            isKeyUp: false,
            isRepeat: false,
            modifiers: [],
            shortcut: shortcut,
            requireShiftOrDrag: true,
            isActiveDrag: true
        )
        XCTAssertEqual(duringDrag, .init(consumed: true, shouldUpdateGeometry: true))
        XCTAssertTrue(tracker.isHeld)

        tracker.reset()
        XCTAssertFalse(tracker.isHeld)
    }

    // MARK: - ShareError.localizedSummary & localizedWizardFeedback

    func testShareErrorLocalizedSummaryAndWizardFeedbackCoverAllCases() {
        let cases: [ShareError] = [
            .notConfigured,
            .invalidCredentials,
            .invalidURLPrefix(reason: "missing https"),
            .network(underlying: "timed out"),
            .quotaExceeded,
            .publicAccessUnreachable,
            .unknown("disk full")
        ]

        for error in cases {
            XCTAssertFalse(error.localizedSummary.isEmpty, "Empty summary for \(error)")
            let feedback = error.localizedWizardFeedback
            XCTAssertFalse(feedback.headline.isEmpty, "Empty wizard headline for \(error)")
            XCTAssertFalse(feedback.detail.isEmpty, "Empty wizard detail for \(error)")
        }

        XCTAssertTrue(ShareError.network(underlying: "timed out").localizedSummary.contains("timed out"))
        XCTAssertTrue(ShareError.invalidURLPrefix(reason: "missing https").localizedSummary.contains("missing https"))
        XCTAssertTrue(ShareError.unknown("disk full").localizedSummary.contains("disk full"))
    }

    // MARK: - WindowDragHandle

    @MainActor
    func testWindowDragHandleInvokesOnDragEndedAfterPerformDragSwallowsMouseUp() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 180, width: 240, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let handle = WindowDragHandle.HandleView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        window.contentView = handle
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        var draggedOrigins: [NSPoint] = []
        var tapCount = 0
        var performDragCount = 0
        var simulatedTargetOrigin = NSPoint(x: 360, y: 420)

        handle.onDragEnded = { draggedOrigins.append($0) }
        handle.onTap = { tapCount += 1 }
        handle.performWindowDrag = { targetWindow, _ in
            performDragCount += 1
            // Simulate AppKit moving the window and swallowing the terminating mouseUp.
            targetWindow.setFrameOrigin(simulatedTargetOrigin)
        }

        func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ))
        }

        // 1. Drag >= 4pt invokes performWindowDrag and fires onDragEnded immediately without mouseUp.
        handle.mouseDown(with: try mouseEvent(.leftMouseDown, at: NSPoint(x: 40, y: 40)))
        handle.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 52, y: 40)))

        XCTAssertEqual(performDragCount, 1)
        XCTAssertEqual(draggedOrigins.count, 1)
        XCTAssertEqual(draggedOrigins[0].x, 360, accuracy: 0.5)
        XCTAssertEqual(draggedOrigins[0].y, 420, accuracy: 0.5)
        XCTAssertEqual(tapCount, 0)

        // 2. A stray mouseUp after performDrag must not double-fire onDragEnded or spuriously trigger onTap.
        handle.mouseUp(with: try mouseEvent(.leftMouseUp, at: NSPoint(x: 52, y: 40)))
        XCTAssertEqual(draggedOrigins.count, 1)
        XCTAssertEqual(tapCount, 0)

        // 3. Subsequent drag works cleanly (isDragging / mouseDownEvent were reset).
        simulatedTargetOrigin = NSPoint(x: 410, y: 500)
        handle.mouseDown(with: try mouseEvent(.leftMouseDown, at: NSPoint(x: 20, y: 20)))
        handle.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 20, y: 30)))

        XCTAssertEqual(performDragCount, 2)
        XCTAssertEqual(draggedOrigins.count, 2)
        XCTAssertEqual(draggedOrigins[1].x, 410, accuracy: 0.5)
        XCTAssertEqual(draggedOrigins[1].y, 500, accuracy: 0.5)
        XCTAssertEqual(tapCount, 0)

        // 4. Pure click (with jitter < 4pt) triggers onTap and never starts a drag.
        handle.mouseDown(with: try mouseEvent(.leftMouseDown, at: NSPoint(x: 30, y: 30)))
        handle.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 32, y: 31)))
        handle.mouseUp(with: try mouseEvent(.leftMouseUp, at: NSPoint(x: 32, y: 31)))

        XCTAssertEqual(performDragCount, 2)
        XCTAssertEqual(draggedOrigins.count, 2)
        XCTAssertEqual(tapCount, 1)
    }
}
