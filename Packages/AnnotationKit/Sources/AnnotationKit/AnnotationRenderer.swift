// Packages/AnnotationKit/Sources/AnnotationKit/AnnotationRenderer.swift
import Foundation
import CoreGraphics
import CoreImage

public enum AnnotationRenderer {
    /// Room kept around annotations that stick out of the image.
    public static let canvasMargin: CGFloat = 12

    /// The image rect grown to hold every annotation that sticks out of it, in image coordinates.
    public static func canvasRect(imageSize: CGSize, objects: [any AnnotationObject]) -> CGRect {
        let image = CGRect(origin: .zero, size: imageSize)
        // Rounding each piece (not the union) keeps the image's own edges exact.
        return objects.reduce(image) { rect, object in
            image.contains(object.bounds) ? rect : rect.union(object.bounds.insetBy(dx: -canvasMargin, dy: -canvasMargin).integral)
        }
    }

    /// The whole-pixel part of `cropRect` inside the image, or nil when they don't overlap.
    public static func pixelCropRect(_ cropRect: CGRect, imageSize: CGSize) -> CGRect? {
        // Round to the nearest pixel; `CGImage.cropping(to:)` would otherwise round outward.
        let rounded = CGRect(
            x: cropRect.minX.rounded(), y: cropRect.minY.rounded(),
            width: cropRect.maxX.rounded() - cropRect.minX.rounded(),
            height: cropRect.maxY.rounded() - cropRect.minY.rounded()
        )
        let clipped = rounded.intersection(CGRect(origin: .zero, size: imageSize))
        return clipped.isEmpty ? nil : clipped
    }

    /// Renders the source image with annotations drawn on top, optionally cropped.
    /// `cropRect` is in image coordinates with top-left origin (y grows down),
    /// matching AnnotationObject.bounds. `CGImage.cropping(to:)` uses the same
    /// top-left pixel space, so the rect is passed through unchanged.
    /// With `expandsCanvas` (and no crop), annotations outside the image grow the
    /// output; the added area is transparent.
    public static func render(
        sourceImage: CGImage,
        objects: [any AnnotationObject],
        cropRect: CGRect? = nil,
        expandsCanvas: Bool = false
    ) -> CGImage? {
        let imageSize = CGSize(width: sourceImage.width, height: sourceImage.height)
        let imageBounds = CGRect(origin: .zero, size: imageSize)
        let canvas: CGRect
        if let crop = cropRect.flatMap({ pixelCropRect($0, imageSize: imageSize) }),
           Int(crop.width) > 0, Int(crop.height) > 0 {
            canvas = crop
        } else if expandsCanvas && cropRect == nil {
            canvas = canvasRect(imageSize: imageSize, objects: objects)
        } else {
            canvas = imageBounds
        }

        guard let ctx = makeContext(canvas: canvas, sourceImage: sourceImage, space: CGColorSpaceCreateDeviceRGB()) else {
            return nil
        }
        SpotlightObject.renderDim(for: objects, canvas: canvas, in: ctx)
        drawObjects(objects, sourceImage: sourceImage, in: ctx)

        return ctx.makeImage()
    }

    /// Draws `objects` in order over an already drawn `sourceImage`. Exports and the live
    /// canvas share this, so both show the same pixels. Expects a flipped context.
    public static func drawObjects(_ objects: [any AnnotationObject], sourceImage: CGImage?, in ctx: CGContext) {
        for (index, object) in objects.enumerated() {
            if let pixelate = object as? PixelateObject, let sourceImage {
                pixelate.renderWithSource(in: ctx, sourceImage: sourceImage)
            } else if let loupe = object as? LoupeObject, let sourceImage {
                drawLoupe(loupe, at: index, in: objects, sourceImage: sourceImage, in: ctx)
            } else {
                object.render(in: ctx)
            }
        }
    }

    /// Draws a single loupe using the same sampling rules as `drawObjects`.
    public static func drawLoupe(
        _ loupe: LoupeObject,
        at index: Int,
        in objects: [any AnnotationObject],
        sourceImage: CGImage,
        in ctx: CGContext
    ) {
        guard let sample = loupeSample(for: loupe, at: index, in: objects, sourceImage: sourceImage) else {
            return
        }
        loupe.renderWithSource(in: ctx, sourceImage: sample, sourceOrigin: loupe.sampleRect.origin)
    }

    /// The pixels `loupe` enlarges: the image with everything drawn below the loupe, plus
    /// redactions drawn after it. Those would otherwise cover the original but leave the
    /// enlarged copy readable. Other loupes are left out.
    private static func loupeSample(
        for loupe: LoupeObject,
        at index: Int,
        in objects: [any AnnotationObject],
        sourceImage: CGImage
    ) -> CGImage? {
        let area = loupe.sampleRect
        let visible = objects.enumerated().filter { other, object in
            if let pixelate = object as? PixelateObject { return pixelate.rect.intersects(area) }
            return other < index && !(object is LoupeObject)
        }.map(\.element)

        // The image's own color space keeps enlarged colors equal to those around the loupe.
        let ctx = sourceImage.colorSpace.flatMap { space in
            space.model == .rgb ? makeContext(canvas: area, sourceImage: sourceImage, space: space) : nil
        } ?? makeContext(canvas: area, sourceImage: sourceImage, space: CGColorSpaceCreateDeviceRGB())
        guard let ctx else { return nil }
        drawObjects(visible, sourceImage: sourceImage, in: ctx)
        return ctx.makeImage()
    }

    /// A bitmap covering `canvas` with the image drawn in it, flipped to image coordinates.
    private static func makeContext(canvas: CGRect, sourceImage: CGImage, space: CGColorSpace) -> CGContext? {
        guard let ctx = CGContext(
            data: nil,
            width: Int(canvas.width), height: Int(canvas.height),
            bitsPerComponent: 8,
            bytesPerRow: Int(canvas.width) * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        let imageSize = CGSize(width: sourceImage.width, height: sourceImage.height)
        ctx.draw(sourceImage, in: CGRect(
            x: -canvas.minX, y: canvas.maxY - imageSize.height,
            width: imageSize.width, height: imageSize.height
        ))
        ctx.translateBy(x: -canvas.minX, y: canvas.maxY)
        ctx.scaleBy(x: 1, y: -1)
        return ctx
    }
}
