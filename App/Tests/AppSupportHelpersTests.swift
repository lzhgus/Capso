import AppKit
import HistoryKit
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

    // MARK: - HistoryCollectionDetailView.insertIndex & HistoryGridSelection

    @MainActor
    func testInsertIndexAfterSelectionHandlesEmptyAndMissingAnchor() {
        let anchor = UUID()
        // Empty collection must return nil instead of trapping on entries[0].
        XCTAssertNil(HistoryCollectionDetailView.insertIndex(after: anchor, in: []))
        XCTAssertNil(HistoryCollectionDetailView.insertIndex(after: nil, in: []))

        let e1 = makeEntry()
        let e2 = makeEntry()
        XCTAssertNil(HistoryCollectionDetailView.insertIndex(after: UUID(), in: [e1, e2]))
        XCTAssertEqual(HistoryCollectionDetailView.insertIndex(after: e1.id, in: [e1, e2]), 1)
        XCTAssertEqual(HistoryCollectionDetailView.insertIndex(after: e2.id, in: [e1, e2]), 2)
    }

    func testHistoryGridSelectionClickAndKeyboardMove() {
        let ids = (0..<4).map { _ in UUID() }
        var selection: Set<UUID> = []
        var anchor: UUID?

        XCTAssertEqual(HistoryGridSelection.columnCount(for: 100), 1)
        XCTAssertGreaterThanOrEqual(HistoryGridSelection.columnCount(for: 600), 3)

        HistoryGridSelection.applyClick(
            id: ids[0], orderedIDs: ids, modifiers: [], selection: &selection, anchorID: &anchor
        )
        XCTAssertEqual(selection, [ids[0]])
        XCTAssertEqual(anchor, ids[0])

        // Shift-click selects range [0...2].
        HistoryGridSelection.applyClick(
            id: ids[2], orderedIDs: ids, modifiers: [.shift], selection: &selection, anchorID: &anchor
        )
        XCTAssertEqual(selection, Set(ids[0...2]))

        // Command-click toggles item out.
        HistoryGridSelection.applyClick(
            id: ids[1], orderedIDs: ids, modifiers: [.command], selection: &selection, anchorID: &anchor
        )
        XCTAssertEqual(selection, [ids[0], ids[2]])
        XCTAssertEqual(anchor, ids[1])

        // Move right from index 1 -> index 2.
        HistoryGridSelection.move(
            .rightArrow, extending: false, columns: 2, orderedIDs: ids, selection: &selection, anchorID: &anchor
        )
        XCTAssertEqual(selection, [ids[2]])
        XCTAssertEqual(anchor, ids[2])
    }

    // MARK: - Helpers

    private func makeEntry() -> HistoryEntry {
        HistoryEntry(
            id: UUID(),
            captureMode: .area,
            imageWidth: 100,
            imageHeight: 100,
            thumbnailFileName: "thumbnail.jpg",
            fullImageFileName: "capture.png",
            fileSize: 1024
        )
    }
}
