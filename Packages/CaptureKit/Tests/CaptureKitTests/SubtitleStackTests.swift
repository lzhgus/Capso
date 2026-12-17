import CaptureKit
import CoreGraphics
import Foundation
import Testing

@Suite("Subtitle screenshots")
struct SubtitleStackTests {
    @Test("Keeps the entire first frame and only the selected rows from each manual capture")
    func manualCapture() throws {
        var stack = SubtitleStack(firstFrame: frame([10, 20, 30, 40]))
        try stack.append(frame: frame([50, 60, 70, 80]), rows: 1..<3)
        try stack.append(frame: frame([50, 60, 70, 80]), rows: 1..<3)
        let image = try stack.render()
        #expect(image.width == 8)
        #expect(try rows(of: image) == [10, 20, 30, 40, 60, 70, 60, 70])
    }

    @Test("Reordering and deleting affect the exported rows without moving the first frame")
    func editStrips() throws {
        var stack = SubtitleStack(firstFrame: frame([10, 20]))
        for value: UInt8 in [30, 40, 50] {
            try stack.append(frame: frame([0, value]), rows: 1..<2)
        }
        let ids = stack.strips.map(\.id)
        stack.move(id: ids[2], by: -1)
        stack.remove(id: ids[0])
        #expect(stack.height == 4)
        #expect(try rows(of: stack.render()) == [10, 20, 50, 40])
    }

    @Test("A capture that exceeds the long image limit leaves the current result exportable")
    func outputLimit() throws {
        let tall = frame(Array(repeating: 42, count: 15_001))
        var stack = SubtitleStack(firstFrame: tall)
        try stack.append(frame: tall, rows: 0..<14_999)
        #expect(throws: SubtitleStack.Failure.limitReached) {
            try stack.append(frame: tall, rows: 0..<1)
        }
        #expect(try stack.render().height == 30_000)
    }

    private func frame(_ values: [UInt8]) -> CGImage {
        let width = 8
        let pixels: [UInt8] = values.flatMap { Array(repeating: [$0, $0, $0, UInt8.max], count: width).flatMap { $0 } }
        return CGImage(
            width: width, height: values.count, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func rows(of image: CGImage) throws -> [UInt8] {
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        return (0..<image.height).map { bytes[$0 * image.bytesPerRow + 1] }
    }
}
