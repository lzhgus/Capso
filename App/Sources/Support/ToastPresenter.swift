import AppKit
import SwiftUI

/// Single app-wide presenter for Tier-1 passive toast notifications.
/// Ensures at most one toast is visible at a time, enforces adaptive contrast
/// for warning icons, respects Reduce Motion, and posts VoiceOver announcements.
@MainActor
final class ToastPresenter {
    static let shared = ToastPresenter()

    private(set) var activeToast: ToastWindow?
    private var dismissTimer: Timer?
    private var presentationID: UInt64 = 0

    /// Injectable for deterministic tests on hosts with Reduce Motion enabled/disabled.
    var shouldReduceMotion: () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Injectable test seam for VoiceOver announcements.
    var announceAccessibility: (String) -> Void = { message in
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    init() {}

    /// Upgrades low-contrast `.systemYellow` to adaptive `.recoveryWarning` amber.
    static func resolvedIconColor(_ color: NSColor) -> NSColor {
        if color == .systemYellow {
            return .recoveryWarning
        }
        return color
    }

    @discardableResult
    func show(
        message: String,
        icon: String = "checkmark.circle.fill",
        iconColor: NSColor = .systemGreen,
        screen: NSScreen? = nil,
        level: NSWindow.Level = .floating,
        ignoresMouseEvents: Bool = false,
        autoDismissAfter: TimeInterval = 1.5
    ) -> ToastWindow {
        let toast = ToastWindow(
            message: message,
            icon: icon,
            iconColor: Self.resolvedIconColor(iconColor),
            screen: screen
        )
        toast.isReleasedWhenClosed = false
        toast.level = level
        toast.ignoresMouseEvents = ignoresMouseEvents
        present(toast, autoDismissAfter: autoDismissAfter)
        return toast
    }

    func present(_ toast: ToastWindow, autoDismissAfter: TimeInterval = 1.5) {
        dismissTimer?.invalidate()
        dismissTimer = nil

        if let previous = activeToast, previous !== toast {
            activeToast = nil
            previous.orderOutWithoutNotifyingPresenter()
        }

        presentationID &+= 1
        let currentID = presentationID
        activeToast = toast

        announceAccessibility(toast.toastMessage)
        toast.performShowPresentation(reduceMotion: shouldReduceMotion())

        dismissTimer = Timer.scheduledTimer(withTimeInterval: autoDismissAfter, repeats: false) { [weak self, weak toast] _ in
            Task { @MainActor in
                guard let self, let toast,
                      self.presentationID == currentID,
                      self.activeToast === toast else { return }
                self.dismiss(toast, presentationID: currentID)
            }
        }
    }

    func dismissCurrent(animated: Bool = false) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        presentationID &+= 1
        guard let toast = activeToast else { return }
        activeToast = nil
        if animated && !shouldReduceMotion() {
            toast.performDismissPresentation(reduceMotion: false) {}
        } else {
            toast.orderOutWithoutNotifyingPresenter()
        }
    }

    func dismissIfCurrent(_ toast: ToastWindow) {
        guard activeToast === toast else { return }
        dismissTimer?.invalidate()
        dismissTimer = nil
        presentationID &+= 1
        activeToast = nil
    }

    private func dismiss(_ toast: ToastWindow, presentationID id: UInt64) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        toast.performDismissPresentation(reduceMotion: shouldReduceMotion()) { [weak self, weak toast] in
            guard let self, let toast,
                  self.presentationID == id,
                  self.activeToast === toast else { return }
            self.activeToast = nil
        }
    }
}
