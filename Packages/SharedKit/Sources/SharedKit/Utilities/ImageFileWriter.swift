// Packages/SharedKit/Sources/SharedKit/Utilities/ImageFileWriter.swift
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Encodes a rendered CGImage back into the byte format of an existing file,
/// so overwriting an opened image preserves its original format.
public enum ImageFileWriter {
    /// - Parameter pixelScale: Pixels per point to record as DPI. When nil,
    ///   keeps the DPI the file at `url` already declares.
    public static func data(
        from cgImage: CGImage,
        matchingFormatOf url: URL,
        quality: Double = 0.85,
        pixelScale: CGFloat? = nil
    ) -> Data? {
        let pathExtension = url.pathExtension.lowercased()
        let scale = pixelScale ?? ImagePixelScale.ofImageFile(at: url)

        if let format = FileFormat(pathExtension: pathExtension),
           let outputFormat = ScreenshotOutputFormat(format) {
            return ImageEncoders.default.encode(cgImage, format: outputFormat, quality: quality, pixelScale: scale)
        }

        guard let type = UTType(filenameExtension: pathExtension) else {
            return ImageUtilities.pngData(from: cgImage, pixelScale: scale)
        }
        if type.conforms(to: .tiff) {
            return ImageUtilities.tiffData(from: cgImage, pixelScale: scale)
        }
        if type.conforms(to: .gif) {
            return NSBitmapImageRep(cgImage: cgImage).representation(using: .gif, properties: [:])
        }
        return ImageUtilities.pngData(from: cgImage, pixelScale: scale)
    }
}
