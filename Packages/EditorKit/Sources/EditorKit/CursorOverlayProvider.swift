// Packages/EditorKit/Sources/EditorKit/CursorOverlayProvider.swift

import CoreGraphics
import CoreImage
import EffectsKit
import Foundation

public final class CursorOverlayProvider: Sendable {
    private static let clickDuration: TimeInterval = 0.13
    private static let clickMinScale: Double = 0.8

    /// Only pauses at least this long hide the cursor.
    static let idleThreshold: TimeInterval = 1.5
    /// The cursor starts fading this long after it last moved…
    static let idleFadeDelay: TimeInterval = 0.1
    /// …and fades out (and back in before it moves again) over this long.
    static let idleFadeDuration: TimeInterval = 0.3

    /// Normalized distance below which two positions count as the same.
    private static let stillDistance = 0.0005
    private static let stillDistanceSq = stillDistance * stillDistance

    /// Click ripple: grows in while the button goes down, holds while it's
    /// held, then widens and fades after release.
    static let ripplePressDuration: TimeInterval = 0.2
    static let rippleReleaseDuration: TimeInterval = 0.2
    /// Used when a recording has no release events (older telemetry).
    static let assumedPressLength: TimeInterval = 0.1

    /// Reference raster resolution for pre-rendered themed vector cursors.
    private static let themedCursorRenderSize: CGFloat = 128

    /// Visual style configuration for cursor scale, pointer theme, and click ripple.
    public let styleConfig: CursorStyleConfig

    private let clicks: [CursorEvent]
    /// Release time for each click, aligned with `clicks`.
    private let releases: [TimeInterval]
    /// Pauses in pointer activity long enough to hide the cursor, as (last activity, next activity).
    private let idleGaps: [(start: TimeInterval, end: TimeInterval)]
    /// Pre-rendered high-resolution CGImage and cached CIImage when `styleConfig.pointerStyle != .classic`.
    private let themedCursorCGImage: CGImage?
    private let themedCursorCIImage: CIImage?
    private let shapeChanges: [(timestamp: TimeInterval, shape: CursorShape)]

    /// - Parameters:
    ///   - events: Raw cursor telemetry events (sorted if needed).
    ///   - hidesIdleCursor: Fade the cursor out while the mouse is still
    ///     (including while typing) and back in just before it moves again.
    ///   - styleConfig: Cursor pointer theme, scale multiplier (1.0x–2.5x), and click ripple styling.
    public convenience init(
        events: [CursorEvent],
        hidesIdleCursor: Bool = false,
        styleConfig: CursorStyleConfig = .default
    ) {
        let sorted = SortedCursorTelemetry.isSortedByTimestamp(events)
            ? events
            : events.sorted { $0.timestamp < $1.timestamp }
        self.init(sortedEvents: sorted, hidesIdleCursor: hidesIdleCursor, styleConfig: styleConfig)
    }

    /// Initializes from an already timestamp-sorted telemetry snapshot without re-sorting.
    public convenience init(
        sortedTelemetry: SortedCursorTelemetry,
        hidesIdleCursor: Bool = false,
        styleConfig: CursorStyleConfig = .default
    ) {
        self.init(
            sortedEvents: sortedTelemetry.events,
            hidesIdleCursor: hidesIdleCursor,
            styleConfig: styleConfig
        )
    }

    /// Initializes from an already timestamp-sorted event stream in a single linear pass.
    public init(
        sortedEvents: [CursorEvent],
        hidesIdleCursor: Bool = false,
        styleConfig: CursorStyleConfig = .default
    ) {
        var clicks: [CursorEvent] = []
        var ups: [TimeInterval] = []
        var gaps: [(start: TimeInterval, end: TimeInterval)] = []
        var shapeChanges: [(timestamp: TimeInterval, shape: CursorShape)] = []
        var lastActivityTime: TimeInterval = 0

        for index in sortedEvents.indices {
            let event = sortedEvents[index]
            switch event.type {
            case .leftClick, .rightClick:
                clicks.append(event)
            case .mouseUp:
                ups.append(event.timestamp)
            case .move, .keyDown:
                break
            }

            if let shape = event.shape {
                shapeChanges.append((event.timestamp, shape))
            }

            if hidesIdleCursor, Self.isPointerActivity(at: index, in: sortedEvents) {
                if event.timestamp - lastActivityTime >= Self.idleThreshold {
                    gaps.append((start: lastActivityTime, end: event.timestamp))
                }
                lastActivityTime = event.timestamp
            }
        }

        self.styleConfig = styleConfig
        self.clicks = clicks
        self.releases = Self.matchReleases(for: clicks, ups: ups)
        self.shapeChanges = shapeChanges

        if hidesIdleCursor {
            // The start of the recording counts as activity, so a cursor that never
            // moves (or only types) fades like any other pause.
            gaps.append((start: lastActivityTime, end: .infinity))
            self.idleGaps = gaps
        } else {
            self.idleGaps = []
        }

        let renderedCGImage = styleConfig.pointerStyle == .classic
            ? nil
            : Self.renderPointerCGImage(
                style: styleConfig.pointerStyle,
                pixelSize: Int(Self.themedCursorRenderSize),
                accentColor: styleConfig.clickRippleColor
            )
        self.themedCursorCGImage = renderedCGImage
        self.themedCursorCIImage = renderedCGImage.map { CIImage(cgImage: $0) }
    }

    private init(
        clicks: [CursorEvent],
        releases: [TimeInterval],
        idleGaps: [(start: TimeInterval, end: TimeInterval)],
        shapeChanges: [(timestamp: TimeInterval, shape: CursorShape)],
        styleConfig: CursorStyleConfig,
        themedCursorCGImage: CGImage?,
        themedCursorCIImage: CIImage?
    ) {
        self.clicks = clicks
        self.releases = releases
        self.idleGaps = idleGaps
        self.shapeChanges = shapeChanges
        self.styleConfig = styleConfig
        self.themedCursorCGImage = themedCursorCGImage
        self.themedCursorCIImage = themedCursorCIImage
    }

    /// Returns a provider with updated `hidesIdleCursor`, reusing previously extracted
    /// click and release timelines (and skipping idle scanning completely when disabled).
    public func updatingHidesIdleCursor(
        _ hidesIdleCursor: Bool,
        sortedEvents: [CursorEvent]
    ) -> CursorOverlayProvider {
        guard hidesIdleCursor else {
            return CursorOverlayProvider(
                clicks: clicks,
                releases: releases,
                idleGaps: [],
                shapeChanges: shapeChanges,
                styleConfig: styleConfig,
                themedCursorCGImage: themedCursorCGImage,
                themedCursorCIImage: themedCursorCIImage
            )
        }
        return CursorOverlayProvider(
            clicks: clicks,
            releases: releases,
            idleGaps: Self.computeIdleGaps(fromSortedEvents: sortedEvents),
            shapeChanges: shapeChanges,
            styleConfig: styleConfig,
            themedCursorCGImage: themedCursorCGImage,
            themedCursorCIImage: themedCursorCIImage
        )
    }

    /// Returns a provider with updated `styleConfig`, reusing all click, release, and idle timelines.
    public func updatingStyleConfig(_ newStyleConfig: CursorStyleConfig) -> CursorOverlayProvider {
        let nextCGImage: CGImage?
        let nextCIImage: CIImage?
        if newStyleConfig.pointerStyle == .classic {
            nextCGImage = nil
            nextCIImage = nil
        } else if newStyleConfig.pointerStyle == styleConfig.pointerStyle
                    && newStyleConfig.clickRippleColor == styleConfig.clickRippleColor,
                  let existing = themedCursorCGImage {
            nextCGImage = existing
            nextCIImage = themedCursorCIImage ?? CIImage(cgImage: existing)
        } else {
            nextCGImage = Self.renderPointerCGImage(
                style: newStyleConfig.pointerStyle,
                pixelSize: Int(Self.themedCursorRenderSize),
                accentColor: newStyleConfig.clickRippleColor
            )
            nextCIImage = nextCGImage.map { CIImage(cgImage: $0) }
        }
        return CursorOverlayProvider(
            clicks: clicks,
            releases: releases,
            idleGaps: idleGaps,
            shapeChanges: shapeChanges,
            styleConfig: newStyleConfig,
            themedCursorCGImage: nextCGImage,
            themedCursorCIImage: nextCIImage
        )
    }

    /// Clamped cursor scale multiplier in `[CursorStyleConfig.minScale, CursorStyleConfig.maxScale]` (`1.0 ... 2.5`).
    public var clampedCursorScale: Double {
        let raw = styleConfig.scale.isFinite ? styleConfig.scale : CursorStyleConfig.minScale
        return min(max(raw, CursorStyleConfig.minScale), CursorStyleConfig.maxScale)
    }

    /// Combined cursor scale multiplier (`clampedCursorScale * clickScale(at: time)`).
    public func effectiveScale(at time: TimeInterval) -> Double {
        clampedCursorScale * clickScale(at: time)
    }

    private static func matchReleases(
        for clicks: [CursorEvent],
        ups: [TimeInterval]
    ) -> [TimeInterval] {
        // Two-pointer sweep matches each click to its release in O(C + U_up).
        var releases: [TimeInterval] = []
        releases.reserveCapacity(clicks.count)
        var upIndex = 0
        for (index, click) in clicks.enumerated() {
            let nextClick = index + 1 < clicks.count ? clicks[index + 1].timestamp : .infinity
            while upIndex < ups.count && ups[upIndex] < click.timestamp {
                upIndex += 1
            }
            if upIndex < ups.count && ups[upIndex] < nextClick {
                releases.append(ups[upIndex])
            } else {
                releases.append(click.timestamp + Self.assumedPressLength)
            }
        }
        return releases
    }

    private static func isPointerActivity(at index: Int, in sortedEvents: [CursorEvent]) -> Bool {
        let event = sortedEvents[index]
        guard event.type != .keyDown, event.timestamp > 0 else { return false }
        // The cursor changing shape under a still mouse isn't activity.
        guard event.type == .move, event.shape != nil, index > 0 else { return true }
        let previous = sortedEvents[index - 1]
        let dx = event.x - previous.x
        let dy = event.y - previous.y
        return (dx * dx + dy * dy) > Self.stillDistanceSq
    }

    private static func computeIdleGaps(
        fromSortedEvents sortedEvents: [CursorEvent]
    ) -> [(start: TimeInterval, end: TimeInterval)] {
        var gaps: [(start: TimeInterval, end: TimeInterval)] = []
        var lastActivityTime: TimeInterval = 0
        for index in sortedEvents.indices where isPointerActivity(at: index, in: sortedEvents) {
            let timestamp = sortedEvents[index].timestamp
            if timestamp - lastActivityTime >= Self.idleThreshold {
                gaps.append((start: lastActivityTime, end: timestamp))
            }
            lastActivityTime = timestamp
        }
        gaps.append((start: lastActivityTime, end: .infinity))
        return gaps
    }

    public func clickScale(at time: TimeInterval) -> Double {
        guard let index = lastIndex(in: clicks, atOrBefore: time, timestamp: \.timestamp) else { return 1.0 }
        let elapsed = time - clicks[index].timestamp
        guard elapsed <= Self.clickDuration else { return 1.0 }
        let progress = elapsed / Self.clickDuration
        return Self.clickMinScale + (1.0 - Self.clickMinScale) * smoothstep(progress)
    }

    /// The ripple at `time` as a radius (fraction of the full radius) and opacity, or `nil`.
    public func ripple(at time: TimeInterval) -> (radius: Double, opacity: Double)? {
        guard styleConfig.clickRippleEnabled else { return nil }
        guard let index = lastIndex(in: clicks, atOrBefore: time, timestamp: \.timestamp) else { return nil }
        let down = clicks[index].timestamp
        let pressed = down + Self.ripplePressDuration
        let released = max(releases[index], pressed)
        if time < pressed {
            return (0.6 + 0.4 * smoothstep((time - down) / Self.ripplePressDuration), 1)
        }
        if time < released { return (1, 1) }
        let fade = (time - released) / Self.rippleReleaseDuration
        guard fade < 1 else { return nil }
        return (1 + 0.5 * smoothstep(fade), 1 - smoothstep(fade))
    }

    /// A soft disc for the ripple using `styleConfig.clickRippleRadius`, centred on the origin,
    /// or `nil` when there is none or ripples are disabled.
    public func rippleImage(at time: TimeInterval) -> CIImage? {
        let baseRadius = styleConfig.clickRippleRadius.isFinite ? styleConfig.clickRippleRadius : 28.0
        return rippleImage(at: time, fullRadius: CGFloat(max(0, baseRadius)))
    }

    /// A soft disc for the ripple, centred on the origin, or `nil` when there is none.
    /// - Parameter fullRadius: Radius in source pixels at the ripple's full size.
    public func rippleImage(at time: TimeInterval, fullRadius: CGFloat) -> CIImage? {
        guard styleConfig.clickRippleEnabled, fullRadius > 0 else { return nil }
        guard let ripple = ripple(at: time) else { return nil }

        let intensity = min(max(styleConfig.clickRippleIntensity.isFinite ? styleConfig.clickRippleIntensity : 0.35, 0.0), 1.0)
        let color = styleConfig.clickRippleColor
        let colorAlpha = min(max(color.alpha.isFinite ? color.alpha : 1.0, 0.0), 1.0)
        let alpha = CGFloat(intensity * colorAlpha * ripple.opacity)
        guard alpha > 1e-4 else { return nil }

        let r = CGFloat(min(max(color.red, 0.0), 1.0))
        let g = CGFloat(min(max(color.green, 0.0), 1.0))
        let b = CGFloat(min(max(color.blue, 0.0), 1.0))
        let radius = fullRadius * CGFloat(ripple.radius)

        let gradient = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: 0, y: 0),
            "inputRadius0": radius * 0.82,
            "inputRadius1": radius,
            "inputColor0": CIColor(red: r, green: g, blue: b, alpha: alpha),
            "inputColor1": CIColor(red: r, green: g, blue: b, alpha: 0),
        ])
        return gradient?.outputImage?.cropped(to: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
    }

    /// 1 when the cursor is fully shown, 0 when hidden.
    public func opacity(at time: TimeInterval) -> Double {
        guard let index = lastIndex(in: idleGaps, atOrBefore: time, timestamp: \.start) else { return 1 }
        let gap = idleGaps[index]
        guard time < gap.end else { return 1 }
        let fadeOutStart = gap.start + Self.idleFadeDelay
        let fadeOut = (time - fadeOutStart) / Self.idleFadeDuration
        let fadeIn = (gap.end - time) / Self.idleFadeDuration
        return 1 - smoothstep(min(fadeOut, fadeIn))
    }

    /// Renders a vector pointer `CIImage` for any `CursorPointerStyle` at the requested size.
    public static func renderPointerImage(
        style: CursorPointerStyle,
        pointSize: CGFloat = 32,
        accentColor: CodableColor = CursorStyleConfig.default.clickRippleColor
    ) -> CIImage {
        let clampedSize = max(8, pointSize)
        let pixelSize = max(16, Int((clampedSize * 2).rounded(.up)))
        guard let cgImage = renderPointerCGImage(style: style, pixelSize: pixelSize, accentColor: accentColor) else {
            return CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: clampedSize, height: clampedSize))
        }
        let scale = clampedSize / CGFloat(pixelSize)
        return CIImage(cgImage: cgImage)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    /// Renders a pointer `CIImage` matching this provider's `styleConfig.pointerStyle`.
    public func pointerImage(pointSize: CGFloat = 32) -> CIImage {
        if let cgImage = themedCursorCGImage, let ciImage = themedCursorCIImage {
            let clampedSize = max(8, pointSize)
            let scale = clampedSize / CGFloat(cgImage.width)
            return ciImage
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        return Self.renderPointerImage(
            style: styleConfig.pointerStyle,
            pointSize: pointSize,
            accentColor: styleConfig.clickRippleColor
        )
    }

    private func lastIndex<T>(
        in elements: [T],
        atOrBefore time: TimeInterval,
        timestamp: (T) -> TimeInterval
    ) -> Int? {
        guard !elements.isEmpty, timestamp(elements[0]) <= time else { return nil }
        var lo = 0
        var hi = elements.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if timestamp(elements[mid]) <= time {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    /// `.arrow` before the first recorded shape, and for recordings without shapes.
    public func shape(at time: TimeInterval) -> CursorShape {
        var low = 0
        var high = shapeChanges.count
        while low < high {
            let middle = (low + high) / 2
            if shapeChanges[middle].timestamp <= time { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? shapeChanges[low - 1].shape : .arrow
    }

    /// The sprite for the cursor's shape at `time`, styled like `styledCursor(_:at:)`.
    public func styledCursor(
        at time: TimeInterval, sprites: CursorSpriteBank
    ) -> (image: CIImage, hotspot: CGPoint)? {
        let sprite = sprites.sprite(for: shape(at: time))
        return styledCursor(sprite.image, at: time).map { ($0, sprite.hotspot) }
    }

    /// The cursor image as it should be drawn at `time` (configured pointer theme,
    /// configured cursor scale `1.0x–2.5x`, click squeeze, and idle fade applied),
    /// or `nil` when it is fully hidden.
    public func styledCursor(_ cursor: CIImage, at time: TimeInterval) -> CIImage? {
        let alpha = CGFloat(opacity(at: time))
        guard alpha > 0 else { return nil }

        var image: CIImage
        if styleConfig.pointerStyle == .classic {
            image = cursor
        } else {
            let baseSize = max(16, max(cursor.extent.width, cursor.extent.height))
            image = pointerImage(pointSize: baseSize)
        }

        let scale = CGFloat(effectiveScale(at: time))
        if abs(scale - 1.0) > 1e-6 {
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }

        if alpha < 1 {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: alpha, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: alpha, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: alpha, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha),
            ])
        }
        return image
    }

    private func smoothstep(_ t: Double) -> Double {
        let c = max(0, min(1, t))
        return c * c * (3 - 2 * c)
    }

    // MARK: - Vector pointer rendering

    private static func renderPointerCGImage(
        style: CursorPointerStyle,
        pixelSize: Int,
        accentColor: CodableColor
    ) -> CGImage? {
        let size = max(16, pixelSize)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: size * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        let s = CGFloat(size)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // CoreGraphics context has bottom-left origin matching CoreImage.
        // Tip / hotspot sits near top-left for arrow pointers, centered for circular styles.
        switch style {
        case .classic:
            let path = CGMutablePath()
            path.move(to: CGPoint(x: s * 0.16, y: s * 0.88))
            path.addLine(to: CGPoint(x: s * 0.16, y: s * 0.20))
            path.addLine(to: CGPoint(x: s * 0.34, y: s * 0.36))
            path.addLine(to: CGPoint(x: s * 0.48, y: s * 0.12))
            path.addLine(to: CGPoint(x: s * 0.59, y: s * 0.18))
            path.addLine(to: CGPoint(x: s * 0.45, y: s * 0.42))
            path.addLine(to: CGPoint(x: s * 0.68, y: s * 0.42))
            path.closeSubpath()

            ctx.setShadow(
                offset: CGSize(width: 0, height: -s * 0.03),
                blur: s * 0.06,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35)
            )
            ctx.addPath(path)
            ctx.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0))
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1.0))
            ctx.setLineWidth(s * 0.055)
            ctx.setLineJoin(.round)
            ctx.drawPath(using: .fillStroke)

        case .modern:
            let path = CGMutablePath()
            path.move(to: CGPoint(x: s * 0.16, y: s * 0.88))
            path.addLine(to: CGPoint(x: s * 0.24, y: s * 0.22))
            path.addLine(to: CGPoint(x: s * 0.45, y: s * 0.42))
            path.addLine(to: CGPoint(x: s * 0.78, y: s * 0.48))
            path.closeSubpath()

            ctx.setShadow(
                offset: CGSize(width: 0, height: -s * 0.03),
                blur: s * 0.07,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.32)
            )
            ctx.addPath(path)
            ctx.setFillColor(CGColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 0.96))
            ctx.setStrokeColor(CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 0.98))
            ctx.setLineWidth(s * 0.06)
            ctx.setLineJoin(.round)
            ctx.drawPath(using: .fillStroke)

        case .circle:
            let inset = s * 0.16
            let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
            let r = CGFloat(min(max(accentColor.red, 0), 1))
            let g = CGFloat(min(max(accentColor.green, 0), 1))
            let b = CGFloat(min(max(accentColor.blue, 0), 1))

            ctx.setShadow(
                offset: CGSize(width: 0, height: -s * 0.02),
                blur: s * 0.05,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.28)
            )
            ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 0.28))
            ctx.fillEllipse(in: rect)
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
            ctx.setLineWidth(s * 0.075)
            ctx.strokeEllipse(in: rect)

        case .dot:
            let inset = s * 0.22
            let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
            let r = CGFloat(min(max(accentColor.red, 0), 1))
            let g = CGFloat(min(max(accentColor.green, 0), 1))
            let b = CGFloat(min(max(accentColor.blue, 0), 1))

            ctx.setShadow(
                offset: CGSize(width: 0, height: -s * 0.02),
                blur: s * 0.06,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35)
            )
            ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 0.96))
            ctx.fillEllipse(in: rect)
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
            ctx.setLineWidth(s * 0.07)
            ctx.strokeEllipse(in: rect)
        }

        return ctx.makeImage()
    }
}
