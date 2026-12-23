import Foundation
import CoreGraphics
import Synchronization

public final class LineObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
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

    public init(start: CGPoint, end: CGPoint, style: StrokeStyle = StrokeStyle()) {
        self.start = start
        self.end = end
        self.style = style
    }

    public var bounds: CGRect {
        let padding = max(style.lineWidth, 1)
        let minX = min(start.x, end.x) - padding
        let minY = min(start.y, end.y) - padding
        let maxX = max(start.x, end.x) + padding
        let maxY = max(start.y, end.y) + padding
        if let controlPoint {
            let cMinX = min(minX, controlPoint.x - padding)
            let cMinY = min(minY, controlPoint.y - padding)
            return CGRect(
                x: cMinX,
                y: cMinY,
                width: max(maxX, controlPoint.x + padding) - cMinX,
                height: max(maxY, controlPoint.y + padding) - cMinY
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
        ctx.setStrokeColor(style.color.cgColor)
        ctx.setLineWidth(style.lineWidth)
        ctx.setAlpha(style.opacity)
        ctx.setLineCap(.round)
        style.pattern.apply(to: ctx, lineWidth: style.lineWidth)
        ctx.move(to: start)
        if let controlPoint {
            ctx.addQuadCurve(to: end, control: controlPoint)
        } else {
            ctx.addLine(to: end)
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    public func move(by delta: CGSize) {
        start = CGPoint(x: start.x + delta.width, y: start.y + delta.height)
        end = CGPoint(x: end.x + delta.width, y: end.y + delta.height)
        if let cp = controlPoint {
            controlPoint = CGPoint(x: cp.x + delta.width, y: cp.y + delta.height)
        }
    }

    public func copy() -> any AnnotationObject {
        let copy = LineObject(start: start, end: end, style: style)
        copy.controlPoint = controlPoint
        return copy
    }
}
