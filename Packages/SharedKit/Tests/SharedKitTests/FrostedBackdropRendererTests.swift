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

    @Test("contrast adjustment preserves transparent (0,0,0,0) pixels and valid premultiplied alpha")
    func contrastPreservesTransparentPixels() throws {
        // 1. Fully transparent source image at contrast = 0.95 must stay (0,0,0,0), never RGB > A.
        let transparentCtx = try #require(CGContext(
            data: nil,
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 32 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        transparentCtx.clear(CGRect(x: 0, y: 0, width: 32, height: 32))
        let transparentSource = try #require(transparentCtx.makeImage())

        let renderedTransparent = try #require(FrostedBackdropRenderer.render(
            from: transparentSource,
            targetSize: CGSize(width: 32, height: 32),
            overshoot: 1.0,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 0
        ))
        let tData = try #require(renderedTransparent.dataProvider?.data)
        let tPtr = try #require(CFDataGetBytePtr(tData))
        let tBPR = renderedTransparent.bytesPerRow
        for y in 0..<renderedTransparent.height {
            for x in 0..<renderedTransparent.width {
                let off = y * tBPR + x * 4
                #expect(tPtr[off] == 0 && tPtr[off + 1] == 0 && tPtr[off + 2] == 0 && tPtr[off + 3] == 0)
            }
        }

        // 2. Opaque source (.noneSkipLast) with overshoot < 1.0 leaves transparent margin pixels
        //    which must also stay (0,0,0,0) at contrast = 0.95.
        let opaquePixels = [UInt8](repeating: 200, count: 32 * 32 * 4)
        let opaqueData = try #require(CFDataCreate(nil, opaquePixels, opaquePixels.count))
        let opaqueProvider = try #require(CGDataProvider(data: opaqueData))
        let opaqueSource = try #require(CGImage(
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 32 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: opaqueProvider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let renderedInset = try #require(FrostedBackdropRenderer.render(
            from: opaqueSource,
            targetSize: CGSize(width: 64, height: 64),
            overshoot: 0.5,
            saturation: 1.5,
            contrast: 0.95,
            blurRadius: 0
        ))
        let iData = try #require(renderedInset.dataProvider?.data)
        let iPtr = try #require(CFDataGetBytePtr(iData))
        let iBPR = renderedInset.bytesPerRow
        // Corner pixel (0, 0) is well inside the transparent margin.
        #expect(iPtr[0] == 0 && iPtr[1] == 0 && iPtr[2] == 0 && iPtr[3] == 0)
        // Center pixel (32, 32) is opaque.
        let centerOff = 32 * iBPR + 32 * 4
        #expect(iPtr[centerOff + 3] == 255)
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
