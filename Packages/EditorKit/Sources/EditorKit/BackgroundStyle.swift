// Packages/EditorKit/Sources/EditorKit/BackgroundStyle.swift

import Foundation

/// Background fill type for the area behind the video frame.
public enum BackgroundColorType: String, Codable, Sendable, CaseIterable, Hashable {
    case solid
    case gradient
    /// Blurred, saturation-boosted copy of the video frame as backdrop.
    case liquidGlass
}

/// A Codable, platform-agnostic color representation using normalized RGBA components.
public struct CodableColor: Codable, Sendable, Equatable, Hashable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public static let white = CodableColor(red: 1.0, green: 1.0, blue: 1.0)
    public static let black = CodableColor(red: 0.0, green: 0.0, blue: 0.0)
    public static let darkGray = CodableColor(red: 0.2, green: 0.2, blue: 0.2)

    // MARK: - Capso Solid Background Palette
    //
    // A warm, desaturated, tinted-neutral palette — never pure #000/#fff,
    // never the AI-slop cyan/purple gradient palette, never full-saturation
    // rainbow swatches. Values are hand-tuned to:
    //   • frame recorded video without fighting it for attention
    //   • read as "warm, restrained, crafted" (see .impeccable.md)
    //   • stay harmonious with macOS's stock `Color.accentColor` as the
    //     selection indicator
    //
    // Hex comments are informative — canonical source is the RGB triple.
    public static let ink   = CodableColor(red: 0.102, green: 0.094, blue: 0.078) // #1A1814 — warm deep black
    public static let stone = CodableColor(red: 0.239, green: 0.216, blue: 0.192) // #3D3731 — warm charcoal
    public static let mist  = CodableColor(red: 0.910, green: 0.898, blue: 0.875) // #E8E5DF — warm off-white
    public static let sand  = CodableColor(red: 0.827, green: 0.796, blue: 0.745) // #D3CBBE — cappuccino
    public static let dusk  = CodableColor(red: 0.290, green: 0.341, blue: 0.459) // #4A5775 — muted indigo
    public static let sage  = CodableColor(red: 0.608, green: 0.659, blue: 0.569) // #9BA891 — muted green
    public static let clay  = CodableColor(red: 0.710, green: 0.514, blue: 0.431) // #B5836E — muted terracotta
}

/// Proportions of the finished video. The canvas grows to reach them; the recording is never cropped.
public enum VideoAspectRatio: String, Codable, CaseIterable, Sendable, Identifiable {
    case auto
    case widescreen16x9
    case vertical9x16
    case square1x1
    case portrait4x5
    case classic4x3

    public var id: String { rawValue }

    /// Width divided by height. `nil` keeps the recording's own proportions plus padding.
    public var ratio: CGFloat? {
        switch self {
        case .auto: nil
        case .widescreen16x9: 16.0 / 9.0
        case .vertical9x16: 9.0 / 16.0
        case .square1x1: 1.0
        case .portrait4x5: 4.0 / 5.0
        case .classic4x3: 4.0 / 3.0
        }
    }

    public var displayName: String {
        switch self {
        case .auto: "Auto"
        case .widescreen16x9: "16:9"
        case .vertical9x16: "9:16"
        case .square1x1: "1:1"
        case .portrait4x5: "4:5"
        case .classic4x3: "4:3"
        }
    }

    /// Maps this legacy background aspect ratio onto the canonical `CanvasAspectRatio`.
    public var asCanvasAspectRatio: CanvasAspectRatio {
        switch self {
        case .auto: .auto
        case .widescreen16x9: .ratio16x9
        case .vertical9x16: .ratio9x16
        case .square1x1: .ratio1x1
        case .portrait4x5: .custom(width: 4, height: 5)
        case .classic4x3: .ratio4x3
        }
    }
}

/// Muted two-color diagonal backgrounds, in the same colors as the screenshot editor's.
public enum BackgroundGradientPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case linen
    case sunset
    case ocean
    case forest
    case dusk
    case obsidian

    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
    public var from: CodableColor { CodableColor(hex: hexes.from) }
    public var to: CodableColor { CodableColor(hex: hexes.to) }
    /// Top-left to bottom-right in `gradientUnitPoints`, matching the screenshot editor.
    public var angle: Double { 45.0 }

    private var hexes: (from: UInt32, to: UInt32) {
        switch self {
        case .linen: (0xF6F0E6, 0xDFCFB6)
        case .sunset: (0xC98468, 0xF0CFA6)
        case .ocean: (0x5F7F96, 0xB9CCD6)
        case .forest: (0x3E5C4B, 0xA3B899)
        case .dusk: (0x5A5C86, 0xB5A9BC)
        case .obsidian: (0x4A4542, 0x161413)
        }
    }

    /// Whether `style`'s gradient is this preset, whichever fill type is selected.
    public func matches(_ style: BackgroundStyle) -> Bool {
        style.gradientFrom == from && style.gradientTo == to && style.gradientAngle == angle
    }
}

private extension CodableColor {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

/// Describes the decorative background rendered behind the video in the editor output.
public struct BackgroundStyle: Codable, Sendable, Equatable, Hashable {
    /// Maximum corner radius exposed to the slider, expressed in SOURCE
    /// (video) pixels — the same space the export compositor works in
    /// (`FrameCompositor.applyRoundedCorners` multiplies by canvas/source
    /// scale). The preview mirrors this by multiplying by preview/source
    /// scale before setting `CALayer.cornerRadius`, so the slider produces
    /// the same visible corner on screen as appears in the exported video.
    ///
    /// Earlier iterations set this value directly as VIEW points, which
    /// meant a slider max of 32 produced a tiny corner on a 1920×1080
    /// preview (~3% of the visible short dimension). 120 source-pixels on
    /// a 1920-wide video is ~6% — matches Annotate's chunky-rounded-card
    /// look that the user is comparing against.
    public static let maxCornerRadius: Double = 120.0

    /// When `false`, the video is rendered without any background decoration.
    public var enabled: Bool
    public var colorType: BackgroundColorType
    public var solidColor: CodableColor
    public var gradientFrom: CodableColor
    public var gradientTo: CodableColor
    /// Angle of the gradient in degrees: 0 = left-to-right, turning clockwise
    /// on screen (90 = top-to-bottom). See `gradientUnitPoints`.
    public var gradientAngle: Double
    /// Padding around the video content, in points (0–80).
    public var padding: Double
    /// Corner radius applied to the video frame.
    public var cornerRadius: Double
    public var shadowEnabled: Bool
    /// Blur radius of the drop shadow (0–30).
    public var shadowRadius: Double
    /// Opacity of the drop shadow (0–1).
    public var shadowOpacity: Double
    public var aspectRatio: VideoAspectRatio = .auto

    public init(
        enabled: Bool = false,
        colorType: BackgroundColorType = .solid,
        solidColor: CodableColor = .darkGray,
        gradientFrom: CodableColor = .black,
        gradientTo: CodableColor = .darkGray,
        gradientAngle: Double = 135.0,
        padding: Double = 20.0,
        cornerRadius: Double = 12.0,
        shadowEnabled: Bool = true,
        shadowRadius: Double = 15.0,
        shadowOpacity: Double = 0.5,
        aspectRatio: VideoAspectRatio = .auto
    ) {
        self.enabled = enabled
        self.colorType = colorType
        self.solidColor = solidColor
        self.gradientFrom = gradientFrom
        self.gradientTo = gradientTo
        self.gradientAngle = gradientAngle
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.shadowEnabled = shadowEnabled
        self.shadowRadius = shadowRadius
        self.shadowOpacity = shadowOpacity
        self.aspectRatio = aspectRatio
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        colorType = try c.decode(BackgroundColorType.self, forKey: .colorType)
        solidColor = try c.decode(CodableColor.self, forKey: .solidColor)
        gradientFrom = try c.decode(CodableColor.self, forKey: .gradientFrom)
        gradientTo = try c.decode(CodableColor.self, forKey: .gradientTo)
        gradientAngle = try c.decode(Double.self, forKey: .gradientAngle)
        padding = try c.decode(Double.self, forKey: .padding)
        cornerRadius = try c.decode(Double.self, forKey: .cornerRadius)
        shadowEnabled = try c.decode(Bool.self, forKey: .shadowEnabled)
        shadowRadius = try c.decode(Double.self, forKey: .shadowRadius)
        shadowOpacity = try c.decode(Double.self, forKey: .shadowOpacity)
        // Projects saved before aspect ratios existed don't have one.
        aspectRatio = try c.decodeIfPresent(VideoAspectRatio.self, forKey: .aspectRatio) ?? .auto
    }

    public func clampedCornerRadius(for frameSize: CGSize) -> Double {
        let geometricCap = min(frameSize.width, frameSize.height) / 2
        return min(max(0, cornerRadius), min(Self.maxCornerRadius, geometricCap))
    }

    /// Gradient start and end in unit space with y pointing down (SwiftUI
    /// `UnitPoint`). Preview and export both use it so they cannot drift.
    public var gradientUnitPoints: (start: CGPoint, end: CGPoint) {
        let radians = gradientAngle * .pi / 180
        let dx = cos(radians) * 0.5
        let dy = sin(radians) * 0.5
        return (CGPoint(x: 0.5 - dx, y: 0.5 - dy), CGPoint(x: 0.5 + dx, y: 0.5 + dy))
    }

    /// Default background style with sensible initial values.
    public static let `default` = BackgroundStyle()
}
