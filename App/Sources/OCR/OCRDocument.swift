import AppKit
import Observation
import OCRKit

/// Each mode owns its native text system, including the undo stack and selection.
/// Never replace an editor's string on SwiftUI updates (especially during IME input).
@MainActor @Observable
final class OCRDocument {
    var table: OCRTable?

    func copyTable(to pasteboard: NSPasteboard = .general) {
        guard let table else { return }
        pasteboard.clearContents()
        pasteboard.setString(table.tsv, forType: .string)
        pasteboard.setData(Data(table.html.utf8), forType: .html)
    }

    var keepLines: Bool
    private let original: OCRDraft
    private let tidy: OCRDraft
    var current: OCRDraft { keepLines ? original : tidy }

    init(regions: [TextRegion], keepLineBreaks: Bool) {
        let paragraphs = OCRContent.layout(regions, keepLineBreaks: false)
        let lines = OCRContent.layout(regions, keepLineBreaks: true)
        keepLines = keepLineBreaks || paragraphs.keptOriginalLines
        original = OCRDraft(text: lines.text, spans: lines.spans)
        tidy = OCRDraft(text: paragraphs.text, spans: paragraphs.spans)
    }
}

@MainActor @Observable
final class OCRDraft: NSObject, NSTextViewDelegate {
    let scrollView: NSScrollView
    let textView: NSTextView
    private let undo = UndoManager()
    private let source: String
    private let selection: OCRSelection
    private var imageRange: NSRange?
    private(set) var highlights: [CGRect] = []

    init(text: String, spans: [(region: TextRegion, range: NSRange)]) {
        source = text
        selection = OCRSelection(text: text, spans: spans)
        scrollView = NSTextView.scrollableTextView()
        textView = scrollView.documentView as! NSTextView
        super.init()
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 10, height: 14)
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.string = text
        textView.allowsUndo = true
        textView.delegate = self
        textView.setAccessibilityLabel(String(localized: "Recognized Text"))
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    var selectedText: String? {
        if let imageRange { return (source as NSString).substring(with: imageRange) }
        let range = textView.selectedRange()
        guard range.length > 0 else { return nil }
        return (textView.string as NSString).substring(with: range)
    }

    func select(from start: CGPoint, to end: CGPoint) {
        guard let range = selection.range(from: start, to: end) else { return }
        if textView.string == source {
            textView.window?.makeFirstResponder(textView)
            textView.setSelectedRange(range)
            textView.scrollRangeToVisible(range)
        } else {
            // Positions in edited text are no longer tied to image coordinates.
            textView.setSelectedRange(NSRange(location: textView.selectedRange().location, length: 0))
            imageRange = range
        }
        highlights = selection.rects(for: range)
    }

    func clearSelection() {
        imageRange = nil
        highlights = []
        textView.setSelectedRange(NSRange(location: textView.selectedRange().location, length: 0))
    }

    func textDidChange(_ notification: Notification) {
        imageRange = nil
        highlights = []
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        imageRange = nil
        highlights = textView.string == source ? selection.rects(for: textView.selectedRange()) : []
    }
}
