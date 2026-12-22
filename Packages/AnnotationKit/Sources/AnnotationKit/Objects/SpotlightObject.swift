// Packages/AnnotationKit/Sources/AnnotationKit/Objects/SpotlightObject.swift
import Foundation
import CoreGraphics

/// Keeps an area bright while everything outside every spotlight is dimmed.
/// The dimming is drawn once for all spotlights by `renderDim`, so several
/// spotlights share one shade instead of stacking.
public final class SpotlightObject: AnnotationObject, @unchecked Sendable {
    public static let dimOpacity: CGFloat = 0.55
    public static let cornerRadius: CGFloat = 8
    private static let dimColor = CGColor(gray: 0, alpha: dimOpacity)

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
        var hasSpotlights = extra != nil
        if !hasSpotlights {
            for object in objects where object is SpotlightObject {
                hasSpotlights = true
                break
            }
        }
        guard hasSpotlights else { return }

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

        var visibleHoles: [CGRect] = []
        for object in objects {
            if let spot = object as? SpotlightObject, spot.rect.intersects(drawRect) {
                visibleHoles.append(spot.rect)
            }
        }
        if let extra, extra.intersects(drawRect) {
            visibleHoles.append(extra)
        }

        ctx.saveGState()
        ctx.setFillColor(Self.dimColor)
        if visibleHoles.isEmpty {
            ctx.fill(drawRect)
        } else if hasOverlappingHoles(visibleHoles) {
            ctx.clip(to: drawRect)
            var rawUnion = visibleHoles[0]
            for i in 1..<visibleHoles.count {
                rawUnion = rawUnion.union(visibleHoles[i])
            }
            let layerRect = rawUnion.integral.intersection(drawRect)
            let drawArea = drawRect.width * drawRect.height
            let layerArea = layerRect.width * layerRect.height

            if !layerRect.isEmpty && layerArea < drawArea * 0.75 {
                // Fill the 4 outer non-hole bands directly without allocating a full-canvas
                // offscreen transparency layer, scoping the layer strictly to `layerRect`.
                if layerRect.minY > drawRect.minY {
                    ctx.fill(CGRect(
                        x: drawRect.minX,
                        y: drawRect.minY,
                        width: drawRect.width,
                        height: layerRect.minY - drawRect.minY
                    ))
                }
                if layerRect.maxY < drawRect.maxY {
                    ctx.fill(CGRect(
                        x: drawRect.minX,
                        y: layerRect.maxY,
                        width: drawRect.width,
                        height: drawRect.maxY - layerRect.maxY
                    ))
                }
                if layerRect.minX > drawRect.minX {
                    ctx.fill(CGRect(
                        x: drawRect.minX,
                        y: layerRect.minY,
                        width: layerRect.minX - drawRect.minX,
                        height: layerRect.height
                    ))
                }
                if layerRect.maxX < drawRect.maxX {
                    ctx.fill(CGRect(
                        x: layerRect.maxX,
                        y: layerRect.minY,
                        width: drawRect.maxX - layerRect.maxX,
                        height: layerRect.height
                    ))
                }

                ctx.saveGState()
                ctx.clip(to: layerRect)
                ctx.beginTransparencyLayer(in: layerRect, auxiliaryInfo: nil)
                ctx.fill(layerRect)
                ctx.setBlendMode(.clear)
                for hole in visibleHoles {
                    let r = min(cornerRadius, hole.width / 2, hole.height / 2)
                    ctx.addPath(CGPath(roundedRect: hole, cornerWidth: r, cornerHeight: r, transform: nil))
                    ctx.fillPath()
                }
                ctx.endTransparencyLayer()
                ctx.restoreGState()
            } else {
                ctx.beginTransparencyLayer(in: drawRect, auxiliaryInfo: nil)
                ctx.fill(drawRect)
                ctx.setBlendMode(.clear)
                for hole in visibleHoles {
                    let r = min(cornerRadius, hole.width / 2, hole.height / 2)
                    ctx.addPath(CGPath(roundedRect: hole, cornerWidth: r, cornerHeight: r, transform: nil))
                    ctx.fillPath()
                }
                ctx.endTransparencyLayer()
            }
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
