import AppKit
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SharedKit

@Suite("ImageUtilities")
struct ImageUtilitiesTests {
    @Test("Thin screenshots retain a pixel on their shortest edge")
    func thinScreenshotScaling() throws {
        for (width, height) in [(1, 4096), (4096, 1)] {
            let image = try makeSolidImage(width: width, height: height, color: CGColor(gray: 0.5, alpha: 1))
            let scaled = try #require(ImageUtilities.scaled(image, maxWidth: 536, maxHeight: 284))
            #expect(scaled.width >= 1 && scaled.width <= 536)
            #expect(scaled.height >= 1 && scaled.height <= 284)
        }
    }

    @Test("Small images are reused and invalid thumbnail bounds are rejected")
    func scalingBoundsAndReuse() throws {
        let image = try makeSolidImage(width: 8, height: 6, color: CGColor(gray: 0.5, alpha: 1))
        #expect(ImageUtilities.scaled(image, maxWidth: 536, maxHeight: 284) === image)
        #expect(ImageUtilities.scaled(image, maxWidth: 536, maxHeight: 284, interpolationQuality: .low) === image)
        #expect(ImageUtilities.scaled(image, maxWidth: 0, maxHeight: 284) == nil)
        #expect(ImageUtilities.scaled(image, maxWidth: 536, maxHeight: -1, interpolationQuality: .low) == nil)
    }

    @Test("Low-interpolation scaling downsamples large images within bounds")
    func lowInterpolationScaling() throws {
        let image = try makeSolidImage(width: 2000, height: 1000, color: CGColor(red: 0.3, green: 0.6, blue: 0.9, alpha: 1))
        let scaled = try #require(
            ImageUtilities.scaled(image, maxWidth: 536, maxHeight: 284, interpolationQuality: .low)
        )
        #expect(scaled.width == 536)
        #expect(scaled.height == 268)
    }

    @Test("Large >3.5x high and medium scaling uses 2-stage downsampling with exact dimensions")
    func twoStageDownsamplingMatchesExpectedDimensions() throws {
        let image = try makeSolidImage(width: 5120, height: 2880, color: CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        let highScaled = try #require(
            ImageUtilities.scaled(image, maxWidth: 536, maxHeight: 284, interpolationQuality: .high)
        )
        let medScaled = try #require(
            ImageUtilities.scaled(image, maxWidth: 536, maxHeight: 284, interpolationQuality: .medium)
        )
        // 5120 * (284 / 2880) = 504.888 -> Int = 504
        #expect(highScaled.width == 504)
        #expect(highScaled.height == 284)
        #expect(medScaled.width == 504)
        #expect(medScaled.height == 284)
    }

    @Test("Disk-decoded Display P3 non-premultiplied PNG and 24-bit JPEG preserve color space and alpha")
    func nonPremultipliedDisplayP3PNGAndJPEGPreserveColorSpaceAndAlpha() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-imgutil-p3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let p3Context = try #require(CGContext(
            data: nil,
            width: 2048,
            height: 1024,
            bitsPerComponent: 8,
            bytesPerRow: 2048 * 4,
            space: displayP3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let translucentP3Red = try #require(CGColor(colorSpace: displayP3, components: [0.95, 0.15, 0.1, 0.5]))
        p3Context.setBlendMode(.copy)
        p3Context.setFillColor(translucentP3Red)
        p3Context.fill(CGRect(x: 0, y: 0, width: 2048, height: 1024))
        let p3Source = try #require(p3Context.makeImage())

        // Disk PNG decodes with non-premultiplied `.last` alpha, triggering fallback CGContext.
        let pngURL = dir.appendingPathComponent("sample-p3.png")
        try #require(ImageUtilities.pngData(from: p3Source)).write(to: pngURL)
        let decodedPNG = try #require(ImageFileReader.image(at: pngURL))
        #expect(decodedPNG.alphaInfo == .last)
        #expect(decodedPNG.colorSpace?.name == CGColorSpace.displayP3)

        // >3.5x reduction exercises both 2-stage scaling and the color-space-preserving fallback.
        let scaledPNG = try #require(ImageUtilities.scaled(decodedPNG, maxWidth: 256, maxHeight: 256))
        #expect(scaledPNG.width == 256)
        #expect(scaledPNG.height == 128)
        #expect(scaledPNG.colorSpace?.name == CGColorSpace.displayP3)

        // Verify translucent alpha (~0.5 -> ~128/255) was preserved in the scaled output.
        var pixel = [UInt8](repeating: 0, count: 4)
        let sampleCtx = try #require(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: displayP3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        sampleCtx.setBlendMode(.copy)
        sampleCtx.draw(scaledPNG, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(pixel[3] >= 120 && pixel[3] <= 136)

        // 24-bit opaque Display P3 JPEG (`alphaInfo == .none`) also preserves Display P3.
        let jpgURL = dir.appendingPathComponent("sample-p3.jpg")
        try #require(ImageUtilities.jpegData(from: p3Source, quality: 0.9)).write(to: jpgURL)
        let decodedJPG = try #require(ImageFileReader.image(at: jpgURL))
        #expect(decodedJPG.colorSpace?.name == CGColorSpace.displayP3)
        let scaledJPG = try #require(ImageUtilities.scaled(decodedJPG, maxWidth: 256, maxHeight: 256))
        #expect(scaledJPG.width == 256)
        #expect(scaledJPG.height == 128)
        #expect(scaledJPG.colorSpace?.name == CGColorSpace.displayP3)
    }

    @Test("File-backed thumbnail decodes bounded upright thumbnails and respects EXIF orientation")
    func fileBackedThumbnail() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-imgutil-thumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wide = try makeSolidImage(width: 2000, height: 1000, color: CGColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1))
        let pngURL = dir.appendingPathComponent("wide.png")
        try #require(ImageUtilities.pngData(from: wide)).write(to: pngURL)

        let pngThumb = try #require(ImageUtilities.thumbnail(at: pngURL, maxPixelSize: 400))
        #expect(pngThumb.width == 400)
        #expect(pngThumb.height == 200)

        // Write a JPEG with EXIF orientation = .right (6, 90° CW): 2000x1000 raw becomes 1000x2000 upright.
        let rotatedURL = dir.appendingPathComponent("rotated.jpg")
        let dest = try #require(CGImageDestinationCreateWithURL(rotatedURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.85,
            kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue,
        ]
        CGImageDestinationAddImage(dest, wide, props as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))

        let rotatedThumb = try #require(ImageUtilities.thumbnail(at: rotatedURL, maxPixelSize: 400))
        #expect(rotatedThumb.width == 200)
        #expect(rotatedThumb.height == 400)

        // Small image does not upscale beyond its native dimensions.
        let tiny = try makeSolidImage(width: 64, height: 32, color: CGColor(gray: 0.5, alpha: 1))
        let tinyURL = dir.appendingPathComponent("tiny.png")
        try #require(ImageUtilities.pngData(from: tiny)).write(to: tinyURL)
        let tinyThumb = try #require(ImageUtilities.thumbnail(at: tinyURL, maxPixelSize: 400))
        #expect(tinyThumb.width == 64)
        #expect(tinyThumb.height == 32)

        // Invalid inputs return nil cleanly.
        #expect(ImageUtilities.thumbnail(at: pngURL, maxPixelSize: 0) == nil)
        #expect(ImageUtilities.thumbnail(at: pngURL, maxPixelSize: -10) == nil)
        #expect(ImageUtilities.thumbnail(at: dir.appendingPathComponent("missing.png"), maxPixelSize: 200) == nil)
        #expect(ImageUtilities.thumbnail(at: URL(string: "https://example.com/a.png")!, maxPixelSize: 200) == nil)
    }

    @Test("Exact resize creates requested pixel dimensions")
    func exactResizeCreatesRequestedPixelDimensions() throws {
        let image = try makeSolidImage(width: 12, height: 8, color: CGColor(red: 1, green: 0, blue: 0, alpha: 1))

        let resized = try #require(ImageUtilities.resized(image, width: 5, height: 7))

        #expect(resized.width == 5)
        #expect(resized.height == 7)
    }

    @Test("Exact resize can upscale")
    func exactResizeCanUpscale() throws {
        let image = try makeSolidImage(width: 4, height: 4, color: CGColor(red: 0, green: 0, blue: 1, alpha: 1))

        let resized = try #require(ImageUtilities.resized(image, width: 9, height: 6))

        #expect(resized.width == 9)
        #expect(resized.height == 6)
    }

    @Test("Screenshot clipboard writes the selected image format")
    func screenshotClipboardWritesSelectedFormat() throws {
        let image = try makeSolidImage(
            width: 8,
            height: 6,
            color: CGColor(red: 0, green: 1, blue: 0, alpha: 1)
        )
        let cases: [(ScreenshotClipboardFormat, NSPasteboard.PasteboardType)] = [
            (.png, .png),
            (.jpeg, ImageUtilities.jpegPasteboardType),
            (.tiff, .tiff),
        ]

        for (format, expectedType) in cases {
            let pasteboard = NSPasteboard(
                name: NSPasteboard.Name("CapsoImageUtilitiesTests.\(UUID().uuidString)")
            )

            #expect(ImageUtilities.copyToPasteboard(image, format: format, pasteboard: pasteboard))
            #expect(pasteboard.types?.first == expectedType)
            #expect(pasteboard.data(forType: expectedType) != nil)
        }
    }
}

private func makeSolidImage(width: Int, height: Int, color: CGColor) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(color)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context.makeImage())
}
