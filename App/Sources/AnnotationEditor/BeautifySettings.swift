import AppKit
import SharedKit
import SwiftUI

/// Background style for the Beautify background surrounding the screenshot.
enum BeautifyBackgroundStyle: String, CaseIterable, Identifiable, Hashable, Sendable {
    /// Flat color fill (the original behaviour).
    case solid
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
        case .liquidGlass: "Liquid Glass"
        case .none: "None"
        }
    }
}

struct BeautifySettings: Equatable, Sendable {
    var isEnabled = false
    var backgroundStyle: BeautifyBackgroundStyle = .solid
    var backgroundColor: Color = .white
    var padding: CGFloat = 40
    var cornerRadius: CGFloat = 12
    var shadowEnabled = true
    var shadowRadius: CGFloat = 20

    var clampedPadding: CGFloat { max(0, padding) }
    var clampedCornerRadius: CGFloat { max(0, cornerRadius) }
    var clampedShadowRadius: CGFloat { shadowEnabled ? max(0, shadowRadius) : 0 }
    var shadowInset: CGFloat { shadowEnabled ? clampedShadowRadius + 6 : 0 }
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

extension BeautifySettings {
    private struct Style: Codable {
        var backgroundStyle: String
        var backgroundColor: [CGFloat]
        var padding: CGFloat
        var cornerRadius: CGFloat
        var shadowEnabled: Bool
        var shadowRadius: CGFloat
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
            shadowRadius: shadowRadius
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

    var hasPendingChanges: Bool {
        pendingSettings != nil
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
