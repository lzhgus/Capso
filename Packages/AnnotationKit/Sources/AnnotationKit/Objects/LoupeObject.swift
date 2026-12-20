// Packages/AnnotationKit/Sources/AnnotationKit/Objects/LoupeObject.swift
import Foundation
import CoreGraphics

/// A round magnifier that enlarges what lies under its center.
///
/// It never samples the screenshot by itself: `AnnotationRenderer.drawObjects` hands it
/// pixels that already include every redaction, so hidden content can't reappear enlarged.
public final class LoupeObject: AnnotationObject, @unchecked Sendable {
    public static let minimumRadius: CGFloat = 24
    /// The choices offered in the toolbars. The ends are also the allowed range.
    public static let magnifications: [CGFloat] = [1.5, 2, 3, 4]
    public static let defaultMagnification: CGFloat = 2

    public let id = ObjectID()
    public var style: StrokeStyle
    public var center: CGPoint
    public var radius: CGFloat {
        didSet { radius = Self.clampedRadius(radius) }
    }
    public var magnification: CGFloat {
        didSet { magnification = Self.clampedMagnification(magnification) }
    }

    public init(
        center: CGPoint,
        radius: CGFloat,
        magnification: CGFloat = LoupeObject.defaultMagnification,
        style: StrokeStyle = StrokeStyle()
    ) {
        self.center = center
        self.radius = Self.clampedRadius(radius)
        self.magnification = Self.clampedMagnification(magnification)
        self.style = style
    }

    private static func clampedRadius(_ value: CGFloat) -> CGFloat {
        max(minimumRadius, value)
    }

    private static func clampedMagnification(_ value: CGFloat) -> CGFloat {
        min(max(value, magnifications.first!), magnifications.last!)
    }

    private var circle: CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    public var bounds: CGRect {
        circle.insetBy(dx: -style.lineWidth / 2, dy: -style.lineWidth / 2)
    }

    /// Whole pixels needed to fill the circle, with room for interpolation at the edge.
    var sampleRect: CGRect {
        let half = radius / magnification + 2
        return CGRect(x: center.x - half, y: center.y - half, width: half * 2, height: half * 2).integral
    }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        hypot(point.x - center.x, point.y - center.y) <= radius + threshold
    }

    /// Without pixels to enlarge, only the dark glass and its ring are drawn.
    public func render(in ctx: CGContext) {
        drawGlass(in: ctx)
        drawRing(in: ctx)
    }

    /// Draws the magnifier. `sourceOrigin` is where the top-left corner of `sourceImage` sits
    /// in image coordinates. Like the other objects, this expects a flipped context.
    public func renderWithSource(in ctx: CGContext, sourceImage: CGImage, sourceOrigin: CGPoint = .zero) {
        drawGlass(in: ctx)

        ctx.saveGState()
        ctx.addEllipse(in: circle)
        ctx.clip()
        ctx.interpolationQuality = .high
        // Scaling the whole image around `center` keeps proportions right past its edges too.
        let height = CGFloat(sourceImage.height) * magnification
        ctx.translateBy(
            x: center.x + (sourceOrigin.x - center.x) * magnification,
            y: center.y + (sourceOrigin.y - center.y) * magnification + height
        )
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(sourceImage, in: CGRect(
            x: 0, y: 0, width: CGFloat(sourceImage.width) * magnification, height: height
        ))
        ctx.restoreGState()

        drawRing(in: ctx)
    }

    /// The soft shadow, and the dark base seen where the circle reaches past the image.
    private func drawGlass(in ctx: CGContext) {
        ctx.saveGState()
        // Shadows ignore the context's scale, so apply it here to match any zoom level.
        let scale = hypot(ctx.ctm.a, ctx.ctm.b)
        ctx.setShadow(offset: .zero, blur: 10 * scale, color: CGColor(gray: 0, alpha: 0.45))
        ctx.setFillColor(CGColor(gray: 0.14, alpha: 1))
        ctx.fillEllipse(in: circle)
        ctx.restoreGState()
    }

    private func drawRing(in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.5))
        ctx.setLineWidth(0.5)
        let inset = min(style.lineWidth / 2 + 0.25, radius)
        ctx.strokeEllipse(in: circle.insetBy(dx: inset, dy: inset))
        ctx.setAlpha(style.opacity)
        ctx.setStrokeColor(style.color.cgColor)
        ctx.setLineWidth(style.lineWidth)
        ctx.strokeEllipse(in: circle)
        ctx.restoreGState()
    }

    public func move(by delta: CGSize) {
        center.x += delta.width
        center.y += delta.height
    }

    public func copy() -> any AnnotationObject {
        LoupeObject(center: center, radius: radius, magnification: magnification, style: style)
    }
}
