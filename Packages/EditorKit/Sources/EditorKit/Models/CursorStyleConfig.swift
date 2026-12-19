// Packages/EditorKit/Sources/EditorKit/Models/CursorStyleConfig.swift

import Foundation

/// Visual style for the rendered cursor pointer.
public enum CursorPointerStyle: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    case classic
    case modern
    case circle
    case dot

    public var displayName: String {
        switch self {
        case .classic: "Classic"
        case .modern: "Modern"
        case .circle: "Circle"
        case .dot: "Dot"
        }
    }
}

/// Appearance and click-ripple configuration for the editor cursor overlay.
public struct CursorStyleConfig: Codable, Sendable, Equatable {
    public static let minScale: Double = 1.0
    public static let maxScale: Double = 2.5

    /// Multiplier applied to cursor size (1.0x–2.5x).
    public var scale: Double
    public var pointerStyle: CursorPointerStyle
    public var clickRippleEnabled: Bool
    public var clickRippleColor: CodableColor
    /// Ripple alpha/intensity multiplier (0.0–1.0).
    public var clickRippleIntensity: Double
    /// Base click ripple radius in source pixels.
    public var clickRippleRadius: Double

    public init(
        scale: Double = 1.0,
        pointerStyle: CursorPointerStyle = .classic,
        clickRippleEnabled: Bool = true,
        clickRippleColor: CodableColor = CodableColor(red: 0.25, green: 0.55, blue: 1.0, alpha: 1.0),
        clickRippleIntensity: Double = 0.35,
        clickRippleRadius: Double = 28.0
    ) {
        self.scale = scale
        self.pointerStyle = pointerStyle
        self.clickRippleEnabled = clickRippleEnabled
        self.clickRippleColor = clickRippleColor
        self.clickRippleIntensity = clickRippleIntensity
        self.clickRippleRadius = clickRippleRadius
    }

    public static let `default` = CursorStyleConfig()
}
