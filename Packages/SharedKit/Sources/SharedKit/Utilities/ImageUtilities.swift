// Packages/SharedKit/Sources/SharedKit/Utilities/ImageUtilities.swift
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public enum ImageUtilities {
    static let jpegPasteboardType = NSPasteboard.PasteboardType("public.jpeg")

    public static func cgImage(from nsImage: NSImage) -> CGImage? {
        nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    public static func pngData(from cgImage: CGImage, pixelScale: CGFloat = 1) -> Data? {
        let properties = ImagePixelScale.dpiProperties(for: pixelScale)
        return encodeImageIO(
            cgImage,
            type: .png,
            properties: properties.isEmpty ? nil : properties as CFDictionary
        )
    }

    public static func tiffData(from cgImage: CGImage, pixelScale: CGFloat = 1) -> Data? {
        let properties = ImagePixelScale.dpiProperties(for: pixelScale)
        return encodeImageIO(
            cgImage,
            type: .tiff,
            properties: properties.isEmpty ? nil : properties as CFDictionary
        )
    }

    /// Copies an explicitly encoded image to the pasteboard.
    ///
    /// Writing an `NSImage` directly lets AppKit choose TIFF. Encoding first
    /// keeps the pasteboard type aligned with the user's clipboard preference.
    @discardableResult
    public static func copyToPasteboard(
        _ cgImage: CGImage,
        format: ScreenshotClipboardFormat,
        jpegQuality: Double = 0.85,
        pixelScale: CGFloat = 1,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let payload = ScreenshotClipboard.prepareImagePayload(
            from: cgImage,
            format: format,
            jpegQuality: jpegQuality,
            pixelScale: pixelScale
        ) else {
            return false
        }
        return ScreenshotClipboard.writePreparedPayloadUnisolated(payload, to: pasteboard)
    }

    public static func jpegData(from cgImage: CGImage, quality: Double = 0.85, pixelScale: CGFloat = 1) -> Data? {
        var properties = ImagePixelScale.dpiProperties(for: pixelScale)
        properties[kCGImageDestinationLossyCompressionQuality] = quality
        return encodeImageIO(
            cgImage,
            type: .jpeg,
            properties: properties as CFDictionary
        )
    }

    static func encodeImageIO(
        _ cgImage: CGImage,
        type: UTType,
        properties: CFDictionary? = nil
    ) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, type.identifier as CFString, 1, nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, properties)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private static let fallbackDeviceRGB = CGColorSpaceCreateDeviceRGB()

    public static func scaled(
        _ cgImage: CGImage,
        maxWidth: Int,
        maxHeight: Int,
        interpolationQuality: CGInterpolationQuality = .high
    ) -> CGImage? {
        guard maxWidth > 0, maxHeight > 0 else { return nil }
        let widthRatio = Double(maxWidth) / Double(cgImage.width)
        let heightRatio = Double(maxHeight) / Double(cgImage.height)
        let scale = min(widthRatio, heightRatio, 1.0)
        guard scale < 1 else { return cgImage }

        let newWidth = max(1, Int(Double(cgImage.width) * scale))
        let newHeight = max(1, Int(Double(cgImage.height) * scale))

        guard let context = CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: cgImage.bitsPerComponent,
            bytesPerRow: 0,
            space: cgImage.colorSpace ?? fallbackDeviceRGB,
            bitmapInfo: cgImage.bitmapInfo.rawValue
        ) else { return nil }

        context.setBlendMode(.copy)
        context.interpolationQuality = interpolationQuality
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        return context.makeImage()
    }

    public static func resized(_ cgImage: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cgImage.colorSpace ?? fallbackDeviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.setBlendMode(.copy)
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
