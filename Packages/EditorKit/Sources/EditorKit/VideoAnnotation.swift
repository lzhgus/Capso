import AnnotationKit
import CoreImage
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

final class VideoAnnotationRenderer: Sendable {
    static let shared = VideoAnnotationRenderer()
    private struct Tile {
        let mark: VideoAnnotation
        let size: CGSize
        let image: CIImage
        let cost: Int
    }

    // One tile per ID, so a drag replaces its old bitmap on every update.
    private let cache = OSAllocatedUnfairLock<[UUID: Tile]>(uncheckedState: [:])

    func draw(_ marks: [VideoAnnotation], at time: Double, size: CGSize, over frame: CIImage) -> CIImage {
        var result = frame
        for mark in marks {
            let alpha = mark.opacity(at: time)
            guard alpha > 0, var image = tile(mark, size: size) else { continue }
            if alpha < 1 {
                image = image.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha)
                ])
            }
            result = image.composited(over: result)
        }
        return result.cropped(to: frame.extent)
    }

    private func tile(_ mark: VideoAnnotation, size: CGSize) -> CIImage? {
        if let hit = cache.withLockUnchecked({ $0[mark.id] }), hit.mark == mark, hit.size == size {
            return hit.image
        }
        let style = StrokeStyle(color: mark.color, lineWidth: mark.lineWidth)
        let object: any AnnotationObject
        switch mark.shape {
        case .box(let rect):
            let box = RectangleObject(rect: rect.cgRect(in: size), style: style)
            if mark.rounded { box.cornerRadius = min(mark.lineWidth * 2, min(box.rect.width, box.rect.height) / 2) }
            object = box
        case let .arrow(start, end):
            func pixel(_ p: CGPoint) -> CGPoint {
                CGPoint(x: p.x * size.width, y: (1 - p.y) * size.height)
            }
            object = ArrowObject(start: pixel(start), end: pixel(end), style: style)
        }
        let pad = ceil(mark.lineWidth / 2) + 1
        let bounds = object.bounds.insetBy(dx: -pad, dy: -pad).integral.intersection(CGRect(origin: .zero, size: size))
        guard !bounds.isEmpty, let context = CGContext(
            data: nil, width: Int(bounds.width * 2), height: Int(bounds.height * 2),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: 2, y: 2)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        object.render(in: context)
        guard let bitmap = context.makeImage() else { return nil }
        let image = CIImage(cgImage: bitmap).transformed(by:
            CGAffineTransform(translationX: bounds.minX, y: bounds.minY).scaledBy(x: 0.5, y: 0.5))
        let tile = Tile(mark: mark, size: size, image: image, cost: bitmap.bytesPerRow * bitmap.height)
        cache.withLockUnchecked { tiles in
            tiles[mark.id] = tile
            var cost = tiles.values.reduce(0) { $0 + $1.cost }
            while cost > 8_000_000, let key = tiles.keys.first, let old = tiles.removeValue(forKey: key) {
                cost -= old.cost
            }
        }
        return image
    }
}
