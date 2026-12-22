import AppKit
import SharedKit
import SwiftUI

/// Background style for the Beautify background surrounding the screenshot.
enum BeautifyBackgroundStyle: String, CaseIterable, Identifiable, Hashable, Sendable {
    /// Flat color fill (the original behaviour).
    case solid
    /// A curated two-color diagonal gradient.
    case gradient
    /// A heavily blurred, saturation-boosted copy of the screenshot
    /// used as the backdrop — extends the image's own colours into the
    /// padding area for a "liquid glass" look.
    case liquidGlass
    /// Transparent, for rounded corners and shadow alone.
    case none

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .solid: "Solid"
        case .gradient: "Gradient"
        case .liquidGlass: "Liquid Glass"
        case .none: "None"
        }
    }
}

/// Canvas proportions for the finished image.
enum BeautifyAspectRatio: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case auto
    case square
    case landscape4x3
    case widescreen16x9
    case portrait4x5
    case vertical9x16

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .auto: "Auto"
        case .square: "1:1"
        case .landscape4x3: "4:3"
        case .widescreen16x9: "16:9"
        case .portrait4x5: "4:5"
        case .vertical9x16: "9:16"
        }
    }

    /// Width / height, or nil to follow the content.
    var ratio: CGFloat? {
        switch self {
        case .auto: nil
        case .square: 1
        case .landscape4x3: 4.0 / 3.0
        case .widescreen16x9: 16.0 / 9.0
        case .portrait4x5: 4.0 / 5.0
        case .vertical9x16: 9.0 / 16.0
        }
    }
}

/// Muted two-color backgrounds, drawn from the top-left to the bottom-right corner.
enum BeautifyGradientPreset: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case linen
    case sunset
    case ocean
    case forest
    case dusk
    case obsidian

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .linen: "Linen"
        case .sunset: "Sunset"
        case .ocean: "Ocean"
        case .forest: "Forest"
        case .dusk: "Dusk"
        case .obsidian: "Obsidian"
        }
    }

    /// Start and end colors in sRGB.
    var cgColors: [CGColor] {
        let hexes: [UInt32] = switch self {
        case .linen: [0xF6F0E6, 0xDFCFB6]
        case .sunset: [0xC98468, 0xF0CFA6]
        case .ocean: [0x5F7F96, 0xB9CCD6]
        case .forest: [0x3E5C4B, 0xA3B899]
        case .dusk: [0x5A5C86, 0xB5A9BC]
        case .obsidian: [0x4A4542, 0x161413]
        }
        return hexes.map { hex in
            CGColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }

    var linearGradient: LinearGradient {
        LinearGradient(colors: cgColors.map { Color(cgColor: $0) }, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// One of the two stacked shadows, in image pixels. Shared by the preview and the export.
struct BeautifyShadowLayer: Equatable, Sendable {
    /// Core Graphics blur. SwiftUI's shadow radius for the same softness is half of this.
    let blur: CGFloat
    let offsetY: CGFloat
    let opacity: CGFloat

    /// Wide, soft shadow.
    static func ambient(radius: CGFloat) -> Self {
        Self(blur: radius * 1.15, offsetY: max(4, radius * 0.45), opacity: 0.24)
    }

    /// Tight shadow along the edge.
    static func contact(radius: CGFloat) -> Self {
        Self(blur: max(2, radius * 0.28), offsetY: max(1, radius * 0.12), opacity: 0.16)
    }
}

struct BeautifySettings: Equatable, Sendable {
    var isEnabled = false
    var backgroundStyle: BeautifyBackgroundStyle = .solid
    var backgroundColor: Color = .white
    var gradientPreset: BeautifyGradientPreset = .dusk
    var aspectRatio: BeautifyAspectRatio = .auto
    var autoBalance = false
    var padding: CGFloat = 40
    var cornerRadius: CGFloat = 12
    var shadowEnabled = true
    var shadowRadius: CGFloat = 20

    var clampedPadding: CGFloat { max(0, padding) }
    var clampedCornerRadius: CGFloat { max(0, cornerRadius) }
    var clampedShadowRadius: CGFloat { shadowEnabled ? max(0, shadowRadius) : 0 }
    /// Room for the ambient shadow, which reaches furthest below the image.
    var shadowInset: CGFloat { shadowEnabled ? ceil(clampedShadowRadius * 1.35) + 8 : 0 }
    var outerInset: CGFloat { clampedPadding + shadowInset }

    /// Resolves dynamic/catalog SwiftUI colors into a concrete sRGB color on `@MainActor`
    /// so `BeautifyRenderer.render` can safely run off the main actor.
    @MainActor
    func resolvedForBackgroundRendering() -> BeautifySettings {
        var copy = self
        if backgroundStyle == .solid {
            let color = NSColor(backgroundColor).usingColorSpace(.sRGB) ?? .white
            copy.backgroundColor = Color(nsColor: color)
        }
        return copy
    }
}

/// Where the image sits on the finished canvas, top-left origin. Shared by the preview and the export.
struct BeautifyLayout: Equatable, Sendable {
    let canvasSize: CGSize
    let imageRect: CGRect

    static func compute(contentSize: CGSize, settings: BeautifySettings) -> BeautifyLayout {
        let minW = contentSize.width + settings.outerInset * 2
        let minH = contentSize.height + settings.outerInset * 2
        var canvas = CGSize(width: ceil(minW), height: ceil(minH))
        if let ratio = settings.aspectRatio.ratio, minH > 0 {
            if minW / minH < ratio {
                canvas.width = ceilIgnoringRoundoff(minH * ratio)
            } else {
                canvas.height = ceilIgnoringRoundoff(minW / ratio)
            }
        }
        let origin = CGPoint(
            x: ((canvas.width - contentSize.width) / 2).rounded(),
            y: ((canvas.height - contentSize.height) / 2).rounded()
        )
        return BeautifyLayout(canvasSize: canvas, imageRect: CGRect(origin: origin, size: contentSize))
    }

    /// Zoom scale that fits `contentSize` inside `viewportSize` with `padding` to spare,
    /// without enlarging past `maxScale` or collapsing below `minScale`.
    static func fitScale(
        contentSize: CGSize,
        viewportSize: CGSize,
        padding: CGFloat = 20,
        minScale: CGFloat = 0.1,
        maxScale: CGFloat = 1.0
    ) -> CGFloat {
        guard contentSize.width > 0, contentSize.height > 0,
              viewportSize.width > 0, viewportSize.height > 0 else {
            return maxScale
        }
        let availableWidth = max(0, viewportSize.width - padding)
        let availableHeight = max(0, viewportSize.height - padding)
        let scaleX = availableWidth / contentSize.width
        let scaleY = availableHeight / contentSize.height
        return min(max(min(scaleX, scaleY), minScale), maxScale)
    }

    /// Keeps e.g. 1600.0000000000002 from becoming 1601.
    private static func ceilIgnoringRoundoff(_ value: CGFloat) -> CGFloat {
        ceil(value - 1e-6)
    }
}

extension BeautifySettings {
    private struct Style: Codable {
        var backgroundStyle: String
        var backgroundColor: [CGFloat]
        var padding: CGFloat
        var cornerRadius: CGFloat
        var shadowEnabled: Bool
        var shadowRadius: CGFloat
        // Optional so styles saved before these existed still decode.
        var gradientPreset: String?
        var aspectRatio: String?
        var autoBalance: Bool?
    }

    /// The last style set in the editor, with Beautify itself left off.
    static func saved(settings: AppSettings = AppSettings()) -> BeautifySettings {
        var result = BeautifySettings()
        guard let data = settings.beautifyStyle,
              let style = try? JSONDecoder().decode(Style.self, from: data) else { return result }
        result.backgroundStyle = BeautifyBackgroundStyle(rawValue: style.backgroundStyle) ?? .solid
        if style.backgroundColor.count == 4 {
            let c = style.backgroundColor
            result.backgroundColor = Color(nsColor: NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: c[3]))
        }
        result.padding = style.padding
        result.cornerRadius = style.cornerRadius
        result.shadowEnabled = style.shadowEnabled
        result.shadowRadius = style.shadowRadius
        result.gradientPreset = style.gradientPreset.flatMap(BeautifyGradientPreset.init) ?? result.gradientPreset
        result.aspectRatio = style.aspectRatio.flatMap(BeautifyAspectRatio.init) ?? result.aspectRatio
        result.autoBalance = style.autoBalance ?? result.autoBalance
        return result
    }

    func saveStyle(settings: AppSettings = AppSettings()) {
        let color = NSColor(backgroundColor).usingColorSpace(.sRGB) ?? .white
        let style = Style(
            backgroundStyle: backgroundStyle.rawValue,
            backgroundColor: [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent],
            padding: padding,
            cornerRadius: cornerRadius,
            shadowEnabled: shadowEnabled,
            shadowRadius: shadowRadius,
            gradientPreset: gradientPreset.rawValue,
            aspectRatio: aspectRatio.rawValue,
            autoBalance: autoBalance
        )
        settings.beautifyStyle = try? JSONEncoder().encode(style)
    }
}

/// Coalesces rapid Beautify slider updates before persisting to `UserDefaults`
/// and invalidating drag caches, while allowing immediate flush before
/// closing, exporting, or dragging.
@MainActor
final class BeautifyStylePersistenceDebouncer {
    static let defaultDelayNanoseconds: UInt64 = 250_000_000

    private let delayNanoseconds: UInt64
    private let persist: (BeautifySettings) -> Void
    private var pendingSettings: BeautifySettings?
    private var pendingAfterPersist: (() -> Void)?
    private var debounceTask: Task<Void, Never>?

    init(
        delayNanoseconds: UInt64 = BeautifyStylePersistenceDebouncer.defaultDelayNanoseconds,
        persist: @escaping (BeautifySettings) -> Void = { $0.saveStyle() }
    ) {
        self.delayNanoseconds = delayNanoseconds
        self.persist = persist
    }

    func schedule(_ settings: BeautifySettings, afterPersist: @escaping () -> Void = {}) {
        pendingSettings = settings
        pendingAfterPersist = afterPersist
        debounceTask?.cancel()
        let delay = delayNanoseconds
        debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func flush() {
        debounceTask?.cancel()
        debounceTask = nil
        guard let settings = pendingSettings else { return }
        let afterPersist = pendingAfterPersist
        pendingSettings = nil
        pendingAfterPersist = nil
        persist(settings)
        afterPersist?()
    }
}

/// Generates a downsampled static Liquid Glass backdrop texture via SharedKit's
/// 4× downsampling `FrostedBackdropRenderer`, avoiding real-time SwiftUI blur
/// passes on full-resolution screenshots during zoom and slider interaction.
enum LiquidGlassPreviewRenderer {
    static let defaultMaxDimension: CGFloat = 640
    static let overshoot: CGFloat = 1.15
    static let saturation: CGFloat = 1.9
    static let contrast: CGFloat = 0.95
    static let fullResolutionBlurRadius: CGFloat = 120.0

    static func render(
        from sourceImage: CGImage,
        cropRect: CGRect? = nil,
        maxDimension: CGFloat = defaultMaxDimension
    ) -> CGImage? {
        let baseImage = croppedImage(from: sourceImage, cropRect: cropRect) ?? sourceImage
        let srcW = CGFloat(baseImage.width)
        let srcH = CGFloat(baseImage.height)
        guard srcW > 0, srcH > 0, maxDimension > 0 else { return nil }

        let longestEdge = max(srcW, srcH)
        let previewScale = longestEdge > maxDimension ? (maxDimension / longestEdge) : 1.0
        let targetSize = CGSize(
            width: max(1, (srcW * previewScale).rounded()),
            height: max(1, (srcH * previewScale).rounded())
        )
        let scaledBlurRadius = max(4.0, fullResolutionBlurRadius * previewScale)

        return FrostedBackdropRenderer.render(
            from: baseImage,
            targetSize: targetSize,
            overshoot: overshoot,
            saturation: saturation,
            contrast: contrast,
            blurRadius: scaledBlurRadius
        )
    }

    private static func croppedImage(from sourceImage: CGImage, cropRect: CGRect?) -> CGImage? {
        guard let cropRect else { return nil }
        let imageBounds = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        let rounded = CGRect(
            x: cropRect.minX.rounded(),
            y: cropRect.minY.rounded(),
            width: cropRect.maxX.rounded() - cropRect.minX.rounded(),
            height: cropRect.maxY.rounded() - cropRect.minY.rounded()
        ).intersection(imageBounds)
        guard !rounded.isEmpty, Int(rounded.width) > 0, Int(rounded.height) > 0 else {
            return nil
        }
        return sourceImage.cropping(to: rounded)
    }
}
