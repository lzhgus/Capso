// Packages/AnnotationKit/Sources/AnnotationKit/Objects/LoupeObject.swift
import CoreGraphics
import CoreImage
import Foundation
import os
import Synchronization

/// A round magnifier that enlarges what lies under its center.
///
/// It never samples the screenshot by itself: `AnnotationRenderer.drawObjects` hands it
/// pixels that already include every redaction, so hidden content can't reappear enlarged.
public final class LoupeObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
    public static let minimumRadius: CGFloat = 24
    /// The choices offered in the toolbars. The ends are also the allowed range.
    public static let magnifications: [CGFloat] = [1.5, 2, 3, 4]
    public static let defaultMagnification: CGFloat = 2

    private static let deviceRGB = CGColorSpaceCreateDeviceRGB()
    private static let shadowColor = CGColor(gray: 0, alpha: 0.45)
    private static let glassFillColor = CGColor(gray: 0.14, alpha: 1)
    private static let innerRingColor = CGColor(gray: 1, alpha: 0.5)
    private static let whiteCIColor = CIColor(red: 1, green: 1, blue: 1, alpha: 1)

    private struct GlassSpriteKey: Hashable {
        let radiusQuarterPx: Int
        let scaleHundredths: Int
    }

    private struct GlassSprite: @unchecked Sendable {
        let key: GlassSpriteKey
        let image: CGImage
        let ciImage: CIImage
        let pad: CGFloat
    }

    private struct RingSpriteKey: Hashable {
        let radiusQuarterPx: Int
        let lineWidthQuarterPx: Int
        let colorRaw: String
        let opacityHundredths: Int
        let scaleHundredths: Int
    }

    private struct RingSprite: @unchecked Sendable {
        let key: RingSpriteKey
        let image: CGImage
        let ciImage: CIImage
        let pad: CGFloat
    }

    private static let glassSpriteCache = OSAllocatedUnfairLock(initialState: [GlassSprite]())
    private static let ringSpriteCache = OSAllocatedUnfairLock(initialState: [RingSprite]())
    private static let maxGlassSpriteCacheEntries = 16
    private static let maxRingSpriteCacheEntries = 24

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
    public var center: CGPoint {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var radius: CGFloat {
        willSet { willMutate() }
        didSet {
            radius = Self.clampedRadius(radius)
            didMutate()
        }
    }
    public var magnification: CGFloat {
        willSet { willMutate() }
        didSet {
            magnification = Self.clampedMagnification(magnification)
            didMutate()
        }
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
    public var sampleRect: CGRect {
        let half = radius / magnification + 2
        return CGRect(x: center.x - half, y: center.y - half, width: half * 2, height: half * 2).integral
    }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        let dx = point.x - center.x
        let dy = point.y - center.y
        let limit = radius + threshold
        return dx * dx + dy * dy <= limit * limit
    }

    /// Without pixels to enlarge, only the dark glass and its ring are drawn.
    public func render(in ctx: CGContext) {
        drawGlass(in: ctx)
        drawRing(in: ctx)
    }

    /// Draws the magnifier. `sourceOrigin` is where the top-left corner of `sourceImage` sits
    /// in image coordinates. Like the other objects, this expects a flipped context.
    /// Pass `isInteractive: true` during live drags to use fast bilinear interpolation and
    /// cached glass/ring sprites instead of CPU bicubic resampling.
    public func renderWithSource(
        in ctx: CGContext,
        sourceImage: CGImage,
        sourceOrigin: CGPoint = .zero,
        isInteractive: Bool = false
    ) {
        drawGlass(in: ctx)

        ctx.saveGState()
        ctx.addEllipse(in: circle)
        ctx.clip()
        ctx.interpolationQuality = isInteractive ? .medium : .high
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

    // MARK: - GPU Core Image Compositing

    /// Composites this loupe entirely on the GPU using hardware-accelerated scaling,
    /// anti-aliased circular masking, and cached glass/ring sprite textures.
    /// Both `base` and `sample` use Core Image bottom-left coordinates mapped to
    /// `canvasRect` (where top-left image point `(x, y)` maps to CI `(x - canvasRect.minX, canvasRect.maxY - y)`).
    public func compositeCIImage(
        over base: CIImage,
        sample: CIImage,
        canvasRect: CGRect,
        scale: CGFloat = 1.0
    ) -> CIImage {
        let ciCenter = CGPoint(
            x: center.x - canvasRect.minX,
            y: canvasRect.maxY - center.y
        )
        let ciCircle = CGRect(
            x: ciCenter.x - radius,
            y: ciCenter.y - radius,
            width: radius * 2,
            height: radius * 2
        )

        var result = base

        // 1. Glass shadow + dark base fill (cached sprite, or uncached clamped-resolution fallback).
        if let glass = Self.glassSpriteForCI(radius: radius, scale: scale) {
            let glassRect = ciCircle.insetBy(dx: -glass.pad, dy: -glass.pad)
            let sx = glassRect.width / max(1, glass.ciImage.extent.width)
            let sy = glassRect.height / max(1, glass.ciImage.extent.height)
            let positionedGlass = glass.ciImage
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .transformed(by: CGAffineTransform(translationX: glassRect.minX, y: glassRect.minY))
            result = positionedGlass.composited(over: result)
        }

        // 2. GPU-magnified circular sample around `ciCenter`.
        let scaleAroundCenter = CGAffineTransform(translationX: ciCenter.x, y: ciCenter.y)
            .scaledBy(x: magnification, y: magnification)
            .translatedBy(x: -ciCenter.x, y: -ciCenter.y)
        let magnified = sample
            .transformed(by: scaleAroundCenter)
            .cropped(to: ciCircle.insetBy(dx: -2, dy: -2))

        if let circleMask = CIFilter(
            name: "CIRoundedRectangleGenerator",
            parameters: [
                "inputExtent": CIVector(cgRect: ciCircle),
                "inputRadius": radius,
                "inputColor": Self.whiteCIColor,
            ]
        )?.outputImage {
            let maskedMagnified = CIFilter(
                name: "CISourceInCompositing",
                parameters: [
                    kCIInputImageKey: magnified,
                    kCIInputBackgroundImageKey: circleMask,
                ]
            )?.outputImage ?? magnified.cropped(to: ciCircle)
            result = maskedMagnified.composited(over: result)
        }

        // 3. Crisp inner + colored outer ring (cached sprite, or uncached clamped-resolution fallback).
        if let ring = Self.ringSpriteForCI(radius: radius, style: style, scale: scale) {
            let ringRect = ciCircle.insetBy(dx: -ring.pad, dy: -ring.pad)
            let sx = ringRect.width / max(1, ring.ciImage.extent.width)
            let sy = ringRect.height / max(1, ring.ciImage.extent.height)
            let positionedRing = ring.ciImage
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .transformed(by: CGAffineTransform(translationX: ringRect.minX, y: ringRect.minY))
            result = positionedRing.composited(over: result)
        }

        return result.cropped(to: base.extent)
    }

    private static let maxUncachedSpritePixelSpan = 2048

    private static func rasterizeGlassSprite(
        radius: CGFloat,
        scale: CGFloat,
        maxPixelSpan: Int? = nil
    ) -> (image: CGImage, ciImage: CIImage, pad: CGFloat)? {
        guard radius > 0, radius.isFinite else { return nil }
        // Shadow blur is 10 user-space units (10 * scale device pixels); 24 units clears >99.9% of Gaussian tail.
        let pad: CGFloat = 24
        let logicalSpan = (radius + pad) * 2
        guard logicalSpan > 0, logicalSpan.isFinite else { return nil }

        let safeScale = (scale.isFinite && scale > 0) ? scale : 1.0
        var pixelSpan = max(1, Int((logicalSpan * safeScale).rounded(.up)))
        if let maxPixelSpan, pixelSpan > maxPixelSpan {
            pixelSpan = maxPixelSpan
        }
        guard let spriteCtx = CGContext(
            data: nil,
            width: pixelSpan,
            height: pixelSpan,
            bitsPerComponent: 8,
            bytesPerRow: pixelSpan * 4,
            space: Self.deviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let actualScale = CGFloat(pixelSpan) / logicalSpan
        spriteCtx.scaleBy(x: actualScale, y: actualScale)
        spriteCtx.setShadow(offset: .zero, blur: 10 * actualScale, color: Self.shadowColor)
        spriteCtx.setFillColor(Self.glassFillColor)
        spriteCtx.fillEllipse(in: CGRect(x: pad, y: pad, width: radius * 2, height: radius * 2))
        guard let image = spriteCtx.makeImage() else { return nil }
        return (image, CIImage(cgImage: image), pad)
    }

    private static func rasterizeRingSprite(
        radius: CGFloat,
        style: StrokeStyle,
        scale: CGFloat,
        maxPixelSpan: Int? = nil
    ) -> (image: CGImage, ciImage: CIImage, pad: CGFloat)? {
        guard radius > 0, radius.isFinite else { return nil }
        let pad: CGFloat = ceil(style.lineWidth * 0.5) + 3
        let logicalSpan = (radius + pad) * 2
        guard logicalSpan > 0, logicalSpan.isFinite else { return nil }

        let safeScale = (scale.isFinite && scale > 0) ? scale : 1.0
        var pixelSpan = max(1, Int((logicalSpan * safeScale).rounded(.up)))
        if let maxPixelSpan, pixelSpan > maxPixelSpan {
            pixelSpan = maxPixelSpan
        }
        guard let spriteCtx = CGContext(
            data: nil,
            width: pixelSpan,
            height: pixelSpan,
            bitsPerComponent: 8,
            bytesPerRow: pixelSpan * 4,
            space: Self.deviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let actualScale = CGFloat(pixelSpan) / logicalSpan
        spriteCtx.scaleBy(x: actualScale, y: actualScale)
        let localCircle = CGRect(x: pad, y: pad, width: radius * 2, height: radius * 2)
        spriteCtx.setStrokeColor(Self.innerRingColor)
        spriteCtx.setLineWidth(0.5)
        let inset = min(style.lineWidth / 2 + 0.25, radius)
        spriteCtx.strokeEllipse(in: localCircle.insetBy(dx: inset, dy: inset))
        spriteCtx.setAlpha(style.opacity)
        spriteCtx.setStrokeColor(style.color.cgColor)
        spriteCtx.setLineWidth(style.lineWidth)
        spriteCtx.strokeEllipse(in: localCircle)
        guard let image = spriteCtx.makeImage() else { return nil }
        return (image, CIImage(cgImage: image), pad)
    }

    private static func glassSpriteForCI(radius: CGFloat, scale: CGFloat) -> (ciImage: CIImage, pad: CGFloat)? {
        if let cached = cachedGlassSprite(radius: radius, scale: scale) {
            return (cached.ciImage, cached.pad)
        }
        let clampedScale = max(0.25, min(scale.isFinite ? scale : 1.0, 4.0))
        guard let uncached = rasterizeGlassSprite(
            radius: radius,
            scale: clampedScale,
            maxPixelSpan: maxUncachedSpritePixelSpan
        ) else {
            return nil
        }
        return (uncached.ciImage, uncached.pad)
    }

    private static func ringSpriteForCI(
        radius: CGFloat,
        style: StrokeStyle,
        scale: CGFloat
    ) -> (ciImage: CIImage, pad: CGFloat)? {
        if let cached = cachedRingSprite(radius: radius, style: style, scale: scale) {
            return (cached.ciImage, cached.pad)
        }
        let clampedScale = max(0.25, min(scale.isFinite ? scale : 1.0, 4.0))
        guard let uncached = rasterizeRingSprite(
            radius: radius,
            style: style,
            scale: clampedScale,
            maxPixelSpan: maxUncachedSpritePixelSpan
        ) else {
            return nil
        }
        return (uncached.ciImage, uncached.pad)
    }

    private static func cachedGlassSprite(radius: CGFloat, scale: CGFloat) -> GlassSprite? {
        guard radius > 0, radius <= 400, scale >= 0.25, scale <= 4 else { return nil }
        let key = GlassSpriteKey(
            radiusQuarterPx: Int((radius * 4).rounded()),
            scaleHundredths: Int((scale * 100).rounded())
        )
        if let hit = glassSpriteCache.withLock({ entries -> GlassSprite? in
            for entry in entries where entry.key == key { return entry }
            return nil
        }) {
            return hit
        }

        guard let rendered = rasterizeGlassSprite(radius: radius, scale: scale) else { return nil }

        let sprite = GlassSprite(key: key, image: rendered.image, ciImage: rendered.ciImage, pad: rendered.pad)
        glassSpriteCache.withLock { entries in
            if entries.count >= maxGlassSpriteCacheEntries {
                entries.removeFirst()
            }
            entries.append(sprite)
        }
        return sprite
    }

    private static func cachedRingSprite(radius: CGFloat, style: StrokeStyle, scale: CGFloat) -> RingSprite? {
        guard radius > 0, radius <= 400, scale >= 0.25, scale <= 4 else { return nil }
        let key = RingSpriteKey(
            radiusQuarterPx: Int((radius * 4).rounded()),
            lineWidthQuarterPx: Int((style.lineWidth * 4).rounded()),
            colorRaw: style.color.rawValue,
            opacityHundredths: Int((style.opacity * 100).rounded()),
            scaleHundredths: Int((scale * 100).rounded())
        )
        if let hit = ringSpriteCache.withLock({ entries -> RingSprite? in
            for entry in entries where entry.key == key { return entry }
            return nil
        }) {
            return hit
        }

        guard let rendered = rasterizeRingSprite(radius: radius, style: style, scale: scale) else { return nil }

        let sprite = RingSprite(key: key, image: rendered.image, ciImage: rendered.ciImage, pad: rendered.pad)
        ringSpriteCache.withLock { entries in
            if entries.count >= maxRingSpriteCacheEntries {
                entries.removeFirst()
            }
            entries.append(sprite)
        }
        return sprite
    }

    /// The soft shadow, and the dark base seen where the circle reaches past the image.
    private func drawGlass(in ctx: CGContext) {
        let ctm = ctx.ctm
        let scale = (ctm.a * ctm.a + ctm.b * ctm.b).squareRoot()
        let isAxisAligned = abs(ctm.b) < 1e-4 && abs(ctm.c) < 1e-4
            && abs(abs(ctm.a) - abs(ctm.d)) < 0.01
        if isAxisAligned, let sprite = Self.cachedGlassSprite(radius: radius, scale: scale) {
            ctx.draw(sprite.image, in: circle.insetBy(dx: -sprite.pad, dy: -sprite.pad))
            return
        }

        ctx.saveGState()
        // Shadows ignore the context's scale, so apply it here to match any zoom level.
        ctx.setShadow(offset: .zero, blur: 10 * scale, color: Self.shadowColor)
        ctx.setFillColor(Self.glassFillColor)
        ctx.fillEllipse(in: circle)
        ctx.restoreGState()
    }

    private func drawRing(in ctx: CGContext) {
        let ctm = ctx.ctm
        let scale = (ctm.a * ctm.a + ctm.b * ctm.b).squareRoot()
        let isAxisAligned = abs(ctm.b) < 1e-4 && abs(ctm.c) < 1e-4
            && abs(abs(ctm.a) - abs(ctm.d)) < 0.01
        if isAxisAligned, let sprite = Self.cachedRingSprite(radius: radius, style: style, scale: scale) {
            ctx.draw(sprite.image, in: circle.insetBy(dx: -sprite.pad, dy: -sprite.pad))
            return
        }

        ctx.saveGState()
        ctx.setStrokeColor(Self.innerRingColor)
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
        center = CGPoint(x: center.x + delta.width, y: center.y + delta.height)
    }

    public func copy() -> any AnnotationObject {
        LoupeObject(center: center, radius: radius, magnification: magnification, style: style)
    }
}
