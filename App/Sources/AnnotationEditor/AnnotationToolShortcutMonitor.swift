import AppKit
import SwiftUI
import AnnotationKit
import SharedKit

private struct AnnotationToolShortcutMonitor: NSViewRepresentable {
    @Binding var currentTool: AnnotationTool
    let isEnabled: Bool
    let shouldHandleWindow: ((NSWindow) -> Bool)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.hostView = view
        context.coordinator.currentTool = $currentTool
        context.coordinator.isEnabled = isEnabled
        context.coordinator.shouldHandleWindow = shouldHandleWindow
        context.coordinator.install()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.hostView = nsView
        context.coordinator.currentTool = $currentTool
        context.coordinator.isEnabled = isEnabled
        context.coordinator.shouldHandleWindow = shouldHandleWindow
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    @MainActor
    final class Coordinator {
        weak var hostView: NSView?
        var currentTool: Binding<AnnotationTool>?
        var isEnabled = true
        var shouldHandleWindow: ((NSWindow) -> Bool)?
        private let settings = AppSettings()
        private var cachedCenterLockShortcut: SquareCenterLockShortcut
        private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?
        nonisolated(unsafe) private var monitor: Any?

        init() {
            self.cachedCenterLockShortcut = settings.squareCenterLockShortcut
            defaultsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let updated = self.settings.squareCenterLockShortcut
                    if self.cachedCenterLockShortcut != updated {
                        self.cachedCenterLockShortcut = updated
                    }
                }
            }
        }

        deinit {
            if let defaultsObserver {
                NotificationCenter.default.removeObserver(defaultsObserver)
            }
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }

        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                // Not `self?.handle(event) ?? event`: a nil result means
                // "consumed", and `??` would turn it back into the event.
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func uninstall() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            hostView = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard isEnabled,
                  matchesOwningWindow(event.window),
                  !isTextInputActive(in: event.window),
                  allowsToolShortcutModifiers(event.modifierFlags),
                  let key = event.charactersIgnoringModifiers,
                  let tool = AnnotationToolShortcut.tool(
                    for: key,
                    keyCode: event.keyCode,
                    shiftHeld: event.modifierFlags.contains(.shift),
                    centerLockShortcut: cachedCenterLockShortcut
                  ) else {
                return event
            }

            currentTool?.wrappedValue = tool
            return nil
        }

        private func matchesOwningWindow(_ window: NSWindow?) -> Bool {
            guard let window else { return false }
            if let shouldHandleWindow {
                return shouldHandleWindow(window)
            }
            guard let hostWindow = hostView?.window else { return false }
            return window === hostWindow
        }

        private func allowsToolShortcutModifiers(_ flags: NSEvent.ModifierFlags) -> Bool {
            let normalized = flags.intersection(.deviceIndependentFlagsMask)
            let disallowed: NSEvent.ModifierFlags = [.command, .option, .control, .function]
            return normalized.intersection(disallowed).isEmpty
        }

        private func isTextInputActive(in window: NSWindow?) -> Bool {
            guard let responder = window?.firstResponder else { return false }
            return responder is NSTextView
                || responder is NSTextField
                || responder is NSComboBox
        }
    }
}

extension View {
    func annotationToolShortcuts(
        currentTool: Binding<AnnotationTool>,
        isEnabled: Bool,
        shouldHandleWindow: ((NSWindow) -> Bool)? = nil
    ) -> some View {
        background(
            AnnotationToolShortcutMonitor(
                currentTool: currentTool,
                isEnabled: isEnabled,
                shouldHandleWindow: shouldHandleWindow
            )
            .frame(width: 0, height: 0)
        )
    }
}
