import AppKit
import SwiftUI
import TranslationKit

struct TranslationOriginalEditor: NSViewRepresentable {
    let card: TranslationCard
    let focusChanged: (Bool) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let editor = OriginalTextView(frame: .zero)
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.font = .systemFont(ofSize: 13)
        editor.textContainerInset = NSSize(width: 5, height: 8)
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.string = card.text
        editor.onChange = { [weak card] text, marked in card?.edit(text, marked: marked) }
        editor.focusChanged = focusChanged
        scroll.documentView = editor
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        return scroll
    }

    // This card's editor owns the live text. Writing it back on a SwiftUI
    // refresh would interrupt marked text and reset the insertion point.
    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}

final class OriginalTextView: NSTextView {
    var onChange: ((String, Bool) -> Void)?
    var focusChanged: ((Bool) -> Void)?

    override func didChangeText() {
        super.didChangeText()
        onChange?(string, hasMarkedText())
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onChange?(self.string, hasMarkedText())
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        onChange?(self.string, hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        onChange?(string, hasMarkedText())
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        focusChanged?(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focusChanged?(false)
        return true
    }
}
