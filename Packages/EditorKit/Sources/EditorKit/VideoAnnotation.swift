import AnnotationKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import os

/// Source seconds and normalized source coordinates, measured from the top left.
public struct VideoAnnotation: Codable, Equatable, Identifiable, Sendable {
    public enum Shape: Codable, Equatable, Sendable {
        case box(NormalizedRect)
        case arrow(start: CGPoint, end: CGPoint)
    }

    public var id: UUID
    public var startTime: Double
    public var endTime: Double
    public var shape: Shape
    public var color: AnnotationColor
    /// Width in points on the recorded display.
    public var lineWidth: CGFloat
    public var rounded: Bool

    public init(id: UUID = UUID(), startTime: Double, endTime: Double, shape: Shape,
                color: AnnotationColor = .red, lineWidth: CGFloat = 4, rounded: Bool = true) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.shape = shape
        self.color = color
        self.lineWidth = lineWidth
        self.rounded = rounded
    }

    var isValid: Bool {
        guard startTime >= 0, endTime > startTime, lineWidth > 0, lineWidth <= 100 else { return false }
        switch shape {
        case .box(let r):
            return r.x >= 0 && r.y >= 0 && r.width > 0 && r.height > 0
                && r.x + r.width <= 1.000001 && r.y + r.height <= 1.000001
        case let .arrow(start, end):
            return [start.x, start.y, end.x, end.y].allSatisfy { (0...1).contains($0) }
        }
    }

    public func opacity(at time: Double) -> Double {
        max(0, min(1, min(time - startTime, endTime - time) / 0.15))
    }
}

/// Each compositor owns the layers for its current frame. No source pixel buffer
/// enters this cache. In-flight CI graphs retain their own immutable inputs.
final class VideoAnnotationRenderer: Sendable {
    private struct Layer {
        let mark: VideoAnnotation
        let image: CIImage
        let opacity: Double
    }

    private struct State {
        var layers: [Layer] = []
        var overlay: CIImage?

        func matches(_ marks: [VideoAnnotation], at time: Double) -> Bool {
            var index = 0
            for mark in marks {
                let opacity = mark.opacity(at: time)
                guard opacity > 0 else { continue }
                guard index < layers.count, layers[index].mark == mark,
                      layers[index].opacity == opacity else { return false }
                index += 1
            }
            return index == layers.count
        }
    }

    private let cache = OSAllocatedUnfairLock(uncheckedState: State())
    private let size: CGSize
    private let pixelsPerPoint: CGFloat

    init(size: CGSize, pixelsPerPoint: CGFloat = 1) {
        self.size = size
        self.pixelsPerPoint = pixelsPerPoint
    }

    var cachedCount: Int { cache.withLockUnchecked { $0.layers.count } }

    func overlay(_ marks: [VideoAnnotation], at time: Double) -> CIImage? {
        cache.withLockUnchecked { state in
            if state.matches(marks, at: time) { return state.overlay }
            var previous: [UUID: Layer] = [:]
            for layer in state.layers { previous[layer.mark.id] = layer }
            var visible: [Layer] = []
            for mark in marks {
                let opacity = mark.opacity(at: time)
                guard opacity > 0 else { continue }
                let old = previous[mark.id]
                guard let image = old?.mark == mark ? old?.image : makeImage(mark) else { continue }
                visible.append(Layer(mark: mark, image: image, opacity: opacity))
            }
            var overlay: CIImage?
            for layer in visible {
                var image = layer.image
                if layer.opacity < 1 {
                    image = image.applyingFilter("CIColorMatrix", parameters: [
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: layer.opacity)
                    ])
                }
                overlay = overlay.map { image.composited(over: $0) } ?? image
            }
            state.layers = visible
            state.overlay = overlay?.cropped(to: CGRect(origin: .zero, size: size))
            return state.overlay
        }
    }

    private func makeImage(_ mark: VideoAnnotation) -> CIImage? {
        let width = mark.lineWidth * pixelsPerPoint
        guard width.isFinite, width > 0, width <= max(size.width, size.height) else { return nil }
        switch mark.shape {
        case .box(let rect):
            // The generator strokes inward. Expand by half a stroke to center
            // the line on the handles, in the same 2× coordinate space as arrows.
            let bounds = rect.cgRect(in: size)
            let radius = mark.rounded ? min(width * 2, min(bounds.width, bounds.height) / 2) : 0
            let stroke = CIFilter.roundedRectangleStrokeGenerator()
            let doubled = bounds.applying(CGAffineTransform(scaleX: 2, y: 2))
            stroke.extent = doubled.insetBy(dx: -width, dy: -width)
            stroke.radius = mark.rounded ? Float(2 * radius + width) : 0
            stroke.width = Float(2 * width)
            stroke.color = CIColor(cgColor: mark.color.cgColor)
            return stroke.outputImage?.transformed(by: .init(scaleX: 0.5, y: 0.5))
        case let .arrow(start, end):
            let origin = CGPoint(x: start.x * size.width, y: (1 - start.y) * size.height)
            let dx = (end.x - start.x) * size.width
            let dy = (start.y - end.y) * size.height
            let length = hypot(dx, dy)
            let arrow = ArrowObject(start: .zero, end: CGPoint(x: length, y: 0),
                                    style: StrokeStyle(color: .white, lineWidth: width))
            arrow.headLength *= pixelsPerPoint
            // Rasterize along the shaft at 2×. A long diagonal needs only a narrow strip.
            let pad = ceil(width / 2) + 1
            let bounds = arrow.bounds.insetBy(dx: -pad, dy: -pad).integral
            let pixels = CGSize(width: bounds.width * 2, height: bounds.height * 2)
            // Only coverage varies along the strip. Keep one byte per pixel.
            let stride = Int(pixels.width)
            var data = Data(count: stride * Int(pixels.height))
            let drawn = data.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(
                    data: bytes.baseAddress, width: stride, height: Int(pixels.height),
                    bitsPerComponent: 8, bytesPerRow: stride, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return false }
                context.scaleBy(x: 2, y: 2)
                context.translateBy(x: -bounds.minX, y: -bounds.minY)
                arrow.render(in: context)
                return true
            }
            guard drawn else { return nil }
            let mask = CIImage(bitmapData: data, bytesPerRow: stride, size: pixels, format: .A8, colorSpace: nil)
            let color = CIImage(color: CIColor(cgColor: mark.color.cgColor))
            let transform = CGAffineTransform(translationX: origin.x, y: origin.y)
                .rotated(by: atan2(dy, dx))
                .translatedBy(x: bounds.minX, y: bounds.minY)
                .scaledBy(x: 0.5, y: 0.5)
            return color.applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: mask])
                .transformed(by: transform)
        }
    }
}
