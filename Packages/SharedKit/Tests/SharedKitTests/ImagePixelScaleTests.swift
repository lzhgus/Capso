import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import SharedKit

@Suite("ImagePixelScale")
struct ImagePixelScaleTests {
    private let encoder = ImageIOEncoder()

    @Test("A 2× image is written at 144 DPI", arguments: ScreenshotOutputFormat.allCases)
    func retinaImageRecordsDPI(format: ScreenshotOutputFormat) throws {
        guard format.isAvailable else { return }

        let data = try #require(encoder.encode(makeImage(), format: format, quality: 0.85, pixelScale: 2))

        #expect(dpi(of: data) == 144)
    }

    @Test("A 1× image encodes exactly as before, with no DPI added", arguments: ScreenshotOutputFormat.allCases)
    func standardImageIsUnchanged(format: ScreenshotOutputFormat) throws {
        guard format.isAvailable, format != .heic else { return }
        let image = makeImage()

        let scaled = try #require(encoder.encode(image, format: format, quality: 0.85, pixelScale: 1))
        let legacy = try #require(encoder.encode(image, format: format, quality: 0.85))

        #expect(scaled == legacy)
        #expect(dpi(of: scaled) ?? 72 == 72)
    }

    @Test("Scales are rounded, and unusable ones fall back to 1")
    func normalizesScale() {
        #expect(ImagePixelScale.normalized(2.000_001) == 2)
        #expect(ImagePixelScale.normalized(0.999) == 1)
        #expect(ImagePixelScale.normalized(1.5) == 1.5)
        #expect(ImagePixelScale.normalized(0) == 1)
        #expect(ImagePixelScale.normalized(-2) == 1)
        #expect(ImagePixelScale.normalized(.nan) == 1)
        #expect(ImagePixelScale.normalized(.infinity) == 1)
    }

    @Test("An unknown display falls back to 1")
    func unknownDisplay() {
        #expect(ImagePixelScale.ofDisplay(0xDEAD_BEEF) == 1)
    }

    @Test("A file's scale is read back from its DPI")
    func readsScaleFromFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let retina = directory.appendingPathComponent("retina.png")
        let standard = directory.appendingPathComponent("standard.png")
        try #require(encoder.encode(makeImage(), format: .png, quality: 1, pixelScale: 2)).write(to: retina)
        try #require(encoder.encode(makeImage(), format: .png, quality: 1)).write(to: standard)

        #expect(ImagePixelScale.ofImageFile(at: retina) == 2)
        #expect(ImagePixelScale.ofImageFile(at: standard) == 1)
        #expect(ImagePixelScale.ofImageFile(at: directory.appendingPathComponent("missing.png")) == 1)
    }

    @Test("Overwriting an opened file keeps its DPI unless a scale is given")
    func imageFileWriterKeepsDPI() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("opened.jpg")
        try #require(encoder.encode(makeImage(), format: .jpeg, quality: 0.85, pixelScale: 2)).write(to: url)

        let kept = try #require(ImageFileWriter.data(from: makeImage(), matchingFormatOf: url))
        let overridden = try #require(ImageFileWriter.data(from: makeImage(), matchingFormatOf: url, pixelScale: 1))

        #expect(dpi(of: kept) == 144)
        #expect(dpi(of: overridden) ?? 72 == 72)
    }

    @Test("Pasteboard images carry the scale", arguments: [ScreenshotClipboardFormat.png, .jpeg, .tiff])
    func pasteboardImageRecordsDPI(format: ScreenshotClipboardFormat) throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ImagePixelScaleTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        #expect(ImageUtilities.copyToPasteboard(makeImage(), format: format, pixelScale: 2, pasteboard: pasteboard))

        let type = try #require(pasteboard.types?.first)
        let data = try #require(pasteboard.data(forType: type))
        #expect(dpi(of: data) == 144)
    }

    @Test("Drag files carry the scale")
    func dragFileRecordsDPI() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = QuickAccessDragFileStore(directory: directory)

        let url = try store.fileURL(for: makeImage(), id: UUID(), pixelScale: 2)

        #expect(ImagePixelScale.ofImageFile(at: url) == 2)
    }

    private func dpi(of data: Data) -> CGFloat? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let dpi = properties[kCGImagePropertyDPIWidth] as? NSNumber else { return nil }
        return CGFloat(dpi.doubleValue)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImagePixelScaleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeImage() -> CGImage {
        let context = CGContext(
            data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        return context.makeImage()!
    }
}
