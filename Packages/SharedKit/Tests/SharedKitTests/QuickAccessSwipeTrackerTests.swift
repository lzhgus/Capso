import CoreGraphics
import Testing
@testable import SharedKit

@Suite("QuickAccessSwipeTracker")
struct QuickAccessSwipeTrackerTests {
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
        var tracker = QuickAccessSwipeTracker(position: .bottomRight)
        swipe(&tracker, dx: 10, steps: 9, interval: 0.05)
        #expect(tracker.offset == 90)
        #expect(tracker.end(timestamp: 10) == .dismiss(.right))
    }

    @Test("A short slow swipe settles back")
    func shortSwipeRestores() {
        var tracker = QuickAccessSwipeTracker(position: .bottomRight)
        swipe(&tracker, dx: 5, steps: 6, interval: 0.05)
        #expect(tracker.end(timestamp: 0.3) == .restore)
    }

    @Test("A quick flick dismisses before the distance threshold")
    func flickDismisses() {
        var tracker = QuickAccessSwipeTracker(position: .bottomLeft)
        swipe(&tracker, dx: -12, steps: 3, interval: 0.01)
        #expect(tracker.end(timestamp: 0.03) == .dismiss(.left))
    }

    @Test("Swiping away from the anchored edge resists and never dismisses")
    func wrongDirectionResists() {
        var tracker = QuickAccessSwipeTracker(position: .bottomLeft)
        swipe(&tracker, dx: 20, steps: 10, interval: 0.01)
        #expect(tracker.offset == QuickAccessSwipeTracker.maximumResistedOffset)
        #expect(tracker.end(timestamp: 0.1) == .restore)
    }

    @Test("Centered cards dismiss either way")
    func centeredDismissesBothWays() {
        var left = QuickAccessSwipeTracker(position: .centerScreen)
        swipe(&left, dx: -10, steps: 10, interval: 0.05)
        #expect(left.end(timestamp: 10) == .dismiss(.left))

        var right = QuickAccessSwipeTracker(position: .centerScreen)
        swipe(&right, dx: 10, steps: 10, interval: 0.05)
        #expect(right.end(timestamp: 10) == .dismiss(.right))
    }

    @Test("Mostly-vertical swipes do not move the card sideways")
    func axisLocksToDominantDirection() {
        var tracker = QuickAccessSwipeTracker(position: .centerScreen)
        swipe(&tracker, dx: 2, dy: -5, steps: 3, interval: 0.01)
        #expect(tracker.offset == 0)
        swipe(&tracker, dx: 30, steps: 4, interval: 0.01)
        #expect(tracker.offset == 0)
    }

    @Test("A cancelled sideways swipe settles back")
    func cancelRestores() {
        var tracker = QuickAccessSwipeTracker(position: .bottomRight)
        swipe(&tracker, dx: 10, steps: 4, interval: 0.01)
        #expect(tracker.cancel() == .restore)
    }

    @Test("Vertical swipes report their direction once far enough and never move the card")
    func verticalSwipes() {
        var tracker = QuickAccessSwipeTracker(position: .centerScreen)
        swipe(&tracker, dx: 1, dy: -8, steps: 4, interval: 0.01)
        #expect(tracker.verticalSwipe == nil)
        swipe(&tracker, dx: 1, dy: -8, steps: 1, interval: 0.01)
        #expect(tracker.verticalSwipe == .down)
        #expect(tracker.offset == 0)

        var up = QuickAccessSwipeTracker(position: .centerScreen)
        swipe(&up, dy: 8, steps: 5, interval: 0.01)
        #expect(up.verticalSwipe == .up)

        var sideways = QuickAccessSwipeTracker(position: .centerScreen)
        swipe(&sideways, dx: 10, steps: 3, interval: 0.01)
        swipe(&sideways, dy: -30, steps: 3, interval: 0.01)
        #expect(sideways.verticalSwipe == nil)
    }

    private func swipe(
        _ tracker: inout QuickAccessSwipeTracker,
        dx: CGFloat = 0,
        dy: CGFloat = 0,
        steps: Int,
        interval: Double
    ) {
        for step in 1...steps {
            tracker.change(fingerDelta: CGVector(dx: dx, dy: dy), timestamp: Double(step) * interval)
        }
    }
}
