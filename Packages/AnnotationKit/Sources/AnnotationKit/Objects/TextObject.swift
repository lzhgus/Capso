import AppKit
import CoreGraphics
import Foundation
import os
import SharedKit
import Synchronization

public final class TextObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
    private static let glyphTraceStrokeWidth: CGFloat = 3.0

    private struct FontCacheKey: Hashable {
        let name: String
        let sizeBits: UInt64
    }

    private struct FontBox: @unchecked Sendable {
        let font: NSFont
    }

    private static let fontCache = OSAllocatedUnfairLock(initialState: [FontCacheKey: FontBox]())
    private static let maxFontCacheEntries = 64

    private struct IntrinsicSizeCache {
        let text: String
        let fontName: String
        let fontSize: CGFloat
        let size: CGSize
    }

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
    public var text: String {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var origin: CGPoint {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var boxSize: CGSize? {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var fontSize: CGFloat {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var fontName: String {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var fillColor: AnnotationColor? {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var outlineColor: AnnotationColor? {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var glyphStrokeColor: AnnotationColor? {
        willSet { willMutate() }
        didSet { didMutate() }
    }

    private let sizeCacheLock = OSAllocatedUnfairLock<IntrinsicSizeCache?>(initialState: nil)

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

    private static func resolvedFont(name: String, size: CGFloat) -> NSFont {
        let key = FontCacheKey(name: name, sizeBits: Double(size).bitPattern)
        if let box = fontCache.withLock({ $0[key] }) {
            return box.font
        }
        let font = NSFont(name: name, size: size) ?? NSFont.safeSystemFont(ofSize: size, weight: .medium)
        let box = FontBox(font: font)
        fontCache.withLock { cache in
            if cache.count >= maxFontCacheEntries {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = box
        }
        return font
    }

    private func intrinsicTextSize() -> CGSize {
        let currentText = text
        let currentFontName = fontName
        let currentFontSize = fontSize
        if let cached = sizeCacheLock.withLock({ $0 }),
           cached.text == currentText,
           cached.fontName == currentFontName,
           cached.fontSize == currentFontSize {
            return cached.size
        }
        let font = Self.resolvedFont(name: currentFontName, size: currentFontSize)
        let size = (currentText as NSString).size(withAttributes: [.font: font])
        sizeCacheLock.withLock { cache in
            cache = IntrinsicSizeCache(
                text: currentText,
                fontName: currentFontName,
                fontSize: currentFontSize,
                size: size
            )
        }
        return size
    }

    private var fillAttributes: [NSAttributedString.Key: Any] {
        let font = Self.resolvedFont(name: fontName, size: fontSize)
        let fgColor = style.opacity == 1
            ? style.color.nsColor
            : style.color.nsColor.withAlphaComponent(style.opacity)
        return [
            .font: font,
            .foregroundColor: fgColor,
        ]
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
        if fillColor != nil || outlineColor != nil {
            let textRect = boxSize.map { CGRect(origin: origin, size: $0) }
                ?? CGRect(origin: origin, size: intrinsicTextSize())
            let bgRect = textRect.insetBy(dx: -effectPadding, dy: -effectPadding)
            let radius = min(4, bgRect.width / 2, bgRect.height / 2)
            let path = CGPath(roundedRect: bgRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.saveGState()
            if let fillColor {
                ctx.setFillColor(fillColor.cgColor.copy(alpha: 0.5) ?? fillColor.cgColor)
                ctx.addPath(path)
                ctx.fillPath()
            }
            if let outlineColor {
                ctx.setStrokeColor(outlineColor.cgColor)
                ctx.setLineWidth(2)
                ctx.addPath(path)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }

        let fillAttrs = fillAttributes
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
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
        origin = CGPoint(x: origin.x + delta.width, y: origin.y + delta.height)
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
