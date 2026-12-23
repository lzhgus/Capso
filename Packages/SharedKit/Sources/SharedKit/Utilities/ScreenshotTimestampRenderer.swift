import Accelerate
import AppKit
import CoreGraphics
import CoreImage
import Foundation
import IOSurface
import Metal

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
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let sharedMetalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    private static let sharedCommandQueue: MTLCommandQueue? = sharedMetalDevice?.makeCommandQueue()
    private static let sharedMetalCIContext: CIContext = {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: sRGBColorSpace,
            .cacheIntermediates: true,
            .useSoftwareRenderer: false,
            .priorityRequestLow: false,
        ]
        if let queue = sharedCommandQueue {
            return CIContext(mtlCommandQueue: queue, options: options)
        }
        if let device = sharedMetalDevice {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: [.workingColorSpace: sRGBColorSpace])
    }()

    /// Renders only the localized timestamp badge (~220×40 px) as a positioned `CIImage`
    /// in bottom-left pixel coordinates matching `canvasSize`, without touching or
    /// allocating a full-resolution canvas bitmap.
    public static func renderOverlayCIImage(
        canvasSize: CGSize,
        date: Date,
        options: ScreenshotTimestampOptions
    ) -> CIImage? {
        guard options.isEnabled else { return nil }
        let width = Int(canvasSize.width.rounded())
        let height = Int(canvasSize.height.rounded())
        guard width > 0, height > 0 else { return nil }
        guard let badge = renderTimestampBadge(
            canvasSize: CGSize(width: width, height: height),
            date: date,
            options: options,
            colorSpace: sRGBColorSpace
        ) else {
            return nil
        }
        return CIImage(cgImage: badge.image).transformed(
            by: CGAffineTransform(translationX: badge.rect.minX, y: badge.rect.minY)
        )
    }

    /// Zero-full-copy GPU `CIImage` compositing path: rasterizes only the small timestamp
    /// badge and composites it over `image` on the GPU without copying full-frame pixels.
    public static func renderCIImage(
        image: CIImage,
        date: Date,
        options: ScreenshotTimestampOptions
    ) -> CIImage {
        guard options.isEnabled else { return image }
        let extent = image.extent
        guard !extent.isEmpty, !extent.isInfinite else { return image }
        guard let overlay = renderOverlayCIImage(canvasSize: extent.size, date: date, options: options) else {
            return image
        }
        let positioned = extent.origin == .zero
            ? overlay
            : overlay.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
        return positioned.composited(over: image).cropped(to: extent)
    }

    /// Zero-full-copy GPU `CIImage` compositing path from a `CGImage`.
    public static func renderCIImage(
        cgImage: CGImage,
        date: Date,
        options: ScreenshotTimestampOptions
    ) -> CIImage {
        let base = CIImage(cgImage: cgImage)
        return renderCIImage(image: base, date: date, options: options)
    }

    /// True GPU-to-GPU compositing: stamps the localized timestamp overlay onto an
    /// already GPU-resident `MTLTexture` into `destination` (zero CPU->GPU full-frame upload).
    public static func renderToMetalTexture(
        sourceTexture: MTLTexture,
        date: Date,
        options: ScreenshotTimestampOptions,
        colorSpace: CGColorSpace? = nil,
        destination: MTLTexture? = nil
    ) -> MTLTexture? {
        let width = sourceTexture.width
        let height = sourceTexture.height
        guard width > 0, height > 0,
              let device = sharedMetalDevice,
              let queue = sharedCommandQueue else {
            return nil
        }

        let target: MTLTexture
        if let destination, destination.width == width, destination.height == height {
            target = destination
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: sourceTexture.pixelFormat,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            desc.storageMode = .private
            guard let created = device.makeTexture(descriptor: desc) else { return nil }
            target = created
        }

        let cs = colorSpace ?? sRGBColorSpace
        guard let baseCI = CIImage(
            mtlTexture: sourceTexture,
            options: [.colorSpace: cs, .properties: [:]]
        ) else {
            return nil
        }

        guard let cmdBuf = queue.makeCommandBuffer() else { return nil }
        if !options.isEnabled {
            if target !== sourceTexture, let blit = cmdBuf.makeBlitCommandEncoder() {
                blit.copy(
                    from: sourceTexture,
                    sourceSlice: 0,
                    sourceLevel: 0,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: width, height: height, depth: 1),
                    to: target,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                )
                blit.endEncoding()
            }
            cmdBuf.commit()
            cmdBuf.waitUntilCompleted()
            return target
        }

        // Localized GPU stamp: blit full texture on GPU (or copy only when destination != sourceTexture)
        // and invoke Core Image Metal render ONLY on the tiny ~220×44 badge bounding box!
        guard let badge = renderTimestampBadge(
            canvasSize: CGSize(width: width, height: height),
            date: date,
            options: options,
            colorSpace: cs
        ) else {
            return nil
        }

        if target !== sourceTexture, let blit = cmdBuf.makeBlitCommandEncoder() {
            blit.copy(
                from: sourceTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: width, height: height, depth: 1),
                to: target,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
        }

        let badgeCI = CIImage(cgImage: badge.image).transformed(
            by: CGAffineTransform(translationX: badge.rect.minX, y: badge.rect.minY)
        )

        let patchBackgroundCI: CIImage
        if target === sourceTexture {
            // Hazard-free in-place Metal stamp: copy ONLY the tiny `badge.rect` (~40 KB) into
            // a badge-sized staging texture so the render pass never reads and writes `target`
            // simultaneously.
            let bx = max(0, min(width - 1, Int(badge.rect.minX.rounded(.down))))
            let by = max(0, min(height - 1, Int(badge.rect.minY.rounded(.down))))
            let bw = max(1, min(width - bx, Int(badge.rect.width.rounded(.up))))
            let bh = max(1, min(height - by, Int(badge.rect.height.rounded(.up))))
            let patchDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: sourceTexture.pixelFormat,
                width: bw,
                height: bh,
                mipmapped: false
            )
            patchDesc.usage = [.shaderRead]
            patchDesc.storageMode = .private
            guard let stagingTex = device.makeTexture(descriptor: patchDesc),
                  let blit = cmdBuf.makeBlitCommandEncoder() else {
                return nil
            }
            blit.copy(
                from: sourceTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: bx, y: by, z: 0),
                sourceSize: MTLSize(width: bw, height: bh, depth: 1),
                to: stagingTex,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
            guard let stagingCI = CIImage(
                mtlTexture: stagingTex,
                options: [.colorSpace: cs, .properties: [:]]
            ) else {
                return nil
            }
            patchBackgroundCI = stagingCI.transformed(
                by: CGAffineTransform(translationX: CGFloat(bx), y: CGFloat(by))
            )
        } else {
            patchBackgroundCI = baseCI
        }

        let composited = badgeCI.composited(over: patchBackgroundCI).cropped(to: badge.rect)
        let renderDestination = CIRenderDestination(mtlTexture: target, commandBuffer: cmdBuf)
        renderDestination.colorSpace = cs
        renderDestination.isFlipped = false
        do {
            _ = try sharedMetalCIContext.startTask(
                toRender: composited,
                from: badge.rect,
                to: renderDestination,
                at: badge.rect.origin
            )
        } catch {
            return nil
        }
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return target
    }

    /// Materializes the GPU-composited timestamped image directly into an `MTLTexture`
    /// using the shared Metal `CIContext` and command queue.
    public static func renderToMetalTexture(
        image: CGImage,
        date: Date,
        options: ScreenshotTimestampOptions,
        destination: MTLTexture? = nil
    ) -> MTLTexture? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let device = sharedMetalDevice,
              let queue = sharedCommandQueue else {
            return nil
        }

        let target: MTLTexture
        if let destination, destination.width == width, destination.height == height {
            target = destination
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            desc.storageMode = .private
            guard let created = device.makeTexture(descriptor: desc) else { return nil }
            target = created
        }

        let composited = renderCIImage(cgImage: image, date: date, options: options)
        let colorSpace = resolvedRGBColorSpace(for: image)
        guard let cmdBuf = queue.makeCommandBuffer() else { return nil }
        sharedMetalCIContext.render(
            composited,
            to: target,
            commandBuffer: cmdBuf,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            colorSpace: colorSpace
        )
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return target
    }

    /// Materializes the GPU-composited timestamped image directly into a Metal-backed
    /// `IOSurface` suitable for zero-copy `CALayer.contents` or video/image pipelines.
    public static func renderToIOSurface(
        image: CGImage,
        date: Date,
        options: ScreenshotTimestampOptions
    ) -> IOSurfaceRef? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerElement = 4
        let bytesPerRow = ((width * bytesPerElement) + 63) & ~63
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: bytesPerElement,
            .bytesPerRow: bytesPerRow,
            .pixelFormat: kCVPixelFormatType_32BGRA,
        ]
        guard let surface = IOSurfaceCreate(props as CFDictionary) else { return nil }
        let composited = renderCIImage(cgImage: image, date: date, options: options)
        let colorSpace = resolvedRGBColorSpace(for: image)
        sharedMetalCIContext.render(
            composited,
            to: surface,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            colorSpace: colorSpace
        )
        return surface
    }

    /// GPU Metal `CIContext` compositing path returning a `CGImage`.
    /// When `deferred` is `true`, Core Image returns a GPU-backed lazy `CGImage`
    /// without eagerly copying full-frame pixels to CPU memory; when `false`, the
    /// Metal render completes eagerly before returning.
    public static func renderGPU(
        image: CGImage,
        date: Date,
        options: ScreenshotTimestampOptions,
        deferred: Bool = false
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

        let baseCI = CIImage(cgImage: image)
        let badgeCI = CIImage(cgImage: badge.image).transformed(
            by: CGAffineTransform(translationX: badge.rect.minX, y: badge.rect.minY)
        )
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let composited = badgeCI.composited(over: baseCI).cropped(to: extent)
        return sharedMetalCIContext.createCGImage(
            composited,
            from: extent,
            format: .RGBA8,
            colorSpace: colorSpace,
            deferred: deferred
        )
    }

    public static func render(
        image: CGImage,
        date: Date,
        options: ScreenshotTimestampOptions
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
        guard !rowOverflow, rowBase <= Int.max - 63 else { return nil }
        let bytesPerRow = (rowBase + 63) & ~63
        let (byteCount, byteOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !byteOverflow, byteCount > 0 else { return nil }
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)

        guard let context = CGContext(
            data: rawBuffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: targetBitmapInfo
        ) else {
            rawBuffer.deallocate()
            return renderCPUReference(image: image, date: date, options: options)
        }

        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.setBlendMode(.copy)
        context.draw(image, in: canvas)
        context.setBlendMode(.normal)
        context.draw(badge.image, in: badge.rect)
        context.flush()

        guard let provider = CGDataProvider(
            dataInfo: nil,
            data: rawBuffer,
            size: byteCount,
            releaseData: { _, ptr, _ in
                ptr.deallocate()
            }
        ) else {
            rawBuffer.deallocate()
            return renderCPUReference(image: image, date: date, options: options)
        }

        if let fastImage = CGImage(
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

        return renderCPUReference(image: image, date: date, options: options)
    }

    /// Legacy full-canvas CPU `CGContext` reference implementation retained as a
    /// non-Metal fallback and pixel-parity / benchmark baseline.
    internal static func renderCPUReference(
        image: CGImage,
        date: Date,
        options: ScreenshotTimestampOptions
    ) -> CGImage? {
        guard options.isEnabled else { return image }

        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: resolvedRGBColorSpace(for: image),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(image, in: canvas)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }

        let (attributed, rect) = makeAttributedTimestamp(
            canvasSize: canvas.size,
            date: date,
            options: options
        )
        attributed.draw(in: rect)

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
