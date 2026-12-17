import Foundation
import CoreGraphics
import CoreImage

public final class PixelateObject: AnnotationObject, @unchecked Sendable {
    private static let sharedCIContext = CIContext(options: [.cacheIntermediates: false])

    private struct CacheEntry {
        // Retain the matched source CGImage so its address cannot be reused by a
        // different CGImage (eliminates ABA cache collisions). `copy()` creates a
        // fresh PixelateObject with `cachedRedacted = nil`, so undo snapshots
        // never retain source or redacted images.
        let sourceImage: CGImage
        let cropRect: CGRect
        let blockSize: CGFloat
        let mode: RedactionMode
        let image: CGImage
    }

    public let id = ObjectID()
    public var style: StrokeStyle
    public var rect: CGRect
    public var blockSize: CGFloat = 12
    public var mode: RedactionMode
    private let cacheLock = NSLock()
    private var cachedRedacted: CacheEntry?

    public init(rect: CGRect, blockSize: CGFloat = 12, mode: RedactionMode = .pixelate) {
        self.rect = rect
        self.style = StrokeStyle()
        self.blockSize = blockSize
        self.mode = mode
    }

    public var bounds: CGRect { rect }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        rect.insetBy(dx: -threshold, dy: -threshold).contains(point)
    }

    public func render(in ctx: CGContext) {
        ctx.saveGState()
        switch mode {
        case .solid:
            ctx.setAlpha(style.opacity)
            ctx.setFillColor(style.color.cgColor)
            ctx.fill(rect)
        case .pixelate, .blur:
            ctx.setFillColor(CGColor(gray: 0.5, alpha: 0.3))
            ctx.fill(rect)
            ctx.setStrokeColor(CGColor(gray: 0.5, alpha: 0.2))
            ctx.setLineWidth(0.5)
            var x = rect.minX
            while x <= rect.maxX {
                ctx.move(to: CGPoint(x: x, y: rect.minY))
                ctx.addLine(to: CGPoint(x: x, y: rect.maxY))
                x += blockSize
            }
            var y = rect.minY
            while y <= rect.maxY {
                ctx.move(to: CGPoint(x: rect.minX, y: y))
                ctx.addLine(to: CGPoint(x: rect.maxX, y: y))
                y += blockSize
            }
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    internal var cachedRedactedImage: CGImage? {
        cacheLock.withLock { cachedRedacted?.image }
    }

    internal var cachedCropRect: CGRect? {
        cacheLock.withLock { cachedRedacted?.cropRect }
    }

    internal static func normalizedCropRect(_ rect: CGRect, imageBounds: CGRect) -> CGRect {
        let clipped = rect.standardized.intersection(imageBounds)
        guard !clipped.isEmpty, imageBounds.width >= 1, imageBounds.height >= 1 else {
            return .null
        }
        let minX = min(max(imageBounds.minX, clipped.minX.rounded()), imageBounds.maxX - 1)
        let minY = min(max(imageBounds.minY, clipped.minY.rounded()), imageBounds.maxY - 1)
        let maxX = min(imageBounds.maxX, max(minX + 1, clipped.maxX.rounded()))
        let maxY = min(imageBounds.maxY, max(minY + 1, clipped.maxY.rounded()))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Apply the selected redaction filter on the source image region.
    /// `rect` is in image coordinates (top-left origin, matching source image pixel dimensions).
    /// The CGContext is assumed to be in a flipped coordinate system (isFlipped NSView).
    public func renderWithSource(in ctx: CGContext, sourceImage: CGImage) {
        guard rect.width > 0, rect.height > 0 else { return }

        if mode == .solid {
            render(in: ctx)
            return
        }

        // Redaction bounds already use source-image pixel coordinates with a top-left origin.
        // Normalize to integer pixels so sub-pixel jitter during interactive drags/zooms
        // does not repeatedly invalidate the cache.
        let imageBounds = CGRect(
            x: 0,
            y: 0,
            width: CGFloat(sourceImage.width),
            height: CGFloat(sourceImage.height)
        )
        let cropRect = Self.normalizedCropRect(rect, imageBounds: imageBounds)
        guard !cropRect.isEmpty else { return }

        let redacted: CGImage?
        if let cached = cacheLock.withLock({ cachedRedacted }),
           cached.sourceImage === sourceImage,
           cached.cropRect == cropRect,
           cached.blockSize == blockSize,
           cached.mode == mode {
            redacted = cached.image
        } else if let cropped = sourceImage.cropping(to: cropRect),
                  let generated = Self.makeRedactedImage(from: cropped, blockSize: blockSize, mode: mode) {
            let entry = CacheEntry(
                sourceImage: sourceImage,
                cropRect: cropRect,
                blockSize: blockSize,
                mode: mode,
                image: generated
            )
            cacheLock.withLock { cachedRedacted = entry }
            redacted = generated
        } else {
            redacted = nil
        }

        guard let redacted else { return }
        draw(redacted, in: cropRect, context: ctx)
    }

    private static func makeRedactedImage(
        from image: CGImage,
        blockSize: CGFloat,
        mode: RedactionMode
    ) -> CGImage? {
        switch mode {
        case .pixelate:
            makeChunkyImage(from: image, blockSize: blockSize)
        case .blur:
            // Pixelating first leaves only block averages, so the blur can't be undone to reveal text.
            // Blur directly at a downsampled working size (<= 1/4 full resolution) and scale the
            // Gaussian radius proportionally; `draw(_:in:context:)` stretches it with `.high` quality.
            makeBlurredImage(from: image, blockSize: blockSize)
        case .solid:
            nil
        }
    }

    private func draw(_ image: CGImage, in rect: CGRect, context ctx: CGContext) {
        ctx.saveGState()
        ctx.interpolationQuality = mode == .pixelate ? .none : .high
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    private static func makeChunkyImage(from image: CGImage, blockSize: CGFloat) -> CGImage? {
        let block = max(4, Int(blockSize.rounded()))
        let tinyWidth = max(1, image.width / block)
        let tinyHeight = max(1, image.height / block)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let downsampledContext = CGContext(
            data: nil,
            width: tinyWidth,
            height: tinyHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        downsampledContext.interpolationQuality = .low
        downsampledContext.draw(image, in: CGRect(x: 0, y: 0, width: tinyWidth, height: tinyHeight))
        guard let downsampled = downsampledContext.makeImage() else { return nil }

        let chunkyWidth = max(1, tinyWidth / 2)
        let chunkyHeight = max(1, tinyHeight / 2)
        guard let chunkyContext = CGContext(
            data: nil,
            width: chunkyWidth,
            height: chunkyHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        chunkyContext.interpolationQuality = .low
        chunkyContext.draw(downsampled, in: CGRect(x: 0, y: 0, width: chunkyWidth, height: chunkyHeight))
        return chunkyContext.makeImage()
    }

    private static func makeBlurredImage(from image: CGImage, blockSize: CGFloat) -> CGImage? {
        guard let chunky = makeChunkyImage(from: image, blockSize: blockSize) else { return nil }
        if chunky.width <= 1 && chunky.height <= 1 {
            return chunky
        }

        // Work at <= 1/4 of full resolution (and <= 4× chunky resolution, i.e. 4 samples per block)
        // so CIGaussianBlur processes 16×–600× fewer pixels while preserving smooth edges.
        let maxDownsampledWidth = max(chunky.width, min(image.width, (image.width + 3) / 4))
        let maxDownsampledHeight = max(chunky.height, min(image.height, (image.height + 3) / 4))
        let workWidth = min(maxDownsampledWidth, chunky.width * 4)
        let workHeight = min(maxDownsampledHeight, chunky.height * 4)

        let fullRadius = max(4, blockSize * 0.9)
        let scaleX = CGFloat(workWidth) / CGFloat(image.width)
        let scaleY = CGFloat(workHeight) / CGFloat(image.height)
        let scaledRadius = max(0.5, fullRadius * min(scaleX, scaleY))

        let chunkyScaleX = CGFloat(workWidth) / CGFloat(chunky.width)
        let chunkyScaleY = CGFloat(workHeight) / CGFloat(chunky.height)
        let targetExtent = CGRect(x: 0, y: 0, width: workWidth, height: workHeight)
        let ciImage = CIImage(cgImage: chunky)
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: chunkyScaleX, y: chunkyScaleY))
            .cropped(to: targetExtent)

        let filter = CIFilter(name: "CIGaussianBlur")
        filter?.setValue(ciImage.clampedToExtent(), forKey: kCIInputImageKey)
        filter?.setValue(scaledRadius, forKey: kCIInputRadiusKey)
        guard let outputImage = filter?.outputImage?.cropped(to: targetExtent) else { return nil }
        return sharedCIContext.createCGImage(outputImage, from: targetExtent)
    }

    public func move(by delta: CGSize) {
        rect.origin.x += delta.width
        rect.origin.y += delta.height
    }

    public func copy() -> any AnnotationObject {
        let copy = PixelateObject(rect: rect, blockSize: blockSize, mode: mode)
        copy.style = style
        return copy
    }
}
