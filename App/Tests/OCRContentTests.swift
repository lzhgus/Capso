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

    func testJoinedTextAppendsOnlyNewPayloads() {
        let line = text("Visit https://a.com today", .zero)
        XCTAssertEqual(
            OCRContent.joinedText([line, code("https://a.com"), code("B")], separator: "\n"),
            "Visit https://a.com today\nB"
        )
        XCTAssertEqual(OCRContent.joinedText([code("B")], separator: "\n"), "B")
        XCTAssertEqual(OCRContent.joinedText([line], separator: " "), line.text)
        XCTAssertEqual(OCRContent.joinedText([], separator: " "), "")
    }
}
