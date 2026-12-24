import AppKit
import CoreGraphics
import Foundation

public enum ScreenshotTimestampPosition: String, CaseIterable, Sendable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left

    public var displayName: String {
        switch self {
        case .topLeft: "Top Left"
        case .top: "Top"
        case .topRight: "Top Right"
        case .right: "Right"
        case .bottomRight: "Bottom Right"
        case .bottom: "Bottom"
        case .bottomLeft: "Bottom Left"
        case .left: "Left"
        }
    }
}

public enum ScreenshotTimestampFormat: String, CaseIterable, Sendable {
    case dateTime
    case date
    case time
    case iso8601

    public var displayName: String {
        switch self {
        case .dateTime: "Date & Time"
        case .date: "Date"
        case .time: "Time"
        case .iso8601: "ISO 8601"
        }
    }

    private static let formatterLock = NSLock()
    private nonisolated(unsafe) static var cachedFormatters: [ScreenshotTimestampFormat: DateFormatter] = [:]

    public func string(from date: Date) -> String {
        if FastDateFormatting.isCurrentCalendarGregorian,
           let parts = FastDateFormatting.localParts(for: date) {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(25)
            switch self {
            case .dateTime:
                FastDateFormatting.appendDateYYYYMMDD(parts, to: &bytes)
                bytes.append(0x20) // ' '
                FastDateFormatting.append2Digits(parts.hour, to: &bytes)
                bytes.append(0x3A) // ':'
                FastDateFormatting.append2Digits(parts.minute, to: &bytes)
            case .date:
                FastDateFormatting.appendDateYYYYMMDD(parts, to: &bytes)
            case .time:
                FastDateFormatting.appendTimeHHColonMMColonSS(parts, to: &bytes)
            case .iso8601:
                FastDateFormatting.appendDateYYYYMMDD(parts, to: &bytes)
                bytes.append(0x54) // 'T'
                FastDateFormatting.appendTimeHHColonMMColonSS(parts, to: &bytes)
                FastDateFormatting.appendISOOffset(parts.gmtOffsetSeconds, to: &bytes)
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        return Self.formatterLock.withLock {
            let formatter: DateFormatter
            if let existing = Self.cachedFormatters[self] {
                formatter = existing
            } else {
                formatter = DateFormatter()
                switch self {
                case .dateTime:
                    formatter.dateFormat = "yyyy-MM-dd HH:mm"
                case .date:
                    formatter.dateFormat = "yyyy-MM-dd"
                case .time:
                    formatter.dateFormat = "HH:mm:ss"
                case .iso8601:
                    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZZZZZ"
                }
                Self.cachedFormatters[self] = formatter
            }
            let currentLocale = Locale.current
            if formatter.locale != currentLocale {
                formatter.locale = currentLocale
            }
            let currentTZ = TimeZone.current
            if formatter.timeZone != currentTZ {
                formatter.timeZone = currentTZ
            }
            return formatter.string(from: date)
        }
    }
}

public struct ScreenshotTimestampOptions: Sendable {
    public static let fontSizeRange: ClosedRange<Int> = 8...72

    public var isEnabled: Bool
    public var position: ScreenshotTimestampPosition
    public var format: ScreenshotTimestampFormat
    public var colorHex: String
    public var fontSize: Int

    public init(
        isEnabled: Bool = false,
        position: ScreenshotTimestampPosition = .bottomRight,
        format: ScreenshotTimestampFormat = .dateTime,
        colorHex: String = "#FFFFFF",
        fontSize: Int = 14
    ) {
        self.isEnabled = isEnabled
        self.position = position
        self.format = format
        self.colorHex = Self.normalizedColorHex(colorHex) ?? "#FFFFFF"
        self.fontSize = min(max(fontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
    }

    public static func normalizedColorHex(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard hex.count == 6, UInt32(hex, radix: 16) != nil else { return nil }
        return "#\(hex.uppercased())"
    }
}

public enum ScreenshotTimestampRenderer {
    private static let fallbackColorSpace = CGColorSpaceCreateDeviceRGB()

    internal enum FastRenderStage: Sendable {
        case context
        case provider
        case finalImage
    }

    public static func render(
        image: CGImage,
        date: Date,
        options: ScreenshotTimestampOptions
    ) -> CGImage? {
        render(image: image, date: date, options: options, failFastStage: nil)
    }

    internal static func render(
        image: CGImage,
        date: Date,
        options: ScreenshotTimestampOptions,
        failFastStage: FastRenderStage?
    ) -> CGImage? {
        guard options.isEnabled else { return image }

        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        let colorSpace = resolvedRGBColorSpace(for: image)
        guard let badge = renderTimestampBadge(
            canvasSize: CGSize(width: width, height: height),
            date: date,
            options: options,
            colorSpace: colorSpace
        ) else {
            return nil
        }

        // Fast localized composition into an uninitialized 64-byte-aligned buffer matching
        // the source pixel layout (zero calloc zero-fill, zero BGRA<->RGBA swizzle, and
        // CoreText/NSShadow rasterization isolated to the ~40 KB badge rect).
        let isBGRA32Little = image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder32Little
            && (image.alphaInfo == .premultipliedFirst || image.alphaInfo == .noneSkipFirst)
        let targetBitmapInfo: UInt32 = isBGRA32Little
            ? (CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            : (CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)

        let (rowBase, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, rowBase <= Int.max - 63 else {
            return renderFallback(image: image, badge: badge, colorSpace: colorSpace)
        }
        let bytesPerRow = (rowBase + 63) & ~63
        let (byteCount, byteOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !byteOverflow, byteCount > 0 else {
            return renderFallback(image: image, badge: badge, colorSpace: colorSpace)
        }
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)

        guard failFastStage != .context, let context = CGContext(
            data: rawBuffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: targetBitmapInfo
        ) else {
            rawBuffer.deallocate()
            return renderFallback(image: image, badge: badge, colorSpace: colorSpace)
        }

        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.setBlendMode(.copy)
        context.draw(image, in: canvas)
        context.setBlendMode(.normal)
        context.draw(badge.image, in: badge.rect)
        context.flush()

        guard failFastStage != .provider, let provider = CGDataProvider(
            dataInfo: nil,
            data: rawBuffer,
            size: byteCount,
            releaseData: { _, ptr, _ in
                ptr.deallocate()
            }
        ) else {
            rawBuffer.deallocate()
            return renderFallback(image: image, badge: badge, colorSpace: colorSpace)
        }

        if failFastStage != .finalImage, let fastImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: targetBitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) {
            return fastImage
        }

        return renderFallback(image: image, badge: badge, colorSpace: colorSpace)
    }

    private static func renderFallback(
        image: CGImage,
        badge: TimestampBadge,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let width = image.width
        let height = image.height
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) ?? CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: fallbackColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        guard let context else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(badge.image, in: badge.rect)
        return context.makeImage()
    }

    private struct TimestampBadge {
        let image: CGImage
        let rect: CGRect
    }

    private static func resolvedRGBColorSpace(for image: CGImage) -> CGColorSpace {
        if let cs = image.colorSpace, cs.model == .rgb {
            return cs
        }
        return fallbackColorSpace
    }

    private static func makeAttributedTimestamp(
        canvasSize: CGSize,
        date: Date,
        options: ScreenshotTimestampOptions
    ) -> (attributed: NSAttributedString, rect: CGRect) {
        let fontSize = CGFloat(options.fontSize)
        let font = NSFont.safeMonospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.65)
        shadow.shadowBlurRadius = max(2, fontSize * 0.16)
        shadow.shadowOffset = CGSize(width: 0, height: -1)

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: nsColor(from: options.colorHex),
            .shadow: shadow,
        ]
        let text = options.format.string(from: date)
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let size = attributed.size()
        let margin = max(8, fontSize)
        let rect = textRect(
            textSize: size,
            canvasSize: canvasSize,
            margin: margin,
            position: options.position
        )
        return (attributed, rect)
    }

    /// Rasterizes ONLY the minimal bounding box around the timestamp text and its shadow
    /// (~220×44 px, <50 KB) into a transparent RGBA8 bitmap.
    private static func renderTimestampBadge(
        canvasSize: CGSize,
        date: Date,
        options: ScreenshotTimestampOptions,
        colorSpace: CGColorSpace
    ) -> TimestampBadge? {
        let (attributed, rect) = makeAttributedTimestamp(
            canvasSize: canvasSize,
            date: date,
            options: options
        )
        let fontSize = CGFloat(options.fontSize)
        let shadowBlur = max(2, fontSize * 0.16)
        // 3× shadow blur + offset covers >99.7% of Gaussian shadow tail.
        let pad = ceil(shadowBlur * 3.0) + 4
        let canvasBounds = CGRect(origin: .zero, size: canvasSize)
        let badgeRect = rect
            .insetBy(dx: -pad, dy: -pad)
            .integral
            .intersection(canvasBounds)
        let badgeW = Int(badgeRect.width)
        let badgeH = Int(badgeRect.height)
        guard badgeW > 0, badgeH > 0 else { return nil }

        guard let badgeCtx = CGContext(
            data: nil,
            width: badgeW,
            height: badgeH,
            bitsPerComponent: 8,
            bytesPerRow: badgeW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        badgeCtx.translateBy(x: -badgeRect.minX, y: -badgeRect.minY)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: badgeCtx, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }
        attributed.draw(in: rect)

        guard let badgeImage = badgeCtx.makeImage() else { return nil }
        return TimestampBadge(image: badgeImage, rect: badgeRect)
    }

    private static func textRect(
        textSize: CGSize,
        canvasSize: CGSize,
        margin: CGFloat,
        position: ScreenshotTimestampPosition
    ) -> CGRect {
        let x: CGFloat
        let y: CGFloat
        switch position {
        case .topLeft:
            x = margin
            y = canvasSize.height - margin - textSize.height
        case .top:
            x = (canvasSize.width - textSize.width) / 2
            y = canvasSize.height - margin - textSize.height
        case .topRight:
            x = canvasSize.width - margin - textSize.width
            y = canvasSize.height - margin - textSize.height
        case .right:
            x = canvasSize.width - margin - textSize.width
            y = (canvasSize.height - textSize.height) / 2
        case .bottomRight:
            x = canvasSize.width - margin - textSize.width
            y = margin
        case .bottom:
            x = (canvasSize.width - textSize.width) / 2
            y = margin
        case .bottomLeft:
            x = margin
            y = margin
        case .left:
            x = margin
            y = (canvasSize.height - textSize.height) / 2
        }
        return CGRect(
            x: max(margin, min(canvasSize.width - margin - textSize.width, x)),
            y: max(margin, min(canvasSize.height - margin - textSize.height, y)),
            width: textSize.width,
            height: textSize.height
        )
    }

    private static func nsColor(from hex: String) -> NSColor {
        var value: UInt32 = 0xFFFFFF
        var parsed: UInt32 = 0
        var digits = 0
        var sawHash = false
        var valid = true
        for b in hex.utf8 {
            if digits == 0 && !sawHash {
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    continue
                }
                if b == 0x23 { // '#'
                    sawHash = true
                    continue
                }
            }
            let nibble: UInt32
            if b >= 0x30 && b <= 0x39 {
                nibble = UInt32(b - 0x30)
            } else if b >= 0x41 && b <= 0x46 {
                nibble = UInt32(b - 0x41 + 10)
            } else if b >= 0x61 && b <= 0x66 {
                nibble = UInt32(b - 0x61 + 10)
            } else if digits == 6 && (b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D) {
                continue
            } else {
                valid = false
                break
            }
            parsed = (parsed << 4) | nibble
            digits += 1
        }
        if valid && digits == 6 {
            value = parsed
        }
        return NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 0.96
        )
    }
}
