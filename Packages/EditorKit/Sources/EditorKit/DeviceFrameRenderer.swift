// Packages/EditorKit/Sources/EditorKit/DeviceFrameRenderer.swift

import CoreGraphics
import CoreImage
import CoreText
import Foundation

// MARK: - DeviceFrameStyle Convenience Presets

public extension DeviceFrameStyle {
    /// Dark macOS window chrome with title bar and traffic lights.
    static let macOSWindowDark = DeviceFrameStyle(kind: .macOSWindow, appearance: .dark)
    /// Light macOS window chrome with title bar and traffic lights.
    static let macOSWindowLight = DeviceFrameStyle(kind: .macOSWindow, appearance: .light)
    /// Dark minimal browser bar with traffic lights and URL pill.
    static let browserBarDark = DeviceFrameStyle(kind: .minimalBrowser, appearance: .dark)
    /// Light minimal browser bar with traffic lights and URL pill.
    static let browserBarLight = DeviceFrameStyle(kind: .minimalBrowser, appearance: .light)
    /// Dark hardware-inspired bezel frame.
    static let bezelDark = DeviceFrameStyle(kind: .bezel, appearance: .dark)
    /// Light aluminum-inspired bezel frame.
    static let bezelLight = DeviceFrameStyle(kind: .bezel, appearance: .light)
}

// MARK: - DeviceFrameLayout

/// Resolved outer dimensions and content placement for a rendered device/window frame.
public struct DeviceFrameLayout: Equatable, Sendable {
    /// Total outer size of the framed window/device (including chrome or bezel).
    public let outerSize: CGSize
    /// Placement rect of the video content inside `outerSize` (Core Image bottom-left origin).
    public let contentRect: CGRect
    /// Outer continuous corner radius applied to the framed window and its drop shadow.
    public let outerCornerRadius: CGFloat
    /// Inner continuous corner radius applied to the video content (non-zero for `.bezel`).
    public let innerCornerRadius: CGFloat

    public init(
        outerSize: CGSize,
        contentRect: CGRect,
        outerCornerRadius: CGFloat,
        innerCornerRadius: CGFloat
    ) {
        self.outerSize = outerSize
        self.contentRect = contentRect
        self.outerCornerRadius = outerCornerRadius
        self.innerCornerRadius = innerCornerRadius
    }
}

// MARK: - DeviceFrameRenderer

/// Pure CoreGraphics vector renderer for decorative device and window frames.
///
/// Renders crisp resolution-independent chrome for `DeviceFrameStyle` (`.none`,
/// `.macOSWindow`, `.minimalBrowser`, `.bezel` in `.dark` or `.light` appearance)
/// with thread-safe bitmap caching keyed by size, style, scale, and corner radius.
public final class DeviceFrameRenderer: Sendable {

    public static let shared = DeviceFrameRenderer()

    // MARK: - Cache Types

    private struct CacheKey: Hashable, Sendable {
        let contentWidth: Int
        let contentHeight: Int
        let style: DeviceFrameStyle
        let scaleTenths: Int
        let cornerRadiusTenths: Int
    }

    private struct CachedAssets: Sendable {
        let layout: DeviceFrameLayout
        let backdrop: CGImage
        let overlay: CGImage?
        let outerMask: CGImage
        let innerMask: CGImage?
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private let maxEntries: Int
        private var entries: [CacheKey: CachedAssets] = [:]
        private var order: [CacheKey] = []
        private var hits = 0
        private var misses = 0

        init(maxEntries: Int) {
            self.maxEntries = max(1, maxEntries)
        }

        func value(for key: CacheKey, create: () -> CachedAssets?) -> CachedAssets? {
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

    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private static let graySpace = CGColorSpaceCreateDeviceGray()
    private let cache: Cache

    public init(maxCacheEntries: Int = 24) {
        self.cache = Cache(maxEntries: maxCacheEntries)
    }

    public func clearCache() {
        cache.clear()
    }

    public func cacheStats() -> (hits: Int, misses: Int, count: Int) {
        cache.stats()
    }

    // MARK: - Layout

    /// Computes outer dimensions, content rect, and corner radii for a video frame of `contentSize`.
    public func layout(
        for contentSize: CGSize,
        style: DeviceFrameStyle,
        scale: CGFloat = 1.0,
        preferredCornerRadius: CGFloat = 12.0
    ) -> DeviceFrameLayout {
        let w = max(0, contentSize.width.rounded())
        let h = max(0, contentSize.height.rounded())
        let safeScale = (scale.isFinite && scale > 0) ? scale : 1.0
        let safeRadius = max(0, preferredCornerRadius.isFinite ? preferredCornerRadius : 0)

        guard w > 0, h > 0, style.kind != .none else {
            return DeviceFrameLayout(
                outerSize: CGSize(width: w, height: h),
                contentRect: CGRect(x: 0, y: 0, width: w, height: h),
                outerCornerRadius: min(safeRadius, min(w, h) / 2.0),
                innerCornerRadius: 0
            )
        }

        switch style.kind {
        case .none:
            return DeviceFrameLayout(
                outerSize: CGSize(width: w, height: h),
                contentRect: CGRect(x: 0, y: 0, width: w, height: h),
                outerCornerRadius: min(safeRadius, min(w, h) / 2.0),
                innerCornerRadius: 0
            )

        case .macOSWindow:
            let barHeight = max(16, min((36.0 * safeScale).rounded(), (h * 0.25).rounded()))
            let outerSize = CGSize(width: w, height: h + barHeight)
            let defaultRadius = max(10.0 * safeScale, safeRadius)
            let outerRadius = min(defaultRadius, min(outerSize.width, outerSize.height) / 2.0)
            // Content sits below the top titlebar; in Core Image bottom-left origin that starts at y = 0.
            return DeviceFrameLayout(
                outerSize: outerSize,
                contentRect: CGRect(x: 0, y: 0, width: w, height: h),
                outerCornerRadius: outerRadius,
                innerCornerRadius: 0
            )

        case .minimalBrowser:
            let barHeight = max(20, min((44.0 * safeScale).rounded(), (h * 0.30).rounded()))
            let outerSize = CGSize(width: w, height: h + barHeight)
            let defaultRadius = max(12.0 * safeScale, safeRadius)
            let outerRadius = min(defaultRadius, min(outerSize.width, outerSize.height) / 2.0)
            return DeviceFrameLayout(
                outerSize: outerSize,
                contentRect: CGRect(x: 0, y: 0, width: w, height: h),
                outerCornerRadius: outerRadius,
                innerCornerRadius: 0
            )

        case .bezel:
            let sideBezel = max(6, min((16.0 * safeScale).rounded(), (min(w, h) * 0.14).rounded()))
            let topBezel = max(sideBezel, min((22.0 * safeScale).rounded(), (h * 0.18).rounded()))
            let outerSize = CGSize(width: w + sideBezel * 2, height: h + sideBezel + topBezel)
            let defaultOuterRadius = max(18.0 * safeScale, safeRadius + sideBezel * 0.6)
            let outerRadius = min(defaultOuterRadius, min(outerSize.width, outerSize.height) / 2.0)
            let innerRadius = min(max(4.0 * safeScale, outerRadius - sideBezel * 0.65), min(w, h) / 2.0)
            return DeviceFrameLayout(
                outerSize: outerSize,
                contentRect: CGRect(x: sideBezel, y: sideBezel, width: w, height: h),
                outerCornerRadius: outerRadius,
                innerCornerRadius: innerRadius
            )
        }
    }

    // MARK: - Rendering API

    /// Renders the vector chrome backdrop (titlebar, browser bar, or bezel) as a `CIImage`.
    /// Returns `nil` when `style.kind == .none` or `contentSize` is empty.
    public func renderFrameBackdrop(
        contentSize: CGSize,
        style: DeviceFrameStyle,
        scale: CGFloat = 1.0,
        preferredCornerRadius: CGFloat = 12.0
    ) -> CIImage? {
        guard let assets = cachedAssets(
            for: contentSize,
            style: style,
            scale: scale,
            preferredCornerRadius: preferredCornerRadius
        ) else {
            return nil
        }
        return CIImage(cgImage: assets.backdrop)
    }

    /// Renders the crisp border highlight ring drawn over the composited video and chrome.
    public func renderFrameOverlay(
        contentSize: CGSize,
        style: DeviceFrameStyle,
        scale: CGFloat = 1.0,
        preferredCornerRadius: CGFloat = 12.0
    ) -> CIImage? {
        guard let assets = cachedAssets(
            for: contentSize,
            style: style,
            scale: scale,
            preferredCornerRadius: preferredCornerRadius
        ), let overlay = assets.overlay else {
            return nil
        }
        return CIImage(cgImage: overlay)
    }

    /// Composites `content` into the vector device frame and returns a clipped `CIImage`
    /// with extent `(0, 0, layout.outerSize.width, layout.outerSize.height)`.
    public func composite(
        content: CIImage,
        style: DeviceFrameStyle,
        scale: CGFloat = 1.0,
        preferredCornerRadius: CGFloat = 12.0
    ) -> CIImage {
        let contentExtent = content.extent
        guard style.kind != .none,
              contentExtent.width > 0,
              contentExtent.height > 0,
              let assets = cachedAssets(
                  for: contentExtent.size,
                  style: style,
                  scale: scale,
                  preferredCornerRadius: preferredCornerRadius
              ) else {
            return content
        }

        let outerRect = CGRect(origin: .zero, size: assets.layout.outerSize)

        // Normalize content origin to (0, 0) then place into contentRect.
        var placedContent = content
        if contentExtent.origin != .zero {
            placedContent = placedContent.transformed(
                by: CGAffineTransform(translationX: -contentExtent.origin.x, y: -contentExtent.origin.y)
            )
        }
        placedContent = placedContent.transformed(
            by: CGAffineTransform(
                translationX: assets.layout.contentRect.origin.x,
                y: assets.layout.contentRect.origin.y
            )
        )

        // Clip video content inside bezel inner screen corners when needed.
        if let innerMask = assets.innerMask {
            let maskCI = CIImage(cgImage: innerMask).transformed(
                by: CGAffineTransform(
                    translationX: assets.layout.contentRect.origin.x,
                    y: assets.layout.contentRect.origin.y
                )
            )
            placedContent = Self.applyMask(placedContent, mask: maskCI)
        }

        let backdropCI = CIImage(cgImage: assets.backdrop)
        var assembled = placedContent.composited(over: backdropCI)

        if let overlay = assets.overlay {
            assembled = CIImage(cgImage: overlay).composited(over: assembled)
        }

        let outerMaskCI = CIImage(cgImage: assets.outerMask)
        return Self.applyMask(assembled, mask: outerMaskCI).cropped(to: outerRect)
    }

    // MARK: - Private: Cache & Rasterization

    private func cachedAssets(
        for contentSize: CGSize,
        style: DeviceFrameStyle,
        scale: CGFloat,
        preferredCornerRadius: CGFloat
    ) -> CachedAssets? {
        guard style.kind != .none else { return nil }
        let cw = Int(contentSize.width.rounded())
        let ch = Int(contentSize.height.rounded())
        guard cw > 0, ch > 0 else { return nil }

        let safeScale = (scale.isFinite && scale > 0) ? scale : 1.0
        let safeRadius = max(0, preferredCornerRadius.isFinite ? preferredCornerRadius : 0)

        let key = CacheKey(
            contentWidth: cw,
            contentHeight: ch,
            style: style,
            scaleTenths: Int((safeScale * 10).rounded()),
            cornerRadiusTenths: Int((safeRadius * 10).rounded())
        )

        return cache.value(for: key) {
            let layout = self.layout(
                for: CGSize(width: CGFloat(cw), height: CGFloat(ch)),
                style: style,
                scale: safeScale,
                preferredCornerRadius: safeRadius
            )
            return Self.rasterizeAssets(layout: layout, style: style, scale: safeScale)
        }
    }

    private static func rasterizeAssets(
        layout: DeviceFrameLayout,
        style: DeviceFrameStyle,
        scale: CGFloat
    ) -> CachedAssets? {
        let outerW = Int(layout.outerSize.width.rounded())
        let outerH = Int(layout.outerSize.height.rounded())
        guard outerW > 0, outerH > 0 else { return nil }

        guard let outerMask = makeMaskImage(
            width: outerW,
            height: outerH,
            cornerRadius: layout.outerCornerRadius
        ) else {
            return nil
        }

        let innerMask: CGImage?
        if layout.innerCornerRadius > 0 {
            let innerW = Int(layout.contentRect.width.rounded())
            let innerH = Int(layout.contentRect.height.rounded())
            innerMask = makeMaskImage(width: innerW, height: innerH, cornerRadius: layout.innerCornerRadius)
        } else {
            innerMask = nil
        }

        guard let backdrop = drawBackdrop(
            width: outerW,
            height: outerH,
            layout: layout,
            style: style,
            scale: scale
        ) else {
            return nil
        }

        let overlay = drawOverlay(
            width: outerW,
            height: outerH,
            layout: layout,
            style: style,
            scale: scale
        )

        return CachedAssets(
            layout: layout,
            backdrop: backdrop,
            overlay: overlay,
            outerMask: outerMask,
            innerMask: innerMask
        )
    }

    private static func makeMaskImage(width: Int, height: Int, cornerRadius: CGFloat) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        let rect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        ctx.setFillColor(gray: 0.0, alpha: 1.0)
        ctx.fill(rect)
        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        ctx.addPath(FrameCompositor.continuousRoundedRectPath(rect: rect, cornerRadius: cornerRadius))
        ctx.fillPath()
        return ctx.makeImage()
    }

    private static func drawBackdrop(
        width: Int,
        height: Int,
        layout: DeviceFrameLayout,
        style: DeviceFrameStyle,
        scale: CGFloat
    ) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let outerRect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        ctx.clear(outerRect)
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)

        let outerPath = FrameCompositor.continuousRoundedRectPath(
            rect: outerRect,
            cornerRadius: layout.outerCornerRadius
        )
        ctx.saveGState()
        ctx.addPath(outerPath)
        ctx.clip()

        let isDark = style.appearance == .dark

        switch style.kind {
        case .none:
            break

        case .macOSWindow:
            drawWindowChrome(
                in: ctx,
                outerRect: outerRect,
                contentRect: layout.contentRect,
                isDark: isDark,
                title: style.title,
                urlText: nil,
                isBrowser: false,
                scale: scale
            )

        case .minimalBrowser:
            drawWindowChrome(
                in: ctx,
                outerRect: outerRect,
                contentRect: layout.contentRect,
                isDark: isDark,
                title: style.title,
                urlText: style.urlText,
                isBrowser: true,
                scale: scale
            )

        case .bezel:
            drawBezelBackdrop(
                in: ctx,
                outerRect: outerRect,
                contentRect: layout.contentRect,
                isDark: isDark,
                scale: scale
            )
        }

        ctx.restoreGState()
        return ctx.makeImage()
    }

    private static func drawWindowChrome(
        in ctx: CGContext,
        outerRect: CGRect,
        contentRect: CGRect,
        isDark: Bool,
        title: String,
        urlText: String?,
        isBrowser: Bool,
        scale: CGFloat
    ) {
        let barHeight = outerRect.height - contentRect.height
        let barRect = CGRect(x: 0, y: contentRect.maxY, width: outerRect.width, height: barHeight)

        // Base window interior fill (prevents transparent seams around video).
        if isDark {
            ctx.setFillColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1.0)
        } else {
            ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
        }
        ctx.fill(outerRect)

        // Subtle vertical gradient across the title/browser bar.
        let topColor = isDark
            ? CGColor(red: 0.21, green: 0.21, blue: 0.23, alpha: 1.0)
            : CGColor(red: 0.97, green: 0.97, blue: 0.975, alpha: 1.0)
        let bottomColor = isDark
            ? CGColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1.0)
            : CGColor(red: 0.91, green: 0.91, blue: 0.92, alpha: 1.0)
        if let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [topColor, bottomColor] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.saveGState()
            ctx.clip(to: barRect)
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: barRect.midX, y: barRect.maxY),
                end: CGPoint(x: barRect.midX, y: barRect.minY),
                options: []
            )
            ctx.restoreGState()
        }

        // Traffic light dots on the left.
        let dotDiameter = max(5.0, min(12.0 * scale, barHeight * 0.34))
        let dotRadius = dotDiameter / 2.0
        let dotSpacing = dotDiameter * 1.65
        let leftMargin = max(dotDiameter * 1.1, min(16.0 * scale, barRect.width * 0.08))
        let centerY = barRect.midY

        let trafficLights: [(CGFloat, CGFloat, CGFloat)] = [
            (1.0, 0.373, 0.337), // #FF5F56 red
            (1.0, 0.741, 0.180), // #FFBD2E yellow
            (0.153, 0.788, 0.247), // #27C93F green
        ]
        for (index, rgb) in trafficLights.enumerated() {
            let cx = leftMargin + dotRadius + CGFloat(index) * dotSpacing
            let dotRect = CGRect(x: cx - dotRadius, y: centerY - dotRadius, width: dotDiameter, height: dotDiameter)
            ctx.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1.0)
            ctx.fillEllipse(in: dotRect)
            ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: isDark ? 0.28 : 0.14)
            ctx.setLineWidth(max(0.5, 0.75 * scale))
            ctx.strokeEllipse(in: dotRect)
        }

        if isBrowser {
            // Subtle back/forward chevrons next to traffic lights if bar is wide enough.
            let navStartX = leftMargin + dotDiameter + dotSpacing * 2.0 + max(10, 14 * scale)
            let chevronColor = isDark
                ? CGColor(red: 0.65, green: 0.65, blue: 0.68, alpha: 0.65)
                : CGColor(red: 0.38, green: 0.38, blue: 0.42, alpha: 0.65)

            if barRect.width > navStartX * 3.0 {
                let chH = dotDiameter * 0.68
                let chW = chH * 0.55
                ctx.saveGState()
                ctx.setStrokeColor(chevronColor)
                ctx.setLineWidth(max(1.0, 1.4 * scale))
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)

                // Back chevron '<'
                ctx.move(to: CGPoint(x: navStartX + chW, y: centerY + chH * 0.5))
                ctx.addLine(to: CGPoint(x: navStartX, y: centerY))
                ctx.addLine(to: CGPoint(x: navStartX + chW, y: centerY - chH * 0.5))
                ctx.strokePath()

                // Forward chevron '>'
                let fwdX = navStartX + chW + max(8, 12 * scale)
                ctx.move(to: CGPoint(x: fwdX, y: centerY + chH * 0.5))
                ctx.addLine(to: CGPoint(x: fwdX + chW, y: centerY))
                ctx.addLine(to: CGPoint(x: fwdX, y: centerY - chH * 0.5))
                ctx.strokePath()
                ctx.restoreGState()
            }

            // Centered URL address pill.
            let pillWidth = max(48, min(barRect.width * 0.46, 460 * scale))
            let pillHeight = max(12, barHeight * 0.58)
            let pillRect = CGRect(
                x: (barRect.width - pillWidth) / 2.0,
                y: centerY - pillHeight / 2.0,
                width: pillWidth,
                height: pillHeight
            )
            let pillPath = FrameCompositor.continuousRoundedRectPath(
                rect: pillRect,
                cornerRadius: pillHeight * 0.34
            )

            ctx.saveGState()
            if isDark {
                ctx.setFillColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 0.92)
            } else {
                ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.88)
            }
            ctx.addPath(pillPath)
            ctx.fillPath()

            ctx.setStrokeColor(
                red: isDark ? 1.0 : 0.0,
                green: isDark ? 1.0 : 0.0,
                blue: isDark ? 1.0 : 0.0,
                alpha: isDark ? 0.10 : 0.08
            )
            ctx.setLineWidth(max(0.5, 1.0 * scale))
            ctx.addPath(pillPath)
            ctx.strokePath()
            ctx.restoreGState()

            let label = (urlText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty {
                drawCenteredChromeLabel(
                    label,
                    in: ctx,
                    bounds: pillRect.insetBy(dx: max(6, 10 * scale), dy: 0),
                    fontSize: max(7, min(12.5 * scale, pillHeight * 0.56)),
                    isDark: isDark
                )
            }
        } else {
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTitle.isEmpty {
                let inset = leftMargin + dotDiameter * 4.0
                let labelBounds = CGRect(
                    x: inset,
                    y: barRect.minY,
                    width: max(0, barRect.width - inset * 2.0),
                    height: barRect.height
                )
                if labelBounds.width > 20 {
                    drawCenteredChromeLabel(
                        trimmedTitle,
                        in: ctx,
                        bounds: labelBounds,
                        fontSize: max(7, min(13.0 * scale, barHeight * 0.42)),
                        isDark: isDark
                    )
                }
            }
        }

        // Crisp 1px divider below title/browser bar.
        let dividerHeight = max(1.0, (1.0 * scale).rounded())
        ctx.setFillColor(
            red: isDark ? 0.0 : 0.0,
            green: isDark ? 0.0 : 0.0,
            blue: isDark ? 0.0 : 0.0,
            alpha: isDark ? 0.45 : 0.12
        )
        ctx.fill(CGRect(x: 0, y: contentRect.maxY, width: outerRect.width, height: dividerHeight))
    }

    private static func drawBezelBackdrop(
        in ctx: CGContext,
        outerRect: CGRect,
        contentRect: CGRect,
        isDark: Bool,
        scale: CGFloat
    ) {
        // Anodized metallic bezel gradient.
        let topColor = isDark
            ? CGColor(red: 0.16, green: 0.165, blue: 0.18, alpha: 1.0)
            : CGColor(red: 0.92, green: 0.915, blue: 0.905, alpha: 1.0)
        let bottomColor = isDark
            ? CGColor(red: 0.09, green: 0.095, blue: 0.105, alpha: 1.0)
            : CGColor(red: 0.83, green: 0.825, blue: 0.815, alpha: 1.0)
        if let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [topColor, bottomColor] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: outerRect.midX, y: outerRect.maxY),
                end: CGPoint(x: outerRect.midX, y: outerRect.minY),
                options: []
            )
        }

        // Subtle recessed inner display well behind video content.
        ctx.setFillColor(red: 0.02, green: 0.02, blue: 0.025, alpha: 1.0)
        ctx.fill(contentRect)

        // Subtle centered camera lens dot in the top bezel.
        let topBandHeight = outerRect.maxY - contentRect.maxY
        let cameraDiameter = max(3.0, min(6.0 * scale, topBandHeight * 0.34))
        let cameraRect = CGRect(
            x: outerRect.midX - cameraDiameter / 2.0,
            y: contentRect.maxY + (topBandHeight - cameraDiameter) / 2.0,
            width: cameraDiameter,
            height: cameraDiameter
        )
        ctx.setFillColor(
            red: isDark ? 0.04 : 0.22,
            green: isDark ? 0.045 : 0.23,
            blue: isDark ? 0.06 : 0.25,
            alpha: 1.0
        )
        ctx.fillEllipse(in: cameraRect)

        let glintSize = cameraDiameter * 0.32
        let glintRect = CGRect(
            x: cameraRect.midX - glintSize * 0.2,
            y: cameraRect.midY + glintSize * 0.1,
            width: glintSize,
            height: glintSize
        )
        ctx.setFillColor(red: 0.32, green: 0.45, blue: 0.68, alpha: 0.65)
        ctx.fillEllipse(in: glintRect)
    }

    private static func drawOverlay(
        width: Int,
        height: Int,
        layout: DeviceFrameLayout,
        style: DeviceFrameStyle,
        scale: CGFloat
    ) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let outerRect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        ctx.clear(outerRect)
        ctx.setShouldAntialias(true)

        let isDark = style.appearance == .dark
        let lineWidth = max(1.0, (1.5 * scale).rounded())
        let strokeRect = outerRect.insetBy(dx: lineWidth / 2.0, dy: lineWidth / 2.0)
        let strokePath = FrameCompositor.continuousRoundedRectPath(
            rect: strokeRect,
            cornerRadius: max(0, layout.outerCornerRadius - lineWidth / 2.0)
        )

        ctx.setStrokeColor(
            red: isDark ? 1.0 : 0.0,
            green: isDark ? 1.0 : 0.0,
            blue: isDark ? 1.0 : 0.0,
            alpha: isDark ? 0.16 : 0.12
        )
        ctx.setLineWidth(lineWidth)
        ctx.addPath(strokePath)
        ctx.strokePath()

        if style.kind == .bezel {
            let innerRimRect = layout.contentRect.insetBy(dx: -0.5, dy: -0.5)
            let innerRimPath = FrameCompositor.continuousRoundedRectPath(
                rect: innerRimRect,
                cornerRadius: layout.innerCornerRadius
            )
            ctx.setStrokeColor(
                red: isDark ? 1.0 : 0.0,
                green: isDark ? 1.0 : 0.0,
                blue: isDark ? 1.0 : 0.0,
                alpha: isDark ? 0.10 : 0.16
            )
            ctx.setLineWidth(max(0.75, 1.0 * scale))
            ctx.addPath(innerRimPath)
            ctx.strokePath()
        }

        return ctx.makeImage()
    }

    private static func drawCenteredChromeLabel(
        _ text: String,
        in ctx: CGContext,
        bounds: CGRect,
        fontSize: CGFloat,
        isDark: Bool
    ) {
        let font = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        let color = isDark
            ? CGColor(red: 0.86, green: 0.86, blue: 0.89, alpha: 0.88)
            : CGColor(red: 0.24, green: 0.24, blue: 0.27, alpha: 0.88)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        let drawX = bounds.midX - min(lineWidth, bounds.width) / 2.0
        let drawY = bounds.midY - (ascent - descent) / 2.0

        ctx.saveGState()
        ctx.clip(to: bounds)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: drawX, y: drawY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private static func applyMask(_ image: CIImage, mask: CIImage) -> CIImage {
        guard let blend = CIFilter(name: "CIBlendWithMask") else {
            return image
        }
        blend.setValue(image, forKey: kCIInputImageKey)
        blend.setValue(CIImage.empty(), forKey: kCIInputBackgroundImageKey)
        blend.setValue(mask, forKey: kCIInputMaskImageKey)
        return blend.outputImage ?? image
    }
}
