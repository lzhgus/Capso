import SwiftUI

private final class SearchTextField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?

    // Recorder monitors must get the first chance to consume the keystroke.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let window, window.isKeyWindow, event.window === window,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              event.characters?.lowercased() == "k" else {
            return super.performKeyEquivalent(with: event)
        }
        guard currentEditor() != nil || window.makeFirstResponder(self) else { return false }
        currentEditor()?.selectAll(nil)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onFocusChange?(currentEditor() != nil)
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        onFocusChange?(true)
        return true
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusChange?(currentEditor() != nil)
    }
}

struct SettingsSearchField: NSViewRepresentable {
    let query: String
    @Binding var isFocused: Bool
    let search: (String) -> Void
    let move: (Int) -> Void
    let submit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = SearchTextField()
        field.focusRingType = .none
        field.onFocusChange = { [coordinator = context.coordinator] in
            coordinator.parent.isFocused = $0
        }
        let placeholder = String(localized: "Search Settings…")
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != query {
            field.stringValue = query
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SettingsSearchField

        init(_ parent: SettingsSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.search(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText(), !parent.query.isEmpty else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.search("")
            default: return false
            }
            return true
        }
    }
}

struct SettingsSearchResults: View {
    let results: [SettingsSearch.Entry]
    let selection: Int
    let open: (SettingsSearch.Entry) -> Void

    var body: some View {
        if results.isEmpty {
            Text("No matching settings")
                .foregroundStyle(.secondary)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(results.indices, id: \.self) { index in
                            resultRow(results[index], selected: selection == index)
                        }
                    }
                    .padding(16)
                }
                .onChange(of: selection) { proxy.scrollTo(selection) }
                .onChange(of: results) { proxy.scrollTo(0, anchor: .top) }
            }
        }
    }

    private func resultRow(_ entry: SettingsSearch.Entry, selected: Bool) -> some View {
        let name = NSLocalizedString(entry.label, comment: "")
        let tab = NSLocalizedString(entry.tab.title, comment: "")
        let group = NSLocalizedString(entry.group, comment: "")
        return Button {
            open(entry)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.system(size: 13))
                Text(verbatim: group.isEmpty ? tab : "\(tab) › \(group)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .preferencesSidebarSelectionBackground(isSelected: selected, isHovered: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(name), \(tab), \(group)"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
