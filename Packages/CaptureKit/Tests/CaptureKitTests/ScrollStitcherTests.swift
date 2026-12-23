import CoreGraphics
import Synchronization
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

        let result = try #require(stitcher.finish())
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

    @Test("Growing buffer stitches beyond initial capacity")
    func growingBufferBeyondInitialCapacity() throws {
        let stitcher = ScrollStitcher()
        let initial = makeFrame(rowsTopToBottom: Array(repeating: .red, count: 600))
        stitcher.setInitialFrame(initial)

        // Stitch enough frames to trigger buffer reallocation beyond initial 1200-row capacity.
        let frameBlue = makeFrame(rowsTopToBottom: Array(repeating: .blue, count: 600))
        for _ in 0..<4 {
            guard case .stitched(300) = stitcher.stitch(newFrame: frameBlue, detectedOffset: 300) else {
                Issue.record("Expected stitched(300)")
                return
            }
        }
        #expect(stitcher.totalHeight == 1800)
        let finalImage = try #require(stitcher.finish())
        #expect(finalImage.height == 1800)
        // Top row stays red, bottom row is blue.
        #expect(classify(samplePixel(finalImage, x: 16, y: 1799)) == .red)
        #expect(classify(samplePixel(finalImage, x: 16, y: 0)) == .blue)
    }

    @Test("Incremental previewImage stays bounded across wide and tall stitches")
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

    @Test("Pixel and bitmap byte budgets are enforced across initial frame, stitch, and capacity growth")
    func byteAndPixelBudgetsAreEnforced() throws {
        // Width 100 px -> 400 bytes/row. maxBitmapBytes = 400 * 150 = 60_000 bytes -> effective max 150 rows.
        let stitcher = ScrollStitcher(maxHeight: 30_000, maxPixels: 1_000_000, maxBitmapBytes: 60_000)
        // Initial frame taller than effective budget (200 > 150) is rejected.
        let oversized = makeSolidFrame(width: 100, height: 200, color: .red)
        stitcher.setInitialFrame(oversized)
        #expect(stitcher.totalHeight == 0)
        #expect(!stitcher.hasLiveBodyBufferForTesting)

        // Valid initial frame of 100 rows fits; capacity growth is capped at 150 rows (never 1024).
        let initial = makeSolidFrame(width: 100, height: 100, color: .red)
        stitcher.setInitialFrame(initial)
        #expect(stitcher.totalHeight == 100)
        #expect(stitcher.effectiveMaxHeight == 150)
        #expect(stitcher.allocatedBodyCapacityRowsForTesting <= 150)

        // Stitching 40 rows brings total to 140 <= 150.
        let green = makeSolidFrame(width: 100, height: 100, color: .green)
        guard case .stitched(40) = stitcher.stitch(newFrame: green, detectedOffset: 40) else {
            Issue.record("Expected stitched(40)")
            return
        }
        #expect(stitcher.totalHeight == 140)

        // Next 20 rows would exceed 150 -> returns .limitReached without mutating existing stitched buffer.
        guard case .limitReached = stitcher.stitch(newFrame: green, detectedOffset: 20) else {
            Issue.record("Expected limitReached")
            return
        }
        #expect(stitcher.totalHeight == 140)
        #expect(stitcher.allocatedBodyCapacityRowsForTesting <= 150)
    }

    @Test("Terminal finish transfers body buffer ownership zero-copy to CGDataProvider with release callback")
    func finishTransfersOwnershipZeroCopyAndPreservesFooter() throws {
        let stitcher = ScrollStitcher()
        let released = Mutex(false)
        stitcher.onBodyBufferReleased = { released.withLock { $0 = true } }

        let initial = makeBandedFrame(width: 64, topHeight: 80, topColor: .red, bottomHeight: 20, bottomColor: .yellow)
        stitcher.setInitialFrame(initial)
        stitcher.setFooterHeight(20)

        let next = makeBandedFrame(width: 64, topHeight: 80, topColor: .blue, bottomHeight: 20, bottomColor: .yellow)
        guard case .stitched(40) = stitcher.stitch(newFrame: next, detectedOffset: 40) else {
            Issue.record("Expected stitched(40)")
            return
        }

        #expect(stitcher.hasLiveBodyBufferForTesting)
        #expect(!released.withLock { $0 })

        do {
            let image = try #require(stitcher.finish())
            #expect(!stitcher.hasLiveBodyBufferForTesting)
            #expect(image.height == 140)
            #expect(classify(samplePixel(image, x: 32, y: 139)) == .red)
            #expect(classify(samplePixel(image, x: 32, y: 30)) == .blue)
            #expect(classify(samplePixel(image, x: 32, y: 5)) == .yellow)
            #expect(!released.withLock { $0 })

            // Calling finish() or stitch() after terminal finish is rejected safely.
            #expect(stitcher.finish() == nil)
            guard case .alignmentFailed = stitcher.stitch(newFrame: next, detectedOffset: 10) else {
                Issue.record("Expected stitch after finish() to fail")
                return
            }
        }

        // Dropping the finished CGImage triggers the CGDataProvider release callback to free bodyBytes.
        #expect(released.withLock { $0 })
    }

    @Test("Failed finish after in-place shrink updates capacityRows so subsequent stitch reallocates safely")
    func finishShrinkFailureUpdatesCapacityRowsAndAllowsSafeRecovery() throws {
        let stitcher = ScrollStitcher()
        let released = Mutex(false)
        stitcher.onBodyBufferReleased = { released.withLock { $0 = true } }

        let initial = makeSolidFrame(width: 64, height: 100, color: .red)
        stitcher.setInitialFrame(initial)
        // Initial allocation over-allocates beyond 100 rows (baseline 1024).
        #expect(stitcher.allocatedBodyCapacityRowsForTesting > 100)

        // Force CGDataProvider construction to fail AFTER realloc shrinks to 100 rows.
        stitcher.makeBodyDataProvider = { _, _, _, _ in nil }
        #expect(stitcher.finish() == nil)
        #expect(stitcher.hasLiveBodyBufferForTesting)
        #expect(stitcher.allocatedBodyCapacityRowsForTesting == 100)
        #expect(!released.withLock { $0 })

        // Subsequent stitch beyond 100 rows must grow capacity rather than writing out of bounds.
        let blue = makeSolidFrame(width: 64, height: 220, color: .blue)
        guard case .stitched(200) = stitcher.stitch(newFrame: blue, detectedOffset: 200) else {
            Issue.record("Expected stitched(200) after failed finish shrink")
            return
        }
        #expect(stitcher.totalHeight == 300)
        #expect(stitcher.allocatedBodyCapacityRowsForTesting >= 300)

        // Restore real provider and verify finish succeeds cleanly with single release.
        stitcher.makeBodyDataProvider = { info, data, size, releaseData in
            CGDataProvider(dataInfo: info, data: data, size: size, releaseData: releaseData)
        }
        do {
            let finalImage = try #require(stitcher.finish())
            #expect(finalImage.height == 300)
            #expect(classify(samplePixel(finalImage, x: 32, y: 299)) == .red)
            #expect(classify(samplePixel(finalImage, x: 32, y: 0)) == .blue)
            #expect(!released.withLock { $0 })
        }
        #expect(released.withLock { $0 })
    }

    @Test("finish freezes previewImage with sticky footer before clearing lastFrame")
    func finishPreservesStickyFooterInPostFinishPreviewImage() throws {
        let stitcher = ScrollStitcher()
        let initial = makeBandedFrame(width: 64, topHeight: 80, topColor: .red, bottomHeight: 20, bottomColor: .yellow)
        stitcher.setInitialFrame(initial)
        stitcher.setFooterHeight(20)

        let next = makeBandedFrame(width: 64, topHeight: 80, topColor: .blue, bottomHeight: 20, bottomColor: .yellow)
        guard case .stitched(40) = stitcher.stitch(newFrame: next, detectedOffset: 40) else {
            Issue.record("Expected stitched(40)")
            return
        }

        // Deliberately do NOT read stitcher.previewImage prior to finish().
        let finished = try #require(stitcher.finish())
        #expect(finished.height == 140)

        // Post-finish previewImage must still include the yellow sticky footer.
        let postFinishPreview = try #require(stitcher.previewImage)
        #expect(classify(samplePixel(postFinishPreview, x: postFinishPreview.width / 2, y: postFinishPreview.height - 1)) == .red)
        #expect(classify(samplePixel(postFinishPreview, x: postFinishPreview.width / 2, y: 0)) == .yellow)
    }

    @Test("Reinitializing stitcher to wider width reallocates footer buffer by byte count without overflow")
    func resetToWiderWidthReallocatesFooterBufferSafely() throws {
        let stitcher = ScrollStitcher()

        // 1. Initialize 100px-wide frame and extract 10 footer rows (allocating 10 * 400 = 4000 bytes).
        let narrow = makeBandedFrame(width: 100, topHeight: 30, topColor: .red, bottomHeight: 10, bottomColor: .yellow)
        stitcher.setInitialFrame(narrow)
        stitcher.setFooterHeight(10)

        // 2. Reinitialize with 200px-wide raw BGRA frame with unique per-column footer bytes
        //    and extract 10 footer rows (needs 10 * 800 = 8000 bytes).
        let wideW = 200
        let wideH = 40
        let wideBPR = wideW * 4
        var wideBGRA = [UInt8](repeating: 0, count: wideH * wideBPR)
        for row in 0..<wideH {
            for x in 0..<wideW {
                let offset = row * wideBPR + x * 4
                if row < 30 {
                    // Body rows: solid blue (BGRA: B=255, G=0, R=0, A=255)
                    wideBGRA[offset] = 255
                    wideBGRA[offset + 1] = 0
                    wideBGRA[offset + 2] = 0
                    wideBGRA[offset + 3] = 255
                } else {
                    // Footer rows (30..<40): distinct byte pattern across all 200 columns
                    wideBGRA[offset] = UInt8(x & 0xFF)                // B
                    wideBGRA[offset + 1] = UInt8((row * 17) & 0xFF)   // G
                    wideBGRA[offset + 2] = UInt8((255 - x) & 0xFF)    // R
                    wideBGRA[offset + 3] = 255                        // A
                }
            }
        }

        wideBGRA.withUnsafeBytes { raw in
            stitcher.setInitialRawBGRA(
                baseAddress: raw.baseAddress!,
                width: wideW,
                height: wideH,
                bytesPerRow: wideBPR
            )
        }
        stitcher.setFooterHeight(10)

        let finished = try #require(stitcher.finish())
        #expect(finished.width == wideW)
        #expect(finished.height == wideH)

        // Verify exact BGRA bytes across the full 200px width of all 10 footer rows.
        let data = try #require(finished.dataProvider?.data)
        let ptr = try #require(CFDataGetBytePtr(data))
        let outBPR = finished.bytesPerRow
        for row in 30..<40 {
            for x in [0, 1, 99, 100, 150, 199] {
                let off = row * outBPR + x * 4
                #expect(ptr[off] == UInt8(x & 0xFF))
                #expect(ptr[off + 1] == UInt8((row * 17) & 0xFF))
                #expect(ptr[off + 2] == UInt8((255 - x) & 0xFF))
                #expect(ptr[off + 3] == 255)
            }
        }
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
