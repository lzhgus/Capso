import KeyboardShortcuts
import SharedKit
import AppKit
@testable import ShareKit
import XCTest
@testable import Capso

@MainActor
final class CaptureSelectionActionTests: XCTestCase {
    func testSwapCaptureShortcutsPreservesBothKeysAndSupportsAnEmptyBinding() {
        let area = KeyboardShortcuts.Name("testArea-\(UUID())")
        let all = KeyboardShortcuts.Name("testAll-\(UUID())")
        defer {
            KeyboardShortcuts.setShortcut(nil, for: area)
            KeyboardShortcuts.setShortcut(nil, for: all)
        }
        let four = KeyboardShortcuts.Shortcut(.four, modifiers: [.command, .shift])
        let five = KeyboardShortcuts.Shortcut(.five, modifiers: [.command, .shift])
        KeyboardShortcuts.setShortcut(four, for: area)
        KeyboardShortcuts.setShortcut(five, for: all)
        ShortcutSettingsView.swapShortcuts(all, area)
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: all), four)
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: area), five)

        KeyboardShortcuts.setShortcut(nil, for: area)
        ShortcutSettingsView.swapShortcuts(all, area)
        XCTAssertNil(KeyboardShortcuts.getShortcut(for: all))
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: area), four)
    }

    func testRejectedAreaShortcutsPreserveTheActiveCaptureAction() throws {
        let actions: [CaptureCoordinator.PostCaptureAction] = [.default, .clipboard, .annotate, .pin, .share]

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for activeAction in actions {
            for rejectedAction in actions {
                let suiteName = "CaptureSelectionActionTests.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
                defer { defaults.removePersistentDomain(forName: suiteName) }
                let coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))
                coordinator.shareCoordinator = ShareCoordinator(pasteboard: board, destination: UnusedShareDestination())

                // Stay on the main actor without yielding: the selection start is
                // pending, and no real screen capture or selection UI is needed.
                start(activeAction, on: coordinator)
                XCTAssertTrue(coordinator.isCaptureSelectionActive)
                XCTAssertEqual(coordinator.pendingAction, activeAction)

                start(rejectedAction, on: coordinator)
                XCTAssertTrue(coordinator.isCaptureSelectionActive)
                XCTAssertEqual(
                    coordinator.pendingAction,
                    activeAction,
                    "Rejected \(rejectedAction) must preserve active \(activeAction)"
                )
            }
        }
    }

    func testRecaptureWaitsTwoFramesOnTheSlowestScreen() {
        XCTAssertEqual(CaptureCoordinator.recaptureDelay(refreshRates: [60]), 2.0 / 60)
        XCTAssertEqual(CaptureCoordinator.recaptureDelay(refreshRates: [120]), 2.0 / 120)
        XCTAssertEqual(CaptureCoordinator.recaptureDelay(refreshRates: [30]), 2.0 / 30)
        XCTAssertEqual(CaptureCoordinator.recaptureDelay(refreshRates: [120, 30, 60]), 2.0 / 30)
    }

    func testRecaptureUsesSixtyHertzForMissingRatesAndCapsTheWait() {
        XCTAssertEqual(CaptureCoordinator.recaptureDelay(refreshRates: []), 2.0 / 60)
        XCTAssertEqual(CaptureCoordinator.recaptureDelay(refreshRates: [0]), 2.0 / 60)
        XCTAssertEqual(CaptureCoordinator.recaptureDelay(refreshRates: [120, 0]), 2.0 / 60)
        XCTAssertEqual(CaptureCoordinator.recaptureDelay(refreshRates: [30, 0]), 2.0 / 30)
        XCTAssertEqual(CaptureCoordinator.recaptureDelay(refreshRates: [1]), 0.1)
    }

    func testPreviousAreaNeedsASavedAreaOnAConnectedDisplay() throws {
        let rect = CGRect(x: 100, y: 200, width: 300, height: 150)
        let saved = StoredCaptureSelection.area(rect: rect, screenID: 2)

        let area = try XCTUnwrap(CaptureCoordinator.previousArea(in: saved, connectedDisplayIDs: [1, 2]))
        XCTAssertEqual(area.rect, rect)
        XCTAssertEqual(area.displayID, 2)

        XCTAssertNil(CaptureCoordinator.previousArea(in: saved, connectedDisplayIDs: [1]))
        XCTAssertNil(CaptureCoordinator.previousArea(in: .fullscreen(screenID: 2), connectedDisplayIDs: [2]))
        XCTAssertNil(CaptureCoordinator.previousArea(in: nil, connectedDisplayIDs: [1, 2]))
    }

    func testAdjustPreviousAreaDoesNotInterruptAnActiveCapture() throws {
        let suiteName = "CaptureSelectionActionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))

        coordinator.captureAreaAndPin()
        coordinator.adjustPreviousArea()
        XCTAssertEqual(coordinator.pendingAction, .pin)
    }

    private func start(_ action: CaptureCoordinator.PostCaptureAction, on coordinator: CaptureCoordinator) {
        switch action {
        case .default: coordinator.captureArea()
        case .clipboard: coordinator.captureAreaToClipboard()
        case .annotate: coordinator.captureAreaAndAnnotate()
        case .pin: coordinator.captureAreaAndPin()
        case .share: coordinator.captureAreaAndShare()
        default: XCTFail("Unsupported area shortcut: \(action)")
        }
    }
}

private struct UnusedShareDestination: ShareDestination {
    func publicURL(for key: String) -> URL? {
        URL(string: "https://example.invalid")!.appendingPathComponent(key)
    }

    func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
        throw URLError(.unsupportedURL)
    }

    func delete(key: String) async throws {}
    func validateConfig() async throws {}
}
