import XCTest
@testable import OCRKit

final class OCRSelectionTests: XCTestCase {
    func testDragSelectsWordsOrIndividualHanCharactersAcrossLines() throws {
        let first = TextRegion(text: "Hello world", boundingBox: CGRect(x: 0, y: 0, width: 110, height: 20), confidence: 1)
        let second = TextRegion(text: "中文测试", boundingBox: CGRect(x: 0, y: 24, width: 80, height: 20), confidence: 1)
        let text = "Hello world\n中文测试"
        let selection = OCRSelection(text: text, spans: [(first, NSRange(location: 0, length: 11)),
                                                          (second, NSRange(location: 12, length: 4))])
        let start = CGPoint(x: 84, y: 10)
        let end = CGPoint(x: 30, y: 34)
        let range = try XCTUnwrap(selection.range(from: start, to: end))
        XCTAssertEqual((text as NSString).substring(with: range), "world\n中文")
        XCTAssertEqual(selection.range(from: end, to: start), range)
        XCTAssertEqual(selection.range(from: end, to: end), NSRange(location: 13, length: 1))
        XCTAssertNil(selection.range(from: CGPoint(x: 200, y: 200), to: end))
        let rects = selection.rects(for: range)
        XCTAssertEqual(rects.count, 2)
        XCTAssertEqual(rects.last?.width ?? 0, 40, accuracy: 1)
        XCTAssertGreaterThan(rects[0].minX, 40)
    }

    func testUTF16OffsetsFollowReorderedLinesAndJoinedWords() {
        let first = TextRegion(text: "😀 applica-", boundingBox: CGRect(x: 0, y: 0, width: 120, height: 15), confidence: 1)
        let second = TextRegion(text: "tion", boundingBox: CGRect(x: 0, y: 20, width: 48, height: 15), confidence: 1)
        let selection = OCRSelection(text: "😀 application", spans: [
            (first, NSRange(location: 0, length: 10)), (second, NSRange(location: 10, length: 4))
        ])
        let point = CGPoint(x: 24, y: 25)
        XCTAssertEqual(selection.range(from: point, to: point), NSRange(location: 3, length: 11))
    }
}
