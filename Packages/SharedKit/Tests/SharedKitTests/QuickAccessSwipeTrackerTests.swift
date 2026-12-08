import CoreGraphics
import Testing
@testable import SharedKit

@Suite("QuickAccessSwipeTracker")
struct QuickAccessSwipeTrackerTests {
    @Test("Cards leave towards their anchored edge; centered cards either way")
    func allowedDirectionsFollowPosition() {
        #expect(QuickAccessSwipeTracker.allowedDirections(for: .bottomLeft) == [.left])
        #expect(QuickAccessSwipeTracker.allowedDirections(for: .bottomRight) == [.right])
        #expect(QuickAccessSwipeTracker.allowedDirections(for: .centerScreen) == [.left, .right])
    }

    @Test("Finger direction is the same with and without natural scrolling")
    func fingerDeltaIgnoresScrollDirectionSetting() {
        // Fingers moving right and down: natural scrolling reports +x and +y.
        let natural = QuickAccessSwipeTracker.fingerDelta(
            scrollingDeltaX: 10, scrollingDeltaY: 4, isDirectionInvertedFromDevice: true
        )
        let classic = QuickAccessSwipeTracker.fingerDelta(
            scrollingDeltaX: -10, scrollingDeltaY: -4, isDirectionInvertedFromDevice: false
        )
        #expect(natural == CGVector(dx: 10, dy: -4))
        #expect(classic == natural)
    }

    @Test("A long swipe towards the anchored edge dismisses")
    func longSwipeDismisses() {
        var tracker = QuickAccessSwipeTracker(position: .bottomRight, isCollapsed: false)
        let feedback = swipe(&tracker, dx: 10, steps: 9, interval: 0.05)
        #expect(feedback.last == .offset(90))
        #expect(tracker.end(timestamp: 10) == .dismiss(.right))
    }

    @Test("A short slow swipe settles back")
    func shortSwipeRestores() {
        var tracker = QuickAccessSwipeTracker(position: .bottomRight, isCollapsed: false)
        _ = swipe(&tracker, dx: 5, steps: 6, interval: 0.05)
        #expect(tracker.end(timestamp: 0.3) == .restore)
    }

    @Test("A quick flick dismisses before the distance threshold")
    func flickDismisses() {
        var tracker = QuickAccessSwipeTracker(position: .bottomLeft, isCollapsed: false)
        _ = swipe(&tracker, dx: -12, steps: 3, interval: 0.01)
        #expect(tracker.end(timestamp: 0.03) == .dismiss(.left))
    }

    @Test("Swiping away from the anchored edge resists and never dismisses")
    func wrongDirectionResists() {
        var tracker = QuickAccessSwipeTracker(position: .bottomLeft, isCollapsed: false)
        let feedback = swipe(&tracker, dx: 20, steps: 10, interval: 0.01)
        #expect(feedback.last == .offset(QuickAccessSwipeTracker.maximumResistedOffset))
        #expect(tracker.end(timestamp: 0.1) == .restore)
    }

    @Test("Centered cards dismiss either way")
    func centeredDismissesBothWays() {
        var left = QuickAccessSwipeTracker(position: .centerScreen, isCollapsed: false)
        _ = swipe(&left, dx: -10, steps: 10, interval: 0.05)
        #expect(left.end(timestamp: 10) == .dismiss(.left))

        var right = QuickAccessSwipeTracker(position: .centerScreen, isCollapsed: false)
        _ = swipe(&right, dx: 10, steps: 10, interval: 0.05)
        #expect(right.end(timestamp: 10) == .dismiss(.right))
    }

    @Test("Swiping down collapses once, then the gesture ends without moving the card")
    func swipeDownCollapses() {
        var tracker = QuickAccessSwipeTracker(position: .bottomRight, isCollapsed: false)
        let feedback = swipe(&tracker, dx: 1, dy: -8, steps: 10, interval: 0.01)
        #expect(feedback.filter { $0 == .collapse }.count == 1)
        #expect(!feedback.contains { if case .offset = $0 { true } else { false } })
        #expect(tracker.end(timestamp: 1) == .none)
    }

    @Test("Swiping up on an expanded stack does nothing")
    func swipeUpOnExpandedDoesNothing() {
        var tracker = QuickAccessSwipeTracker(position: .bottomRight, isCollapsed: false)
        let feedback = swipe(&tracker, dy: 10, steps: 10, interval: 0.01)
        #expect(feedback.allSatisfy { $0 == .none })
    }

    @Test("Swiping up expands a collapsed stack; sideways swipes are ignored there")
    func collapsedStackOnlyExpands() {
        var up = QuickAccessSwipeTracker(position: .bottomLeft, isCollapsed: true)
        #expect(swipe(&up, dy: 8, steps: 10, interval: 0.01).contains(.expand))

        var sideways = QuickAccessSwipeTracker(position: .bottomLeft, isCollapsed: true)
        #expect(swipe(&sideways, dx: -20, steps: 10, interval: 0.01).allSatisfy { $0 == .none })
        #expect(sideways.end(timestamp: 1) == .none)
    }

    @Test("Mostly-vertical swipes do not move the card sideways")
    func axisLocksToDominantDirection() {
        var tracker = QuickAccessSwipeTracker(position: .centerScreen, isCollapsed: false)
        _ = swipe(&tracker, dx: 2, dy: -5, steps: 3, interval: 0.01)
        #expect(tracker.offset == 0)
        _ = swipe(&tracker, dx: 30, steps: 4, interval: 0.01)
        #expect(tracker.offset == 0)
    }

    @Test("A cancelled sideways swipe settles back")
    func cancelRestores() {
        var tracker = QuickAccessSwipeTracker(position: .bottomRight, isCollapsed: false)
        _ = swipe(&tracker, dx: 10, steps: 4, interval: 0.01)
        #expect(tracker.cancel() == .restore)
        #expect(tracker.offset == 0)
    }

    private func swipe(
        _ tracker: inout QuickAccessSwipeTracker,
        dx: CGFloat = 0,
        dy: CGFloat = 0,
        steps: Int,
        interval: Double
    ) -> [QuickAccessSwipeTracker.Feedback] {
        (1...steps).map { step in
            tracker.change(fingerDelta: CGVector(dx: dx, dy: dy), timestamp: Double(step) * interval)
        }
    }
}
