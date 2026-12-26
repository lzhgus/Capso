import AppKit
import HistoryKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class HistoryGridLayoutTests: XCTestCase {
    func testDensityAndSharedColumns() {
        for (count, expected) in [(1, 2), (2, 2), (3, 3), (5, 5), (20, 5)] {
            let layout = HistoryGridLayout(width: 940, largestDay: count)
            XCTAssertEqual(layout.columns, expected)
            XCTAssertEqual(layout.items.count, expected)
            let width = min(320, (908 - CGFloat(expected - 1) * 12) / CGFloat(expected))
            for item in layout.items {
                guard case .fixed(let size) = item.size else { return XCTFail("Expected a fixed grid") }
                XCTAssertEqual(size, width, accuracy: 0.001)
            }
        }
        XCTAssertEqual(HistoryGridLayout(width: 480, largestDay: 20).cardWidth, 218)
        XCTAssertEqual(HistoryGridLayout(width: 200, largestDay: 5).columns, 1)
    }

    func testZeroAndNarrowWidthsAlwaysFitOneNonnegativeColumn() {
        for width: CGFloat in [0, 1, 12, 31, 32, 33, 40, 80, 160] {
            let layout = HistoryGridLayout(width: width, largestDay: 20, collections: 4)
            XCTAssertEqual(layout.columns, 1)
            XCTAssertEqual(layout.cardWidth, max(0, width - 2 * HistoryGridLayout.inset))
        }
    }

    func testCollectionsAndDaysUseTheSameLargestGroup() {
        let morePDFs = HistoryGridLayout(width: 940, largestDay: 1, collections: 4)
        let moreCaptures = HistoryGridLayout(width: 940, largestDay: 4, collections: 1)
        XCTAssertEqual(morePDFs.columns, 4)
        XCTAssertEqual(moreCaptures.columns, 4)
        XCTAssertEqual(morePDFs.cardWidth, moreCaptures.cardWidth)
    }

    func testVerticalNavigationUsesEnlargedCards() {
        let layout = HistoryGridLayout(width: 940, largestDay: 2)
        XCTAssertEqual(layout.destination(from: 1, key: .downArrow, count: 6), 3)
        XCTAssertEqual(layout.destination(from: 4, key: .upArrow, count: 6), 2)
        XCTAssertEqual(layout.destination(from: 4, key: .downArrow, count: 6), 5)
        XCTAssertEqual(layout.destination(from: 1, key: .upArrow, count: 6), 0)
        XCTAssertEqual(layout.destination(from: 2, key: .rightArrow, count: 6), 3)
        XCTAssertEqual(layout.destination(from: 2, key: .leftArrow, count: 6), 1)
    }

    func testThumbnailSupportsTwoPixelsPerPointAtMaximumWidth() throws {
        let layout = HistoryGridLayout(width: 1600, largestDay: 1)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1280, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        let data = try XCTUnwrap(ThumbnailGenerator.generateThumbnail(from: image))
        let thumbnail = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(layout.cardWidth, 320)
        XCTAssertGreaterThanOrEqual(thumbnail.pixelsWide, Int(2 * layout.cardWidth))
    }
}
