import CoreGraphics
import CoreVideo
import Foundation
import os

public enum MagnifierColorFormat: String, Codable, CaseIterable, Sendable {
    case hex
    case rgb

    public var toggled: MagnifierColorFormat {
        self == .hex ? .rgb : .hex
    }
}

/// One sRGB pixel, with 0...255 components.
public struct MagnifierPixelSample: Equatable, Sendable {
    public let r: Int
    public let g: Int
    public let b: Int

    private static let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)
    private static let sRGBLinearLUT: [Double] = (0..<256).map { component in
        let value = Double(component) / 255.0
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    public init(r: Int, g: Int, b: Int) {
        self.r = min(max(r, 0), 255)
        self.g = min(max(g, 0), 255)
        self.b = min(max(b, 0), 255)
    }

    public func formatted(as format: MagnifierColorFormat) -> String {
        switch format {
        case .hex:
            let digits = Self.hexDigits
            var utf8: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
                0x23, // '#'
                digits[(r >> 4) & 0xF], digits[r & 0xF],
                digits[(g >> 4) & 0xF], digits[g & 0xF],
                digits[(b >> 4) & 0xF], digits[b & 0xF]
            )
            return withUnsafeBytes(of: &utf8) { buf in
                String(decoding: buf, as: UTF8.self)
            }
        case .rgb:
            return "rgb(\(r), \(g), \(b))"
        }
    }

    /// WCAG relative luminance, 0 (black) to 1 (white).
    public var relativeLuminance: Double {
        let lut = Self.sRGBLinearLUT
        return 0.2126 * lut[r] + 0.7152 * lut[g] + 0.0722 * lut[b]
    }

    /// Whether white contrasts with this color better than black does.
    public var isDark: Bool {
        relativeLuminance < 0.179
    }
}

public enum CaptureMagnifier {
    /// Odd, so one cell is exactly in the middle.
    public static let defaultGridSize = 13

    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Reusable 1×1 sRGB context + 4-byte pixel buffer to avoid allocating a
    /// `CGColorSpace` and `CGContext` on every `mouseMoved` event (60–120 Hz).
    private final class SinglePixelSampler: @unchecked Sendable {
        let pixel: UnsafeMutablePointer<UInt8>
        let context: CGContext

        init?() {
            let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: 4)
            ptr.initialize(repeating: 0, count: 4)
            guard let ctx = CGContext(
                data: ptr,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CaptureMagnifier.sRGBColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                ptr.deallocate()
                return nil
            }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            self.pixel = ptr
            self.context = ctx
        }

        deinit {
            pixel.deallocate()
        }
    }

    private static let samplerLock = OSAllocatedUnfairLock<SinglePixelSampler?>(
        initialState: SinglePixelSampler()
    )

    /// The top-left-origin image pixel under a bottom-left-origin view point.
    /// Points outside the view resolve to the nearest edge pixel.
    public static func pixelCoordinate(
        viewPoint: CGPoint,
        viewBounds: CGRect,
        imageSize: CGSize
    ) -> (x: Int, y: Int)? {
        guard viewBounds.width > 0, viewBounds.height > 0,
              imageSize.width >= 1, imageSize.height >= 1,
              viewPoint.x.isFinite, viewPoint.y.isFinite else { return nil }

        let x = (viewPoint.x - viewBounds.minX) * imageSize.width / viewBounds.width
        let y = (viewBounds.maxY - viewPoint.y) * imageSize.height / viewBounds.height
        return (
            x: Int(min(max(x, 0), imageSize.width - 1)),
            y: Int(min(max(y, 0), imageSize.height - 1))
        )
    }

    /// Reads one pixel as sRGB without copying the rest of the image.
    public static func samplePixel(in image: CGImage, x: Int, y: Int) -> MagnifierPixelSample? {
        guard x >= 0, y >= 0, x < image.width, y < image.height,
              let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            return nil
        }

        let rgba: (UInt8, UInt8, UInt8, UInt8)? = samplerLock.withLock { sampler in
            guard let sampler else { return nil }
            sampler.context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let b = sampler.pixel
            return (b[0], b[1], b[2], b[3])
        }
        guard let (rByte, gByte, bByte, aByte) = rgba else { return nil }

        let alpha = Int(aByte)
        if alpha == 255 {
            return MagnifierPixelSample(r: Int(rByte), g: Int(gByte), b: Int(bByte))
        }
        if alpha == 0 {
            return MagnifierPixelSample(r: 0, g: 0, b: 0)
        }
        let half = alpha >> 1
        return MagnifierPixelSample(
            r: (Int(rByte) * 255 + half) / alpha,
            g: (Int(gByte) * 255 + half) / alpha,
            b: (Int(bByte) * 255 + half) / alpha
        )
    }

    /// The image pixels covered by a grid centered on a pixel. Smaller than the
    /// grid near an image edge; `cropOffset` then says which cell it starts at.
    public static func cropRegion(
        centerX: Int,
        centerY: Int,
        gridSize: Int = defaultGridSize,
        imageSize: CGSize
    ) -> CGRect {
        let grid = CGRect(
            x: centerX - gridSize / 2,
            y: centerY - gridSize / 2,
            width: gridSize,
            height: gridSize
        )
        let region = grid.intersection(CGRect(origin: .zero, size: imageSize))
        return region.isNull ? .zero : region
    }

    /// Grid cells, from the grid's top-left, to skip before drawing `region`
    /// so that the center pixel stays in the center cell.
    public static func cropOffset(
        of region: CGRect,
        centerX: Int,
        centerY: Int,
        gridSize: Int = defaultGridSize
    ) -> CGPoint {
        CGPoint(
            x: region.minX - CGFloat(centerX - gridSize / 2),
            y: region.minY - CGFloat(centerY - gridSize / 2)
        )
    }

    /// Places the loupe on the preferred sides of the cursor (bottom-left
    /// origin; below and to the right by default), flipping each axis that
    /// would leave `bounds`.
    public static func loupeFrame(
        around cursorPoint: CGPoint,
        in bounds: CGRect,
        size: CGSize,
        offset: CGPoint,
        margin: CGFloat,
        preferLeft: Bool = false,
        preferAbove: Bool = false
    ) -> CGRect {
        let safeBounds = CGRect(
            x: bounds.minX + margin,
            y: bounds.minY + margin,
            width: max(0, bounds.width - margin * 2),
            height: max(0, bounds.height - margin * 2)
        )
        let left = cursorPoint.x - offset.x - size.width
        let right = cursorPoint.x + offset.x
        let x = preferLeft
            ? (left >= safeBounds.minX ? left : right)
            : (right + size.width <= safeBounds.maxX ? right : left)

        let below = cursorPoint.y - offset.y - size.height
        let above = cursorPoint.y + offset.y
        let y = preferAbove
            ? (above + size.height <= safeBounds.maxY ? above : below)
            : (below >= safeBounds.minY ? below : above)
        return CGRect(
            x: max(min(x, safeBounds.maxX - size.width), safeBounds.minX),
            y: max(min(y, safeBounds.maxY - size.height), safeBounds.minY),
            width: size.width,
            height: size.height
        )
    }
}

/// Session-scoped zero-copy pixel sampler for magnifier/eyedropper sessions.
///
/// Constructed once per frozen `CGImage` or live `CVPixelBuffer`, eliminating per-hover
/// `CGImage.cropping(to:)` and `CGContext.draw` overhead for sRGB and Display P3 images
/// while preserving exact sRGB color conversion and unpremultiplication.
public final class CaptureMagnifierSampler: @unchecked Sendable {
    private enum PixelLayout {
        case rgba(premultiplied: Bool)
        case bgra(premultiplied: Bool)
        case argb(premultiplied: Bool)
        case abgr(premultiplied: Bool)
        case rgbx
        case bgrx
        case xrgb
        case xbgr
    }

    private enum ColorTransform {
        case sRGB
        case displayP3ToSRGB
    }

    private enum Backing {
        case directCFData(
            data: CFData,
            ptr: UnsafePointer<UInt8>,
            bytesPerRow: Int,
            layout: PixelLayout,
            transform: ColorTransform
        )
        case directPixelBuffer(
            buffer: CVPixelBuffer,
            transform: ColorTransform
        )
        case pixelBufferFallback(
            buffer: CVPixelBuffer,
            colorSpace: CGColorSpace
        )
        case cgImageFallback(image: CGImage)
    }

    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Precomputed 8-bit sRGB/Display P3 EOTF -> linear [0, 1] table.
    private static let linearDecodeLUT: [Float] = (0..<256).map { c in
        let v = Float(c) / 255.0
        return v <= 0.04045 ? (v / 12.92) : powf((v + 0.055) / 1.055, 2.4)
    }

    /// Precomputed 4096-entry linear [0, 1] -> 8-bit sRGB OETF table (max error < 0.05 LSB).
    private static let sRGBEncodeLUTCount = 4096
    private static let sRGBEncodeLUT: [UInt8] = (0...sRGBEncodeLUTCount).map { i in
        let v = Float(i) / Float(sRGBEncodeLUTCount)
        let encoded = v <= 0.0031308 ? (v * 12.92) : (1.055 * powf(v, 1.0 / 2.4) - 0.055)
        let scaled = Int((encoded * 255.0).rounded())
        return UInt8(min(max(scaled, 0), 255))
    }

    private final class FallbackContext: @unchecked Sendable {
        let pixel: UnsafeMutablePointer<UInt8>
        let context: CGContext

        init?() {
            let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: 4)
            ptr.initialize(repeating: 0, count: 4)
            guard let ctx = CGContext(
                data: ptr,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CaptureMagnifierSampler.sRGBColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                ptr.deallocate()
                return nil
            }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            self.pixel = ptr
            self.context = ctx
        }

        deinit {
            pixel.deallocate()
        }
    }

    public let width: Int
    public let height: Int

    private let backing: Backing
    private let fallbackLock = OSAllocatedUnfairLock<FallbackContext?>(initialState: nil)

    /// Creates a session-scoped zero-copy sampler for `image`.
    public init(image: CGImage) {
        self.width = image.width
        self.height = image.height

        if let layout = Self.directLayout(for: image),
           let transform = Self.colorTransform(for: image.colorSpace),
           let data = image.dataProvider?.data,
           !image.bytesPerRow.multipliedReportingOverflow(by: image.height).overflow,
           CFDataGetLength(data) >= image.bytesPerRow * image.height,
           let ptr = CFDataGetBytePtr(data) {
            self.backing = .directCFData(
                data: data,
                ptr: ptr,
                bytesPerRow: image.bytesPerRow,
                layout: layout,
                transform: transform
            )
        } else {
            self.backing = .cgImageFallback(image: image)
        }
    }

    /// Creates a session-scoped zero-copy sampler directly over a 32BGRA `CVPixelBuffer`.
    public init?(pixelBuffer: CVPixelBuffer, colorSpace: CGColorSpace? = nil) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return nil
        }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0 else { return nil }

        let resolvedSpace: CGColorSpace
        if let colorSpace {
            resolvedSpace = colorSpace
        } else if let attachment = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferCGColorSpaceKey, nil),
                  CFGetTypeID(attachment) == CGColorSpace.typeID {
            resolvedSpace = (attachment as! CGColorSpace)
        } else {
            resolvedSpace = Self.sRGBColorSpace
        }

        self.width = w
        self.height = h
        if let transform = Self.colorTransform(for: resolvedSpace) {
            self.backing = .directPixelBuffer(buffer: pixelBuffer, transform: transform)
        } else {
            self.backing = .pixelBufferFallback(buffer: pixelBuffer, colorSpace: resolvedSpace)
        }
    }

    /// Reads one pixel at top-left coordinate `(x, y)` as sRGB without copying the image.
    @inline(__always)
    public func samplePixel(x: Int, y: Int) -> MagnifierPixelSample? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }

        switch backing {
        case .directCFData(_, let ptr, let bpr, let layout, let transform):
            return Self.readPixel(
                ptr: ptr,
                offset: y * bpr + x * 4,
                layout: layout,
                transform: transform
            )
        case .directPixelBuffer(let buffer, let transform):
            guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
                return nil
            }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            let bpr = CVPixelBufferGetBytesPerRow(buffer)
            return Self.readPixel(
                ptr: base,
                offset: y * bpr + x * 4,
                layout: .bgra(premultiplied: true),
                transform: transform
            )
        case .pixelBufferFallback(let buffer, let colorSpace):
            return samplePixelBufferViaFallback(buffer: buffer, colorSpace: colorSpace, x: x, y: y)
        case .cgImageFallback(let image):
            return sampleViaFallback(image: image, x: x, y: y)
        }
    }

    /// Alias for `samplePixel(x:y:)`.
    @inline(__always)
    public func sample(x: Int, y: Int) -> MagnifierPixelSample? {
        samplePixel(x: x, y: y)
    }

    private func samplePixelBufferViaFallback(
        buffer: CVPixelBuffer,
        colorSpace: CGColorSpace,
        x: Int,
        y: Int
    ) -> MagnifierPixelSample? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        let pixelBytes: [UInt8]?
        if let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
            let bpr = CVPixelBufferGetBytesPerRow(buffer)
            let offset = y * bpr + x * 4
            pixelBytes = [base[offset], base[offset + 1], base[offset + 2], base[offset + 3]]
        } else {
            pixelBytes = nil
        }
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)

        guard let bytes = pixelBytes,
              let cfData = CFDataCreate(nil, bytes, 4),
              let provider = CGDataProvider(data: cfData) else {
            return nil
        }
        let effectiveSpace = colorSpace.numberOfComponents == 3 ? colorSpace : Self.sRGBColorSpace
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        guard let pixelImage = CGImage(
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 4,
            space: effectiveSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else {
            return nil
        }
        return drawSinglePixelThroughFallback(pixelImage)
    }

    private func sampleViaFallback(image: CGImage, x: Int, y: Int) -> MagnifierPixelSample? {
        guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            return nil
        }
        return drawSinglePixelThroughFallback(pixel)
    }

    private func drawSinglePixelThroughFallback(_ pixel: CGImage) -> MagnifierPixelSample? {
        let rgba: (UInt8, UInt8, UInt8, UInt8)? = fallbackLock.withLock { ctx in
            if ctx == nil {
                ctx = FallbackContext()
            }
            guard let sampler = ctx else { return nil }
            sampler.context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let b = sampler.pixel
            return (b[0], b[1], b[2], b[3])
        }
        guard let (rByte, gByte, bByte, aByte) = rgba else { return nil }
        return Self.unpremultiply(r: Int(rByte), g: Int(gByte), b: Int(bByte), alpha: Int(aByte))
    }

    @inline(__always)
    private static func readPixel(
        ptr: UnsafePointer<UInt8>,
        offset: Int,
        layout: PixelLayout,
        transform: ColorTransform
    ) -> MagnifierPixelSample {
        let c0 = Int(ptr[offset])
        let c1 = Int(ptr[offset + 1])
        let c2 = Int(ptr[offset + 2])
        let c3 = Int(ptr[offset + 3])

        let sample: MagnifierPixelSample
        switch layout {
        case .rgba(let premul):
            sample = premul
                ? unpremultiply(r: c0, g: c1, b: c2, alpha: c3)
                : (c3 == 0 ? MagnifierPixelSample(r: 0, g: 0, b: 0) : MagnifierPixelSample(r: c0, g: c1, b: c2))
        case .bgra(let premul):
            sample = premul
                ? unpremultiply(r: c2, g: c1, b: c0, alpha: c3)
                : (c3 == 0 ? MagnifierPixelSample(r: 0, g: 0, b: 0) : MagnifierPixelSample(r: c2, g: c1, b: c0))
        case .argb(let premul):
            sample = premul
                ? unpremultiply(r: c1, g: c2, b: c3, alpha: c0)
                : (c0 == 0 ? MagnifierPixelSample(r: 0, g: 0, b: 0) : MagnifierPixelSample(r: c1, g: c2, b: c3))
        case .abgr(let premul):
            sample = premul
                ? unpremultiply(r: c3, g: c2, b: c1, alpha: c0)
                : (c0 == 0 ? MagnifierPixelSample(r: 0, g: 0, b: 0) : MagnifierPixelSample(r: c3, g: c2, b: c1))
        case .rgbx:
            sample = MagnifierPixelSample(r: c0, g: c1, b: c2)
        case .bgrx:
            sample = MagnifierPixelSample(r: c2, g: c1, b: c0)
        case .xrgb:
            sample = MagnifierPixelSample(r: c1, g: c2, b: c3)
        case .xbgr:
            sample = MagnifierPixelSample(r: c3, g: c2, b: c1)
        }

        switch transform {
        case .sRGB:
            return sample
        case .displayP3ToSRGB:
            return convertDisplayP3ToSRGB(sample)
        }
    }

    @inline(__always)
    private static func unpremultiply(r: Int, g: Int, b: Int, alpha: Int) -> MagnifierPixelSample {
        if alpha >= 255 {
            return MagnifierPixelSample(r: min(255, max(0, r)), g: min(255, max(0, g)), b: min(255, max(0, b)))
        }
        if alpha <= 0 {
            return MagnifierPixelSample(r: 0, g: 0, b: 0)
        }
        let half = alpha >> 1
        return MagnifierPixelSample(
            r: min(255, max(0, (r * 255 + half) / alpha)),
            g: min(255, max(0, (g * 255 + half) / alpha)),
            b: min(255, max(0, (b * 255 + half) / alpha))
        )
    }

    @inline(__always)
    private static func convertDisplayP3ToSRGB(_ p3: MagnifierPixelSample) -> MagnifierPixelSample {
        let decode = linearDecodeLUT
        let encode = sRGBEncodeLUT
        let lr = decode[p3.r]
        let lg = decode[p3.g]
        let lb = decode[p3.b]

        // Exact D65 linear Display P3 -> linear sRGB matrix.
        let sr = min(max(1.2249401763 * lr - 0.2249401763 * lg, 0), 1)
        let sg = min(max(-0.0420569547 * lr + 1.0420569547 * lg, 0), 1)
        let sb = min(max(-0.0196375546 * lr - 0.0786360456 * lg + 1.0982736002 * lb, 0), 1)

        let scale = Float(sRGBEncodeLUTCount)
        return MagnifierPixelSample(
            r: Int(encode[Int((sr * scale).rounded())]),
            g: Int(encode[Int((sg * scale).rounded())]),
            b: Int(encode[Int((sb * scale).rounded())])
        )
    }

    private static func colorTransform(for colorSpace: CGColorSpace?) -> ColorTransform? {
        guard let name = colorSpace?.name else { return nil }
        if name == CGColorSpace.sRGB {
            return .sRGB
        }
        if name == CGColorSpace.displayP3 {
            return .displayP3ToSRGB
        }
        return nil
    }

    private static func directLayout(for image: CGImage) -> PixelLayout? {
        guard image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              !image.bitmapInfo.contains(.floatComponents) else {
            return nil
        }
        let byteOrder = image.bitmapInfo.intersection(.byteOrderMask)
        let isLittle: Bool
        switch byteOrder {
        case .byteOrder32Little:
            isLittle = true
        case .byteOrder32Big, .byteOrderDefault:
            isLittle = false
        default:
            return nil
        }
        switch (image.alphaInfo, isLittle) {
        case (.premultipliedLast, false): return .rgba(premultiplied: true)
        case (.last, false): return .rgba(premultiplied: false)
        case (.noneSkipLast, false): return .rgbx
        case (.premultipliedFirst, true): return .bgra(premultiplied: true)
        case (.first, true): return .bgra(premultiplied: false)
        case (.noneSkipFirst, true): return .bgrx
        case (.premultipliedFirst, false): return .argb(premultiplied: true)
        case (.first, false): return .argb(premultiplied: false)
        case (.noneSkipFirst, false): return .xrgb
        case (.premultipliedLast, true): return .abgr(premultiplied: true)
        case (.last, true): return .abgr(premultiplied: false)
        case (.noneSkipLast, true): return .xbgr
        default: return nil
        }
    }
}
