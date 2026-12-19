// Packages/EditorKit/Sources/EditorKit/SubtitleRenderer.swift

import CoreGraphics
import CoreImage
import CoreText
import Foundation

/// Renders single-language or bilingual subtitles into transparent `CIImage` overlays
/// using CoreText and CoreGraphics, with thread-safe bitmap caching keyed by
/// `(cue, style, canvasSize, scale)` to avoid re-laying out text every video frame.
public final class SubtitleRenderer: Sendable {

    public static let shared = SubtitleRenderer()

    // MARK: - Cache Types

    private struct ColorKey: Hashable, Sendable {
        let r: Int
        let g: Int
        let b: Int
        let a: Int

        init(_ color: CodableColor) {
            self.r = Int((color.red * 1000).rounded())
            self.g = Int((color.green * 1000).rounded())
            self.b = Int((color.blue * 1000).rounded())
            self.a = Int((color.alpha * 1000).rounded())
        }
    }

    private struct CacheKey: Hashable, Sendable {
        let cueID: UUID
        let primaryText: String
        let secondaryText: String?
        let showBilingual: Bool
        let fontName: String
        let fontSizeTenths: Int
        let secondaryScaleHundredths: Int
        let textColor: ColorKey
        let secondaryTextColor: ColorKey
        let strokeColor: ColorKey
        let strokeWidthTenths: Int
        let backgroundEnabled: Bool
        let backgroundColor: ColorKey
        let backgroundCornerRadiusTenths: Int
        let shadowEnabled: Bool
        let position: SubtitlePosition
        let verticalMarginThousandths: Int
        let maxWidthThousandths: Int
        let canvasWidth: Int
        let canvasHeight: Int
        let scaleTenths: Int
    }

    private struct CachedSubtitle: Sendable {
        let cgImage: CGImage
        let origin: CGPoint
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private let maxEntries: Int
        private var entries: [CacheKey: CachedSubtitle] = [:]
        private var order: [CacheKey] = []
        private var hits = 0
        private var misses = 0

        init(maxEntries: Int) {
            self.maxEntries = max(1, maxEntries)
        }

        func value(for key: CacheKey, create: () -> CachedSubtitle?) -> CachedSubtitle? {
            lock.lock()
            if let existing = entries[key] {
                hits += 1
                lock.unlock()
                return existing
            }
            lock.unlock()

            guard let created = create() else { return nil }

            lock.lock()
            if let existing = entries[key] {
                hits += 1
                lock.unlock()
                return existing
            }
            misses += 1
            entries[key] = created
            order.append(key)
            if order.count > maxEntries {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
            lock.unlock()
            return created
        }

        func stats() -> (hits: Int, misses: Int, count: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (hits, misses, entries.count)
        }

        func clear() {
            lock.lock()
            entries.removeAll()
            order.removeAll()
            hits = 0
            misses = 0
            lock.unlock()
        }
    }

    private struct MeasuredLine {
        let ctLine: CTLine
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        let leading: CGFloat

        var height: CGFloat {
            ascent + descent + leading
        }
    }

    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let cache: Cache

    public init(maxCacheEntries: Int = 32) {
        self.cache = Cache(maxEntries: maxCacheEntries)
    }

    public func clearCache() {
        cache.clear()
    }

    public func cacheStats() -> (hits: Int, misses: Int, count: Int) {
        cache.stats()
    }

    // MARK: - Public Render API

    /// Renders `cue` using `style` positioned for `canvasSize` (Core Image bottom-left coordinates).
    ///
    /// Returns `nil` when subtitles are disabled, text is empty, or `canvasSize` is invalid.
    public func render(
        cue: SubtitleCue,
        style: SubtitleStyle,
        canvasSize: CGSize,
        scale: CGFloat = 1.0
    ) -> CIImage? {
        guard style.enabled, canvasSize.width > 0, canvasSize.height > 0 else {
            return nil
        }

        let primary = cue.primaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let secondaryRaw = style.showBilingual
            ? cue.secondaryText?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        let secondary = (secondaryRaw?.isEmpty == false) ? secondaryRaw : nil

        guard !primary.isEmpty || secondary != nil else {
            return nil
        }

        let safeScale = (scale.isFinite && scale > 0) ? scale : 1.0
        let cw = Int(canvasSize.width.rounded())
        let ch = Int(canvasSize.height.rounded())
        guard cw > 0, ch > 0 else { return nil }

        let key = CacheKey(
            cueID: cue.id,
            primaryText: primary,
            secondaryText: secondary,
            showBilingual: style.showBilingual,
            fontName: style.fontName,
            fontSizeTenths: Int((style.fontSize * 10).rounded()),
            secondaryScaleHundredths: Int((style.secondaryFontScale * 100).rounded()),
            textColor: ColorKey(style.textColor),
            secondaryTextColor: ColorKey(style.secondaryTextColor),
            strokeColor: ColorKey(style.strokeColor),
            strokeWidthTenths: Int((style.strokeWidth * 10).rounded()),
            backgroundEnabled: style.backgroundEnabled,
            backgroundColor: ColorKey(style.backgroundColor),
            backgroundCornerRadiusTenths: Int((style.backgroundCornerRadius * 10).rounded()),
            shadowEnabled: style.shadowEnabled,
            position: style.position,
            verticalMarginThousandths: Int((style.verticalMarginRatio * 1000).rounded()),
            maxWidthThousandths: Int((style.maxWidthRatio * 1000).rounded()),
            canvasWidth: cw,
            canvasHeight: ch,
            scaleTenths: Int((safeScale * 10).rounded())
        )

        guard let cached = cache.value(for: key, create: {
            Self.rasterize(
                primaryText: primary,
                secondaryText: secondary,
                style: style,
                canvasSize: CGSize(width: CGFloat(cw), height: CGFloat(ch)),
                scale: safeScale
            )
        }) else {
            return nil
        }

        return CIImage(cgImage: cached.cgImage).transformed(
            by: CGAffineTransform(translationX: cached.origin.x, y: cached.origin.y)
        )
    }

    // MARK: - Private: CoreText Layout & CoreGraphics Rasterization

    private static func rasterize(
        primaryText: String,
        secondaryText: String?,
        style: SubtitleStyle,
        canvasSize: CGSize,
        scale: CGFloat
    ) -> CachedSubtitle? {
        let clampedMaxWidthRatio = CGFloat(min(max(style.maxWidthRatio, 0.2), 0.96))
        let clampedMarginRatio = CGFloat(min(max(style.verticalMarginRatio, 0.0), 0.45))

        let primaryFontSize = max(8.0, CGFloat(style.fontSize) * scale)
        let secondaryRatio = CGFloat(min(max(style.secondaryFontScale, 0.4), 1.5))
        let secondaryFontSize = max(7.0, primaryFontSize * secondaryRatio)

        let primaryFont = resolveFont(named: style.fontName, size: primaryFontSize, bold: true)
        let secondaryFont = resolveFont(named: style.fontName, size: secondaryFontSize, bold: false)

        let strokeWidth = max(0.0, CGFloat(style.strokeWidth) * scale)
        let horizontalPad = style.backgroundEnabled
            ? max(10.0, primaryFontSize * 0.55)
            : max(4.0, strokeWidth * 2.0)
        let verticalPad = style.backgroundEnabled
            ? max(6.0, primaryFontSize * 0.30)
            : max(4.0, strokeWidth * 2.0)

        let maxBoxWidth = max(32.0, canvasSize.width * clampedMaxWidthRatio)
        let maxTextWidth = max(24.0, maxBoxWidth - horizontalPad * 2.0 - strokeWidth * 2.0)

        let primaryLines = primaryText.isEmpty
            ? []
            : buildLines(for: primaryText, font: primaryFont, maxWidth: maxTextWidth)
        let secondaryLines = secondaryText.map {
            buildLines(for: $0, font: secondaryFont, maxWidth: maxTextWidth)
        } ?? []

        guard !primaryLines.isEmpty || !secondaryLines.isEmpty else {
            return nil
        }

        let lineSpacing = max(2.0, primaryFontSize * 0.14)
        let bilingualGap = (!primaryLines.isEmpty && !secondaryLines.isEmpty)
            ? max(4.0, primaryFontSize * 0.24)
            : 0.0

        func blockHeight(_ lines: [MeasuredLine]) -> CGFloat {
            guard !lines.isEmpty else { return 0 }
            let sum = lines.reduce(CGFloat(0)) { $0 + $1.height }
            return sum + CGFloat(lines.count - 1) * lineSpacing
        }

        let primaryBlockH = blockHeight(primaryLines)
        let secondaryBlockH = blockHeight(secondaryLines)
        let totalTextH = primaryBlockH + bilingualGap + secondaryBlockH

        let widestLine = (primaryLines + secondaryLines).reduce(CGFloat(0)) { max($0, $1.width) }
        let pillWidth = min(maxBoxWidth, ceil(widestLine + horizontalPad * 2.0 + strokeWidth * 2.0))
        let pillHeight = ceil(totalTextH + verticalPad * 2.0 + strokeWidth * 2.0)

        let shadowBlur: CGFloat = style.shadowEnabled ? max(2.0, 6.0 * scale) : 0.0
        let shadowOffsetY: CGFloat = style.shadowEnabled ? max(1.0, 2.0 * scale) : 0.0
        let shadowPad = style.shadowEnabled ? ceil(shadowBlur * 2.0 + shadowOffsetY) : 0.0

        let bitmapW = max(1, Int(ceil(pillWidth + shadowPad * 2.0)))
        let bitmapH = max(1, Int(ceil(pillHeight + shadowPad * 2.0)))

        guard let ctx = CGContext(
            data: nil,
            width: bitmapW,
            height: bitmapH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: CGFloat(bitmapW), height: CGFloat(bitmapH)))
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldSmoothFonts(true)

        let pillRect = CGRect(
            x: shadowPad,
            y: shadowPad,
            width: pillWidth,
            height: pillHeight
        )

        // 1. Optional pill backdrop.
        if style.backgroundEnabled && style.backgroundColor.alpha > 0 {
            let cornerRadius = min(
                CGFloat(max(0, style.backgroundCornerRadius)) * scale,
                min(pillRect.width, pillRect.height) / 2.0
            )
            let pillPath = FrameCompositor.continuousRoundedRectPath(
                rect: pillRect,
                cornerRadius: cornerRadius
            )
            ctx.saveGState()
            if style.shadowEnabled {
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -shadowOffsetY),
                    blur: shadowBlur,
                    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45)
                )
            }
            ctx.setFillColor(cgColor(style.backgroundColor))
            ctx.addPath(pillPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // 2. Draw text blocks (CoreGraphics bottom-left origin: primary sits above secondary).
        let textTopY = pillRect.maxY - verticalPad - strokeWidth
        var cursorY = textTopY

        let strokeCGColor = cgColor(style.strokeColor)
        let primaryCGColor = cgColor(style.textColor)
        let secondaryCGColor = cgColor(style.secondaryTextColor)
        let applyTextShadow = style.shadowEnabled && !style.backgroundEnabled

        for line in primaryLines {
            let baselineY = cursorY - line.ascent
            drawLine(
                line,
                centeredIn: pillRect,
                baselineY: baselineY,
                fillColor: primaryCGColor,
                strokeColor: strokeCGColor,
                strokeWidth: strokeWidth,
                shadowEnabled: applyTextShadow,
                shadowOffsetY: shadowOffsetY,
                shadowBlur: shadowBlur,
                in: ctx
            )
            cursorY -= (line.height + lineSpacing)
        }

        if !primaryLines.isEmpty && !secondaryLines.isEmpty {
            cursorY += lineSpacing
            cursorY -= bilingualGap
        }

        for line in secondaryLines {
            let baselineY = cursorY - line.ascent
            drawLine(
                line,
                centeredIn: pillRect,
                baselineY: baselineY,
                fillColor: secondaryCGColor,
                strokeColor: strokeCGColor,
                strokeWidth: strokeWidth * max(0.7, secondaryRatio),
                shadowEnabled: applyTextShadow,
                shadowOffsetY: shadowOffsetY,
                shadowBlur: shadowBlur,
                in: ctx
            )
            cursorY -= (line.height + lineSpacing)
        }

        guard let cgImage = ctx.makeImage() else {
            return nil
        }

        // 3. Position bitmap in canvas coordinates (Core Image bottom-left origin).
        let marginY = canvasSize.height * clampedMarginRatio
        let originX = ((canvasSize.width - CGFloat(bitmapW)) / 2.0).rounded()
        let originY: CGFloat
        switch style.position {
        case .bottom:
            originY = (marginY - shadowPad).rounded()
        case .center:
            originY = ((canvasSize.height - CGFloat(bitmapH)) / 2.0).rounded()
        case .top:
            originY = (canvasSize.height - marginY - pillHeight - shadowPad).rounded()
        }

        return CachedSubtitle(cgImage: cgImage, origin: CGPoint(x: originX, y: originY))
    }

    private static func drawLine(
        _ line: MeasuredLine,
        centeredIn pillRect: CGRect,
        baselineY: CGFloat,
        fillColor: CGColor,
        strokeColor: CGColor,
        strokeWidth: CGFloat,
        shadowEnabled: Bool,
        shadowOffsetY: CGFloat,
        shadowBlur: CGFloat,
        in ctx: CGContext
    ) {
        let drawX = pillRect.midX - line.width / 2.0

        // Draw crisp outer stroke first so interior glyph weight remains intact.
        if strokeWidth > 0 && strokeColor.alpha > 0 {
            ctx.saveGState()
            if shadowEnabled {
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -shadowOffsetY),
                    blur: shadowBlur,
                    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.72)
                )
            }
            ctx.setLineWidth(strokeWidth * 2.0)
            ctx.setLineJoin(.round)
            ctx.setStrokeColor(strokeColor)
            ctx.setTextDrawingMode(.stroke)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: drawX, y: baselineY)
            CTLineDraw(line.ctLine, ctx)
            ctx.restoreGState()
        }

        ctx.saveGState()
        if shadowEnabled && strokeWidth <= 0 {
            ctx.setShadow(
                offset: CGSize(width: 0, height: -shadowOffsetY),
                blur: shadowBlur,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.72)
            )
        }
        ctx.setFillColor(fillColor)
        ctx.setTextDrawingMode(.fill)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: drawX, y: baselineY)
        CTLineDraw(line.ctLine, ctx)
        ctx.restoreGState()
    }

    private static func buildLines(for text: String, font: CTFont, maxWidth: CGFloat) -> [MeasuredLine] {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]

        var measured: [MeasuredLine] = []
        let paragraphs = text.components(separatedBy: .newlines)

        for paragraph in paragraphs {
            let trimmed = paragraph.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            let attributed = NSAttributedString(string: trimmed, attributes: attributes)
            let typesetter = CTTypesetterCreateWithAttributedString(attributed)
            let totalLength = attributed.length
            var startIndex = 0

            while startIndex < totalLength {
                let count = CTTypesetterSuggestLineBreak(typesetter, startIndex, Double(maxWidth))
                let lineLength = max(1, count)
                let ctLine = CTTypesetterCreateLine(typesetter, CFRange(location: startIndex, length: lineLength))
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                let width = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
                measured.append(
                    MeasuredLine(
                        ctLine: ctLine,
                        width: width,
                        ascent: ascent,
                        descent: descent,
                        leading: max(0, leading)
                    )
                )
                startIndex += lineLength
            }
        }

        return measured
    }

    private static func resolveFont(named fontName: String, size: CGFloat, bold: Bool) -> CTFont {
        let trimmed = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let baseFont: CTFont

        if trimmed.isEmpty || lower == "sf pro display" || lower == "sf pro" || lower == "system" {
            baseFont = CTFontCreateUIFontForLanguage(.system, size, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        } else {
            baseFont = CTFontCreateWithName(trimmed as CFString, size, nil)
        }

        if bold,
           let boldFont = CTFontCreateCopyWithSymbolicTraits(baseFont, size, nil, .boldTrait, .boldTrait) {
            return boldFont
        }
        return baseFont
    }

    private static func cgColor(_ color: CodableColor) -> CGColor {
        CGColor(
            red: CGFloat(min(max(color.red, 0), 1)),
            green: CGFloat(min(max(color.green, 0), 1)),
            blue: CGFloat(min(max(color.blue, 0), 1)),
            alpha: CGFloat(min(max(color.alpha, 0), 1))
        )
    }
}
