import Testing
import Foundation
@testable import EditorKit

@Suite("CursorFollowPath")
struct CursorFollowPathTests {
    /// Builds a `CursorFollowPath` by sampling `position(t)` onto a `SmoothedCursorTimeline`.
    private func followPath(until end: Double, _ position: (Double) -> (Double, Double)) -> CursorFollowPath {
        let dt = CursorFollowPath.sampleInterval
        let count = Int((end / dt).rounded(.down)) + 1
        var xs = [Double]()
        var ys = [Double]()
        xs.reserveCapacity(count)
        ys.reserveCapacity(count)
        for i in 0..<count {
            let p = position(Double(i) * dt)
            xs.append(p.0)
            ys.append(p.1)
        }
        let timeline = SmoothedCursorTimeline(xs: xs, ys: ys, sampleInterval: dt, duration: end)
        return CursorFollowPath(timeline: timeline, from: 0, to: end)
    }

    @Test("A cursor that stays put gives one waypoint")
    func stillCursor() {
        let waypoints = followPath(until: 5) { _ in (0.3, 0.4) }.waypoints
        #expect(waypoints.count == 1)
        #expect(abs(waypoints[0].x - 0.3) < 1e-9 && abs(waypoints[0].y - 0.4) < 1e-9)
    }

    @Test("Small wandering and jitter don't move the camera")
    func jitterIsIgnored() {
        let waypoints = followPath(until: 6) { t in
            (0.5 + 0.04 * sin(t * 3), 0.5 + 0.03 * cos(t * 7))
        }.waypoints
        #expect(waypoints.count == 1)
    }

    @Test("Moderate intentional cursor moves outside tightened holdRadius trigger camera tracking")
    func moderateMoveTriggersTracking() {
        let waypoints = followPath(until: 4) { t in
            t < 1.0 ? (0.40, 0.50) : (0.52, 0.50)
        }.waypoints
        #expect(waypoints.count == 2)
        #expect(abs(waypoints[1].x - 0.52) < 0.01)
    }

    @Test("Short pause of 140ms is enough to settle and create a responsive waypoint")
    func responsiveSettleDuration() {
        let waypoints = followPath(until: 3) { t in
            if t < 1.0 { return (0.2, 0.3) }
            if t < 1.16 { return (0.7, 0.6) }
            return (0.3, 0.8)
        }.waypoints
        #expect(waypoints.count == 3)
        #expect(abs(waypoints[1].x - 0.7) < 0.01 && abs(waypoints[1].y - 0.6) < 0.01)
    }

    @Test("Moving to a new spot and settling adds a waypoint at the moment it settles")
    func moveAndSettle() {
        let waypoints = followPath(until: 6) { t in
            t < 2 ? (0.2, 0.2) : t < 2.4 ? (0.2 + (t - 2) / 0.4 * 0.6, 0.2 + (t - 2) / 0.4 * 0.5) : (0.8, 0.7)
        }.waypoints
        #expect(waypoints.count == 2)
        #expect(abs(waypoints[1].x - 0.8) < 0.01 && abs(waypoints[1].y - 0.7) < 0.01)
        #expect(abs(waypoints[1].time - 2.4) < 0.06)
    }

    @Test("The camera holds, pans responsively with ease-out, and arrives when the cursor settles")
    func panTiming() {
        let path = CursorFollowPath(waypoints: [
            .init(time: 0, x: 0.2, y: 0.2),
            .init(time: 3, x: 0.8, y: 0.6),
        ])
        let panStart = 3 - CursorFollowPath.panDuration
        #expect(path.position(at: panStart - 0.01) == (0.2, 0.2))
        // Ease-out cubic starts responsively (>50% covered in first quarter) and decelerates smoothly.
        let quarter = path.position(at: panStart + CursorFollowPath.panDuration * 0.25)
        let expectedQuarterProgress = EditorEasing.easeOutCubic(0.25)
        #expect(expectedQuarterProgress > 0.55)
        #expect(abs(quarter.x - (0.2 + 0.6 * expectedQuarterProgress)) < 1e-9)
        #expect(abs(quarter.y - (0.2 + 0.4 * expectedQuarterProgress)) < 1e-9)

        let middle = path.position(at: panStart + CursorFollowPath.panDuration / 2)
        let expectedMidProgress = EditorEasing.easeOutCubic(0.5)
        #expect(abs(middle.x - (0.2 + 0.6 * expectedMidProgress)) < 1e-9)
        #expect(abs(middle.y - (0.2 + 0.4 * expectedMidProgress)) < 1e-9)
        #expect(path.position(at: 3) == (0.8, 0.6))
        #expect(path.position(at: 10) == (0.8, 0.6))

        var previous = path.position(at: 0)
        for step in 1...4000 {
            let p = path.position(at: Double(step) * 0.001)
            #expect(hypot(p.x - previous.x, p.y - previous.y) < 0.01)
            previous = p
        }
    }

    @Test("Waypoints closer together than the pan duration are still continuous")
    func closelySpacedWaypoints() {
        let path = CursorFollowPath(waypoints: [
            .init(time: 0, x: 0.2, y: 0.2),
            .init(time: 1.0, x: 0.5, y: 0.5),
            .init(time: 1.3, x: 0.8, y: 0.3),
            .init(time: 1.6, x: 0.3, y: 0.7),
        ])
        var previous = path.position(at: 0)
        for step in 1...3000 {
            let time = Double(step) * 0.001
            let p = path.position(at: time)
            #expect(hypot(p.x - previous.x, p.y - previous.y) < 0.015, "jumped at \(time)")
            previous = p
        }
        #expect(path.position(at: 1.3) == (0.8, 0.3))
        #expect(path.position(at: 2.0) == (0.3, 0.7))
    }
}
