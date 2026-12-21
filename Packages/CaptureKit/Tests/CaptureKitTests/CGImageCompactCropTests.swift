import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import CaptureKit

@Suite("CaptureImageProcessing")
struct CGImageCompactCropTests {
    private final class ReleaseFlag: @unchecked Sendable {
        let released = Mutex(false)
    }

    private static let releaseCallback: CGDataProviderReleaseDataCallback = { info, data, _ in
        free(UnsafeMutableRawPointer(mutating: data))
        if let info {
            let box = Unmanaged<ReleaseFlag>.fromOpaque(info).takeRetainedValue()
            box.released.withLock { $0 = true }
        }
    }

    private func makeTrackedParentImage(
        width: Int,
        height: Int,
        colorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB(),
        fillRGBA: (UInt8, UInt8, UInt8, UInt8) = (200, 100, 50, 255)
    ) throws -> (image: CGImage, flag: ReleaseFlag) {
        let bytesPerRow = width * 4
        let count = bytesPerRow * height
        let raw = try #require(malloc(count)).assumingMemoryBound(to: UInt8.self)
        for i in stride(from: 0, to: count, by: 4) {
            raw[i] = fillRGBA.0
            raw[i + 1] = fillRGBA.1
            raw[i + 2] = fillRGBA.2
            raw[i + 3] = fillRGBA.3
        }
        let flag = ReleaseFlag()
        let info = Unmanaged.passRetained(flag).toOpaque()
        guard let provider = CGDataProvider(
            dataInfo: info,
            data: raw,
            size: count,
            releaseData: Self.releaseCallback
        ) else {
            free(raw)
            Unmanaged<ReleaseFlag>.fromOpaque(info).release()
            throw CocoaError(.coderInvalidValue)
        }
        let image = try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        return (image, flag)
    }

    @Test("Compact crop releases parent provider when cropped area is below 50 percent")
    func compactCropReleasesParentProvider() throws {
        var cropped: CGImage?
        let flag: ReleaseFlag
        do {
            let tracked = try makeTrackedParentImage(width: 200, height: 200)
            flag = tracked.flag
            // 40×40 = 1,600 px out of 40,000 px (4% < 50%) -> must compact copy.
            let rawCrop = try #require(tracked.image.cropping(to: CGRect(x: 10, y: 10, width: 40, height: 40)))
            cropped = CaptureImageProcessing.compactImageIfNeeded(
                rawCrop,
                parentPixelArea: tracked.image.width * tracked.image.height
            )
        }

        let result = try #require(cropped)
        #expect(result.width == 40)
        #expect(result.height == 40)
        #expect(
            flag.released.withLock { $0 },
            "Compact crop must decouple from the parent CGImage so the full-screen buffer can be freed"
        )
    }

    @Test("Standard CGImage.cropping retains parent while compactCrop over 50 percent skips copy without cursor")
    func largeCropSkipsCopyWhenNoCursorOverlay() throws {
        var cropped: CGImage?
        let flag: ReleaseFlag
        do {
            let tracked = try makeTrackedParentImage(width: 100, height: 100)
            flag = tracked.flag
            // 80×80 = 64% >= 50%, no cursor -> skips copy, retaining parent.
            let rawCrop = try #require(tracked.image.cropping(to: CGRect(x: 0, y: 0, width: 80, height: 80)))
            cropped = CaptureImageProcessing.compactImageIfNeeded(
                rawCrop,
                parentPixelArea: tracked.image.width * tracked.image.height
            )
        }

        #expect(cropped != nil)
        #expect(!flag.released.withLock { $0 })
        cropped = nil
        #expect(flag.released.withLock { $0 })
    }

    @Test("Compact crop preserves Display P3 color space and semi-transparent alpha")
    func compactCropPreservesDisplayP3AndAlpha() throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let tracked = try makeTrackedParentImage(
            width: 100,
            height: 100,
            colorSpace: p3,
            fillRGBA: (128, 64, 32, 128)
        )
        let rawCrop = try #require(tracked.image.cropping(to: CGRect(x: 0, y: 0, width: 20, height: 20)))
        let cropped = CaptureImageProcessing.compactImageIfNeeded(
            rawCrop,
            parentPixelArea: tracked.image.width * tracked.image.height
        )

        #expect(cropped.colorSpace?.name == CGColorSpace.displayP3)
        #expect(cropped.alphaInfo == .premultipliedFirst || cropped.alphaInfo == .premultipliedLast)

        var pixel = [UInt8](repeating: 0, count: 4)
        let ctx = try #require(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(abs(Int(pixel[0]) - 128) <= 2)
        #expect(abs(Int(pixel[1]) - 64) <= 2)
        #expect(abs(Int(pixel[2]) - 32) <= 2)
        #expect(abs(Int(pixel[3]) - 128) <= 2)
    }

    @Test("Compact crop with cursor overlay composites cursor and decouples parent in a single pass")
    func compactCropWithCursorCompositesAndReleasesParent() throws {
        let cursorCtx = try #require(CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        cursorCtx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        cursorCtx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let cursorImg = try #require(cursorCtx.makeImage())

        let snapshot = try #require(CaptureImageProcessing.CursorOverlaySnapshot.make(
            cursorImage: cursorImg,
            cursorSize: CGSize(width: 8, height: 8),
            hotSpot: CGPoint(x: 0, y: 0),
            cursorLocation: CGPoint(x: 20, y: 20),
            selectionRect: CGRect(x: 10, y: 10, width: 40, height: 40),
            targetPixelSize: CGSize(width: 80, height: 80) // 2x Retina
        ))
        // Cursor at screen-local (20,20) inside selection (10,10,40,40) at 2x -> pixel (20,20),
        // hotSpot (0,0) at top-left of 8x8 cursor -> drawRect y = 20 - 8*2 = 4, size = 16x16.
        #expect(snapshot.drawRect == CGRect(x: 20, y: 4, width: 16, height: 16))

        var cropped: CGImage?
        let flag: ReleaseFlag
        do {
            // Even with >= 50% area, presence of cursor triggers single rasterization and releases parent.
            let tracked = try makeTrackedParentImage(width: 100, height: 100, fillRGBA: (200, 0, 0, 255))
            flag = tracked.flag
            let rawCrop = try #require(tracked.image.cropping(to: CGRect(x: 0, y: 0, width: 80, height: 80)))
            cropped = CaptureImageProcessing.compactImageIfNeeded(
                rawCrop,
                parentPixelArea: tracked.image.width * tracked.image.height,
                cursorOverlay: snapshot
            )
        }

        let result = try #require(cropped)
        #expect(flag.released.withLock { $0 })

        // Pixel inside the green cursor drawRect (x=24, y=10 in CGContext bottom-left coords).
        var insideCursor = [UInt8](repeating: 0, count: 4)
        let sampleCtx = try #require(CGContext(
            data: &insideCursor,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        sampleCtx.draw(result, in: CGRect(x: -24, y: -10, width: result.width, height: result.height))
        #expect(insideCursor[1] > 200)
        #expect(insideCursor[0] < 20)
    }

    @Test("CursorOverlaySnapshot returns nil when cursor is outside selection")
    func cursorOutsideSelectionReturnsNil() throws {
        let cursorCtx = try #require(CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let cursorImg = try #require(cursorCtx.makeImage())
        let snapshot = CaptureImageProcessing.CursorOverlaySnapshot.make(
            cursorImage: cursorImg,
            cursorSize: CGSize(width: 4, height: 4),
            hotSpot: .zero,
            cursorLocation: CGPoint(x: 5, y: 5),
            selectionRect: CGRect(x: 10, y: 10, width: 40, height: 40),
            targetPixelSize: CGSize(width: 80, height: 80)
        )
        #expect(snapshot == nil)
    }
}
