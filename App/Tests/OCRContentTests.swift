import AppKit
import OCRKit
import XCTest
@testable import Capso

final class OCRContentTests: XCTestCase {
    private func text(_ text: String, _ rect: CGRect) -> TextRegion {
        TextRegion(text: text, boundingBox: rect, confidence: 1)
    }

    private func code(_ payload: String, x: CGFloat = 0) -> TextRegion {
        TextRegion(text: payload, boundingBox: CGRect(x: x, y: 0, width: 100, height: 100), confidence: 1, isQRCode: true)
    }

    func testMergeDropsNoiseInsideCodesAndRepeatedPayloads() {
        let merged = OCRContent.merge(
            text: [
                text("□8i", CGRect(x: 20, y: 40, width: 30, height: 10)),
                text("Scan me", CGRect(x: 0, y: 110, width: 100, height: 10)),
            ],
            codes: [code("A"), code("A", x: 200), code("B", x: 400)]
        )
        XCTAssertEqual(merged.map(\.text), ["Scan me", "A", "B"])
        XCTAssertEqual(merged.map(\.isQRCode), [false, true, true])
    }

    func testClipboardTidiesOnlyPrintedLines() {
        let input = [
            text("这是一段自动换行的", CGRect(x: 0, y: 0, width: 160, height: 20)),
            text("中文正文。", CGRect(x: 0, y: 24, width: 100, height: 20)),
            code("link"),
        ]
        XCTAssertEqual(OCRContent.layout(input, keepLineBreaks: false).text, "这是一段自动换行的中文正文。\nlink")
        XCTAssertEqual(OCRContent.layout(input, keepLineBreaks: true).text, "这是一段自动换行的\n中文正文。\nlink")
    }

    func testJoinedTextAppendsOnlyNewPayloads() {
        let line = text("Visit https://a.com today", .zero)
        XCTAssertEqual(
            OCRContent.layout([line, code("https://a.com"), code("B")], keepLineBreaks: true).text,
            "Visit https://a.com today\nB"
        )
        XCTAssertEqual(OCRContent.layout([code("B")], keepLineBreaks: true).text, "B")
        XCTAssertEqual(OCRContent.layout([line], keepLineBreaks: false).text, line.text)
        XCTAssertEqual(OCRContent.layout([], keepLineBreaks: false).text, "")
    }

    @MainActor
    func testEditorKeepsBothDraftsAndDetachesStaleHighlights() {
        let regions = [
            text("Screen recordings now save", CGRect(x: 0, y: 0, width: 240, height: 20)),
            text("while running.", CGRect(x: 0, y: 24, width: 140, height: 20))
        ]
        let document = OCRDocument(regions: regions, keepLineBreaks: false)
        XCTAssertFalse(document.keepLines)
        let draft = document.current
        XCTAssertEqual(draft.textView.string, "Screen recordings now save while running.")
        draft.select(from: CGPoint(x: 5, y: 10), to: CGPoint(x: 35, y: 10))
        XCTAssertEqual(draft.selectedText, "Screen")
        XCTAssertEqual(draft.textView.selectedRange(), NSRange(location: 0, length: 6))
        draft.textView.insertText("Video", replacementRange: draft.textView.selectedRange())
        XCTAssertTrue(draft.highlights.isEmpty)
        draft.select(from: CGPoint(x: 5, y: 10), to: CGPoint(x: 35, y: 10))
        XCTAssertEqual(draft.selectedText, "Screen")
        XCTAssertEqual(draft.textView.selectedRange().length, 0)
        document.keepLines = true
        XCTAssertEqual(document.current.textView.string, "Screen recordings now save\nwhile running.")
        document.current.textView.insertText("New ", replacementRange: NSRange(location: 0, length: 0))
        document.keepLines = false
        XCTAssertEqual(document.current.textView.string, "Video recordings now save while running.")
        document.keepLines = true
        XCTAssertTrue(document.current.textView.string.hasPrefix("New "))
        document.current.textView.undoManager?.undo()
        XCTAssertEqual(document.current.textView.string, "Screen recordings now save\nwhile running.")
        document.keepLines = false
        XCTAssertTrue(document.current.textView.string.hasPrefix("Video"))
        XCTAssertTrue(document.current.textView.usesFindBar)
        XCTAssertTrue(document.current.textView.allowsUndo)
    }

    @MainActor
    func testTableWritesPlainAndHTMLToOnePasteboardItem() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let document = OCRDocument(regions: [], keepLineBreaks: false)
        let table = try XCTUnwrap(OCRTable(rows: [["A", "B"], ["苹果", "2"]]))
        document.table = table
        document.copyTable(to: board)
        XCTAssertEqual(board.pasteboardItems?.count, 1)
        XCTAssertEqual(board.string(forType: .string), "A\tB\n苹果\t2")
        XCTAssertEqual(board.data(forType: .html), Data(table.html.utf8))
    }

    @MainActor
    func testQRFeedbackOnlySuppressesTranslationForCodesAlone() {
        let qr = code("https://example.org")
        let only = OCRCoordinator.copyFeedback(text: qr.text, regions: [qr])
        XCTAssertEqual(only.message, String(localized: "Copied QR code"))
        XCTAssertFalse(only.canTranslate)
        let mixed = OCRCoordinator.copyFeedback(text: qr.text, regions: [text(qr.text, .zero), qr])
        XCTAssertEqual(mixed.message, OCRCoordinator.copiedCharacters(qr.text.count))
        XCTAssertTrue(mixed.canTranslate)
    }

    @MainActor
    func testEditorShortcutsWithoutWindowOrMainMenu() {
        let editor = ShortcutEditor()
        editor.string = "Select this"
        XCTAssertNil(editor.window)
        XCTAssertTrue(OCROverlayWindow.performEdit("a", modifiers: .command, in: editor))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(OCROverlayWindow.performEdit("x", modifiers: .command, in: editor))
        XCTAssertTrue(OCROverlayWindow.performEdit("v", modifiers: .command, in: editor))
        XCTAssertFalse(OCROverlayWindow.performEdit("v", modifiers: [.command, .option], in: editor))
        XCTAssertFalse(OCROverlayWindow.performEdit("x", modifiers: [], in: editor))
        XCTAssertEqual(editor.actions, ["cut", "paste"])
    }

    @MainActor
    func testCaptureToastCannotTakeFocusAndDropsActionsWhenClosed() {
        let toast = ToastWindow(message: "Copied", pauseOnHover: true, actions: [("Edit", {})])
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertTrue(toast.styleMask.contains(.nonactivatingPanel))
        toast.closeImmediately()
        XCTAssertNil(toast.contentView)
    }

    @MainActor
    func testEditorStartsWithOriginalLinesForCodeOrExplicitChoice() {
        let code = ["func run() {", "work()", "}"].enumerated().map {
            text($1, CGRect(x: 0, y: $0 * 24, width: 100, height: 20))
        }
        XCTAssertTrue(OCRDocument(regions: code, keepLineBreaks: false).keepLines)
        let sentence = text("This is a sentence.", CGRect(x: 0, y: 0, width: 150, height: 20))
        XCTAssertTrue(OCRDocument(regions: [sentence], keepLineBreaks: true).keepLines)
    }
}

// Exercise AppKit dispatch without replacing the user's clipboard.
private final class ShortcutEditor: NSTextView {
    var actions: [String] = []
    override func cut(_ sender: Any?) { actions.append("cut") }
    override func paste(_ sender: Any?) { actions.append("paste") }
}
