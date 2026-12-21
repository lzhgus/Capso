import Foundation
import CoreGraphics
import AppKit
import SharedKit

public final class TextObject: AnnotationObject, @unchecked Sendable {
    private static let glyphTraceStrokeWidth: CGFloat = 3.0

    private struct IntrinsicSizeCache {
        let text: String
        let fontName: String
        let fontSize: CGFloat
        let size: CGSize
    }

    public let id = ObjectID()
    public var style: StrokeStyle
    public var text: String
    public var origin: CGPoint
    public var boxSize: CGSize?
    public var fontSize: CGFloat
    public var fontName: String
    public var fillColor: AnnotationColor?
    public var outlineColor: AnnotationColor?
    public var glyphStrokeColor: AnnotationColor?

    private let sizeCacheLock = NSLock()
    private var cachedIntrinsicSize: IntrinsicSizeCache?

    public init(
        text: String,
        origin: CGPoint,
        boxSize: CGSize? = nil,
        fontSize: CGFloat = 48,
        fontName: String = ".AppleSystemUIFont",
        fillColor: AnnotationColor? = nil,
        outlineColor: AnnotationColor? = nil,
        glyphStrokeColor: AnnotationColor? = nil,
        style: StrokeStyle = StrokeStyle()
    ) {
        self.text = text
        self.origin = origin
        self.boxSize = boxSize
        self.fontSize = fontSize
        self.fontName = fontName
        self.fillColor = fillColor
        self.outlineColor = outlineColor
        self.glyphStrokeColor = glyphStrokeColor
        self.style = style
    }

    private func resolvedFont(name: String, size: CGFloat) -> NSFont {
        NSFont(name: name, size: size) ?? NSFont.safeSystemFont(ofSize: size, weight: .medium)
    }

    private func intrinsicTextSize() -> CGSize {
        let currentText = text
        let currentFontName = fontName
        let currentFontSize = fontSize
        if let cached = sizeCacheLock.withLock({ cachedIntrinsicSize }),
           cached.text == currentText,
           cached.fontName == currentFontName,
           cached.fontSize == currentFontSize {
            return cached.size
        }
        let font = resolvedFont(name: currentFontName, size: currentFontSize)
        let size = (currentText as NSString).size(withAttributes: [.font: font])
        sizeCacheLock.withLock {
            cachedIntrinsicSize = IntrinsicSizeCache(
                text: currentText,
                fontName: currentFontName,
                fontSize: currentFontSize,
                size: size
            )
        }
        return size
    }

    private var fillAttributes: [NSAttributedString.Key: Any] {
        let font = resolvedFont(name: fontName, size: fontSize)
        return [
            .font: font,
            .foregroundColor: style.color.nsColor.withAlphaComponent(style.opacity),
        ]
    }

    private var traceAttributes: [NSAttributedString.Key: Any]? {
        guard let glyphStrokeColor else { return nil }
        var attrs = fillAttributes
        attrs[.strokeColor] = glyphStrokeColor.nsColor
        attrs[.strokeWidth] = Self.glyphTraceStrokeWidth
        return attrs
    }

    private var textBounds: CGRect {
        if let boxSize {
            return CGRect(origin: origin, size: boxSize)
        }
        return CGRect(origin: origin, size: intrinsicTextSize())
    }

    private var boxPadding: CGFloat { 4 }

    private var effectPadding: CGFloat {
        let boxEffectPadding = (fillColor != nil || outlineColor != nil) ? boxPadding : 0
        let glyphStrokePadding = glyphStrokeColor == nil ? 0 : max(boxPadding, ceil(fontSize * 0.03))
        return max(boxEffectPadding, glyphStrokePadding)
    }

    private var effectBounds: CGRect {
        textBounds.insetBy(dx: -effectPadding, dy: -effectPadding)
    }

    private var boxedTextRect: CGRect {
        textBounds.insetBy(dx: boxPadding, dy: boxPadding)
    }

    public var bounds: CGRect {
        (fillColor != nil || outlineColor != nil || glyphStrokeColor != nil) ? effectBounds : textBounds
    }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        bounds.insetBy(dx: -threshold, dy: -threshold).contains(point)
    }

    public func render(in ctx: CGContext) {
        let fillAttrs = fillAttributes
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        if fillColor != nil || outlineColor != nil {
            let textRect = boxSize.map { CGRect(origin: origin, size: $0) }
                ?? CGRect(origin: origin, size: intrinsicTextSize())
            let bgRect = textRect.insetBy(dx: -effectPadding, dy: -effectPadding)
            let path = NSBezierPath(roundedRect: bgRect, xRadius: 4, yRadius: 4)
            if let fillColor {
                fillColor.nsColor.withAlphaComponent(0.5).setFill()
                path.fill()
            }
            if let outlineColor {
                outlineColor.nsColor.setStroke()
                path.lineWidth = 2
                path.stroke()
            }
        }
        if let glyphStrokeColor {
            var traceAttrs = fillAttrs
            traceAttrs[.strokeColor] = glyphStrokeColor.nsColor
            traceAttrs[.strokeWidth] = Self.glyphTraceStrokeWidth
            drawText(with: traceAttrs)
        }
        drawText(with: fillAttrs)
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawText(with attributes: [NSAttributedString.Key: Any]) {
        if boxSize != nil {
            (text as NSString).draw(
                with: boxedTextRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attributes
            )
        } else {
            (text as NSString).draw(at: origin, withAttributes: attributes)
        }
    }

    public func move(by delta: CGSize) {
        origin.x += delta.width
        origin.y += delta.height
    }

    public func copy() -> any AnnotationObject {
        TextObject(
            text: text,
            origin: origin,
            boxSize: boxSize,
            fontSize: fontSize,
            fontName: fontName,
            fillColor: fillColor,
            outlineColor: outlineColor,
            glyphStrokeColor: glyphStrokeColor,
            style: style
        )
    }
}
