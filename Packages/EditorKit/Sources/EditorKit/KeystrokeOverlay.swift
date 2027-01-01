// Packages/EditorKit/Sources/EditorKit/KeystrokeOverlay.swift

import CoreGraphics
import CoreImage
import CoreText
import EffectsKit
import Foundation
import os

// MARK: - Style

public enum KeystrokeOverlayPosition: String, Codable, CaseIterable, Sendable {
    case bottomCenter
    case bottomLeft
    case bottomRight
    case topCenter
}

public enum KeystrokeOverlaySize: String, Codable, CaseIterable, Sendable {
    case small
    case medium
    case large

    /// Font size relative to the canvas's short side.
    var fontFraction: CGFloat {
        switch self {
        case .small: 0.024
        case .medium: 0.032
        case .large: 0.042
        }
    }
}

public enum KeystrokeOverlayAppearance: String, Codable, CaseIterable, Sendable {
    case dark
    case light
    case accent
}

/// How recorded keystrokes are drawn over the recording.
public struct KeystrokeOverlayStyle: Codable, Sendable, Equatable {
    public enum Presentation: String, Codable, Sendable { case classic, keycaps }
    public var presentation: Presentation
    public var showsKeyNames: Bool
    public var extraScale: Double
    public var enabled: Bool
    /// Leaves out keys pressed without ⌘ or ⌃.
    public var shortcutsOnly: Bool
    public var position: KeystrokeOverlayPosition
    public var size: KeystrokeOverlaySize
    public var appearance: KeystrokeOverlayAppearance

    public init(
        enabled: Bool = true,
        shortcutsOnly: Bool = false,
        position: KeystrokeOverlayPosition = .bottomCenter,
        size: KeystrokeOverlaySize = .medium,
        appearance: KeystrokeOverlayAppearance = .dark,
        presentation: Presentation = .classic, showsKeyNames: Bool = true, extraScale: Double = 1
    ) {
        self.presentation = presentation
        self.showsKeyNames = showsKeyNames
        self.extraScale = extraScale
        self.enabled = enabled
        self.shortcutsOnly = shortcutsOnly
        self.position = position
        self.size = size
        self.appearance = appearance
    }

    public static let `default` = KeystrokeOverlayStyle()
    public static let newProject = KeystrokeOverlayStyle(size: .large, presentation: .keycaps)

    private enum CodingKeys: CodingKey {
        case enabled, shortcutsOnly, position, size, appearance, presentation, showsKeyNames, extraScale
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(shortcutsOnly, forKey: .shortcutsOnly)
        try c.encode(position, forKey: .position)
        try c.encode(size, forKey: .size)
        try c.encode(appearance, forKey: .appearance)
        if presentation != .classic { try c.encode(presentation, forKey: .presentation) }
        if !showsKeyNames { try c.encode(false, forKey: .showsKeyNames) }
        if extraScale != 1 { try c.encode(extraScale, forKey: .extraScale) }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = Self.default
        presentation = (try? c.decode(Presentation.self, forKey: .presentation)) ?? .classic
        showsKeyNames = (try? c.decode(Bool.self, forKey: .showsKeyNames)) ?? true
        extraScale = min(1.3, max(1, (try? c.decode(Double.self, forKey: .extraScale)) ?? 1))
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
        shortcutsOnly = try c.decodeIfPresent(Bool.self, forKey: .shortcutsOnly) ?? fallback.shortcutsOnly
        position = try c.decodeIfPresent(KeystrokeOverlayPosition.self, forKey: .position) ?? fallback.position
        size = try c.decodeIfPresent(KeystrokeOverlaySize.self, forKey: .size) ?? fallback.size
        appearance = try c.decodeIfPresent(KeystrokeOverlayAppearance.self, forKey: .appearance) ?? fallback.appearance
    }
}

// MARK: - Timeline

/// What the overlay shows at one moment.
public struct ActiveKeystrokeDisplay: Sendable, Equatable {
    public let text: String
    public let opacity: Double
    public let scale: Double
    public let isCommand: Bool
    let press: Int
    let grouped: Bool

    public init(text: String, opacity: Double, scale: Double, isCommand: Bool, press: Int = 0, grouped: Bool = false) {
        self.press = press
        self.grouped = grouped
        self.text = text
        self.opacity = opacity
        self.scale = scale
        self.isCommand = isCommand
    }
}

/// Recorded keystrokes, joined into groups that are shown together.
public struct KeystrokeTimeline: Sendable, Equatable {
    static let maximumGap: TimeInterval = 0.9
    static let maximumGroupLength = 12
    static let fadeInDuration: TimeInterval = 0.10
    static let holdDuration: TimeInterval = 1.40
    static let fadeOutDuration: TimeInterval = 0.35

    /// In the order they were pressed, without empty ones.
    public let events: [KeystrokeEvent]
    private let groups: [[KeystrokeEvent]]
    private let shortcutGroups: [[KeystrokeEvent]]

    public init(events: [KeystrokeEvent]) {
        self.events = events.filter { !$0.label.isEmpty }.sorted { $0.timestamp < $1.timestamp }
        groups = Self.makeGroups(self.events)
        shortcutGroups = Self.makeGroups(self.events.filter(\.isCommand))
    }

    public var isEmpty: Bool { events.isEmpty }

    public func hasVisibleEvents(shortcutsOnly: Bool) -> Bool {
        !(shortcutsOnly ? shortcutGroups : groups).isEmpty
    }

    private static func makeGroups(_ events: [KeystrokeEvent]) -> [[KeystrokeEvent]] {
        var groups: [[KeystrokeEvent]] = []
        for event in events {
            if let group = groups.last, let previous = group.last,
               !event.isCommand, !previous.isCommand,
               event.timestamp - previous.timestamp <= maximumGap,
               group.count < maximumGroupLength {
                groups[groups.count - 1].append(event)
            } else {
                groups.append([event])
            }
        }
        return groups
    }

    /// The keys pressed so far in the group visible at `time`. A group gives way as soon as the next starts.
    public func activeDisplay(at time: TimeInterval, shortcutsOnly: Bool) -> ActiveKeystrokeDisplay? {
        let groups = shortcutsOnly ? shortcutGroups : groups
        // Binary search for the last group that has started.
        var low = 0
        var high = groups.count
        while low < high {
            let middle = (low + high) / 2
            if groups[middle][0].timestamp <= time { low = middle + 1 } else { high = middle }
        }
        guard low > 0, let last = groups[low - 1].last else { return nil }
        let group = groups[low - 1]
        let fadeEnd = last.timestamp + Self.holdDuration + Self.fadeOutDuration
        guard time < fadeEnd else { return nil }

        let entry = min(1, (time - group[0].timestamp) / Self.fadeInDuration)
        let exit = min(1, (fadeEnd - time) / Self.fadeOutDuration)
        // Eases out, going slightly past the end before settling.
        let p = entry - 1
        let eased = 1 + 2.70158 * p * p * p + 1.70158 * p * p
        let visible = group.filter { $0.timestamp <= time }
        let phase = min(1, (time - group[0].timestamp) / 0.12)
        return ActiveKeystrokeDisplay(
            text: Self.text(for: visible),
            opacity: min(entry, exit * exit * (3 - 2 * exit)),
            scale: 0.94 + 0.06 * eased,
            isCommand: last.isCommand,
            press: Int((sin(.pi * phase) * 6).rounded()),
            grouped: visible.count > 1
        )
    }

    private static func text(for group: [KeystrokeEvent]) -> String {
        var text = ""
        var previousIsCharacter = true
        for event in group {
            let isCharacter = isSingleCharacter(event.label)
            if !text.isEmpty, !(isCharacter && previousIsCharacter) { text += " " }
            text += event.label
            previousIsCharacter = isCharacter
        }
        return text
    }

    /// `"a"` and `"⇧A"` read as typing; `"F5"` and `"⌥←"` need space around them.
    private static func isSingleCharacter(_ label: String) -> Bool {
        label.count == 1 || (label.count == 2 && label.hasPrefix("⇧"))
    }
}

// MARK: - Renderer

/// Draws keystroke badges, keeping recent ones so that they aren't drawn again for every frame.
public final class KeystrokeOverlayRenderer: @unchecked Sendable {
    public static let shared = KeystrokeOverlayRenderer()

    struct Badge {
        /// The badge with its lower left corner at the origin; its shadow reaches beyond that.
        let image: CIImage
        /// Without the shadow.
        let size: CGSize
        // The last key moves independently of the panel and modifier keys.
        var movingKey: CIImage?
        var step: CGFloat = 0

        func image(press: Int) -> CIImage {
            guard let movingKey else { return image }
            let dy = -(CGFloat(press) * step).rounded()
            return movingKey.transformed(by: .init(translationX: 0, y: dy)).composited(over: image)
        }
    }

    private struct Key: Hashable {
        let text: String
        let caps: [String]?
        let extraScale: Double
        let size: KeystrokeOverlaySize
        let appearance: KeystrokeOverlayAppearance
        let canvasWidth: Int
        let canvasHeight: Int
    }

    private static let cacheLimit = 32
    private let cache = OSAllocatedUnfairLock<[Key: Badge]>(uncheckedState: [:])

    public init() {}

    var cachedBadgeCount: Int { cache.withLockUnchecked { $0.count } }

    /// The lower left corner of a badge, in Core Image's coordinates.
    public static func badgeOrigin(
        badgeSize: CGSize, canvasSize: CGSize, position: KeystrokeOverlayPosition
    ) -> CGPoint {
        let margin = margins(canvasSize: canvasSize)
        let x: CGFloat = switch position {
        case .bottomLeft: margin.width
        case .bottomRight: canvasSize.width - margin.width - badgeSize.width
        case .bottomCenter, .topCenter: (canvasSize.width - badgeSize.width) / 2
        }
        let y: CGFloat = switch position {
        case .topCenter: canvasSize.height - margin.height - badgeSize.height
        case .bottomCenter, .bottomLeft, .bottomRight: margin.height
        }
        return CGPoint(
            x: max(0, min(x, canvasSize.width - badgeSize.width)),
            y: max(0, min(y, canvasSize.height - badgeSize.height))
        )
    }

    static func margins(canvasSize: CGSize) -> CGSize {
        CGSize(width: max(16, canvasSize.width * 0.04), height: max(16, canvasSize.height * 0.055))
    }

    /// Where a badge goes when a caption is shown along the same edge: next to it rather than over it.
    static func badgeOrigin(
        badgeSize: CGSize, canvasSize: CGSize, position: KeystrokeOverlayPosition, avoiding caption: CaptionPlacement?
    ) -> CGPoint {
        var origin = badgeOrigin(badgeSize: badgeSize, canvasSize: canvasSize, position: position)
        guard let caption, (caption.position == .top) == (position == .topCenter) else { return origin }
        let gap: CGFloat = 12
        switch caption.position {
        case .bottom: origin.y = max(origin.y, caption.frame.maxY + gap)
        case .top: origin.y = min(origin.y, caption.frame.minY - gap - badgeSize.height)
        }
        origin.y = max(0, min(origin.y, canvasSize.height - badgeSize.height))
        return origin
    }

    func draw(
        _ display: ActiveKeystrokeDisplay, style: KeystrokeOverlayStyle, over background: CIImage, canvasSize: CGSize,
        avoiding caption: CaptionPlacement? = nil
    ) -> CIImage {
        guard display.opacity > 0,
              let badge = badge(text: display.text, style: style, canvasSize: canvasSize,
                                grouped: display.grouped) else { return background }
        let origin = Self.badgeOrigin(
            badgeSize: badge.size, canvasSize: canvasSize, position: style.position, avoiding: caption
        )
        let center = CGPoint(x: badge.size.width / 2, y: badge.size.height / 2)
        // Whole pixels keep the text sharp.
        var image = badge.image(press: display.press).transformed(
            by: CGAffineTransform(translationX: origin.x.rounded() + center.x, y: origin.y.rounded() + center.y)
                .scaledBy(x: display.scale, y: display.scale)
                .translatedBy(x: -center.x, y: -center.y)
        )
        if display.opacity < 1 {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: display.opacity),
            ])
        }
        return image.composited(over: background).cropped(to: CGRect(origin: .zero, size: canvasSize))
    }

    func badge(text: String, style: KeystrokeOverlayStyle, canvasSize: CGSize,
               grouped: Bool = false) -> Badge? {
        let useCaps = style.presentation == .keycaps && !grouped
        let text = useCaps && text.count == 2 && text.first == "⇧" && text.last?.isUppercase == true
            ? String(text.dropFirst()) : text
        let caps = useCaps ? Self.keycaps(text, names: style.showsKeyNames) : nil
        let key = Key(
            text: text, caps: caps, extraScale: style.extraScale,
            size: style.size, appearance: style.appearance,
            canvasWidth: Int(canvasSize.width.rounded()), canvasHeight: Int(canvasSize.height.rounded())
        )
        if let cached = cache.withLockUnchecked({ $0[key] }) { return cached }
        guard let badge = Self.makeBadge(text: text, style: style, canvasSize: canvasSize, caps: caps) else { return nil }
        cache.withLockUnchecked { cache in
            // Simple cap: clears when full; evict oldest if redrawing ever shows up in a profile.
            if cache.count >= Self.cacheLimit { cache.removeAll() }
            cache[key] = badge
        }
        return badge
    }

    static func keycaps(_ label: String, names: Bool) -> [String]? {
        let modifiers: [Character: String] = ["⌃": "control", "⌥": "option", "⇧": "shift", "⌘": "command"]
        let prefix = label.prefix { modifiers[$0] != nil }
        let key = String(label.dropFirst(prefix.count))
        let functionKey = key.first == "F" && Int(key.dropFirst()).map { (1...24).contains($0) } == true
        guard !key.isEmpty, !prefix.isEmpty || functionKey || "⇥⇤↩⎋⌫⌦↑↓←→".contains(key) else { return nil }
        return prefix.map { names ? "\($0) \(modifiers[$0]!)" : String($0) } + [key]
    }

    private static func keycapBadge(_ keys: [String], colors: Colors, font: CGFloat,
                                    available: CGSize) -> Badge? {
        let gap = font * 1.1
        let padding = font * 0.38
        let height = font * 1.7
        let lines = keys.enumerated().map { index, text in
            makeLine(text, fontSize: index == keys.count - 1 ? font : font * 0.78,
                     color: index == keys.count - 1 ? CGColor(gray: 1, alpha: 1) : colors.text)
        }
        let widths = lines.map { max(font * 1.9, measure($0).width + font * 0.92) }
        let width = widths.reduce(0, +) + CGFloat(keys.count - 1) * gap + 2 * padding
        let totalHeight = height + 2 * padding
        let scale = min(1, available.width / width, available.height / totalHeight)
        let size = CGSize(width: ceil(width * scale), height: ceil(totalHeight * scale))
        let inset = ceil(font * scale * 0.6)
        guard let ctx = CGContext(data: nil, width: Int(size.width + 2 * inset), height: Int(size.height + 2 * inset),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: inset, y: inset)
        drawPanel(in: ctx, size: size, radius: size.height * 0.23, fill: colors.fill, border: colors.border,
                  borderWidth: 1, shadowBlur: font * scale * 0.4, shadowDrop: font * scale * 0.12, shadowInset: inset)
        ctx.scaleBy(x: scale, y: scale)
        func draw(_ line: CTLine, in ctx: CGContext, at x: CGFloat, _ y: CGFloat) {
            let m = measure(line)
            ctx.textPosition = CGPoint(x: x - m.width / 2, y: y - (m.ascent - m.descent) / 2)
            CTLineDraw(line, ctx)
        }
        let plus = makeLine("+", fontSize: font * 0.78, color: colors.text)
        var movingKey: CIImage?
        var x = padding
        for i in lines.indices {
            let last = i == lines.count - 1
            let rect = CGRect(x: x, y: padding, width: widths[i], height: height)
            let bounds = rect.insetBy(dx: -font * 0.04, dy: -font * 0.04)
                .applying(.init(scaleX: scale, y: scale)).integral
            let target: CGContext
            if last {
                guard let cap = CGContext(data: nil, width: Int(bounds.width), height: Int(bounds.height),
                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                cap.translateBy(x: -bounds.minX, y: -bounds.minY)
                cap.scaleBy(x: scale, y: scale)
                target = cap
            } else {
                target = ctx
            }
            let radius = font * 0.34
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            target.setFillColor(last ? CGColor(srgbRed: 0.96, green: 0.49, blue: 0.01, alpha: 1)
                                     : colors.text.copy(alpha: 0.14)!)
            target.setStrokeColor(colors.border)
            target.setLineWidth(font * 0.04)
            target.addPath(path)
            target.drawPath(using: .fillStroke)
            draw(lines[i], in: target, at: rect.midX, rect.midY)
            if last {
                guard let image = target.makeImage() else { return nil }
                movingKey = CIImage(cgImage: image).transformed(by: .init(translationX: bounds.minX, y: bounds.minY))
            } else {
                draw(plus, in: ctx, at: rect.maxX + gap / 2, totalHeight / 2)
            }
            x += widths[i] + gap
        }
        guard let image = ctx.makeImage() else { return nil }
        return Badge(image: CIImage(cgImage: image).transformed(by: .init(translationX: -inset, y: -inset)),
                     size: size, movingKey: movingKey, step: font * 0.025 * scale)
    }

    // MARK: - Drawing

    private static func makeBadge(text: String, style: KeystrokeOverlayStyle, canvasSize: CGSize,
                                  caps: [String]?) -> Badge? {
        let margin = margins(canvasSize: canvasSize)
        let available = CGSize(width: canvasSize.width - 2 * margin.width, height: canvasSize.height - 2 * margin.height)
        guard available.width > 0, available.height > 0 else { return nil }

        let colors = Colors(style.appearance)
        var fontSize = min(96, max(14, min(canvasSize.width, canvasSize.height) * style.size.fontFraction))
        if let caps {
            return keycapBadge(caps, colors: colors, font: fontSize * style.extraScale,
                               available: available)
        }
        var line = makeLine(text, fontSize: fontSize, color: colors.text)
        var size = badgeSize(for: line, fontSize: fontSize)
        // Everything grows with the font, so one step is enough to make a long text fit.
        let fit = min(available.width / size.width, available.height / size.height)
        if fit < 1 {
            fontSize *= fit * 0.97
            line = makeLine(text, fontSize: fontSize, color: colors.text)
            size = badgeSize(for: line, fontSize: fontSize)
        }

        let blur = fontSize * 0.4
        let drop = fontSize * 0.12
        let inset = (blur + drop).rounded(.up) + 1
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil,
            width: Int(size.width + 2 * inset),
            height: Int(size.height + 2 * inset),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.translateBy(x: inset, y: inset)
        drawPanel(
            in: context, size: size, radius: size.height * 0.32, fill: colors.fill, border: colors.border,
            borderWidth: max(1, (fontSize * 0.03).rounded()), shadowBlur: blur, shadowDrop: drop, shadowInset: inset
        )

        let metrics = measure(line)
        context.textPosition = CGPoint(
            x: (size.width - metrics.width) / 2,
            y: (size.height - metrics.ascent + metrics.descent) / 2
        )
        CTLineDraw(line, context)

        guard let image = context.makeImage() else { return nil }
        return Badge(
            image: CIImage(cgImage: image).transformed(by: CGAffineTransform(translationX: -inset, y: -inset)),
            size: size
        )
    }

    /// Draws a rounded panel with a border and a shadow, its lower left corner at the origin.
    /// - Parameter shadowInset: How far the shadow reaches beyond the panel.
    static func drawPanel(
        in context: CGContext, size: CGSize, radius: CGFloat, fill: CGColor, border: CGColor, borderWidth: CGFloat,
        shadowBlur: CGFloat, shadowDrop: CGFloat, shadowInset: CGFloat
    ) {
        let rect = CGRect(origin: .zero, size: size)
        let outline = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // Only outside the panel, where it can't darken the translucent fill.
        context.saveGState()
        context.addRect(rect.insetBy(dx: -shadowInset, dy: -shadowInset))
        context.addPath(outline)
        context.clip(using: .evenOdd)
        context.setShadow(
            offset: CGSize(width: 0, height: -shadowDrop), blur: shadowBlur,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35)
        )
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.addPath(outline)
        context.fillPath()
        context.restoreGState()

        context.setFillColor(fill)
        context.addPath(outline)
        context.fillPath()

        context.setStrokeColor(border)
        context.setLineWidth(borderWidth)
        let innerRadius = max(0, radius - borderWidth / 2)
        context.addPath(CGPath(
            roundedRect: rect.insetBy(dx: borderWidth / 2, dy: borderWidth / 2),
            cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil
        ))
        context.strokePath()
    }

    private struct Colors {
        let fill: CGColor
        let border: CGColor
        let text: CGColor

        init(_ appearance: KeystrokeOverlayAppearance) {
            func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat) -> CGColor {
                CGColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: alpha)
            }
            switch appearance {
            case .dark:
                fill = color(18, 18, 22, 0.84)
                border = color(255, 255, 255, 0.22)
                text = color(255, 255, 255, 1)
            case .light:
                fill = color(248, 248, 250, 0.90)
                border = color(190, 190, 198, 0.9)
                text = color(28, 28, 32, 1)
            case .accent:
                fill = color(20, 88, 210, 0.88)
                border = color(120, 180, 255, 0.9)
                text = color(255, 255, 255, 1)
            }
        }
    }

    private static func makeLine(_ text: String, fontSize: CGFloat, color: CGColor) -> CTLine {
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]))
    }

    private static func measure(_ line: CTLine) -> (width: CGFloat, ascent: CGFloat, descent: CGFloat) {
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        return (width, ascent, descent)
    }

    /// Even, so that a centred badge starts on a whole pixel of an even canvas. The height depends
    /// on the font alone, as a symbol from another font would otherwise make the badge jump while typing.
    private static func badgeSize(for line: CTLine, fontSize: CGFloat) -> CGSize {
        let height = 2 * (fontSize * 0.95).rounded(.up)
        let width = 2 * ((measure(line).width + fontSize * 1.3) / 2).rounded(.up)
        return CGSize(width: max(width, height), height: height)
    }
}
