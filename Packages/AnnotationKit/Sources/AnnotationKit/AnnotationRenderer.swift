// Packages/AnnotationKit/Sources/AnnotationKit/AnnotationRenderer.swift
import CoreGraphics
import CoreImage
import Foundation
import Metal

public enum AnnotationRenderer {
    /// Room kept around annotations that stick out of the image.
    public static let canvasMargin: CGFloat = 12
    private static let deviceRGB = CGColorSpaceCreateDeviceRGB()

    /// Conservative image-space outset beyond `object.bounds` covering every pixel
    /// `object` can render (including tapered arrowheads and loupe glass shadows).
    @inline(__always)
    public static func renderOutset(for object: any AnnotationObject) -> CGFloat {
        if object is SpotlightObject {
            return 4
        }
        if let arrow = object as? ArrowObject {
            return max(arrow.headLength, arrow.style.lineWidth * 3) * 0.4 + arrow.style.lineWidth + 4
        }
        if object is LoupeObject {
            return max(object.style.lineWidth * 0.5, 24) + 4
        }
        if object is PixelateObject {
            return 2
        }
        if object is TextObject {
            return max(object.style.lineWidth, 8) + 4
        }
        return max(object.style.lineWidth, 4) + 4
    }

    /// Conservative image-coordinate bounding rect covering every pixel
    /// `object.render(in:)` (or `SpotlightObject.renderDim`) can affect.
    @inline(__always)
    public static func renderBounds(for object: any AnnotationObject) -> CGRect {
        let base = object.bounds
        guard !base.isNull else { return .null }
        let outset = renderOutset(for: object)
        return base.insetBy(dx: -outset, dy: -outset)
    }

    /// Computes the conservative image-space dirty rect for a static mutation from
    /// `previousImageRect` to `currentImageRect`, expanding it to include the full
    /// `renderBounds` of any `LoupeObject` in `objects` whose `sampleRect` intersects
    /// either the old or new mutated rect (so magnified loupe pixels are never left stale).
    public static func loupeAwareInvalidationRect(
        previous previousImageRect: CGRect?,
        current currentImageRect: CGRect?,
        in objects: [any AnnotationObject]
    ) -> CGRect {
        var dirty = CGRect.null
        if let prev = previousImageRect, !prev.isNull, !prev.isEmpty {
            dirty = dirty.union(prev)
        }
        if let curr = currentImageRect, !curr.isNull, !curr.isEmpty {
            dirty = dirty.union(curr)
        }
        guard !dirty.isNull, !dirty.isEmpty else { return .null }

        var expanded = dirty
        for object in objects {
            guard let loupe = object as? LoupeObject else { continue }
            let sample = loupe.sampleRect
            let hitsPrev = previousImageRect.map { !$0.isNull && !$0.isEmpty && sample.intersects($0) } ?? false
            let hitsCurr = currentImageRect.map { !$0.isNull && !$0.isEmpty && sample.intersects($0) } ?? false
            if hitsPrev || hitsCurr {
                let loupeBounds = renderBounds(for: loupe)
                if !loupeBounds.isNull, !loupeBounds.isEmpty {
                    expanded = expanded.union(loupeBounds)
                }
            }
        }
        return expanded
    }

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
        let canvas = resolvedCanvasRect(
            sourceImage: sourceImage,
            objects: objects,
            cropRect: cropRect,
            expandsCanvas: expandsCanvas
        )

        guard let ctx = makeContext(canvas: canvas, sourceImage: sourceImage, space: Self.deviceRGB) else {
            return nil
        }
        SpotlightObject.renderDimUnclippedBitmap(for: objects, canvas: canvas, in: ctx)
        drawObjects(objects, sourceImage: sourceImage, in: ctx)

        return ctx.makeImage()
    }

    // MARK: - GPU Core Image / Metal Compositing Pipeline

    private enum SparseOverlayResult {
        case overlay(CIImage)
        case empty
        case failed
    }

    /// Builds an end-to-end GPU `CIImage` compositing graph for `sourceImage` and `objects`,
    /// running Spotlight dimming and Loupe magnification on the GPU and rasterizing sparse
    /// vector/redaction overlays only over their tight bounding boxes instead of full 4K/5K bitmaps.
    public static func renderCIImage(
        sourceImage: CGImage,
        objects: [any AnnotationObject],
        cropRect: CGRect? = nil,
        expandsCanvas: Bool = false,
        useCachedSourceTexture: Bool = true
    ) -> (image: CIImage, extent: CGRect)? {
        renderCIImageImpl(
            sourceImage: sourceImage,
            objects: objects,
            cropRect: cropRect,
            expandsCanvas: expandsCanvas,
            useCachedSourceTexture: useCachedSourceTexture,
            sparseContextFactory: nil
        )
    }

    internal static func renderCIImageImpl(
        sourceImage: CGImage,
        objects: [any AnnotationObject],
        cropRect: CGRect? = nil,
        expandsCanvas: Bool = false,
        useCachedSourceTexture: Bool = true,
        sparseContextFactory: ((Int, Int) -> CGContext?)?
    ) -> (image: CIImage, extent: CGRect)? {
        let canvas = resolvedCanvasRect(
            sourceImage: sourceImage,
            objects: objects,
            cropRect: cropRect,
            expandsCanvas: expandsCanvas
        )
        let ciExtent = CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height)
        guard !ciExtent.isEmpty else { return nil }

        let imageBounds = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        let sourceCI = useCachedSourceTexture
            ? AnnotationGPUContext.cachedSourceCIImage(for: sourceImage)
            : CIImage(cgImage: sourceImage)

        // Position source image inside the canvas in Core Image bottom-left coordinates.
        let positionedSource = sourceCI.transformed(
            by: CGAffineTransform(
                translationX: -canvas.minX,
                y: canvas.maxY - imageBounds.height
            )
        )
        let clearCanvas = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: ciExtent)
        var current = positionedSource.composited(over: clearCanvas).cropped(to: ciExtent)

        // Keep an undimmed track uncropped to `ciExtent` (`positionedSource.extent.union(ciExtent)`)
        // so loupes near crop boundaries sample real `sourceImage` pixels matching CPU `render`.
        let loupeTrackExtent = positionedSource.extent.union(ciExtent)
        let loupeTrackCanvas = imageBounds.union(canvas)
        let clearLoupeTrack = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0))
            .cropped(to: loupeTrackExtent)
        var loupeBaseTrack = positionedSource.composited(over: clearLoupeTrack)
            .cropped(to: loupeTrackExtent)
        let hasLoupes = objects.contains { $0 is LoupeObject }

        // 1. GPU Spotlight dimming (fused fragment pass, zero CPU dim fill).
        current = SpotlightObject.compositeDimCIImage(over: current, objects: objects, canvas: canvas)

        // 2. Walk annotations in z-order, batching contiguous vector/redaction overlays into
        // sparse localized bitmaps while compositing Loupes directly on the GPU.
        var pendingBatch: [any AnnotationObject] = []

        func flushPendingBatch() -> Bool {
            guard !pendingBatch.isEmpty else { return true }
            defer { pendingBatch.removeAll(keepingCapacity: true) }
            let clipRect = hasLoupes ? loupeTrackCanvas : canvas
            switch rasterizeSparseOverlay(
                pendingBatch,
                sourceImage: sourceImage,
                canvas: canvas,
                clipRect: clipRect,
                contextFactory: sparseContextFactory
            ) {
            case .overlay(let overlay):
                current = overlay.composited(over: current).cropped(to: ciExtent)
                if hasLoupes {
                    loupeBaseTrack = overlay.composited(over: loupeBaseTrack).cropped(to: loupeTrackExtent)
                }
                return true
            case .empty:
                return true
            case .failed:
                return false
            }
        }

        for (index, object) in objects.enumerated() {
            if object is SpotlightObject {
                continue
            }
            if let loupe = object as? LoupeObject {
                guard flushPendingBatch() else { return nil }
                // Privacy invariant: include any later PixelateObject redactions that intersect
                // the loupe's sample rect so redacted content can never leak enlarged.
                let area = loupe.sampleRect
                var laterRedactions: [any AnnotationObject] = []
                for otherIndex in (index + 1)..<objects.count {
                    if let redaction = objects[otherIndex] as? PixelateObject,
                       redaction.rect.intersects(area) {
                        laterRedactions.append(redaction)
                    }
                }
                let sampleCI: CIImage
                if laterRedactions.isEmpty {
                    sampleCI = loupeBaseTrack
                } else {
                    switch rasterizeSparseOverlay(
                        laterRedactions,
                        sourceImage: sourceImage,
                        canvas: canvas,
                        clipRect: loupeTrackCanvas,
                        contextFactory: sparseContextFactory
                    ) {
                    case .overlay(let redactionOverlay):
                        sampleCI = redactionOverlay.composited(over: loupeBaseTrack).cropped(to: loupeTrackExtent)
                    case .empty:
                        sampleCI = loupeBaseTrack
                    case .failed:
                        return nil
                    }
                }
                current = loupe.compositeCIImage(over: current, sample: sampleCI, canvasRect: canvas)
            } else {
                pendingBatch.append(object)
            }
        }
        guard flushPendingBatch() else { return nil }

        return (current, ciExtent)
    }

    /// Materializes `renderCIImage` directly into a GPU `MTLTexture` using `AnnotationGPUContext`.
    public static func renderToMetalTexture(
        sourceImage: CGImage,
        objects: [any AnnotationObject],
        cropRect: CGRect? = nil,
        expandsCanvas: Bool = false,
        destination: MTLTexture? = nil,
        useCachedSourceTexture: Bool = true
    ) -> MTLTexture? {
        guard let rendered = renderCIImage(
            sourceImage: sourceImage,
            objects: objects,
            cropRect: cropRect,
            expandsCanvas: expandsCanvas,
            useCachedSourceTexture: useCachedSourceTexture
        ) else {
            return nil
        }
        let colorSpace = AnnotationGPUContext.resolvedRGBColorSpace(for: sourceImage)
        return AnnotationGPUContext.render(
            rendered.image,
            bounds: rendered.extent,
            colorSpace: colorSpace,
            destination: destination
        )
    }

    /// Renders annotations through the GPU Metal `CIContext` pipeline and returns a `CGImage`,
    /// falling back cleanly to full CPU `render` if the GPU graph fails closed.
    public static func renderGPU(
        sourceImage: CGImage,
        objects: [any AnnotationObject],
        cropRect: CGRect? = nil,
        expandsCanvas: Bool = false,
        deferred: Bool = false
    ) -> CGImage? {
        guard let rendered = renderCIImage(
            sourceImage: sourceImage,
            objects: objects,
            cropRect: cropRect,
            expandsCanvas: expandsCanvas
        ) else {
            return render(
                sourceImage: sourceImage,
                objects: objects,
                cropRect: cropRect,
                expandsCanvas: expandsCanvas
            )
        }
        let colorSpace = AnnotationGPUContext.resolvedRGBColorSpace(for: sourceImage)
        if let cgImage = AnnotationGPUContext.makeCGImage(
            from: rendered.image,
            extent: rendered.extent,
            colorSpace: colorSpace,
            deferred: deferred
        ) {
            return cgImage
        }
        return render(
            sourceImage: sourceImage,
            objects: objects,
            cropRect: cropRect,
            expandsCanvas: expandsCanvas
        )
    }

    private static func resolvedCanvasRect(
        sourceImage: CGImage,
        objects: [any AnnotationObject],
        cropRect: CGRect?,
        expandsCanvas: Bool
    ) -> CGRect {
        let imageSize = CGSize(width: sourceImage.width, height: sourceImage.height)
        let imageBounds = CGRect(origin: .zero, size: imageSize)
        if let crop = cropRect.flatMap({ pixelCropRect($0, imageSize: imageSize) }),
           Int(crop.width) > 0, Int(crop.height) > 0 {
            return crop
        } else if expandsCanvas && cropRect == nil {
            return canvasRect(imageSize: imageSize, objects: objects)
        } else {
            return imageBounds
        }
    }

    /// Rasterizes a batch of non-spotlight, non-loupe objects into a tight bounding-box
    /// transparent bitmap positioned in Core Image bottom-left canvas coordinates.
    private static func rasterizeSparseOverlay(
        _ batch: [any AnnotationObject],
        sourceImage: CGImage,
        canvas: CGRect,
        clipRect: CGRect,
        contextFactory: ((Int, Int) -> CGContext?)?
    ) -> SparseOverlayResult {
        var unionRect = CGRect.null
        for object in batch {
            let pad = renderOutset(for: object)
            let padded = object.bounds.insetBy(dx: -pad, dy: -pad)
            if !padded.isNull, !padded.isEmpty,
               padded.origin.x.isFinite, padded.origin.y.isFinite,
               padded.size.width.isFinite, padded.size.height.isFinite {
                unionRect = unionRect.union(padded)
            }
        }
        let clipped = unionRect.integral.intersection(clipRect)
        if clipped.isNull || clipped.isEmpty {
            return .empty
        }
        guard clipped.width < CGFloat(Int.max), clipped.height < CGFloat(Int.max) else {
            return .failed
        }
        let w = Int(clipped.width)
        let h = Int(clipped.height)
        guard w > 0, h > 0 else { return .empty }

        let ctx: CGContext?
        if let contextFactory {
            ctx = contextFactory(w, h)
        } else {
            ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: Self.deviceRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )
        }
        guard let ctx else { return .failed }

        // Flip to top-left image coordinates offset by `clipped.origin`.
        ctx.translateBy(x: -clipped.minX, y: clipped.maxY)
        ctx.scaleBy(x: 1, y: -1)
        drawObjects(batch, sourceImage: sourceImage, in: ctx)

        guard let img = ctx.makeImage() else { return .failed }
        let ciOrigin = CGPoint(
            x: clipped.minX - canvas.minX,
            y: canvas.maxY - clipped.maxY
        )
        return .overlay(
            CIImage(cgImage: img).transformed(
                by: CGAffineTransform(translationX: ciOrigin.x, y: ciOrigin.y)
            )
        )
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
        in ctx: CGContext,
        isInteractive: Bool = false
    ) {
        let area = loupe.sampleRect
        var visible: [any AnnotationObject] = []
        for (other, object) in objects.enumerated() {
            if let pixelate = object as? PixelateObject {
                if pixelate.rect.intersects(area) {
                    visible.append(pixelate)
                }
            } else if other < index, !(object is LoupeObject), !(object is SpotlightObject) {
                let pad = renderOutset(for: object)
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
                loupe.renderWithSource(
                    in: ctx,
                    sourceImage: cropped,
                    sourceOrigin: overlap.origin,
                    isInteractive: isInteractive
                )
                return
            }
        }

        guard let sample = loupeSample(area: area, visible: visible, sourceImage: sourceImage) else {
            return
        }
        loupe.renderWithSource(
            in: ctx,
            sourceImage: sample,
            sourceOrigin: area.origin,
            isInteractive: isInteractive
        )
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
