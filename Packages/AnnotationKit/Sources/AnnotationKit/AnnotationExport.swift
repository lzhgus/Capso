import Foundation
import CoreGraphics
import SharedKit

public extension AnnotationRenderer {
    /// Snapshot mutable objects at the same time as the render. No object references
    /// or source pixels are needed by the background writer.
    static func export(
        sourceImage: CGImage, objects: [any AnnotationObject], cropRect: CGRect? = nil,
        expandsCanvas: Bool = false, sourceTransform: CGAffineTransform = .identity,
        includeAnnotations: Bool, finish: (CGImage) -> CGImage? = { $0 }
    ) -> AnnotationExport? {
        guard let annotated = render(sourceImage: sourceImage, objects: objects,
                                     cropRect: cropRect, expandsCanvas: expandsCanvas),
              let rendered = finish(annotated) else { return nil }
        guard includeAnnotations else { return AnnotationExport(renderedImage: rendered) }

        let source = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        let crop = cropRect.flatMap { pixelCropRect($0, imageSize: source.size) }
        let canvas = expandsCanvas && cropRect == nil
            ? canvasRect(imageSize: source.size, objects: objects) : source
        let visible = crop ?? canvas
        // A failed crop must never publish the renderer's uncropped fallback.
        guard (cropRect == nil || crop != nil),
              visible.width == CGFloat(annotated.width), visible.height == CGFloat(annotated.height)
        else { return nil }

        let offset = CGAffineTransform(translationX: -visible.minX, y: -visible.minY)
        let redactions = objects.compactMap { ($0 as? PixelateObject)?.rect.integral }
        var hidden = redactions.map { $0.intersection(source) }
        if let crop {
            hidden += [
                CGRect(x: 0, y: 0, width: source.width, height: crop.minY),
                CGRect(x: 0, y: crop.maxY, width: source.width, height: source.height - crop.maxY),
                CGRect(x: 0, y: crop.minY, width: crop.minX, height: crop.height),
                CGRect(x: crop.maxX, y: crop.minY, width: source.width - crop.maxX, height: crop.height)
            ]
        }
        var masks = redactions
        for case let loupe as LoupeObject in objects where hidden.contains(where: { $0.intersects(loupe.sampleRect) }) {
            masks.append(loupe.bounds.integral)
        }
        let annotations = objects.compactMap { object -> CaptureAnnotation? in
            let rect = object.bounds.intersection(visible)
            guard !rect.isEmpty else { return nil }
            let bounds = rect.applying(offset)
            let kind: CaptureAnnotation.Kind
            var start: CGPoint?
            var end: CGPoint?
            var text: String?
            var number: Int?
            switch object {
            case is PixelateObject:
                return CaptureAnnotation(kind: .redaction, bounds: bounds)
            case let arrow as ArrowObject:
                kind = .arrow
                start = arrow.start
                end = arrow.end
            case let line as LineObject:
                kind = .line
                start = line.start
                end = line.end
            case let counter as CounterObject:
                kind = .counter
                if visible.contains(counter.bounds), !masks.contains(where: { $0.intersects(rect) }) {
                    number = counter.number
                }
                if let tip = counter.tip {
                    start = counter.center
                    end = tip
                }
            case let label as TextObject:
                kind = .text
                // Even a partial intersection may conceal part of a word.
                if visible.contains(label.bounds), !masks.contains(where: { $0.intersects(rect) }) {
                    text = label.text
                }
            case is RectangleObject: kind = .rectangle
            case is EllipseObject: kind = .ellipse
            case is FreehandObject: kind = .freehand
            case is SpotlightObject: kind = .spotlight
            case is LoupeObject: kind = .loupe
            default: return nil
            }
            return CaptureAnnotation(kind: kind, bounds: bounds, start: start?.applying(offset),
                                     end: end?.applying(offset), text: text, number: number,
                                     color: object.style.color.hexRGB)
        }
        let inverse = sourceTransform.inverted()
        return AnnotationExport(renderedImage: rendered, snapshot: AnnotationSnapshot(
            annotatedImage: annotated, annotations: annotations, crop: crop,
            canvasOffset: CGPoint(x: -canvas.minX, y: -canvas.minY),
            hiddenRegions: hidden.filter { !$0.isEmpty }.map { $0.applying(inverse) },
            masks: masks.map { $0.intersection(visible) }.filter { !$0.isEmpty }.map { $0.applying(offset) }
        ))
    }
}
