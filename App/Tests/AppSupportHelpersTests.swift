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
}
