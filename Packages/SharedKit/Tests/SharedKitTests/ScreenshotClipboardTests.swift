import AppKit
import CapsoTestSupport
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SharedKit

@Suite("ScreenshotClipboard")
struct ScreenshotClipboardTests {
    @Test("Image content copies image data without materializing a file")
    func imageContentCopiesImageWithoutMaterializingFile() throws {
        let pasteboard = makeTestPasteboard(prefix: "ScreenshotClipboardTests")
        var requestedFileURL = false

        let copied = ScreenshotClipboard.copy(
            try makeSolidImage(width: 4, height: 3, red: 0.2, green: 0.4, blue: 0.8),
            content: .image,
            imageFormat: .png,
            pasteboard: pasteboard
        ) {
            requestedFileURL = true
            return URL(fileURLWithPath: "/tmp/unused.png")
        }

        #expect(copied)
        #expect(!requestedFileURL)
        #expect(pasteboard.data(forType: .png) != nil)
        #expect(pasteboard.string(forType: .string) == nil)
    }

    @Test("File path content copies a readable absolute path as text")
    func filePathContentCopiesReadableAbsolutePath() throws {
        try withTemporaryDirectory(prefix: "ScreenshotClipboardTests") { dir in
            let fileURL = dir.url(named: "Screenshot.png")
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fileURL)
            let pasteboard = makeTestPasteboard(prefix: "ScreenshotClipboardTests")

            let copied = ScreenshotClipboard.copy(
                try makeSolidImage(width: 4, height: 3, red: 0.2, green: 0.4, blue: 0.8),
                content: .filePath,
                imageFormat: .png,
                pasteboard: pasteboard
            ) {
                fileURL
            }

            #expect(copied)
            #expect(pasteboard.string(forType: .string) == fileURL.path)
            #expect(FileManager.default.isReadableFile(atPath: fileURL.path))
            #expect(pasteboard.data(forType: .png) == nil)
        }
    }

    @Test("Unreadable file path leaves existing clipboard content unchanged")
    func unreadableFilePathLeavesClipboardUnchanged() throws {
        try withTemporaryDirectory(prefix: "ScreenshotClipboardTests") { dir in
            let pasteboard = makeTestPasteboard(prefix: "ScreenshotClipboardTests")
            pasteboard.setString("keep me", forType: .string)
            let missingURL = dir.url(named: "Missing.png")

            let copied = ScreenshotClipboard.copy(
                try makeSolidImage(width: 4, height: 3, red: 0.2, green: 0.4, blue: 0.8),
                content: .filePath,
                imageFormat: .png,
                pasteboard: pasteboard
            ) {
                missingURL
            }

            #expect(!copied)
            #expect(pasteboard.string(forType: .string) == "keep me")
        }
    }

    @Test("Format mapping helpers expose consistent pasteboard types and UTTypes")
    func formatMappingHelpers() {
        #expect(ScreenshotClipboard.pasteboardType(for: .png) == .png)
        #expect(ScreenshotClipboard.pasteboardType(for: .jpeg) == NSPasteboard.PasteboardType("public.jpeg"))
        #expect(ScreenshotClipboard.pasteboardType(for: .tiff) == .tiff)

        #expect(ScreenshotClipboard.utType(for: .png) == .png)
        #expect(ScreenshotClipboard.utType(for: .jpeg) == .jpeg)
        #expect(ScreenshotClipboard.utType(for: .tiff) == .tiff)

        #expect(ScreenshotClipboard.matchingPasteboardType(forEncodedFormat: .png, clipboardFormat: .png) == .png)
        #expect(ScreenshotClipboard.matchingPasteboardType(forEncodedFormat: .jpeg, clipboardFormat: .jpeg) == NSPasteboard.PasteboardType("public.jpeg"))
        #expect(ScreenshotClipboard.matchingPasteboardType(forEncodedFormat: .png, clipboardFormat: .tiff) == nil)
        #expect(ScreenshotClipboard.matchingPasteboardType(forEncodedFormat: .heic, clipboardFormat: .png) == nil)
    }

    @Test("prepareImagePayload from CGImage encodes each supported format")
    func prepareImagePayloadFromCGImage() throws {
        let image = try makeSolidImage(width: 8, height: 6, red: 0.2, green: 0.4, blue: 0.8)
        let formats: [(ScreenshotClipboardFormat, UTType, NSPasteboard.PasteboardType)] = [
            (.png, .png, .png),
            (.jpeg, .jpeg, NSPasteboard.PasteboardType("public.jpeg")),
            (.tiff, .tiff, .tiff),
        ]

        for (format, expectedUTType, expectedPasteboardType) in formats {
            let payload = try #require(ScreenshotClipboard.prepareImagePayload(from: image, format: format))
            #expect(payload.pasteboardType == expectedPasteboardType)
            #expect(payload.pasteboardTypeRawValue == expectedPasteboardType.rawValue)
            let metadata = try #require(ImageFileReader.containerMetadata(for: payload.data))
            #expect(metadata.type.conforms(to: expectedUTType))
        }
    }

    @Test("prepareImagePayload from file URL passes through matching upright bytes without re-encoding")
    func prepareImagePayloadFromFileURLPassthroughWhenMatchingAndUpright() throws {
        try withTemporaryDirectory(prefix: "ScreenshotClipboardPayloadTests") { dir in
            let image = try makeSolidImage(width: 10, height: 6, red: 0.2, green: 0.4, blue: 0.8)
            let pngURL = dir.url(named: "upright.png")
            let originalPNG = try #require(ImageUtilities.pngData(from: image))
            try originalPNG.write(to: pngURL)

            let payload = try #require(ScreenshotClipboard.prepareImagePayload(fromFileURL: pngURL, format: .png))
            #expect(payload.pasteboardType == .png)
            #expect(payload.data == originalPNG)
        }
    }

    @Test("prepareImagePayload from file URL transcodes when format mismatches or extension is spoofed")
    func prepareImagePayloadFromFileURLTranscodesWhenFormatMismatches() throws {
        try withTemporaryDirectory(prefix: "ScreenshotClipboardTranscodeTests") { dir in
            let image = try makeSolidImage(width: 10, height: 6, red: 0.2, green: 0.4, blue: 0.8)
            let pngURL = dir.url(named: "source.png")
            try #require(ImageUtilities.pngData(from: image)).write(to: pngURL)

            let tiffPayload = try #require(ScreenshotClipboard.prepareImagePayload(fromFileURL: pngURL, format: .tiff))
            #expect(tiffPayload.pasteboardType == .tiff)
            let tiffMeta = try #require(ImageFileReader.containerMetadata(for: tiffPayload.data))
            #expect(tiffMeta.type.conforms(to: .tiff))

            // File with `.png` extension containing JPEG bytes must transcode to PNG instead of passing through JPEG bytes.
            let spoofedURL = dir.url(named: "spoofed.png")
            let jpegBytes = try #require(ImageUtilities.jpegData(from: image))
            try jpegBytes.write(to: spoofedURL)

            let transcodedPNG = try #require(ScreenshotClipboard.prepareImagePayload(fromFileURL: spoofedURL, format: .png))
            #expect(transcodedPNG.pasteboardType == .png)
            #expect(transcodedPNG.data != jpegBytes)
            let pngMeta = try #require(ImageFileReader.containerMetadata(for: transcodedPNG.data))
            #expect(pngMeta.type.conforms(to: .png))
        }
    }

    @Test("prepareImagePayload from file URL re-encodes upright when EXIF orientation is rotated")
    func prepareImagePayloadFromFileURLNormalizesRotatedEXIF() throws {
        try withTemporaryDirectory(prefix: "ScreenshotClipboardEXIFTests") { dir in
            // 10x4 image tagged with EXIF orientation .right (6) -> upright dimensions become 4x10.
            let rawImage = try makeSolidImage(width: 10, height: 4, red: 0.2, green: 0.4, blue: 0.8)
            let rotatedData = NSMutableData()
            let dest = try #require(CGImageDestinationCreateWithData(rotatedData, UTType.jpeg.identifier as CFString, 1, nil))
            let props: [CFString: Any] = [
                kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue,
            ]
            CGImageDestinationAddImage(dest, rawImage, props as CFDictionary)
            #expect(CGImageDestinationFinalize(dest))

            let jpegURL = dir.url(named: "rotated.jpg")
            try (rotatedData as Data).write(to: jpegURL)

            let payload = try #require(ScreenshotClipboard.prepareImagePayload(fromFileURL: jpegURL, format: .jpeg))
            #expect(payload.pasteboardType == NSPasteboard.PasteboardType("public.jpeg"))
            #expect(payload.data != (rotatedData as Data))

            let source = try #require(CGImageSourceCreateWithData(payload.data as CFData, nil))
            let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(decoded.width == 4)
            #expect(decoded.height == 10)
        }
    }

    @Test("prepareImagePayload from missing file URL returns nil")
    func prepareImagePayloadFromMissingFileReturnsNil() throws {
        try withTemporaryDirectory(prefix: "ScreenshotClipboardMissing") { dir in
            #expect(ScreenshotClipboard.prepareImagePayload(fromFileURL: dir.url(named: "missing.png"), format: .png) == nil)
        }
    }

    @MainActor
    @Test("writePreparedPayload writes exact data and type onto the pasteboard")
    func writePreparedPayloadWritesDataAndType() throws {
        let pasteboard = makeTestPasteboard(prefix: "ScreenshotClipboardTests")
        pasteboard.setString("previous", forType: .string)

        let image = try makeSolidImage(width: 4, height: 3, red: 0.2, green: 0.4, blue: 0.8)
        let payload = try #require(ScreenshotClipboard.prepareImagePayload(from: image, format: .png))
        let wrote = ScreenshotClipboard.writePreparedPayload(payload, to: pasteboard)

        #expect(wrote)
        #expect(pasteboard.string(forType: .string) == nil)
        #expect(pasteboard.data(forType: .png) == payload.data)
    }
}
