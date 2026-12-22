import AppKit
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

public struct PreparedClipboardPayload: Sendable, Equatable {
    public let data: Data
    public let pasteboardTypeRawValue: String

    public var pasteboardType: NSPasteboard.PasteboardType {
        NSPasteboard.PasteboardType(pasteboardTypeRawValue)
    }

    public init(data: Data, pasteboardType: NSPasteboard.PasteboardType) {
        self.data = data
        self.pasteboardTypeRawValue = pasteboardType.rawValue
    }

    public init(data: Data, pasteboardTypeRawValue: String) {
        self.data = data
        self.pasteboardTypeRawValue = pasteboardTypeRawValue
    }
}

public enum ScreenshotClipboard {
    public static func pasteboardType(
        for format: ScreenshotClipboardFormat
    ) -> NSPasteboard.PasteboardType {
        switch format {
        case .png:
            return .png
        case .jpeg:
            return ImageUtilities.jpegPasteboardType
        case .tiff:
            return .tiff
        }
    }

    public static func utType(for format: ScreenshotClipboardFormat) -> UTType {
        switch format {
        case .png:
            return .png
        case .jpeg:
            return .jpeg
        case .tiff:
            return .tiff
        }
    }

    public static func matchingPasteboardType(
        forEncodedFormat outputFormat: ScreenshotOutputFormat,
        clipboardFormat: ScreenshotClipboardFormat
    ) -> NSPasteboard.PasteboardType? {
        switch (outputFormat, clipboardFormat) {
        case (.png, .png):
            return .png
        case (.jpeg, .jpeg):
            return ImageUtilities.jpegPasteboardType
        default:
            return nil
        }
    }

    /// Encodes a `CGImage` into clipboard-ready bytes off the main actor.
    public static func prepareImagePayload(
        from image: CGImage,
        format: ScreenshotClipboardFormat,
        jpegQuality: Double = 0.85,
        pixelScale: CGFloat = 1
    ) -> PreparedClipboardPayload? {
        let data: Data? = switch format {
        case .png:
            ImageUtilities.pngData(from: image, pixelScale: pixelScale)
        case .jpeg:
            ImageUtilities.jpegData(from: image, quality: jpegQuality, pixelScale: pixelScale)
        case .tiff:
            ImageUtilities.tiffData(from: image, pixelScale: pixelScale)
        }
        guard let data else { return nil }
        return PreparedClipboardPayload(data: data, pasteboardType: pasteboardType(for: format))
    }

    /// Prepares clipboard-ready image bytes from a file on disk off the main actor.
    ///
    /// When the file container matches the requested clipboard format and has
    /// upright (`.up`) EXIF orientation, returns the original bytes directly
    /// without decoding pixels. Otherwise decodes via `ImageFileReader`
    /// (applying EXIF orientation) and transcodes to `format`.
    public static func prepareImagePayload(
        fromFileURL sourceURL: URL,
        format: ScreenshotClipboardFormat,
        jpegQuality: Double = 0.85
    ) -> PreparedClipboardPayload? {
        guard sourceURL.isFileURL else { return nil }

        let targetPasteboardType = pasteboardType(for: format)
        let targetUTType = utType(for: format)

        if let extType = UTType(filenameExtension: sourceURL.pathExtension.lowercased()),
           extType.conforms(to: targetUTType),
           let rawData = try? Data(contentsOf: sourceURL),
           let metadata = ImageFileReader.containerMetadata(for: rawData),
           metadata.orientation == .up,
           metadata.type.conforms(to: targetUTType) {
            return PreparedClipboardPayload(data: rawData, pasteboardType: targetPasteboardType)
        }

        guard let image = ImageFileReader.image(at: sourceURL) else { return nil }
        return prepareImagePayload(from: image, format: format, jpegQuality: jpegQuality)
    }

    @MainActor
    @discardableResult
    public static func writePreparedPayload(
        _ payload: PreparedClipboardPayload,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        writePreparedPayloadUnisolated(payload, to: pasteboard)
    }

    @MainActor
    @discardableResult
    public static func writeFilePath(
        _ fileURL: URL,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard fileURL.isFileURL,
              FileManager.default.isReadableFile(atPath: fileURL.path) else {
            return false
        }
        pasteboard.clearContents()
        return pasteboard.setString(fileURL.path, forType: .string)
    }

    @discardableResult
    static func writePreparedPayloadUnisolated(
        _ payload: PreparedClipboardPayload,
        to pasteboard: NSPasteboard
    ) -> Bool {
        let item = NSPasteboardItem()
        guard item.setData(payload.data, forType: payload.pasteboardType) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    @discardableResult
    public static func copy(
        _ image: CGImage,
        content: ScreenshotClipboardContent,
        imageFormat: ScreenshotClipboardFormat,
        pixelScale: CGFloat = 1,
        pasteboard: NSPasteboard = .general,
        fileURLProvider: () throws -> URL
    ) -> Bool {
        switch content {
        case .image:
            return ImageUtilities.copyToPasteboard(
                image,
                format: imageFormat,
                pixelScale: pixelScale,
                pasteboard: pasteboard
            )
        case .filePath:
            guard let fileURL = try? fileURLProvider(),
                  fileURL.isFileURL,
                  FileManager.default.isReadableFile(atPath: fileURL.path) else {
                return false
            }
            pasteboard.clearContents()
            return pasteboard.setString(fileURL.path, forType: .string)
        }
    }
}
