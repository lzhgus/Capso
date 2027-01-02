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
}
