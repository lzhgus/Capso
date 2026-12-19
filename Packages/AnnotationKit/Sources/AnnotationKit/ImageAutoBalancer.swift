// Packages/AnnotationKit/Sources/AnnotationKit/ImageAutoBalancer.swift
import Foundation
import CoreGraphics

/// Finds the crop that evens out a screenshot's flat-colored borders.
public enum ImageAutoBalancer: Sendable {
    /// The crop that trims every border down to the narrowest one, in pixels with a
    /// top-left origin (ready for `CGImage.cropping(to:)`). Nil when the corners don't
    /// share one color, fewer than two sides have a border, or the borders are already even.
    public static func balancedCropRect(in image: CGImage, tolerance: Int = 14) -> CGRect? {
        let w = image.width
        let h = image.height
        guard w >= 40, h >= 40,
              let ctx = CGContext(
                data: nil, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let data = ctx.data else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Row 0 of the buffer is the top row of the image.
        let pixels = UnsafePointer(data.assumingMemoryBound(to: UInt8.self))
        let corners = [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)].map { ($0.1 * w + $0.0) * 4 }
        func average(_ channel: Int) -> Int {
            corners.reduce(0) { $0 + Int(pixels[$1 + channel]) } / corners.count
        }
        let (r, g, b, a) = (average(0), average(1), average(2), average(3))

        func matches(_ offset: Int) -> Bool {
            abs(Int(pixels[offset]) - r) <= tolerance
                && abs(Int(pixels[offset + 1]) - g) <= tolerance
                && abs(Int(pixels[offset + 2]) - b) <= tolerance
                && abs(Int(pixels[offset + 3]) - a) <= tolerance
        }
        guard corners.allSatisfy(matches) else { return nil }

        func rowMatches(_ y: Int) -> Bool {
            (0..<w).allSatisfy { matches((y * w + $0) * 4) }
        }
        let top = (0..<h).first { !rowMatches($0) } ?? h
        guard top < h else { return nil }
        let bottom = (0..<h).first { !rowMatches(h - 1 - $0) } ?? h

        let rows = top..<(h - bottom)
        func columnMatches(_ x: Int) -> Bool {
            rows.allSatisfy { matches(($0 * w + x) * 4) }
        }
        let left = (0..<w).first { !columnMatches($0) } ?? w
        let right = (0..<w).first { !columnMatches(w - 1 - $0) } ?? w

        guard w - left - right >= 20, h - top - bottom >= 20 else { return nil }
        let sides = [top, bottom, left, right]
        guard sides.filter({ $0 > 0 }).count >= 2,
              let target = sides.min(), sides.contains(where: { $0 > target }) else { return nil }

        return CGRect(
            x: left - target,
            y: top - target,
            width: w - left - right + target * 2,
            height: h - top - bottom + target * 2
        )
    }

    /// Grows `rect` to keep every annotation visible within `limit`, all in image coordinates.
    public static func expand(_ rect: CGRect, toInclude objects: [any AnnotationObject], within limit: CGRect) -> CGRect {
        objects.reduce(rect) { result, object in
            // These report their bounds without the stroke, which is centered on the edge.
            let overhang = object is RectangleObject || object is EllipseObject ? object.style.lineWidth / 2 : 0
            let drawn = object.bounds.insetBy(dx: -overhang, dy: -overhang)
            guard drawn.intersects(limit), !rect.contains(drawn.intersection(limit)) else { return result }
            let margin = AnnotationRenderer.canvasMargin
            return result.union(drawn.insetBy(dx: -margin, dy: -margin).integral)
        }
        .intersection(limit)
    }
}
