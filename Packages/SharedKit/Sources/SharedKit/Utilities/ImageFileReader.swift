// Packages/SharedKit/Sources/SharedKit/Utilities/ImageFileReader.swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ImageFileReader {
    public static let supportedContentTypes: [UTType] = {
        var types: [UTType] = [.png, .jpeg, .heic]
        if let heif = UTType(filenameExtension: "heif") {
            types.append(heif)
        }
        types.append(contentsOf: [.tiff, .gif])
        return types
    }()

    public static func isSupported(_ url: URL) -> Bool {
        guard url.isFileURL,
              let type = UTType(filenameExtension: url.pathExtension.lowercased()) else {
            return false
        }
        return supportedContentTypes.contains { type.conforms(to: $0) }
    }

    /// Thread-safe full-resolution image decoding via ImageIO.
    /// Applies EXIF orientation when present so callers always receive an upright `CGImage`.
    public static func image(at url: URL) -> CGImage? {
        guard url.isFileURL else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return nil
        }

        let decodeOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let rawImage = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary),
              rawImage.width > 0,
              rawImage.height > 0 else {
            return nil
        }

        let orientation = orientation(from: source)
        guard orientation != .up else {
            return rawImage
        }
        return applyingOrientation(orientation, to: rawImage) ?? rawImage
    }

    /// Inspects image container type and EXIF orientation from encoded bytes without decoding pixels.
    public static func containerMetadata(
        for data: Data
    ) -> (type: UTType, orientation: CGImagePropertyOrientation)? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let typeIdentifier = CGImageSourceGetType(source) as String?,
              let type = UTType(typeIdentifier) else {
            return nil
        }
        return (type, orientation(from: source))
    }

    private static func orientation(from source: CGImageSource) -> CGImagePropertyOrientation {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return .up
        }
        if let rawNumber = properties[kCGImagePropertyOrientation] as? NSNumber,
           let orientation = CGImagePropertyOrientation(rawValue: rawNumber.uint32Value) {
            return orientation
        }
        if let tiffProperties = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let rawNumber = tiffProperties[kCGImagePropertyTIFFOrientation] as? NSNumber,
           let orientation = CGImagePropertyOrientation(rawValue: rawNumber.uint32Value) {
            return orientation
        }
        return .up
    }

    private static func applyingOrientation(
        _ orientation: CGImagePropertyOrientation,
        to image: CGImage
    ) -> CGImage? {
        let width = image.width
        let height = image.height
        let w = CGFloat(width)
        let h = CGFloat(height)

        let outputWidth: Int
        let outputHeight: Int
        let transform: CGAffineTransform

        switch orientation {
        case .up:
            return image
        case .upMirrored:
            outputWidth = width
            outputHeight = height
            transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case .down:
            outputWidth = width
            outputHeight = height
            transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case .downMirrored:
            outputWidth = width
            outputHeight = height
            transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case .leftMirrored:
            outputWidth = height
            outputHeight = width
            transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case .right:
            outputWidth = height
            outputHeight = width
            transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case .rightMirrored:
            outputWidth = height
            outputHeight = width
            transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .left:
            outputWidth = height
            outputHeight = width
            transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        }

        let colorSpace: CGColorSpace
        if let imageSpace = image.colorSpace, imageSpace.model == .rgb {
            colorSpace = imageSpace
        } else {
            colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }

        guard let context = CGContext(
            data: nil,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        context.concatenate(transform)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }
}
