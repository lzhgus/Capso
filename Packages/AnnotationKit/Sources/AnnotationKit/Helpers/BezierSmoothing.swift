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

    /// Returns the exact tight bounding box of a single cubic Bezier curve segment
    /// using closed-form analytical extrema (zero heap allocation).
    @inline(__always)
    public static func segmentBounds(from start: CGPoint, segment: CubicSegment) -> CGRect {
        let (minX, maxX) = cubicAxisBounds(start.x, segment.control1.x, segment.control2.x, segment.end.x)
        let (minY, maxY) = cubicAxisBounds(start.y, segment.control1.y, segment.control2.y, segment.end.y)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    @inline(__always)
    private static func cubicAxisBounds(
        _ p0: CGFloat,
        _ p1: CGFloat,
        _ p2: CGFloat,
        _ p3: CGFloat
    ) -> (min: CGFloat, max: CGFloat) {
        var minVal = min(p0, p3)
        var maxVal = max(p0, p3)
        // Convex-hull fast path: if both control points lie inside [minVal, maxVal],
        // the curve cannot exceed its endpoints on this axis.
        if p1 >= minVal && p1 <= maxVal && p2 >= minVal && p2 <= maxVal {
            return (minVal, maxVal)
        }

        // Derivative B'(t) = 3 * (a*t^2 + 2*b*t + c) = 0
        let a = -p0 + 3 * p1 - 3 * p2 + p3
        let b = p0 - 2 * p1 + p2
        let c = p1 - p0

        @inline(__always)
        func includeRoot(_ t: CGFloat) {
            guard t > 0 && t < 1 else { return }
            let u = 1 - t
            let u2 = u * u
            let t2 = t * t
            let value = u2 * u * p0 + 3 * u2 * t * p1 + 3 * u * t2 * p2 + t2 * t * p3
            if value < minVal { minVal = value }
            if value > maxVal { maxVal = value }
        }

        if abs(a) < 1e-12 {
            if abs(b) > 1e-12 {
                includeRoot(-c / (2 * b))
            }
        } else {
            let disc = b * b - a * c
            if disc >= 0 {
                let root = disc.squareRoot()
                let invA = 1 / a
                includeRoot((-b + root) * invA)
                includeRoot((-b - root) * invA)
            }
        }
        return (minVal, maxVal)
    }
}
