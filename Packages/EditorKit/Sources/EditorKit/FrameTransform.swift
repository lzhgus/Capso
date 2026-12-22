// Packages/EditorKit/Sources/EditorKit/FrameTransform.swift

import Foundation

/// A 2D scale + translate transform applied to a video frame during compositing.
///
/// All values are in normalized coordinates unless otherwise noted.
/// `scale` > 1.0 zooms in; translations shift the visible crop window.
public struct FrameTransform: Sendable, Equatable {
    /// Uniform scale factor. 1.0 = no zoom.
    public var scale: Double
    /// Horizontal translation. 0 = centered.
    public var translateX: Double
    /// Vertical translation. 0 = centered.
    public var translateY: Double

    public init(scale: Double = 1.0, translateX: Double = 0.0, translateY: Double = 0.0) {
        self.scale = scale
        self.translateX = translateX
        self.translateY = translateY
    }

    /// No-op transform: no zoom, no translation.
    public static let identity = FrameTransform()
}

extension NormalizedRect {
    /// Where this part of the source frame appears in the zoomed frame, which may be partly
    /// or entirely outside it. The same mapping `FrameCompositor` applies to the pixels.
    public func transformed(by zoom: FrameTransform) -> NormalizedRect {
        let (scale, focus) = zoom.scaleAndFocus
        return NormalizedRect(
            x: (x - focus.x) * scale + 0.5,
            y: (y - focus.y) * scale + 0.5,
            width: width * scale,
            height: height * scale
        )
    }

    /// The inverse of `transformed(by:)`: from the zoomed frame back to the source frame.
    public func untransformed(by zoom: FrameTransform) -> NormalizedRect {
        let (scale, focus) = zoom.scaleAndFocus
        return NormalizedRect(
            x: (x - 0.5) / scale + focus.x,
            y: (y - 0.5) / scale + focus.y,
            width: width / scale,
            height: height / scale
        )
    }
}

private extension FrameTransform {
    /// `.identity` carries a (0, 0) focus, although the view is centred without zoom.
    var scaleAndFocus: (scale: Double, focus: (x: Double, y: Double)) {
        if self == .identity {
            return (scale: 1.0, focus: (x: 0.5, y: 0.5))
        }
        return (scale: scale, focus: (x: translateX, y: translateY))
    }
}
