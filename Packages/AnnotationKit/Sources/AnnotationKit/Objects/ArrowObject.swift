// Packages/AnnotationKit/Sources/AnnotationKit/Objects/ArrowObject.swift
import Foundation
import CoreGraphics
import Synchronization

public final class ArrowObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
    public let id = ObjectID()
    internal let spatialTag = AnnotationMutationTracker.allocateTag()
    private let _mutationRevision = Atomic<UInt64>(0)
    internal var lastCapturedDragSessionID: UInt64 = 0

    internal var mutationRevision: UInt64 {
        _mutationRevision.load(ordering: .relaxed)
    }

    @inline(__always)
    private func willMutate() {
        AnnotationMutationTracker.willMutate(self)
    }

    @inline(__always)
    private func didMutate() {
        _mutationRevision.wrappingAdd(1, ordering: .relaxed)
        AnnotationMutationTracker.didMutate(tag: spatialTag)
    }

    public var style: StrokeStyle {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var start: CGPoint {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var end: CGPoint {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var controlPoint: CGPoint? {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var headLength: CGFloat = 15 {
        willSet { willMutate() }
        didSet { didMutate() }
    }

    public init(start: CGPoint, end: CGPoint, style: StrokeStyle = StrokeStyle()) {
        self.start = start
        self.end = end
        self.style = style
    }

    /// Arrowhead length scales with stroke width for visual consistency.
    private var effectiveHeadLength: CGFloat {
        max(headLength, style.lineWidth * 3)
    }

    public var bounds: CGRect {
        let hl = effectiveHeadLength
        let minX = min(start.x, end.x) - hl
        let minY = min(start.y, end.y) - hl
        let maxX = max(start.x, end.x) + hl
        let maxY = max(start.y, end.y) + hl
        if let controlPoint {
            let cMinX = min(minX, controlPoint.x - hl)
            let cMinY = min(minY, controlPoint.y - hl)
            return CGRect(
                x: cMinX,
                y: cMinY,
                width: max(maxX, controlPoint.x + hl) - cMinX,
                height: max(maxY, controlPoint.y + hl) - cMinY
            )
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        let maxDistance = threshold + style.lineWidth / 2
        guard bounds.insetBy(dx: -maxDistance, dy: -maxDistance).contains(point) else { return false }
        let maxDistSq = maxDistance * maxDistance
        if let controlPoint {
            return AnnotationGeometry.distanceSquaredToQuadraticCurve(
                point: point,
                start: start,
                control: controlPoint,
                end: end
            ) <= maxDistSq
        }
        if start == end {
            let dx = point.x - start.x
            let dy = point.y - start.y
            return dx * dx + dy * dy <= threshold * threshold
        }
        return AnnotationGeometry.distanceSquaredToSegment(point: point, start: start, end: end) <= maxDistSq
    }

    public func render(in ctx: CGContext) {
        ctx.saveGState()
        let color = style.color.cgColor
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineWidth(style.lineWidth)
        ctx.setAlpha(style.opacity)
        let hl = effectiveHeadLength
        let endAngle = AnnotationGeometry.curveEndAngle(start: start, control: controlPoint, end: end)

        switch style.arrowHead {
        case .standard:
            strokeShaft(in: ctx, cap: .round)
            ctx.setLineDash(phase: 0, lengths: [])
            let (p1, p2) = headCorners(tip: end, angle: endAngle, length: hl, spread: .pi / 6)
            ctx.move(to: end); ctx.addLine(to: p1)
            ctx.move(to: end); ctx.addLine(to: p2)
            ctx.strokePath()
        case .filled, .double:
            let headLength = hl * 1.2
            let trim = headLength * 0.8
            // Dots are zero-length dashes, which only a round cap makes visible.
            let cap: CGLineCap = style.pattern == .dotted ? .round : .butt
            strokeShaft(in: ctx, cap: cap, trimStart: style.arrowHead == .double ? trim : 0, trimEnd: trim)
            fillHead(in: ctx, tip: end, angle: endAngle, length: headLength)
            if style.arrowHead == .double {
                let startAngle = AnnotationGeometry.curveEndAngle(start: end, control: controlPoint, end: start)
                fillHead(in: ctx, tip: start, angle: startAngle, length: headLength)
            }
        case .tapered:
            fillTaperedShaft(in: ctx, headLength: hl * 1.3)
            fillHead(in: ctx, tip: end, angle: endAngle, length: hl * 1.3)
        }
        ctx.restoreGState()
    }

    private func strokeShaft(in ctx: CGContext, cap: CGLineCap, trimStart: CGFloat = 0, trimEnd: CGFloat = 0) {
        ctx.setLineCap(cap)
        style.pattern.apply(to: ctx, lineWidth: style.lineWidth)
        if trimStart == 0 && trimEnd == 0 {
            ctx.move(to: start)
            if let controlPoint {
                ctx.addQuadCurve(to: end, control: controlPoint)
            } else {
                ctx.addLine(to: end)
            }
        } else {
            let (points, _) = trimmedShaftPoints(trimStart: trimStart, trimEnd: trimEnd)
            ctx.addLines(between: points)
        }
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
    }

    /// The shaft as a polyline, shortened by `trimStart` / `trimEnd` along its length
    /// so it ends at the base of a solid head instead of poking through its tip.
    /// Also returns the cumulative arc length at each returned vertex.
    private func trimmedShaftPoints(trimStart: CGFloat, trimEnd: CGFloat) -> (points: [CGPoint], cumulative: [CGFloat]) {
        guard let controlPoint else {
            let dx = end.x - start.x
            let dy = end.y - start.y
            let total = (dx * dx + dy * dy).squareRoot()
            guard total > 0 else { return ([start, start], [0, 0]) }
            let from = min(trimStart, total * 0.5)
            let to = max(total - trimEnd, from)
            let invTotal = 1 / total
            let p0 = CGPoint(x: start.x + dx * (from * invTotal), y: start.y + dy * (from * invTotal))
            let p1 = CGPoint(x: start.x + dx * (to * invTotal), y: start.y + dy * (to * invTotal))
            return ([p0, p1], [0, to - from])
        }

        let segmentCount = 24
        var samplePts = [CGPoint]()
        samplePts.reserveCapacity(segmentCount + 1)
        var lengths = [CGFloat]()
        lengths.reserveCapacity(segmentCount + 1)

        var prev = start
        samplePts.append(start)
        lengths.append(0)
        var running: CGFloat = 0
        let invN = 1 / CGFloat(segmentCount)
        for i in 1...segmentCount {
            let t = CGFloat(i) * invN
            let u = 1 - t
            let a = u * u
            let b = 2 * u * t
            let d = t * t
            let p = CGPoint(
                x: a * start.x + b * controlPoint.x + d * end.x,
                y: a * start.y + b * controlPoint.y + d * end.y
            )
            let dx = p.x - prev.x
            let dy = p.y - prev.y
            running += (dx * dx + dy * dy).squareRoot()
            samplePts.append(p)
            lengths.append(running)
            prev = p
        }

        let total = running
        let from = min(trimStart, total * 0.5)
        let to = max(total - trimEnd, from)

        @inline(__always)
        func interpolate(at distance: CGFloat) -> CGPoint {
            for i in 1..<lengths.count where lengths[i] >= distance {
                let segLen = max(lengths[i] - lengths[i - 1], .ulpOfOne)
                let frac = (distance - lengths[i - 1]) / segLen
                let p0 = samplePts[i - 1]
                let p1 = samplePts[i]
                return CGPoint(x: p0.x + (p1.x - p0.x) * frac, y: p0.y + (p1.y - p0.y) * frac)
            }
            return samplePts[0]
        }

        var outPoints = [CGPoint]()
        outPoints.reserveCapacity(segmentCount + 2)
        var outCum = [CGFloat]()
        outCum.reserveCapacity(segmentCount + 2)

        outPoints.append(interpolate(at: from))
        outCum.append(0)
        for i in 0..<samplePts.count {
            let d = lengths[i]
            if d > from && d < to {
                outPoints.append(samplePts[i])
                outCum.append(d - from)
            }
        }
        outPoints.append(interpolate(at: to))
        outCum.append(to - from)
        return (outPoints, outCum)
    }

    @inline(__always)
    private func headCorners(tip: CGPoint, angle: CGFloat, length: CGFloat, spread: CGFloat) -> (CGPoint, CGPoint) {
        (CGPoint(x: tip.x - length * cos(angle - spread), y: tip.y - length * sin(angle - spread)),
         CGPoint(x: tip.x - length * cos(angle + spread), y: tip.y - length * sin(angle + spread)))
    }

    private func fillHead(in ctx: CGContext, tip: CGPoint, angle: CGFloat, length: CGFloat) {
        let (p1, p2) = headCorners(tip: tip, angle: angle, length: length, spread: .pi / 7)
        ctx.move(to: tip)
        ctx.addLine(to: p1)
        ctx.addLine(to: p2)
        ctx.closePath()
        ctx.fillPath()
    }

    /// A filled outline that is thin at the tail and as wide as the stroke near the head.
    private func fillTaperedShaft(in ctx: CGContext, headLength: CGFloat) {
        let (points, cumulative) = trimmedShaftPoints(trimStart: 0, trimEnd: headLength * 0.8)
        let count = points.count
        guard count >= 2, let total = cumulative.last, total > 0 else { return }

        let invTotal = 1 / max(total, 1)
        var polygon = [CGPoint](repeating: .zero, count: count * 2)
        let lastIdx = count - 1

        for i in 0..<count {
            let p = points[i]
            let a = points[i > 0 ? i - 1 : 0]
            let b = points[i < lastIdx ? i + 1 : lastIdx]
            let tx = b.x - a.x
            let ty = b.y - a.y
            let lenSq = tx * tx + ty * ty
            let nx: CGFloat
            let ny: CGFloat
            if lenSq > 0 {
                let invLen = 1 / lenSq.squareRoot()
                nx = -ty * invLen
                ny = tx * invLen
            } else {
                nx = 0
                ny = 1
            }
            let progress = min(cumulative[i] * invTotal, 1)
            let half = style.lineWidth * (0.15 + 0.85 * progress)
            let ox = half * nx
            let oy = half * ny
            polygon[i] = CGPoint(x: p.x + ox, y: p.y + oy)
            polygon[count * 2 - 1 - i] = CGPoint(x: p.x - ox, y: p.y - oy)
        }
        ctx.addLines(between: polygon)
        ctx.closePath()
        ctx.fillPath()
    }

    public func move(by delta: CGSize) {
        start.x += delta.width; start.y += delta.height
        end.x += delta.width; end.y += delta.height
        controlPoint?.x += delta.width
        controlPoint?.y += delta.height
    }

    public func copy() -> any AnnotationObject {
        let c = ArrowObject(start: start, end: end, style: style)
        c.controlPoint = controlPoint
        c.headLength = headLength
        return c
    }
}
