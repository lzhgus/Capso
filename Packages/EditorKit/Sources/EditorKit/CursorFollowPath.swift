// Packages/EditorKit/Sources/EditorKit/CursorFollowPath.swift

import Foundation

/// Where a follow-cursor zoom looks over time. Instead of chasing the cursor
/// every frame, the camera holds on places where the cursor settles and pans
/// between them with an eased move that arrives as the cursor settles.
public struct CursorFollowPath: Sendable {
    struct Waypoint: Equatable {
        var time: TimeInterval
        var x: Double
        var y: Double
    }

    static let sampleInterval: TimeInterval = 0.04
    /// Cursor movement inside this radius (normalized) keeps the camera where it is.
    static let holdRadius: Double = 0.08
    /// The cursor counts as settled once it stays inside this radius…
    static let settleRadius: Double = 0.05
    /// …for at least this long.
    static let settleDuration: TimeInterval = 0.12
    static let panDuration: TimeInterval = 0.35

    let waypoints: [Waypoint]

    /// Returns the clamped active crop rectangle, or `nil` when full-frame or degenerate.
    public static func effectiveCropRect(_ cropRect: NormalizedRect?) -> NormalizedRect? {
        guard let rawCrop = cropRect else { return nil }
        let clamped = rawCrop.clamped()
        guard clamped.width > 1e-6, clamped.height > 1e-6 else { return nil }
        let isFull = abs(clamped.x) < 1e-6 &&
            abs(clamped.y) < 1e-6 &&
            abs(clamped.width - 1.0) < 1e-6 &&
            abs(clamped.height - 1.0) < 1e-6
        return isFull ? nil : clamped
    }

    /// Maps a full-source normalized point `[0, 1]²` into cropped `[0, 1]²` coordinates.
    public static func mapToCroppedSpace(
        _ point: (x: Double, y: Double),
        cropRect: NormalizedRect?
    ) -> (x: Double, y: Double) {
        guard let crop = effectiveCropRect(cropRect) else {
            return point
        }
        return (
            x: min(1.0, max(0.0, (point.x - crop.x) / crop.width)),
            y: min(1.0, max(0.0, (point.y - crop.y) / crop.height))
        )
    }

    public init(
        timeline: SmoothedCursorTimeline,
        from start: TimeInterval,
        to end: TimeInterval,
        cropRect: NormalizedRect? = nil
    ) {
        guard start <= end else {
            self.waypoints = []
            return
        }
        let resolvedCrop = Self.effectiveCropRect(cropRect)
        var builder = WaypointBuilder()
        var t = start
        let step = Self.sampleInterval

        if let crop = resolvedCrop {
            let cropX = crop.x
            let cropY = crop.y
            let invW = 1.0 / crop.width
            let invH = 1.0 / crop.height
            while t <= end {
                let raw = timeline.position(at: t)
                let mx = min(1.0, max(0.0, (raw.x - cropX) * invW))
                let my = min(1.0, max(0.0, (raw.y - cropY) * invH))
                builder.consume(Waypoint(time: t, x: mx, y: my))
                t += step
            }
        } else {
            while t <= end {
                let p = timeline.position(at: t)
                builder.consume(Waypoint(time: t, x: p.x, y: p.y))
                t += step
            }
        }
        self.waypoints = builder.finish()
    }

    init(waypoints: [Waypoint]) {
        self.waypoints = waypoints
    }

    /// Camera focus at `time`.
    public func position(at time: TimeInterval) -> (x: Double, y: Double) {
        guard let first = waypoints.first else { return (0.5, 0.5) }
        guard waypoints.count > 1 else { return (first.x, first.y) }

        if time < first.time {
            return (first.x, first.y)
        }

        // Binary search for the last waypoint with `waypoint.time <= time`.
        var lo = 0
        var hi = waypoints.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if waypoints[mid].time <= time {
                lo = mid
            } else {
                hi = mid - 1
            }
        }

        let current = waypoints[lo]
        guard lo + 1 < waypoints.count else {
            return (current.x, current.y)
        }
        let next = waypoints[lo + 1]
        // A pan never starts before the previous one arrives, so close waypoints get shorter pans.
        let panStart = max(next.time - Self.panDuration, current.time)
        if time < panStart {
            return (current.x, current.y)
        }
        let p = EditorEasing.easeOutCubic((time - panStart) / (next.time - panStart))
        return (current.x + (next.x - current.x) * p, current.y + (next.y - current.y) * p)
    }

    private struct WaypointBuilder {
        private static let holdRadiusSq = holdRadius * holdRadius
        private static let settleRadiusSq = settleRadius * settleRadius

        private var waypoints: [Waypoint] = []
        private var anchor: Waypoint?
        private var anchorSum = (x: 0.0, y: 0.0, count: 0.0)
        private var candidate: Waypoint?
        private var candidateSum = (x: 0.0, y: 0.0, count: 0.0)

        mutating func consume(_ sample: Waypoint) {
            guard let currentAnchor = anchor else {
                anchor = sample
                anchorSum = (sample.x, sample.y, 1.0)
                return
            }

            if candidate == nil {
                if distanceSquared(sample, currentAnchor) <= Self.holdRadiusSq {
                    anchorSum = (anchorSum.x + sample.x, anchorSum.y + sample.y, anchorSum.count + 1)
                    return
                }
                candidate = sample
                candidateSum = (sample.x, sample.y, 1)
                return
            }

            guard let start = candidate else { return }
            if distanceSquared(sample, start) > Self.settleRadiusSq {
                candidate = sample
                candidateSum = (sample.x, sample.y, 1)
                return
            }
            candidateSum = (candidateSum.x + sample.x, candidateSum.y + sample.y, candidateSum.count + 1)
            guard sample.time - start.time >= settleDuration - 1e-6 else { return }

            let settled = Waypoint(time: start.time, x: candidateSum.x / candidateSum.count, y: candidateSum.y / candidateSum.count)
            let current = Waypoint(time: currentAnchor.time, x: anchorSum.x / anchorSum.count, y: anchorSum.y / anchorSum.count)
            if distanceSquared(settled, current) >= Self.settleRadiusSq {
                waypoints.append(current)
                anchor = settled
                anchorSum = candidateSum
            }
            candidate = nil
        }

        mutating func finish() -> [Waypoint] {
            if let currentAnchor = anchor {
                waypoints.append(Waypoint(time: currentAnchor.time, x: anchorSum.x / anchorSum.count, y: anchorSum.y / anchorSum.count))
            }
            return waypoints
        }
    }

    @inline(__always)
    private static func distanceSquared(_ a: Waypoint, _ b: Waypoint) -> Double {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return dx * dx + dy * dy
    }
}
