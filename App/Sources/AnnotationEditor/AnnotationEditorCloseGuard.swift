// App/Sources/AnnotationEditor/AnnotationEditorCloseGuard.swift
import AppKit
import Observation

extension NSWindow {
    /// Shared shortcut routing for annotation editor windows.
    /// Returns `true` when the event was handled.
    func handleAnnotationKeyEquivalent(_ event: NSEvent) -> Bool {
        if event.isInjectedCopyShortcut {
            return true
        }
        return routeAnnotationClipboardShortcutToCanvas(event) || routeUndoShortcutToTextEditing(event)
    }

    /// Shared `sendEvent` pre-filter for annotation editor windows. Returns `true`
    /// when the event was consumed and should not be forwarded to `super.sendEvent`.
    func handleAnnotationSendEvent(_ event: NSEvent) -> Bool {
        if event.isInjectedCopyShortcut {
            return true
        }
        return event.type == .keyDown && routeAnnotationClipboardShortcutToCanvas(event)
    }
}

/// Non-modal in-window close confirmation state for `AnnotationEditorWindow`.
@MainActor
@Observable
final class AnnotationEditorClosePromptState {
    var isShowingDiscardConfirmation = false
}

@MainActor
enum AnnotationEditorCloseGuard {
    static func shouldClose(hasUnsavedChanges: Bool, confirmDiscard: () -> Bool) -> Bool {
        !hasUnsavedChanges || confirmDiscard()
    }
}
