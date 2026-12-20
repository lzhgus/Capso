// Packages/AnnotationKit/Sources/AnnotationKit/Objects/SpotlightObject.swift
import Foundation
import CoreGraphics

/// Keeps an area bright while everything outside every spotlight is dimmed.
/// The dimming is drawn once for all spotlights by `renderDim`, so several
/// spotlights share one shade instead of stacking.
public final class SpotlightObject: AnnotationObject, @unchecked Sendable {
    public static let dimOpacity: CGFloat = 0.55
    public static let cornerRadius: CGFloat = 8

    public let id = ObjectID()
    public var style: StrokeStyle
    public var rect: CGRect

    public init(rect: CGRect, style: StrokeStyle = StrokeStyle()) {
        self.rect = rect
        self.style = style
    }

    public var bounds: CGRect { rect }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        rect.insetBy(dx: -threshold, dy: -threshold).contains(point)
    }

    /// Drawn by `renderDim` instead.
    public func render(in ctx: CGContext) {}

    public func move(by delta: CGSize) {
        rect.origin.x += delta.width; rect.origin.y += delta.height
    }

    public func copy() -> any AnnotationObject {
        SpotlightObject(rect: rect, style: style)
    }

    /// Dims `canvas` except inside every spotlight among `objects` (plus `extra`, e.g. one being drawn).
    /// Restricts drawing and hole overlap detection to `canvas ∩ clip` while preserving
    /// transparency-layer `.clear` semantics whenever multiple visible holes overlap.
    public static func renderDim(for objects: [any AnnotationObject], extra: CGRect? = nil, canvas: CGRect, in ctx: CGContext) {
        let holes = objects.compactMap { ($0 as? SpotlightObject)?.rect } + (extra.map { [$0] } ?? [])
        guard !holes.isEmpty else { return }

        let clipBounds = ctx.boundingBoxOfClipPath
        let drawRect: CGRect
        if !clipBounds.isNull, !clipBounds.isInfinite,
           clipBounds.origin.x.isFinite, clipBounds.origin.y.isFinite,
           clipBounds.size.width.isFinite, clipBounds.size.height.isFinite {
            drawRect = canvas.intersection(clipBounds)
        } else {
            drawRect = canvas
        }
        guard !drawRect.isNull, !drawRect.isEmpty else { return }

        let visibleHoles = holes.filter { $0.intersects(drawRect) }

        ctx.saveGState()
        ctx.setFillColor(CGColor(gray: 0, alpha: dimOpacity))
        if visibleHoles.isEmpty {
            ctx.fill(drawRect)
        } else if hasOverlappingHoles(visibleHoles) {
            ctx.clip(to: drawRect)
            ctx.beginTransparencyLayer(in: drawRect, auxiliaryInfo: nil)
            ctx.fill(drawRect)
            ctx.setBlendMode(.clear)
            for hole in visibleHoles {
                let r = min(cornerRadius, hole.width / 2, hole.height / 2)
                ctx.addPath(CGPath(roundedRect: hole, cornerWidth: r, cornerHeight: r, transform: nil))
                ctx.fillPath()
            }
            ctx.endTransparencyLayer()
        } else {
            ctx.clip(to: drawRect)
            let path = CGMutablePath()
            path.addRect(drawRect)
            for hole in visibleHoles {
                let r = min(cornerRadius, hole.width / 2, hole.height / 2)
                path.addRoundedRect(in: hole, cornerWidth: r, cornerHeight: r)
            }
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        }
        ctx.restoreGState()
    }

    private static func hasOverlappingHoles(_ holes: [CGRect]) -> Bool {
        guard holes.count > 1 else { return false }
        for i in 0..<holes.count {
            for j in (i + 1)..<holes.count where holes[i].intersects(holes[j]) {
                return true
            }
        }
        return false
    }
}
