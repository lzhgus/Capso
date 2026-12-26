import AppKit
import XCTest
@testable import Capso

final class ImageTransformsTests: XCTestCase {
    // Each pixel has a different blue channel, numbered left to right from the top row.
    private func context(width: Int, height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
    }

    private func source() throws -> CGImage {
        let bitmap = try context(width: 5, height: 3)
        let data = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt32.self)
        for index in 0..<15 { data[index] = 0xff000000 | UInt32(index + 1) }
        return try XCTUnwrap(bitmap.makeImage())
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        let bitmap = try context(width: image.width, height: image.height)
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt32.self)
        return (0..<(image.width * image.height)).map { UInt8(truncatingIfNeeded: data[$0]) }
    }

    private let corner = CGRect(x: 0, y: 0, width: 3, height: 2)

    func testRotateLeftKeepsCornerPixelsInsideCrop() throws {
        let image = try source()
        let rotated = try XCTUnwrap(ImageTransforms.rotate90CCW(image))
        let crop = RectTransforms.rotate90CCW(corner, in: CGSize(width: image.width, height: image.height))
        XCTAssertEqual(crop, CGRect(x: 0, y: 2, width: 2, height: 3))
        XCTAssertEqual(try pixels(rotated), [5, 10, 15, 4, 9, 14, 3, 8, 13, 2, 7, 12, 1, 6, 11])
        XCTAssertEqual(try pixels(XCTUnwrap(rotated.cropping(to: crop))), [3, 8, 2, 7, 1, 6])
    }

    func testFourLeftTurnsRestoreImageAndCrop() throws {
        let original = try source()
        var image = original
        var crop = corner
        for _ in 0..<4 {
            crop = RectTransforms.rotate90CCW(crop, in: CGSize(width: image.width, height: image.height))
            image = try XCTUnwrap(ImageTransforms.rotate90CCW(image))
        }
        XCTAssertEqual(image.width, original.width)
        XCTAssertEqual(image.height, original.height)
        XCTAssertEqual(try pixels(image), try pixels(original))
        XCTAssertEqual(crop, corner)
        XCTAssertEqual(try pixels(XCTUnwrap(image.cropping(to: crop))), [1, 2, 3, 6, 7, 8])
    }

    func testHorizontalFlipFollowedByLeftTurnKeepsCropAligned() throws {
        let image = try source()
        let flipped = try XCTUnwrap(ImageTransforms.flipHorizontal(image))
        let mirrored = RectTransforms.flipHorizontal(corner, in: CGSize(width: image.width, height: image.height))
        let rotated = try XCTUnwrap(ImageTransforms.rotate90CCW(flipped))
        let crop = RectTransforms.rotate90CCW(mirrored, in: CGSize(width: flipped.width, height: flipped.height))
        XCTAssertEqual(crop, CGRect(x: 0, y: 0, width: 2, height: 3))
        XCTAssertEqual(try pixels(XCTUnwrap(rotated.cropping(to: crop))), [1, 6, 2, 7, 3, 8])
    }

    func testLeftTurnFollowedByHorizontalFlipKeepsCropAligned() throws {
        let image = try source()
        let rotated = try XCTUnwrap(ImageTransforms.rotate90CCW(image))
        let crop = RectTransforms.rotate90CCW(corner, in: CGSize(width: image.width, height: image.height))
        let flipped = try XCTUnwrap(ImageTransforms.flipHorizontal(rotated))
        let mirrored = RectTransforms.flipHorizontal(crop, in: CGSize(width: rotated.width, height: rotated.height))
        XCTAssertEqual(mirrored, CGRect(x: 1, y: 2, width: 2, height: 3))
        XCTAssertEqual(try pixels(XCTUnwrap(flipped.cropping(to: mirrored))), [8, 3, 7, 2, 6, 1])
    }
}
