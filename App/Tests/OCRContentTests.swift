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

    func testMergeDropsNoiseButKeepsBothPositionsOfARepeatedQRCode() {
        let merged = OCRContent.merge(
            text: [
                text("□8i", CGRect(x: 20, y: 40, width: 30, height: 10)),
                text("Scan me", CGRect(x: 0, y: 110, width: 100, height: 10)),
            ],
            codes: [code("A"), code("A", x: 200), code("B", x: 400)]
        )
        XCTAssertEqual(merged.map(\.text), ["Scan me", "A", "A", "B"])
        XCTAssertEqual(merged.filter(\.isQRCode).map(\.boundingBox.minX), [0, 200, 400])
        XCTAssertEqual(OCRContent.joinedText(merged, separator: "\n"), "Scan me\nA\nB")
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

    func testLinkActionsUseDistinctWebDestinationsAndKeepQRProvenance() {
        let regions = [
            TextRegion(
                text: "See https://example.org/docs, then https://example.org/help?q=a&b=2.",
                boundingBox: .zero, confidence: 1, isURL: true
            ),
            TextRegion(text: "https://example.org/docs", boundingBox: .zero, confidence: 1, isURL: true),
            code("https://example.org/docs"),
            code("https://example.org/docs", x: 200),
            code("  http://example.org/qr#page\n"),
            code("WIFI:S:Test;T:WPA;;"),
            code("file:///tmp/test"),
            code("https:///missing-host"),
            code("https://example.org/path and some text"),
        ]
        let links = OCRContent.links(in: regions, detectLinks: true)
        XCTAssertEqual(links.map(\.url.absoluteString), [
            "https://example.org/docs", "https://example.org/help?q=a&b=2", "http://example.org/qr#page"
        ])
        XCTAssertEqual(links.map(\.isQRCode), [true, false, true])
        XCTAssertTrue(OCRContent.links(in: regions, detectLinks: false).isEmpty)
    }
}
