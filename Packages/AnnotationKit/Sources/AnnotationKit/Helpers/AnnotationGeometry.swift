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
        distanceSquaredToQuadraticCurve(point: point, start: start, control: control, end: end).squareRoot()
    }

    /// Exact squared Euclidean distance from `point` to the quadratic Bezier curve
    /// defined by `(start, control, end)` using closed-form cubic roots of
    /// `(Q(t) - P) · Q'(t) = 0`.
    static func distanceSquaredToQuadraticCurve(
        point: CGPoint,
        start: CGPoint,
        control: CGPoint,
        end: CGPoint
    ) -> CGFloat {
        // Q(t) = A*t^2 + 2*B*t + P0, with C = P0 - P
        let ax = start.x - 2 * control.x + end.x
        let ay = start.y - 2 * control.y + end.y
        let aa = ax * ax + ay * ay
        if aa < 1e-12 {
            return distanceSquaredToSegment(point: point, start: start, end: end)
        }

        let bx = control.x - start.x
        let by = control.y - start.y
        let cx = start.x - point.x
        let cy = start.y - point.y

        // Normalized cubic: t^3 + c2*t^2 + c1*t + c0 = 0
        let invAA = 1 / aa
        let c2 = 3 * (ax * bx + ay * by) * invAA
        let c1 = (2 * (bx * bx + by * by) + (ax * cx + ay * cy)) * invAA
        let c0 = (bx * cx + by * cy) * invAA

        @inline(__always)
        func distSq(at t: CGFloat) -> CGFloat {
            let clamped = max(0, min(1, t))
            let dx = (ax * clamped + 2 * bx) * clamped + cx
            let dy = (ay * clamped + 2 * by) * clamped + cy
            return dx * dx + dy * dy
        }

        // Start with endpoints t = 0 and t = 1.
        let endDX = end.x - point.x
        let endDY = end.y - point.y
        var best = min(cx * cx + cy * cy, endDX * endDX + endDY * endDY)

        let shift = c2 / 3
        let p = c1 - c2 * shift
        let q = (2 * c2 * c2 * c2 / 27) - (c2 * c1 / 3) + c0
        let halfQ = q * 0.5
        let thirdP = p / 3
        let disc = halfQ * halfQ + thirdP * thirdP * thirdP

        if disc >= 0 {
            let sqrtDisc = disc.squareRoot()
            let u = cbrt(-halfQ + sqrtDisc) + cbrt(-halfQ - sqrtDisc)
            let t = u - shift
            if t > 0 && t < 1 {
                best = min(best, distSq(at: t))
            }
        } else {
            let negThirdP = -thirdP
            let r = 2 * negThirdP.squareRoot()
            let denom = (negThirdP * negThirdP * negThirdP).squareRoot()
            let cosArg = max(-1, min(1, -halfQ / denom))
            let phi = acos(cosArg) / 3
            let twoPiOver3: CGFloat = 2 * .pi / 3
            for k in 0..<3 {
                let t = r * cos(phi + CGFloat(k) * twoPiOver3) - shift
                if t > 0 && t < 1 {
                    best = min(best, distSq(at: t))
                }
            }
        }

        return best
    }

    @inline(__always)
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

    @inline(__always)
    static func distanceToSegment(point: CGPoint, start: CGPoint, end: CGPoint) -> CGFloat {
        distanceSquaredToSegment(point: point, start: start, end: end).squareRoot()
    }

    @inline(__always)
    static func distanceSquaredToSegment(point: CGPoint, start: CGPoint, end: CGPoint) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSq = dx * dx + dy * dy
        guard lengthSq > 0 else {
            let px = point.x - start.x
            let py = point.y - start.y
            return px * px + py * py
        }

        var t = ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSq
        if t < 0 { t = 0 } else if t > 1 { t = 1 }
        let px = point.x - (start.x + t * dx)
        let py = point.y - (start.y + t * dy)
        return px * px + py * py
    }

    static func curveEndAngle(start: CGPoint, control: CGPoint?, end: CGPoint) -> CGFloat {
        if let control {
            let dx = end.x - control.x
            let dy = end.y - control.y
            if dx * dx + dy * dy > 0 {
                return atan2(dy, dx)
            }
        }
        return atan2(end.y - start.y, end.x - start.x)
    }

    /// Points along a straight line or quadratic curve from `start` to `end`.
    static func curvePoints(start: CGPoint, control: CGPoint?, end: CGPoint, count: Int) -> [CGPoint] {
        guard count > 1, let control else {
            return [start, end]
        }
        var result: [CGPoint] = []
        result.reserveCapacity(count + 1)
        let invCount = 1 / CGFloat(count)
        for i in 0...count {
            let t = CGFloat(i) * invCount
            let u = 1 - t
            let a = u * u
            let b = 2 * u * t
            let d = t * t
            result.append(CGPoint(
                x: a * start.x + b * control.x + d * end.x,
                y: a * start.y + b * control.y + d * end.y
            ))
        }
        return result
    }
}
