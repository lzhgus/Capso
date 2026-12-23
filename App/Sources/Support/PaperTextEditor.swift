import AppKit
import SwiftUI

struct PaperTextEditor: View {
    let initialText: String
    let label: String
    var compact = false
    let onEdit: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.appearsActive) private var appearsActive
    @State private var isFirstResponder = false

    static func background(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 38/255, green: 39/255, blue: 42/255)
            : Color(red: 237/255, green: 239/255, blue: 242/255)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let dark = scheme == .dark
        let paper = dark ? Color(red: 51/255, green: 53/255, blue: 56/255) : Color.white
        let focused = isFirstResponder && appearsActive
        let edge = dark ? Color.white : Color(red: 44/255, green: 53/255, blue: 64/255)

        Editor(initialText: initialText, label: label, compact: compact, onEdit: onEdit, focused: $isFirstResponder)
            .clipShape(shape)
            .background {
                ZStack {
                    shape.inset(by: 9).fill(paper)
                        .shadow(color: dark ? .black.opacity(0.4) : Color(red: 33/255, green: 48/255, blue: 72/255, opacity: 0.17), radius: 12, y: 11)
                    shape.inset(by: 3).fill(paper)
                        .shadow(color: dark ? .black.opacity(0.3) : Color(red: 24/255, green: 41/255, blue: 62/255, opacity: 0.13), radius: 4.5, y: 4)
                    if focused {
                        shape.inset(by: 5).fill(paper)
                            .shadow(color: .accentColor.opacity(0.25), radius: 10, y: 6)
                        shape.inset(by: -2).fill(Color.accentColor.opacity(0.12))
                    }
                    shape.fill(paper)
                        .shadow(color: .black.opacity(dark ? 0.22 : 0.095), radius: 1, y: 1)
                }
            }
            .overlay {
                shape.stroke(focused ? Color.accentColor.opacity(0.73) : edge.opacity(0.10),
                             lineWidth: focused ? 1 : 0.7)
                    .allowsHitTesting(false)
            }
    }

    private struct Editor: NSViewRepresentable {
        let initialText: String
        let label: String
        let compact: Bool
        let onEdit: (String) -> Void
        @Binding var focused: Bool

        func makeNSView(context: Context) -> NSScrollView {
            let scroll = TextView.scrollableTextView()
            scroll.borderType = .noBorder
            scroll.drawsBackground = false
            let editor = scroll.documentView as! TextView
            editor.drawsBackground = false
            editor.insertionPointColor = .controlAccentColor
            editor.isRichText = false
            editor.importsGraphics = false
            editor.allowsUndo = true
            editor.isAutomaticLinkDetectionEnabled = false
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = 24
            editor.defaultParagraphStyle = paragraph
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 14),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
                .kern: 0.07
            ]
            editor.textStorage?.setAttributedString(NSAttributedString(string: initialText, attributes: attributes))
            editor.typingAttributes = attributes
            editor.setAccessibilityLabel(label)
            editor.onFocus = { focused = $0 }
            return scroll
        }

        func updateNSView(_ scroll: NSScrollView, context: Context) {
            guard let editor = scroll.documentView as? TextView else { return }
            editor.onEdit = onEdit
            // AppKit owns the live text, selection, marked range and undo history.
            let padding = editor.textContainer?.lineFragmentPadding ?? 0
            let inset = NSSize(width: (compact ? 15 : 18) - padding, height: 17)
            if editor.textContainerInset != inset { editor.textContainerInset = inset }
        }
    }

    private final class TextView: NSTextView {
        var onEdit: ((String) -> Void)?
        var onFocus: ((Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.makeFirstResponder(self)
            setSelectedRange(NSRange(location: string.utf16.count, length: 0))
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            reportFocus()
            return true
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            reportFocus()
            return true
        }

        private func reportFocus() {
            // A responder change can happen while SwiftUI is installing this view.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onFocus?(self.window?.firstResponder === self)
            }
        }

        override func didChangeText() {
            super.didChangeText()
            onEdit?(string)
        }
    }
}
