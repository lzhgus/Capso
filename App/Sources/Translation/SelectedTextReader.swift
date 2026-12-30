import AppKit

enum SelectedTextReader {
    @MainActor
    static func readSelectedText() async -> String? {
        if let text = accessibilitySelectedText() {
            return text
        }
        return await copySelectedText()
    }

    @MainActor
    private static func accessibilitySelectedText() -> String? {
        let system = AXUIElementCreateSystemWide()
        var focusedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            system,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        ) == .success else {
            return nil
        }
        guard let focusedValue else { return nil }
        let focused = focusedValue as! AXUIElement

        var selectedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focused,
            kAXSelectedTextAttribute as CFString,
            &selectedValue
        ) == .success else {
            return nil
        }
        return cleaned(selectedValue as? String)
    }

    @MainActor
    private static func copySelectedText() async -> String? {
        let pasteboard = NSPasteboard.general
        let savedItems = (pasteboard.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }

        pasteboard.clearContents()
        postCopyShortcut()
        try? await Task.sleep(nanoseconds: 120_000_000)
        let copied = cleaned(pasteboard.string(forType: .string))

        pasteboard.clearContents()
        if !savedItems.isEmpty {
            pasteboard.writeObjects(savedItems)
        }
        return copied
    }

    static func postCopyShortcut(post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) {
        // Keep synthetic modifiers separate from keys the user is still holding.
        guard let source = CGEventSource(stateID: .privateState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: false)
        else { return }
        keyDown.flags = .maskCommand
        keyUp.flags = []
        post(keyDown)
        post(keyUp)
    }

    private static func cleaned(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
