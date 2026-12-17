import AppKit
import ImageIO
import UniformTypeIdentifiers
import Testing
@testable import SharedKit

@Suite("ImageFileReader")
struct ImageFileReaderTests {
    @Test("supported content types cover issue formats")
    func supportedContentTypesCoverIssueFormats() {
        let types = ImageFileReader.supportedContentTypes
        #expect(types.contains(.png))
        #expect(types.contains(.jpeg))
        #expect(types.contains(.heic))
        #expect(types.contains(.tiff))
        #expect(types.contains(.gif))
    }

    @Test("accepts image extensions case-insensitively")
    func isSupportedAcceptsImageExtensionsCaseInsensitively() {
        for name in ["b.PNG", "b.jpg", "b.jpeg", "b.heic", "b.heif", "b.tif", "b.tiff", "b.gif"] {
            let url = URL(fileURLWithPath: "/tmp/\(name)")
            #expect(ImageFileReader.isSupported(url), "expected \(name) to be supported")
        }
    }

    @Test("rejects non-image and non-file URLs")
    func isSupportedRejectsNonImageAndNonFileURLs() throws {
        #expect(!ImageFileReader.isSupported(URL(fileURLWithPath: "/tmp/x.pdf")))
        #expect(!ImageFileReader.isSupported(URL(fileURLWithPath: "/tmp/x.txt")))
        #expect(!ImageFileReader.isSupported(URL(fileURLWithPath: "/tmp/x")))
        let remoteURL = try #require(URL(string: "capso://grab/area"))
        #expect(!ImageFileReader.isSupported(remoteURL))
    }

    @Test("loads PNG at original pixel size")
    func loadsPNGAtOriginalPixelSize() throws {
        let image = try makeImage(width: 9, height: 4)
        let url = try writeImage(image, extension: "png", using: .png)
        defer { try? FileManager.default.removeItem(at: url) }

        let loaded = try #require(ImageFileReader.image(at: url))

        #expect(loaded.width == 9)
        #expect(loaded.height == 4)
    }

    @Test("loads JPEG, TIFF, and GIF")
    func loadsJPEGTIFFAndGIF() throws {
        let image = try makeImage(width: 6, height: 3)

        for (ext, type) in [("jpg", NSBitmapImageRep.FileType.jpeg), ("tiff", .tiff), ("gif", .gif)] {
            let url = try writeImage(image, extension: ext, using: type)
            defer { try? FileManager.default.removeItem(at: url) }

            let loaded = try #require(ImageFileReader.image(at: url), "failed to load .\(ext)")

            #expect(loaded.width == 6, "unexpected width for .\(ext)")
            #expect(loaded.height == 3, "unexpected height for .\(ext)")
        }
    }

    @Test("loads HEIC when an encoder is available")
    func loadsHEICWhenEncoderAvailable() throws {
        let image = try makeImage(width: 5, height: 5)
        guard let url = writeHEIC(image) else {
            // Some Intel Macs lack an HEVC encoder; skip rather than fail the suite.
            return
        }
        defer { try? FileManager.default.removeItem(at: url) }

        let loaded = try #require(ImageFileReader.image(at: url))

        #expect(loaded.width == 5)
        #expect(loaded.height == 5)
    }

    @Test("returns nil for corrupt data")
    func returnsNilForCorruptData() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-imagefile-\(UUID().uuidString)")
            .appendingPathExtension("png")
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(ImageFileReader.image(at: url) == nil)
    }

    @Test("returns nil for a missing file")
    func returnsNilForMissingFile() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-imagefile-missing-\(UUID().uuidString)")
            .appendingPathExtension("png")

        #expect(ImageFileReader.image(at: url) == nil)
    }

    @Test("returns nil for a non-file URL")
    func returnsNilForNonFileURL() throws {
        let remoteURL = try #require(URL(string: "https://example.com/image.png"))
        #expect(ImageFileReader.image(at: remoteURL) == nil)
    }

    @Test("applies EXIF orientation transforms for rotated and mirrored images")
    func appliesEXIFOrientation() throws {
        // 4x2 image with a distinct red marker at stored top-left (col=0, row=0).
        let base = try makeOrientationMarkerImage(width: 4, height: 2)

        let cases: [(CGImagePropertyOrientation, Int, Int, Int, Int)] = [
            // (orientation, expectedWidth, expectedHeight, redPixelX, redPixelYFromTop)
            (.up, 4, 2, 0, 0),
            (.upMirrored, 4, 2, 3, 0),
            (.down, 4, 2, 3, 1),
            (.downMirrored, 4, 2, 0, 1),
            (.leftMirrored, 2, 4, 0, 0),
            (.right, 2, 4, 1, 0),
            (.rightMirrored, 2, 4, 1, 3),
            (.left, 2, 4, 0, 3),
        ]

        for (orientation, expectedW, expectedH, expectedX, expectedY) in cases {
            let url = try writeOrientedTIFF(base, orientation: orientation)
            defer { try? FileManager.default.removeItem(at: url) }

            let loaded = try #require(
                ImageFileReader.image(at: url),
                "failed to load orientation \(orientation.rawValue)"
            )
            #expect(loaded.width == expectedW, "width mismatch for orientation \(orientation.rawValue)")
            #expect(loaded.height == expectedH, "height mismatch for orientation \(orientation.rawValue)")

            let (r, g, b) = try readRGBPixel(in: loaded, x: expectedX, yFromTop: expectedY)
            #expect(r > 200 && g < 50 && b < 50,
                    "marker pixel mismatch for orientation \(orientation.rawValue) at (\(expectedX),\(expectedY)): rgb=(\(r),\(g),\(b))")
        }
    }

    @Test("reads multiple formats concurrently from background tasks")
    func readsMultipleFormatsConcurrently() async throws {
        let pngURL = try writeImage(try makeImage(width: 12, height: 8), extension: "png", using: .png)
        let jpgURL = try writeImage(try makeImage(width: 10, height: 6), extension: "jpg", using: .jpeg)
        let tiffURL = try writeImage(try makeImage(width: 14, height: 9), extension: "tiff", using: .tiff)
        let gifURL = try writeImage(try makeImage(width: 7, height: 5), extension: "gif", using: .gif)
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-concurrent-missing-\(UUID().uuidString).png")
        defer {
            for url in [pngURL, jpgURL, tiffURL, gifURL] {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let fixtures: [(URL, Int, Int)] = [
            (pngURL, 12, 8),
            (jpgURL, 10, 6),
            (tiffURL, 14, 9),
            (gifURL, 7, 5),
        ]

        let allSucceeded = await withTaskGroup(of: Bool.self) { group in
            for iteration in 0..<32 {
                let (url, expectedW, expectedH) = fixtures[iteration % fixtures.count]
                group.addTask {
                    guard let img = ImageFileReader.image(at: url) else { return false }
                    return img.width == expectedW && img.height == expectedH
                }
            }
            group.addTask {
                ImageFileReader.image(at: missingURL) == nil
            }
            var ok = true
            for await result in group {
                ok = ok && result
            }
            return ok
        }

        #expect(allSucceeded)
    }

    @Test("containerMetadata identifies format and orientation without pixel decode")
    func containerMetadataReportsTypeAndOrientation() throws {
        let base = try makeOrientationMarkerImage(width: 4, height: 2)
        let pngURL = try writeImage(base, extension: "png", using: .png)
        let tiffURL = try writeOrientedTIFF(base, orientation: .right)
        defer {
            try? FileManager.default.removeItem(at: pngURL)
            try? FileManager.default.removeItem(at: tiffURL)
        }

        let pngMeta = try #require(ImageFileReader.containerMetadata(for: try Data(contentsOf: pngURL)))
        #expect(pngMeta.type.conforms(to: .png))
        #expect(pngMeta.orientation == .up)

        let tiffMeta = try #require(ImageFileReader.containerMetadata(for: try Data(contentsOf: tiffURL)))
        #expect(tiffMeta.type.conforms(to: .tiff))
        #expect(tiffMeta.orientation == .right)

        #expect(ImageFileReader.containerMetadata(for: Data([0x01, 0x02, 0x03])) == nil)
    }

    private func makeOrientationMarkerImage(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Fill background blue.
        context.setFillColor(CGColor(red: 0.0, green: 0.0, blue: 1.0, alpha: 1.0))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Paint stored top-left pixel (row=0, col=0 => CG y = height - 1) red.
        context.setFillColor(CGColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0))
        context.fill(CGRect(x: 0, y: height - 1, width: 1, height: 1))
        return try #require(context.makeImage())
    }

    private func writeOrientedTIFF(_ cgImage: CGImage, orientation: CGImagePropertyOrientation) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-oriented-\(orientation.rawValue)-\(UUID().uuidString)")
            .appendingPathExtension("tiff")
        let destination = try #require(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.tiff.identifier as CFString, 1, nil
        ))
        let props: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation.rawValue
        ]
        CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    private func readRGBPixel(in image: CGImage, x: Int, yFromTop: Int) throws -> (UInt8, UInt8, UInt8) {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let offset = (yFromTop * width + x) * 4
        return (pixels[offset], pixels[offset + 1], pixels[offset + 2])
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    /// Overwriting an opened image reuses its own extension, so a readable format Capso
    /// cannot write would produce bytes that disagree with the file name.
    @Test("Every readable format can also be written")
    func everyReadableFormatIsWritable() throws {
        let image = try makeImage(width: 8, height: 8)

        for type in ImageFileReader.supportedContentTypes {
            let ext = try #require(type.preferredFilenameExtension)
            let url = URL(fileURLWithPath: "/tmp/capso-invariant.\(ext)")

            guard let data = ImageFileWriter.data(from: image, matchingFormatOf: url) else {
                // Absent codec, as on Intel Macs without HEVC.
                continue
            }
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let written = try #require(CGImageSourceGetType(source) as String?)
            let writtenType = try #require(UTType(written))

            if ext == "heif" {
                #expect(writtenType == .heic, "\(ext) was written as \(written)")
            } else {
                #expect(writtenType.conforms(to: type), "\(ext) was written as \(written)")
            }
        }
    }

    private func writeImage(_ cgImage: CGImage, extension ext: String, using type: NSBitmapImageRep.FileType) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-imagefile-\(UUID().uuidString)")
            .appendingPathExtension(ext)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let data = try #require(rep.representation(using: type, properties: [:]))
        try data.write(to: url)
        return url
    }

    private func writeHEIC(_ cgImage: CGImage) -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-imagefile-\(UUID().uuidString)")
            .appendingPathExtension("heic")
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.heic.identifier as CFString, 1, nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return url
    }
}
