// Packages/SharedKit/Tests/SharedKitTests/FrostedBackdropRendererTests.swift
import CoreGraphics
import Testing
@testable import SharedKit

@Suite("FrostedBackdropRenderer")
struct FrostedBackdropRendererTests {
    @Test("returns nil for zero target size")
    func zeroTargetSizeReturnsNil() throws {
        let source = try makeCGImage(width: 64, height: 64)

        let result = FrostedBackdropRenderer.render(
            from: source,
            targetSize: .zero,
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        )

        #expect(result == nil)
    }

    @Test("produces exact target size for small inputs without downsampling")
    func smallTargetSize() throws {
        let source = try makeCGImage(width: 64, height: 64)

        let small = try #require(FrostedBackdropRenderer.render(
            from: source,
            targetSize: CGSize(width: 120, height: 80),
            overshoot: 1.05,
            saturation: 1.4,
            contrast: 0.98,
            blurRadius: 80
        ))

        #expect(small.width == 120)
        #expect(small.height == 80)
    }

    @Test("produces exact target size for large inputs using 4x downsampling")
    func largeTargetSizeDownsampled() throws {
        let source = try makeCGImage(width: 64, height: 64)

        let large = try #require(FrostedBackdropRenderer.render(
            from: source,
            targetSize: CGSize(width: 400, height: 320),
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        ))

        #expect(large.width == 400)
        #expect(large.height == 320)
    }

    @Test("renderWorkingImage returns downsampled working resolution for large targets and exact size for small targets")
    func renderWorkingImageDimensions() throws {
        let source = try makeCGImage(width: 64, height: 64)

        let workingLarge = try #require(FrostedBackdropRenderer.renderWorkingImage(
            from: source,
            targetSize: CGSize(width: 400, height: 320),
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        ))
        #expect(workingLarge.width == 100)
        #expect(workingLarge.height == 80)

        let workingSmall = try #require(FrostedBackdropRenderer.renderWorkingImage(
            from: source,
            targetSize: CGSize(width: 120, height: 80),
            overshoot: 1.05,
            saturation: 1.4,
            contrast: 0.98,
            blurRadius: 80
        ))
        #expect(workingSmall.width == 120)
        #expect(workingSmall.height == 80)

        let workingZero = FrostedBackdropRenderer.renderWorkingImage(
            from: source,
            targetSize: .zero,
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        )
        #expect(workingZero == nil)
    }

    @Test("downsamples wide and tall banner strips when only one axis is >= 320")
    func bannerStripDownsamplesWhenSingleAxisExceedsThreshold() throws {
        let source = try makeCGImage(width: 64, height: 64)

        let wideStrip = try #require(FrostedBackdropRenderer.renderWorkingImage(
            from: source,
            targetSize: CGSize(width: 1200, height: 120),
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        ))
        #expect(wideStrip.width == 300)
        #expect(wideStrip.height == 30)

        let tallStrip = try #require(FrostedBackdropRenderer.renderWorkingImage(
            from: source,
            targetSize: CGSize(width: 100, height: 800),
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        ))
        #expect(tallStrip.width == 25)
        #expect(tallStrip.height == 200)
    }

    private func makeCGImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }
}
