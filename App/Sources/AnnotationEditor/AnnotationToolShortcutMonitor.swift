import AppKit
import SwiftUI
import AnnotationKit
import SharedKit

private struct AnnotationToolShortcutMonitor: NSViewRepresentable {
    @Binding var currentTool: AnnotationTool
    let tools: [AnnotationTool]
    let isEnabled: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.install(in: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.shortcuts = self
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    @MainActor
    final class Coordinator {
        var shortcuts: AnnotationToolShortcutMonitor
        private var monitor: Any?

        init(_ shortcuts: AnnotationToolShortcutMonitor) {
            self.shortcuts = shortcuts
        }

        func install(in view: NSView) {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak view] event in
                // Local monitors see every app window. Resolve the host at event
                // time because the representable starts out detached.
                guard let self, let window = view?.window, event.window === window else { return event }
                return self.handle(event, in: window)
            }
        }

        func uninstall() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func handle(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
            guard shortcuts.isEnabled, !isTextInputActive(in: window),
                  let tool = AnnotationToolShortcut.tool(
                    for: event.charactersIgnoringModifiers,
                    keyCode: event.keyCode,
                    modifiers: event.modifierFlags,
                    tools: shortcuts.tools,
                    centerLockShortcut: AppSettings().squareCenterLockShortcut
                  ) else {
                return event
            }

            shortcuts.currentTool = tool
            return nil
        }

        private func isTextInputActive(in window: NSWindow) -> Bool {
            guard let responder = window.firstResponder else { return false }
            return responder is NSText
                || responder is NSTextField
                || responder is NSComboBox
        }
    }
}

extension View {
    func annotationToolShortcuts(
        currentTool: Binding<AnnotationTool>,
        tools: [AnnotationTool],
        isEnabled: Bool
    ) -> some View {
        background(
            AnnotationToolShortcutMonitor(
                currentTool: currentTool,
                tools: tools,
                isEnabled: isEnabled
            )
            .frame(width: 0, height: 0)
        )
    }
}
