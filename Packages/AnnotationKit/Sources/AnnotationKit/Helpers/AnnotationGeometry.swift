import CoreGraphics
import Foundation

enum AnnotationGeometry {
    static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let overlap = a.intersection(b)
        guard !overlap.isNull else { return 0 }
        let shared = overlap.width * overlap.height
        let union = a.width * a.height + b.width * b.height - shared
        return union > 0 ? shared / union : 0
    }

    static func distanceToQuadraticCurve(
        point: CGPoint,
        start: CGPoint,
        control: CGPoint,
        end: CGPoint
    ) -> CGFloat {
        var best = CGFloat.greatestFiniteMagnitude
        var previous = start

        for i in 1...32 {
            let t = CGFloat(i) / 32
            let current = quadraticPoint(t: t, start: start, control: control, end: end)
            best = min(best, distanceToSegment(point: point, start: previous, end: current))
            previous = current
        }

        return best
    }

    static func quadraticPoint(
        t: CGFloat,
        start: CGPoint,
        control: CGPoint,
        end: CGPoint
    ) -> CGPoint {
        let u = 1 - t
        return CGPoint(
            x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
            y: u * u * start.y + 2 * u * t * control.y + t * t * end.y
        )
    }

    static func distanceToSegment(point: CGPoint, start: CGPoint, end: CGPoint) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSq = dx * dx + dy * dy
        guard lengthSq > 0 else { return hypot(point.x - start.x, point.y - start.y) }

        var t = ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSq
        t = max(0, min(1, t))
        let projection = CGPoint(x: start.x + t * dx, y: start.y + t * dy)
        return hypot(point.x - projection.x, point.y - projection.y)
    }

    static func curveEndAngle(start: CGPoint, control: CGPoint?, end: CGPoint) -> CGFloat {
        if let control, hypot(end.x - control.x, end.y - control.y) > 0 {
            return atan2(end.y - control.y, end.x - control.x)
        }
        return atan2(end.y - start.y, end.x - start.x)
    }

    /// Points along a straight line or quadratic curve from `start` to `end`.
    static func curvePoints(start: CGPoint, control: CGPoint?, end: CGPoint, count: Int) -> [CGPoint] {
        let c = control ?? CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        return (0...count).map { i in
            let t: CGFloat = CGFloat(i) / CGFloat(count)
            let u: CGFloat = 1 - t
            let a: CGFloat = u * u
            let b: CGFloat = 2 * u * t
            let d: CGFloat = t * t
            let x: CGFloat = a * start.x + b * c.x + d * end.x
            let y: CGFloat = a * start.y + b * c.y + d * end.y
            return CGPoint(x: x, y: y)
        }
    }
}
