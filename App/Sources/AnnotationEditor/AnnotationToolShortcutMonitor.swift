import AppKit
import SwiftUI
import AnnotationKit
import SharedKit

private struct AnnotationToolShortcutMonitor: NSViewRepresentable {
    @Binding var currentTool: AnnotationTool
    let tools: [AnnotationTool]
    let numberHints: AnnotationToolNumberHints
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
        context.coordinator.hintController?.isEnabled = isEnabled
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    @MainActor
    final class Coordinator {
        var shortcuts: AnnotationToolShortcutMonitor
        private var monitor: Any?
        private(set) var hintController: AnnotationToolHintController?

        init(_ shortcuts: AnnotationToolShortcutMonitor) {
            self.shortcuts = shortcuts
        }

        func install(in view: NSView) {
            guard monitor == nil else { return }
            hintController = AnnotationToolHintController(
                hints: shortcuts.numberHints, host: view, isEnabled: shortcuts.isEnabled
            )
            let mask: NSEvent.EventTypeMask = [
                .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
            ]
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self, weak view] event in
                guard let self else { return event }
                // Interruptions in other windows count too. Only a key down in
                // the host window can actually consume the event.
                self.hintController?.handle(
                    event.type, modifiers: event.modifierFlags, window: event.window,
                    momentumPhase: event.type == .scrollWheel ? event.momentumPhase : []
                )
                guard event.type == .keyDown, let window = view?.window, event.window === window else { return event }
                return self.handle(event, in: window)
            }
        }

        func uninstall() {
            hintController?.uninstall()
            hintController = nil
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func handle(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
            guard shortcuts.isEnabled, !AnnotationToolHintController.isTextInputActive(in: window),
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
    }
}

extension View {
    func annotationToolShortcuts(
        currentTool: Binding<AnnotationTool>,
        tools: [AnnotationTool],
        numberHints: AnnotationToolNumberHints,
        isEnabled: Bool
    ) -> some View {
        background(
            AnnotationToolShortcutMonitor(
                currentTool: currentTool,
                tools: tools,
                numberHints: numberHints,
                isEnabled: isEnabled
            )
            .frame(width: 0, height: 0)
        )
    }
}
