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
    private static let fallbackBGRABitmapInfo =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private static func makeScalingContext(
        for cgImage: CGImage,
        width: Int,
        height: Int
    ) -> CGContext? {
        let colorSpace = cgImage.colorSpace ?? fallbackDeviceRGB
        if let exact = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: cgImage.bitsPerComponent,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: cgImage.bitmapInfo.rawValue
        ) {
            return exact
        }
        // Preserve Display P3 / sRGB color spaces when the source pixel layout
        // isn't directly writable as a CGContext target (e.g. non-premultiplied
        // `.last` PNGs or 24-bit opaque `.none` JPEGs).
        if let preservedSpace = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: fallbackBGRABitmapInfo
        ) {
            return preservedSpace
        }
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallbackDeviceRGB,
            bitmapInfo: fallbackBGRABitmapInfo
        )
    }

    private static func drawScaled(
        _ cgImage: CGImage,
        width: Int,
        height: Int,
        interpolationQuality: CGInterpolationQuality
    ) -> CGImage? {
        guard let context = makeScalingContext(for: cgImage, width: width, height: height) else {
            return nil
        }
        context.setBlendMode(.copy)
        context.interpolationQuality = interpolationQuality
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    public static func scaled(
        _ cgImage: CGImage,
        maxWidth: Int,
        maxHeight: Int,
        interpolationQuality: CGInterpolationQuality = .high
    ) -> CGImage? {
        guard maxWidth > 0, maxHeight > 0 else { return nil }
        let srcWidth = cgImage.width
        let srcHeight = cgImage.height
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let widthRatio = Double(maxWidth) / Double(srcWidth)
        let heightRatio = Double(maxHeight) / Double(srcHeight)
        let scale = min(widthRatio, heightRatio, 1.0)
        guard scale < 1 else { return cgImage }

        let newWidth = max(1, Int(Double(srcWidth) * scale))
        let newHeight = max(1, Int(Double(srcHeight) * scale))

        // For large high/medium-quality reductions (>3.5x), perform a 2-stage
        // downsample: stage 1 uses strided `.low` decimation to 2x target
        // dimensions (avoiding a wide Lanczos tap footprint across millions of
        // source pixels), and stage 2 resamples the small intermediate to the
        // exact target size at the requested quality.
        if (interpolationQuality == .high || interpolationQuality == .medium),
           (1.0 / scale) > 3.5 {
            let midWidth = min(srcWidth, newWidth * 2)
            let midHeight = min(srcHeight, newHeight * 2)
            if (midWidth < srcWidth || midHeight < srcHeight),
               let intermediate = drawScaled(
                   cgImage,
                   width: midWidth,
                   height: midHeight,
                   interpolationQuality: .low
               ),
               let refined = drawScaled(
                   intermediate,
                   width: newWidth,
                   height: newHeight,
                   interpolationQuality: interpolationQuality
               ) {
                return refined
            }
        }

        return drawScaled(
            cgImage,
            width: newWidth,
            height: newHeight,
            interpolationQuality: interpolationQuality
        )
    }

    /// Decodes a file-backed image directly into an upright bounded thumbnail
    /// via `CGImageSourceCreateThumbnailAtIndex`, avoiding full-resolution
    /// bitmap decoding when only a thumbnail is needed.
    public static func thumbnail(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard url.isFileURL, maxPixelSize > 0 else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return nil
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            thumbnailOptions as CFDictionary
        ),
        image.width > 0,
        image.height > 0 else {
            return nil
        }
        return image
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
