import CoreGraphics
import Foundation

public enum CameraOverlayPosition: String, Codable, CaseIterable, Sendable {
    case bottomRight
    case bottomLeft
    case topRight
    case topLeft
}

public enum CameraOverlayShape: String, Codable, CaseIterable, Sendable {
    /// Keeps the camera's own proportions.
    case roundedRect
    case circle
    case square
}

/// How the camera video is drawn over the recording.
public struct CameraOverlayStyle: Codable, Sendable, Equatable {
    public static let sizeFractionRange = 0.10...0.40
    public static let cornerRadiusRange = 0.0...48.0

    public var enabled: Bool
    public var position: CameraOverlayPosition
    public var shape: CameraOverlayShape
    /// Width relative to the canvas.
    public var sizeFraction: Double
    /// In pixels on a canvas whose short side is 1080; only used by `.roundedRect`.
    public var cornerRadius: Double
    public var mirrored: Bool
    public var shadowEnabled: Bool
    /// Makes the camera smaller while the recording is zoomed in.
    public var shrinkOnZoom: Bool

    public init(
        enabled: Bool = true,
        position: CameraOverlayPosition = .bottomRight,
        shape: CameraOverlayShape = .roundedRect,
        sizeFraction: Double = 0.22,
        cornerRadius: Double = 24,
        mirrored: Bool = true,
        shadowEnabled: Bool = true,
        shrinkOnZoom: Bool = true
    ) {
        self.enabled = enabled
        self.position = position
        self.shape = shape
        self.sizeFraction = sizeFraction
        self.cornerRadius = cornerRadius
        self.mirrored = mirrored
        self.shadowEnabled = shadowEnabled
        self.shrinkOnZoom = shrinkOnZoom
    }

    public static let `default` = CameraOverlayStyle()

    public var clampedSizeFraction: Double {
        min(max(sizeFraction, Self.sizeFractionRange.lowerBound), Self.sizeFractionRange.upperBound)
    }

    public var clampedCornerRadius: Double {
        min(max(cornerRadius, Self.cornerRadiusRange.lowerBound), Self.cornerRadiusRange.upperBound)
    }
}

public enum CameraOverlayLayout {
    private static let referenceShortSide: CGFloat = 1080
    /// How much smaller the camera gets once the recording is zoomed in to 2x.
    private static let maxShrink: CGFloat = 0.22

    /// Where the camera goes on the canvas, with the origin at the bottom left.
    public static func compute(
        canvasSize: CGSize,
        cameraAspect: CGFloat,
        style: CameraOverlayStyle,
        zoomScale: CGFloat
    ) -> (rect: CGRect, cornerRadius: CGFloat) {
        let shortSide = min(canvasSize.width, canvasSize.height)
        guard shortSide > 0 else { return (.zero, 0) }

        let aspect: CGFloat = switch style.shape {
        case .circle, .square: 1
        case .roundedRect: cameraAspect.isFinite && cameraAspect > 0 ? min(max(cameraAspect, 0.5), 2) : 16.0 / 9.0
        }
        // Tiny canvases have no room for the minimum margin.
        let margin = min(max(16, shortSide * 0.03), shortSide / 4)

        var width = canvasSize.width * CGFloat(style.clampedSizeFraction)
        // On very wide canvases the height is what runs out first.
        width = min(width, (canvasSize.height - 2 * margin) * aspect)
        if style.shrinkOnZoom, zoomScale > 1 {
            width *= 1 - maxShrink * min(1, zoomScale - 1)
        }
        let size = CGSize(width: width, height: width / aspect)

        let isLeft = style.position == .bottomLeft || style.position == .topLeft
        let isBottom = style.position == .bottomLeft || style.position == .bottomRight
        let origin = CGPoint(
            x: isLeft ? margin : canvasSize.width - margin - size.width,
            y: isBottom ? margin : canvasSize.height - margin - size.height
        )

        let cornerRadius: CGFloat = switch style.shape {
        case .circle: size.width / 2
        case .square: 0
        case .roundedRect:
            min(
                CGFloat(style.clampedCornerRadius) * shortSide / referenceShortSide,
                min(size.width, size.height) / 2
            )
        }
        return (CGRect(origin: origin, size: size), cornerRadius)
    }
}
