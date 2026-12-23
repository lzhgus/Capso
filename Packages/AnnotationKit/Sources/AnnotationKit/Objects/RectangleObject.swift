// Packages/AnnotationKit/Sources/AnnotationKit/Objects/RectangleObject.swift
import Foundation
import CoreGraphics
import Synchronization

public final class RectangleObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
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
    public var rect: CGRect {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var cornerRadius: CGFloat = 0 {
        willSet { willMutate() }
        didSet { didMutate() }
    }

    public init(rect: CGRect, style: StrokeStyle = StrokeStyle()) {
        self.rect = rect
        self.style = style
    }

    public var bounds: CGRect { rect }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        if style.filled {
            return rect.insetBy(dx: -threshold, dy: -threshold).contains(point)
        }
        let outer = rect.insetBy(dx: -(threshold + style.lineWidth / 2), dy: -(threshold + style.lineWidth / 2))
        let inner = rect.insetBy(dx: threshold + style.lineWidth / 2, dy: threshold + style.lineWidth / 2)
        return outer.contains(point) && !inner.contains(point)
    }

    public func render(in ctx: CGContext) {
        ctx.saveGState()
        ctx.setAlpha(style.opacity)
        let path: CGPath
        if cornerRadius > 0 {
            path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        } else {
            path = CGPath(rect: rect, transform: nil)
        }
        if style.filled {
            ctx.setFillColor(style.color.cgColor)
            ctx.addPath(path); ctx.fillPath()
        } else {
            ctx.setStrokeColor(style.color.cgColor)
            ctx.setLineWidth(style.lineWidth)
            ctx.addPath(path); ctx.strokePath()
        }
        ctx.restoreGState()
    }

    public func move(by delta: CGSize) {
        rect = rect.offsetBy(dx: delta.width, dy: delta.height)
    }

    public func copy() -> any AnnotationObject {
        let c = RectangleObject(rect: rect, style: style)
        c.cornerRadius = cornerRadius
        return c
    }
}
