// Packages/EditorKit/Sources/EditorKit/MotionBlur.swift

import CoreGraphics
import Foundation

/// How strongly zoom and pan movement is blurred.
public enum MotionBlurLevel: String, Codable, CaseIterable, Sendable, Equatable {
    case off
    case low
    case medium
    case high

    public var intensity: Double {
        switch self {
        case .off: 0.0
        case .low: 0.5
        case .medium: 1.0
        case .high: 2.0
        }
    }
}

/// Blur for one frame, derived from how far the view moved since the previous frame.
public struct MotionBlurParameters: Sendable, Equatable {
    /// `CIZoomBlur` amount.
    public let zoomAmount: Double
    public let zoomCenter: CGPoint
    /// `CIMotionBlur` radius in pixels.
    public let panRadius: Double
    /// Radians, counterclockwise in Core Image's y-up space.
    public let panAngle: Double

    public static let none = MotionBlurParameters(zoomAmount: 0, zoomCenter: .zero, panRadius: 0, panAngle: 0)

    public var isZero: Bool { zoomAmount <= 0 && panRadius <= 0 }

    private static let zoomGain = 220.0
    private static let panGain = 0.35
    private static let referenceHeight = 1080.0
    /// Anything weaker is invisible and not worth a filter pass.
    private static let minimumStrength = 0.5
    /// Caps at 1080p, applied before the level's intensity so fast movement never makes two levels look alike.
    private static let maxBaseZoomAmount = 18.0
    private static let maxBasePanRadius = 15.0

    public init(zoomAmount: Double, zoomCenter: CGPoint, panRadius: Double, panAngle: Double) {
        self.zoomAmount = zoomAmount
        self.zoomCenter = zoomCenter
        self.panRadius = panRadius
        self.panAngle = panAngle
    }

    public static func compute(
        from previous: FrameTransform,
        to current: FrameTransform,
        frameSize: CGSize,
        level: MotionBlurLevel
    ) -> MotionBlurParameters {
        guard level != .off, frameSize.width > 0, frameSize.height > 0 else { return .none }
        let prev = centered(previous)
        let curr = centered(current)

        let scaleRatioDelta = abs(curr.scale - prev.scale) / max(prev.scale, 1.0)
        let resolutionFactor = Double(min(frameSize.width, frameSize.height)) / referenceHeight
        let baseZoom = min(maxBaseZoomAmount, scaleRatioDelta * zoomGain)
        let zoomAmount = droppingInvisible(baseZoom * level.intensity * resolutionFactor)

        // Content moves against the focus; screen y points down, Core Image y points up.
        let dx = -(curr.translateX - prev.translateX) * Double(frameSize.width) * curr.scale
        let dy = (curr.translateY - prev.translateY) * Double(frameSize.height) * curr.scale
        let basePan = min(maxBasePanRadius * resolutionFactor, hypot(dx, dy) * panGain)
        let panRadius = droppingInvisible(basePan * level.intensity)

        return MotionBlurParameters(
            zoomAmount: zoomAmount,
            // Zooming already puts the focus at the centre of the viewport.
            zoomCenter: CGPoint(x: frameSize.width / 2, y: frameSize.height / 2),
            panRadius: panRadius,
            panAngle: panRadius > 0 ? atan2(dy, dx) : 0
        )
    }

    /// `.identity` carries a (0, 0) focus, but without zoom the view is centred.
    private static func centered(_ transform: FrameTransform) -> FrameTransform {
        transform == .identity ? FrameTransform(scale: 1, translateX: 0.5, translateY: 0.5) : transform
    }

    private static func droppingInvisible(_ strength: Double) -> Double {
        strength < minimumStrength ? 0 : strength
    }
}
