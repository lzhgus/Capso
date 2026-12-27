import EffectsKit
import Foundation

/// All pointer and zoom inputs that can change independently of a screen sample.
public struct PointerFrame: Equatable, Sendable {
    private let position: CGPoint?
    private let zoom: FrameTransform
    private let shape: CursorShape?
    private let scale: Double?
    private let opacity: Double?
    private let rippleRadius: Double?
    private let rippleOpacity: Double?

    public init(
        at time: TimeInterval, timeline: SmoothedCursorTimeline?,
        overlay: CursorOverlayProvider?, zoom: ZoomInterpolator?
    ) {
        let point = timeline?.position(at: time)
        position = point.map { CGPoint(x: $0.x, y: $0.y) }
        self.zoom = zoom?.transform(at: time, cursorPosition: point) ?? .identity
        shape = overlay?.shape(at: time)
        scale = overlay?.clickScale(at: time)
        opacity = overlay?.opacity(at: time)
        let ripple = overlay?.ripple(at: time)
        rippleRadius = ripple?.radius
        rippleOpacity = ripple?.opacity
    }
}
