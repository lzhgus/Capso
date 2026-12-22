// Packages/SharedKit/Sources/SharedKit/Utilities/ImageFileReader.swift
import CoreGraphics
import Foundation
import ImageIO
import os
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

    private static let fastSupportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif",
    ]
    private static let extensionSupportCache = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
    private static let packedExtensionCache = OSAllocatedUnfairLock<[UInt64: Bool]>(initialState: [:])
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Packs up to 8 lowercased ASCII extension bytes from a file URL into a `UInt64`
    /// without allocating any `String` or invoking `CFURLCopyPathExtension`.
    /// Returns `0` for no extension, or `nil` when fallback to `url.pathExtension` is required.
    @inline(__always)
    static func packedASCIIExtension(of url: URL) -> UInt64? {
        url.withUnsafeFileSystemRepresentation { ptr -> UInt64? in
            guard let ptr else { return nil }
            let len = strlen(ptr)
            guard len > 0 else { return 0 }
            // Strip any trailing '/' on directory URLs.
            var end = len
            while end > 0 && ptr[end - 1] == 0x2F { end -= 1 }
            guard end > 0 else { return 0 }

            var dot = -1
            var i = end - 1
            while i >= 0 {
                let c = UInt8(bitPattern: ptr[i])
                if c == 0x2F { break } // '/'
                if c == 0x2E { // '.'
                    dot = i
                    break
                }
                i -= 1
            }
            // No dot, or leading hidden-file dot like "/.gitignore"
            guard dot > 0 && ptr[dot - 1] != 0x2F else { return 0 }
            let extLen = end - (dot + 1)
            guard extLen > 0 else { return 0 }
            guard extLen <= 8 else { return nil }

            var packed: UInt64 = 0
            for j in 0..<extLen {
                let raw = UInt8(bitPattern: ptr[dot + 1 + j])
                guard raw < 0x80 else { return nil } // non-ASCII -> fallback
                let lower = (raw >= 0x41 && raw <= 0x5A) ? (raw &+ 32) : raw
                packed |= UInt64(lower) << (UInt64(j) &* 8)
            }
            return packed
        }
    }

    @inline(__always)
    static func packStaticASCII(_ s: StaticString) -> UInt64 {
        var packed: UInt64 = 0
        let ptr = s.utf8Start
        for j in 0..<s.utf8CodeUnitCount {
            packed |= UInt64(ptr[j]) << (UInt64(j) &* 8)
        }
        return packed
    }

    private static let packedPNG = packStaticASCII("png")
    private static let packedJPG = packStaticASCII("jpg")
    private static let packedJPEG = packStaticASCII("jpeg")
    private static let packedHEIC = packStaticASCII("heic")
    private static let packedHEIF = packStaticASCII("heif")
    private static let packedTIF = packStaticASCII("tif")
    private static let packedTIFF = packStaticASCII("tiff")
    private static let packedGIF = packStaticASCII("gif")

    @inline(__always)
    static func isFastSupportedImagePacked(_ packed: UInt64) -> Bool {
        switch packed {
        case packedPNG, packedJPG, packedJPEG, packedHEIC, packedHEIF, packedTIF, packedTIFF, packedGIF:
            return true
        default:
            return false
        }
    }

    static func isSupportedPacked(_ packed: UInt64, fallbackURL url: URL) -> Bool {
        if packed == 0 { return false }
        if isFastSupportedImagePacked(packed) { return true }
        if let cached = packedExtensionCache.withLock({ $0[packed] }) {
            return cached
        }
        let ext = url.pathExtension.lowercased()
        let supported = isSupportedExtension(ext)
        packedExtensionCache.withLock { cache in
            if cache.count < 512 {
                cache[packed] = supported
            }
        }
        return supported
    }

    public static func isSupported(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if let packed = packedASCIIExtension(of: url) {
            return isSupportedPacked(packed, fallbackURL: url)
        }
        let rawExt = url.pathExtension
        guard !rawExt.isEmpty else { return false }
        return isSupportedExtension(rawExt.lowercased())
    }

    static func isSupportedExtension(_ lowercasedExt: String) -> Bool {
        if fastSupportedExtensions.contains(lowercasedExt) {
            return true
        }
        if let cached = extensionSupportCache.withLock({ $0[lowercasedExt] }) {
            return cached
        }
        let supported: Bool
        if let type = UTType(filenameExtension: lowercasedExt) {
            supported = supportedContentTypes.contains { type.conforms(to: $0) }
        } else {
            supported = false
        }
        extensionSupportCache.withLock { cache in
            if cache.count < 512 {
                cache[lowercasedExt] = supported
            }
        }
        return supported
    }

    /// Thread-safe full-resolution image decoding via ImageIO.
    /// Applies EXIF orientation when present so callers always receive an upright `CGImage`.
    public static func image(at url: URL) -> CGImage? {
        guard url.isFileURL else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return nil
        }

        let orientation = orientation(from: source)
        let decodeOptions: CFDictionary
        if orientation == .up {
            decodeOptions = [
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary
        } else {
            // Skip caching intermediate un-oriented raster since we immediately redraw it upright.
            decodeOptions = [
                kCGImageSourceShouldCache: false,
            ] as CFDictionary
        }
        guard let rawImage = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions),
              rawImage.width > 0,
              rawImage.height > 0 else {
            return nil
        }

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
            colorSpace = sRGBColorSpace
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

        context.setBlendMode(.copy)
        context.concatenate(transform)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }
}
