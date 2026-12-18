import Foundation
import CoreGraphics

public enum BezierSmoothing {
    public struct CubicSegment: Equatable, Sendable {
        public let end: CGPoint
        public let control1: CGPoint
        public let control2: CGPoint

        public init(end: CGPoint, control1: CGPoint, control2: CGPoint) {
            self.end = end
            self.control1 = control1
            self.control2 = control2
        }
    }

    /// Computes the Catmull-Rom cubic Bezier segment from `p1` to `p2` given
    /// neighboring points `p0` (before `p1`) and `p3` (after `p2`).
    @inline(__always)
    public static func cubicSegment(
        p0: CGPoint,
        p1: CGPoint,
        p2: CGPoint,
        p3: CGPoint
    ) -> CubicSegment {
        let cp1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
        let cp2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
        return CubicSegment(end: p2, control1: cp1, control2: cp2)
    }

    /// Computes the cubic Bezier segment at `segmentIndex` (`1..<points.count`)
    /// for a polyline containing at least 3 points.
    @inline(__always)
    public static func cubicSegment(in points: [CGPoint], at segmentIndex: Int) -> CubicSegment {
        let p0 = points[max(0, segmentIndex - 2)]
        let p1 = points[segmentIndex - 1]
        let p2 = points[segmentIndex]
        let p3 = points[min(points.count - 1, segmentIndex + 1)]
        return cubicSegment(p0: p0, p1: p1, p2: p2, p3: p3)
    }

    /// Returns the tight bounding box of a single cubic Bezier curve segment.
    public static func segmentBounds(from start: CGPoint, segment: CubicSegment) -> CGRect {
        let path = CGMutablePath()
        path.move(to: start)
        path.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
        return path.boundingBoxOfPath
    }

    public static func smoothPath(from points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard points.count >= 2 else {
            if let p = points.first { path.move(to: p) }
            return path
        }
        path.move(to: points[0])
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 1..<points.count {
            let segment = cubicSegment(in: points, at: i)
            path.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
        }
        return path
    }
}
