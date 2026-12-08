import CoreGraphics
import Foundation

/// Which way a Quick Access card leaves the screen when it is swiped away.
public enum QuickAccessSwipeDirection: Sendable, Equatable {
    case left
    case right
}

/// Turns one two-finger trackpad swipe over a Quick Access card into what the
/// card should do: follow the fingers sideways and then either fly off or
/// settle back, or collapse/expand the stack on a vertical swipe.
///
/// Deltas are finger movement in AppKit screen orientation (x grows right,
/// y grows up); use `fingerDelta(scrollingDeltaX:scrollingDeltaY:isDirectionInvertedFromDevice:)`
/// to get them from a scroll event, so the gesture follows the fingers
/// regardless of the natural scrolling setting.
public struct QuickAccessSwipeTracker: Sendable {
    /// Live feedback while the fingers are still on the trackpad.
    public enum Feedback: Sendable, Equatable {
        case none
        /// Shift the card sideways by this many points (negative is left).
        case offset(CGFloat)
        /// Tuck the stack away at the bottom edge of the screen.
        case collapse
        /// Bring a collapsed stack back.
        case expand
    }

    /// What to do once the fingers lift.
    public enum Outcome: Sendable, Equatable {
        /// Nothing moved the card; leave it alone.
        case none
        /// Put the card back where the swipe started.
        case restore
        /// Discard the card, flying out in this direction.
        case dismiss(QuickAccessSwipeDirection)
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
    /// Vertical travel that collapses or expands the stack.
    public static let verticalTriggerDistance: CGFloat = 36
    /// How far a card gives when swiped towards a side it cannot leave from.
    public static let maximumResistedOffset: CGFloat = 12

    private static let resistance: CGFloat = 0.2
    private static let velocityWindow: TimeInterval = 0.1

    public let allowedDirections: Set<QuickAccessSwipeDirection>
    public let isCollapsed: Bool

    private var axis: Axis?
    private var total = CGVector.zero
    private var didTriggerVertical = false
    private var samples: [(time: TimeInterval, dx: CGFloat)] = []

    public init(position: QuickAccessPosition, isCollapsed: Bool) {
        self.allowedDirections = Self.allowedDirections(for: position)
        self.isCollapsed = isCollapsed
    }

    /// Cards leave towards the screen edge they are anchored to; a centered
    /// card can leave either way.
    public static func allowedDirections(for position: QuickAccessPosition) -> Set<QuickAccessSwipeDirection> {
        switch position {
        case .bottomLeft: [.left]
        case .bottomRight: [.right]
        case .centerScreen: [.left, .right]
        }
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

    /// The swipe moves the card sideways (rather than collapsing or expanding).
    public var isMovingCard: Bool { axis == .horizontal && !isCollapsed }

    /// The sideways offset the card is currently shown at.
    public var offset: CGFloat {
        guard isMovingCard else { return 0 }
        return resistedOffset(total.dx)
    }

    public mutating func change(fingerDelta delta: CGVector, timestamp: TimeInterval) -> Feedback {
        total.dx += delta.dx
        total.dy += delta.dy

        if axis == nil {
            guard max(abs(total.dx), abs(total.dy)) >= Self.axisLockDistance else { return .none }
            axis = abs(total.dx) >= abs(total.dy) ? .horizontal : .vertical
        }

        switch axis {
        case .horizontal:
            guard !isCollapsed else { return .none }
            samples.append((timestamp, delta.dx))
            samples.removeAll { timestamp - $0.time > Self.velocityWindow }
            return .offset(offset)
        case .vertical:
            guard !didTriggerVertical else { return .none }
            if isCollapsed, total.dy >= Self.verticalTriggerDistance {
                didTriggerVertical = true
                return .expand
            }
            if !isCollapsed, total.dy <= -Self.verticalTriggerDistance {
                didTriggerVertical = true
                return .collapse
            }
            return .none
        case nil:
            return .none
        }
    }

    public mutating func end(timestamp: TimeInterval) -> Outcome {
        defer { reset() }
        guard isMovingCard else { return .none }

        let dx = total.dx
        let direction: QuickAccessSwipeDirection = dx < 0 ? .left : .right
        guard dx != 0, allowedDirections.contains(direction) else { return .restore }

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

    /// The fingers left without a clean end (the system cancelled the gesture).
    public mutating func cancel() -> Outcome {
        defer { reset() }
        return isMovingCard ? .restore : .none
    }

    private mutating func reset() {
        axis = nil
        total = .zero
        didTriggerVertical = false
        samples = []
    }

    private func resistedOffset(_ dx: CGFloat) -> CGFloat {
        let direction: QuickAccessSwipeDirection = dx < 0 ? .left : .right
        if dx == 0 || allowedDirections.contains(direction) { return dx }
        let resisted = min(abs(dx) * Self.resistance, Self.maximumResistedOffset)
        return dx < 0 ? -resisted : resisted
    }
}
