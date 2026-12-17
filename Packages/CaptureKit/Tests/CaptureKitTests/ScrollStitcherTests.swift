import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("ScrollStitcher")
struct ScrollStitcherTests {
    @Test("A slightly changing fixed header is not repeated in the stitched image")
    func changingFixedHeaderIsNotRepeated() throws {
        let first = makeFrame(rowsTopToBottom: [
            .red,
            .orange,
            .yellow,
            .green,
            .cyan,
            .blue,
        ])
        let next = makeFrame(
            rowsTopToBottom: [
                .red,
                .green,
                .cyan,
                .blue,
                .purple,
                .white,
            ],
            changedHeaderPixel: true
        )

        let stitcher = ScrollStitcher()
        stitcher.setInitialFrame(first)
        _ = stitcher.stitch(newFrame: next, detectedOffset: 2)

        let result = try #require(stitcher.mergedImage)
        #expect(result.height == 8)
        #expect(rowsTopToBottom(in: result) == [
            .red,
            .orange,
            .yellow,
            .green,
            .cyan,
            .blue,
            .purple,
            .white,
        ])
    }

    @Test("Growing buffer stitches beyond initial capacity and caches mergedImage until invalidated")
    func growingBufferAndCacheInvalidation() throws {
        let stitcher = ScrollStitcher()
        let initial = makeFrame(rowsTopToBottom: Array(repeating: .red, count: 600))
        stitcher.setInitialFrame(initial)
        let cached1 = try #require(stitcher.mergedImage)
        let cached2 = try #require(stitcher.mergedImage)
        #expect(cached1 === cached2)

        // Stitch enough frames to trigger buffer reallocation beyond initial 1200-row capacity.
        let frameBlue = makeFrame(rowsTopToBottom: Array(repeating: .blue, count: 600))
        for _ in 0..<4 {
            guard case .stitched(300) = stitcher.stitch(newFrame: frameBlue, detectedOffset: 300) else {
                Issue.record("Expected stitched(300)")
                return
            }
        }
        #expect(stitcher.totalHeight == 1800)
        let finalImage = try #require(stitcher.mergedImage)
        #expect(finalImage !== cached1)
        #expect(finalImage.height == 1800)
        // Top row stays red, bottom row is blue.
        #expect(classify(samplePixel(finalImage, x: 16, y: 1799)) == .red)
        #expect(classify(samplePixel(finalImage, x: 16, y: 0)) == .blue)
    }

    @Test("Incremental previewImage stays bounded across wide and tall stitches without reading mergedImage")
    func incrementalPreviewImageBoundedAcrossMultipleStitches() throws {
        let stitcher = ScrollStitcher()
        let initial = makeSolidFrame(width: 1120, height: 1000, color: .red)
        stitcher.setInitialFrame(initial)

        let preview1 = try #require(stitcher.previewImage)
        let preview1Cached = try #require(stitcher.previewImage)
        #expect(preview1 === preview1Cached)
        #expect(preview1.width == 560)
        #expect(preview1.height == 500)
        #expect(classify(samplePixel(preview1, x: preview1.width / 2, y: preview1.height - 1)) == .red)

        // Stitch past 5000px so scaled height exceeds 2400px and triggers preview compaction.
        let greenFrame = makeSolidFrame(width: 1120, height: 1000, color: .green)
        for _ in 0..<5 {
            guard case .stitched(800) = stitcher.stitch(newFrame: greenFrame, detectedOffset: 800) else {
                Issue.record("Expected stitched(800)")
                return
            }
            let stepPreview = try #require(stitcher.previewImage)
            #expect(stepPreview.width <= 560)
            #expect(stepPreview.height <= 2400)
            #expect(stepPreview.width > 0 && stepPreview.height > 0)
        }

        // Append a blue strip at the bottom and verify both ends + sticky footer compositing.
        let blueFrame = makeBandedFrame(width: 1120, topHeight: 900, topColor: .blue, bottomHeight: 100, bottomColor: .yellow)
        stitcher.setFooterHeight(100)
        guard case .stitched(600) = stitcher.stitch(newFrame: blueFrame, detectedOffset: 600) else {
            Issue.record("Expected stitched(600)")
            return
        }

        let finalPreview = try #require(stitcher.previewImage)
        #expect(finalPreview !== preview1)
        #expect(finalPreview.width <= 560)
        #expect(finalPreview.height <= 2400)
        #expect(classify(samplePixel(finalPreview, x: finalPreview.width / 2, y: finalPreview.height - 1)) == .red)
        #expect(classify(samplePixel(finalPreview, x: finalPreview.width / 2, y: 0)) == .yellow)
    }

    private func makeSolidFrame(width: Int, height: Int, color: RowColor) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let c = color.components
        context.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: c.3)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func makeBandedFrame(
        width: Int,
        topHeight: Int,
        topColor: RowColor,
        bottomHeight: Int,
        bottomColor: RowColor
    ) -> CGImage {
        let totalHeight = topHeight + bottomHeight
        let context = CGContext(
            data: nil,
            width: width,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let tc = topColor.components
        context.setFillColor(red: tc.0, green: tc.1, blue: tc.2, alpha: tc.3)
        context.fill(CGRect(x: 0, y: bottomHeight, width: width, height: topHeight))
        let bc = bottomColor.components
        context.setFillColor(red: bc.0, green: bc.1, blue: bc.2, alpha: bc.3)
        context.fill(CGRect(x: 0, y: 0, width: width, height: bottomHeight))
        return context.makeImage()!
    }

    private enum RowColor: Equatable {
        case red, orange, yellow, green, cyan, blue, purple, white

        var components: (CGFloat, CGFloat, CGFloat, CGFloat) {
            switch self {
            case .red: (1, 0, 0, 1)
            case .orange: (1, 0.5, 0, 1)
            case .yellow: (1, 1, 0, 1)
            case .green: (0, 1, 0, 1)
            case .cyan: (0, 1, 1, 1)
            case .blue: (0, 0, 1, 1)
            case .purple: (0.5, 0, 1, 1)
            case .white: (1, 1, 1, 1)
            }
        }
    }

    private func makeFrame(
        rowsTopToBottom: [RowColor],
        changedHeaderPixel: Bool = false
    ) -> CGImage {
        let width = 32
        let height = rowsTopToBottom.count
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        for (topRow, color) in rowsTopToBottom.enumerated() {
            let components = color.components
            context.setFillColor(
                red: components.0,
                green: components.1,
                blue: components.2,
                alpha: components.3
            )
            context.fill(CGRect(x: 0, y: height - topRow - 1, width: width, height: 1))
        }

        if changedHeaderPixel {
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: height - 1, width: 1, height: 1))
        }

        return context.makeImage()!
    }

    private func rowsTopToBottom(in image: CGImage) -> [RowColor] {
        (0..<image.height).map { topRow in
            classify(samplePixel(image, x: image.width / 2, y: image.height - topRow - 1))
        }
    }

    private func samplePixel(
        _ image: CGImage,
        x: Int,
        y: Int
    ) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(image, in: CGRect(x: -x, y: -y, width: image.width, height: image.height))
        return (
            CGFloat(pixel[0]) / 255,
            CGFloat(pixel[1]) / 255,
            CGFloat(pixel[2]) / 255
        )
    }

    private func classify(_ pixel: (r: CGFloat, g: CGFloat, b: CGFloat)) -> RowColor {
        let candidates: [RowColor] = [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .white]
        return candidates.min { lhs, rhs in
            distance(pixel, from: lhs) < distance(pixel, from: rhs)
        }!
    }

    private func distance(
        _ pixel: (r: CGFloat, g: CGFloat, b: CGFloat),
        from color: RowColor
    ) -> CGFloat {
        let components = color.components
        return abs(pixel.r - components.0)
            + abs(pixel.g - components.1)
            + abs(pixel.b - components.2)
    }
}
