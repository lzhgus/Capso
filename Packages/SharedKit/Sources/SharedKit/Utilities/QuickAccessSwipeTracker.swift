import CoreGraphics
import Foundation

/// Which way a Quick Access card leaves the screen when it is swiped away.
public enum QuickAccessSwipeDirection: Sendable, Equatable {
    case left
    case right
}

/// Turns one two-finger trackpad swipe over a Quick Access card into what the
/// card should do: follow the fingers sideways and then either fly off or
/// settle back, or tuck the stack away and bring it back on a vertical swipe.
///
/// Deltas are finger movement in AppKit screen orientation (x grows right,
/// y grows up); use `fingerDelta(scrollingDeltaX:scrollingDeltaY:isDirectionInvertedFromDevice:)`
/// to get them from a scroll event, so the gesture follows the fingers
/// regardless of the natural scrolling setting.
public struct QuickAccessSwipeTracker: Sendable {
    /// What to do once the fingers lift.
    public enum Outcome: Sendable, Equatable {
        /// Nothing moved the card; leave it alone.
        case none
        /// Put the card back where the swipe started.
        case restore
        /// Discard the card, flying out in this direction.
        case dismiss(QuickAccessSwipeDirection)
    }

    public enum VerticalSwipe: Sendable, Equatable {
        case up
        case down
    }

    private enum Axis {
        case horizontal
        case vertical
    }

    /// Travel before the swipe commits to an axis.
    public static let axisLockDistance: CGFloat = 6
    /// Sideways travel that discards the card on release.
    public static let dismissDistance: CGFloat = 80
    /// A flick at least this fast (points per second) discards the card…
    public static let dismissVelocity: CGFloat = 500
    /// …once it has travelled at least this far.
    public static let flickMinimumDistance: CGFloat = 20
    /// Vertical travel that tucks the stack away or brings it back.
    public static let verticalTriggerDistance: CGFloat = 36
    /// How far a card gives when swiped towards a side it cannot leave from.
    public static let maximumResistedOffset: CGFloat = 12

    private static let resistance: CGFloat = 0.2
    private static let velocityWindow: TimeInterval = 0.1

    private let position: QuickAccessPosition
    private var axis: Axis?
    private var total = CGVector.zero
    private var samples: [(time: TimeInterval, dx: CGFloat)] = []

    public init(position: QuickAccessPosition) {
        self.position = position
    }

    /// Finger movement for a scroll event, in AppKit orientation.
    ///
    /// With natural scrolling the content follows the fingers, so the deltas
    /// already point the way the fingers moved (with y flipped, as scroll
    /// deltas grow downwards). Without it, both axes are reversed.
    public static func fingerDelta(
        scrollingDeltaX: CGFloat,
        scrollingDeltaY: CGFloat,
        isDirectionInvertedFromDevice: Bool
    ) -> CGVector {
        isDirectionInvertedFromDevice
            ? CGVector(dx: scrollingDeltaX, dy: -scrollingDeltaY)
            : CGVector(dx: -scrollingDeltaX, dy: scrollingDeltaY)
    }

    /// Cards leave towards the screen edge they are anchored to; a centered
    /// card can leave either way.
    public func canLeave(_ direction: QuickAccessSwipeDirection) -> Bool {
        switch position {
        case .bottomLeft: direction == .left
        case .bottomRight: direction == .right
        case .centerScreen: true
        }
    }

    /// The sideways offset the card is shown at (negative is left).
    public var offset: CGFloat {
        guard axis == .horizontal else { return 0 }
        let dx = total.dx
        if canLeave(dx < 0 ? .left : .right) { return dx }
        let resisted = min(abs(dx) * Self.resistance, Self.maximumResistedOffset)
        return dx < 0 ? -resisted : resisted
    }

    /// Set once the fingers have moved far enough up or down.
    public var verticalSwipe: VerticalSwipe? {
        guard axis == .vertical, abs(total.dy) >= Self.verticalTriggerDistance else { return nil }
        return total.dy < 0 ? .down : .up
    }

    public mutating func change(fingerDelta delta: CGVector, timestamp: TimeInterval) {
        total.dx += delta.dx
        total.dy += delta.dy
        if axis == nil {
            guard max(abs(total.dx), abs(total.dy)) >= Self.axisLockDistance else { return }
            axis = abs(total.dx) >= abs(total.dy) ? .horizontal : .vertical
        }
        samples.append((timestamp, delta.dx))
        samples.removeAll { timestamp - $0.time > Self.velocityWindow }
    }

    public func end(timestamp: TimeInterval) -> Outcome {
        guard axis == .horizontal else { return .none }

        let dx = total.dx
        let direction: QuickAccessSwipeDirection = dx < 0 ? .left : .right
        guard dx != 0, canLeave(direction) else { return .restore }

        let recent = samples.filter { timestamp - $0.time <= Self.velocityWindow }
        let velocity: CGFloat
        if let first = recent.first, recent.count > 1 {
            let elapsed = max(timestamp - first.time, 1.0 / 120.0)
            velocity = recent.reduce(0) { $0 + $1.dx } / CGFloat(elapsed)
        } else {
            velocity = 0
        }

        let distance = abs(dx)
        let flicked = distance >= Self.flickMinimumDistance
            && abs(velocity) >= Self.dismissVelocity
            && (velocity < 0) == (dx < 0)
        return distance >= Self.dismissDistance || flicked ? .dismiss(direction) : .restore
    }

    /// The system cancelled the gesture, so it must not discard the card.
    public func cancel() -> Outcome {
        axis == .horizontal ? .restore : .none
    }
}
