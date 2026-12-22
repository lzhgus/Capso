// Packages/AnnotationKit/Sources/AnnotationKit/AnnotationRenderer.swift
import Foundation
import CoreGraphics

public enum AnnotationRenderer {
    /// Room kept around annotations that stick out of the image.
    public static let canvasMargin: CGFloat = 12
    private static let deviceRGB = CGColorSpaceCreateDeviceRGB()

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

        guard let ctx = makeContext(canvas: canvas, sourceImage: sourceImage, space: Self.deviceRGB) else {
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
        let area = loupe.sampleRect
        var visible: [any AnnotationObject] = []
        for (other, object) in objects.enumerated() {
            if let pixelate = object as? PixelateObject {
                if pixelate.rect.intersects(area) {
                    visible.append(pixelate)
                }
            } else if other < index, !(object is LoupeObject), !(object is SpotlightObject) {
                let pad = max(object.style.lineWidth, 4)
                if object.bounds.insetBy(dx: -pad, dy: -pad).intersects(area) {
                    visible.append(object)
                }
            }
        }

        // Fast zero-copy path when no annotations intersect the loupe sample region:
        // crop `sourceImage` in O(1) without allocating a bitmap CGContext.
        if visible.isEmpty {
            let imageBounds = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
            let overlap = area.intersection(imageBounds)
            if overlap.isNull || overlap.isEmpty {
                loupe.render(in: ctx)
                return
            }
            if let cropped = sourceImage.cropping(to: overlap) {
                loupe.renderWithSource(in: ctx, sourceImage: cropped, sourceOrigin: overlap.origin)
                return
            }
        }

        guard let sample = loupeSample(area: area, visible: visible, sourceImage: sourceImage) else {
            return
        }
        loupe.renderWithSource(in: ctx, sourceImage: sample, sourceOrigin: area.origin)
    }

    /// The pixels `loupe` enlarges: the image with everything intersecting `area` drawn below
    /// the loupe, plus redactions drawn after it. Other loupes are left out.
    private static func loupeSample(
        area: CGRect,
        visible: [any AnnotationObject],
        sourceImage: CGImage
    ) -> CGImage? {
        // The image's own color space keeps enlarged colors equal to those around the loupe.
        let ctx = sourceImage.colorSpace.flatMap { space in
            space.model == .rgb ? makeContext(canvas: area, sourceImage: sourceImage, space: space) : nil
        } ?? makeContext(canvas: area, sourceImage: sourceImage, space: Self.deviceRGB)
        guard let ctx else { return nil }
        drawObjects(visible, sourceImage: sourceImage, in: ctx)
        return ctx.makeImage()
    }

    /// A bitmap covering `canvas` with the image drawn in it, flipped to image coordinates.
    private static func makeContext(canvas: CGRect, sourceImage: CGImage, space: CGColorSpace) -> CGContext? {
        let width = Int(canvas.width)
        let height = Int(canvas.height)
        guard width > 0, height > 0, let ctx = CGContext(
            data: nil,
            width: width, height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        let imageBounds = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        let overlap = canvas.intersection(imageBounds)
        if !overlap.isNull && !overlap.isEmpty {
            let drawImage: CGImage
            if overlap == imageBounds || overlap != overlap.integral {
                drawImage = sourceImage
            } else {
                drawImage = sourceImage.cropping(to: overlap) ?? sourceImage
            }
            if drawImage === sourceImage {
                ctx.draw(sourceImage, in: CGRect(
                    x: -canvas.minX, y: canvas.maxY - imageBounds.height,
                    width: imageBounds.width, height: imageBounds.height
                ))
            } else {
                ctx.draw(drawImage, in: CGRect(
                    x: overlap.minX - canvas.minX,
                    y: canvas.maxY - overlap.maxY,
                    width: overlap.width,
                    height: overlap.height
                ))
            }
        }
        ctx.translateBy(x: -canvas.minX, y: canvas.maxY)
        ctx.scaleBy(x: 1, y: -1)
        return ctx
    }
}
