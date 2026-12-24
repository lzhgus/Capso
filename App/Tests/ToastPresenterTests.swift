import AppKit
import XCTest
@testable import Capso

@MainActor
final class ToastPresenterTests: XCTestCase {
    override func tearDown() {
        ToastPresenter.shared.dismissCurrent()
        ToastPresenter.shared.shouldReduceMotion = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
        ToastPresenter.shared.announceAccessibility = { message in
            NSAccessibility.post(
                element: NSApp as Any,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
        super.tearDown()
    }

    func testSingleActiveToastReplacesPreviousToastAndUsesAnimationBehaviorNone() {
        let presenter = ToastPresenter.shared
        presenter.shouldReduceMotion = { true }

        let first = presenter.show(message: "First toast", autoDismissAfter: 60)
        XCTAssertTrue(first.isVisible)
        XCTAssertEqual(first.animationBehavior, .none)
        XCTAssertTrue(presenter.activeToast === first)

        let second = presenter.show(message: "Second toast", autoDismissAfter: 60)
        XCTAssertFalse(first.isVisible, "New toast must replace previous active toast so toasts never stack")
        XCTAssertTrue(second.isVisible)
        XCTAssertTrue(presenter.activeToast === second)
    }

    func testSystemYellowUpgradesToAdaptiveRecoveryWarning() {
        XCTAssertEqual(ToastPresenter.resolvedIconColor(.systemYellow), .recoveryWarning)
        XCTAssertEqual(ToastPresenter.resolvedIconColor(.systemGreen), .systemGreen)

        let toast = ToastWindow(message: "Warning", icon: "info.circle.fill", iconColor: .systemYellow)
        XCTAssertEqual(toast.resolvedIconColor, .recoveryWarning)
    }

    func testToastAnnouncesToVoiceOverAndHonorsReduceMotionAutoDismiss() {
        let presenter = ToastPresenter.shared
        presenter.shouldReduceMotion = { true }

        var announced: [String] = []
        presenter.announceAccessibility = { announced.append($0) }

        let toast = ToastWindow(message: "Copied 42 characters")
        toast.show(autoDismissAfter: 0.08)

        XCTAssertEqual(announced, ["Copied 42 characters"])
        XCTAssertTrue(toast.isVisible)
        XCTAssertEqual(toast.alphaValue, 1)

        RunLoop.current.run(until: Date().addingTimeInterval(0.18))
        XCTAssertFalse(toast.isVisible)
        XCTAssertNil(presenter.activeToast)
    }
}
