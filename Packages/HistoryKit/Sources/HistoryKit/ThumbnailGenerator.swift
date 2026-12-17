// Packages/HistoryKit/Sources/HistoryKit/ThumbnailGenerator.swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Generates JPEG thumbnails from full-resolution CGImages.
public enum ThumbnailGenerator {
    /// Maximum thumbnail width in pixels (2× for Retina).
    private static let maxThumbnailWidth = 640
    /// Maximum thumbnail height in pixels so tall scrolling captures stay bounded.
    private static let maxThumbnailHeight = 1280

    /// Generate a JPEG thumbnail from a full-resolution image.
    /// Small images are never upscaled, and tall images are aspect-fit capped.
    /// Returns nil if the image cannot be resized or encoded.
    public static func generateThumbnail(from image: CGImage, quality: Double = 0.7) -> Data? {
        guard image.width > 0, image.height > 0 else { return nil }

        let widthScale = Double(maxThumbnailWidth) / Double(image.width)
        let heightScale = Double(maxThumbnailHeight) / Double(image.height)
        let scale = min(widthScale, heightScale, 1.0)

        let thumbWidth = max(1, Int((Double(image.width) * scale).rounded()))
        let thumbHeight = max(1, Int((Double(image.height) * scale).rounded()))

        let thumbImage: CGImage
        if scale < 1.0 {
            guard let context = CGContext(
                data: nil,
                width: thumbWidth,
                height: thumbHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return nil }

            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: thumbWidth, height: thumbHeight))
            guard let resized = context.makeImage() else { return nil }
            thumbImage = resized
        } else {
            thumbImage = image
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }

        let properties = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, thumbImage, properties)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
