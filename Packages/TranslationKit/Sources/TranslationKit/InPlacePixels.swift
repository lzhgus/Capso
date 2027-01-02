import CoreGraphics
import Foundation

struct Pixel: Sendable {
    let red: Int
    let green: Int
    let blue: Int

    init(_ r: Int, _ g: Int, _ b: Int) {
        red = r
        green = g
        blue = b
    }

    func color(alpha: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: InPlacePixels.space, components: [
            CGFloat(red) / 255, CGFloat(green) / 255, CGFloat(blue) / 255, alpha
        ])!
    }

    func distance(_ other: Pixel) -> Int {
        max(abs(red - other.red), abs(green - other.green), abs(blue - other.blue))
    }

    private var luminance: Double {
        func linear(_ channel: Int) -> Double {
            let v = Double(channel) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func readable(on background: Pixel) -> Pixel {
        let a = luminance + 0.05
        let b = background.luminance + 0.05
        if max(a, b) >= min(a, b) * 4.5 { return self }
        return b / 0.05 > 1.05 / b ? Pixel(0, 0, 0) : Pixel(255, 255, 255)
    }
}

/// Normalize channel order, row stride and color space once. Memory row zero
/// corresponds to the top of the source image, like the OCR rectangles.
struct InPlacePixels {
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let bounds: CGRect
    private let context: CGContext
    private let bytes: UnsafePointer<UInt8>

    static func canvas(_ image: CGImage) throws -> CGContext {
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { throw InPlaceLayout.Failure.invalidImage }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context
    }

    init(_ image: CGImage) throws {
        context = try Self.canvas(image)
        guard let data = context.data else { throw InPlaceLayout.Failure.invalidImage }
        bytes = UnsafePointer(data.assumingMemoryBound(to: UInt8.self))
        bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    }

    private func pixel(_ x: Int, _ y: Int) -> Pixel {
        let i = 4 * (y * Int(bounds.width) + x)
        return Pixel(Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
    }

    // All input rectangles have already been rounded outwards and clipped.
    func background(_ frames: [CGRect]) -> (color: Pixel, uneven: Bool) {
        var ring: [Pixel] = []
        for r in frames {
            let left = Int(r.minX), top = Int(r.minY), right = Int(r.maxX), bottom = Int(r.maxY)
            for x in left..<right {
                if top > 0 { ring.append(pixel(x, top - 1)) }
                if bottom < context.height { ring.append(pixel(x, bottom)) }
            }
            for y in top..<bottom {
                if left > 0 { ring.append(pixel(left - 1, y)) }
                if right < context.width { ring.append(pixel(right, y)) }
            }
        }
        if ring.isEmpty { return (pixel(0, 0), true) }
        func median(_ key: KeyPath<Pixel, Int>) -> Int {
            ring.map { $0[keyPath: key] }.sorted()[ring.count / 2]
        }
        let color = Pixel(median(\.red), median(\.green), median(\.blue))
        return (color, ring.count(where: { $0.distance(color) > 12 }) * 8 > ring.count)
    }

    func foreground(_ frames: [CGRect], on background: Pixel) -> Pixel {
        // Average the most distant color band so an isolated noisy pixel
        // cannot dictate the color of an entire paragraph.
        var bins = Array(repeating: (r: 0, g: 0, b: 0, count: 0), count: 16)
        for rect in frames {
            for y in Int(rect.minY)..<Int(rect.maxY) {
                for x in Int(rect.minX)..<Int(rect.maxX) {
                    let p = pixel(x, y)
                    let index = p.distance(background) / 16
                    bins[index].r += p.red
                    bins[index].g += p.green
                    bins[index].b += p.blue
                    bins[index].count += 1
                }
            }
        }
        guard let bin = bins.last(where: { $0.count >= 3 }) else { return background.readable(on: background) }
        return Pixel(bin.r / bin.count, bin.g / bin.count, bin.b / bin.count).readable(on: background)
    }

    /// OCR may include a leading icon as a bullet or an extra letter. Keep
    /// the separated square of ink intact, even if the box starts inside it.
    func excludingIcon(_ r: CGRect, _ bg: Pixel) -> CGRect {
        guard r.width > 2 * r.height else { return r }
        var firstInk: Int?
        var lastInk: Int?
        for x in Int(r.minX)..<Int(min(r.maxX, r.minX + 2.2 * r.height)) {
            let ys = Int(r.minY)..<Int(r.maxY)
            guard ys.contains(where: { pixel(x, $0).distance(bg) > 28 }) else { continue }
            if firstInk == nil { firstInk = x }
            if let lastInk, CGFloat(lastInk) - r.minX < 1.35 * r.height,
               CGFloat(x - lastInk - 1) > 0.48 * r.height {
                return CGRect(x: CGFloat(x) - 1, y: r.minY, width: r.maxX - CGFloat(x) + 1, height: r.height)
            }
            lastInk = x
        }
        if let firstInk, CGFloat(firstInk) - r.minX > r.height * 0.2 {
            let left = CGFloat(firstInk) - 1
            return CGRect(x: left, y: r.minY, width: r.maxX - left, height: r.height)
        }
        return r
    }

    // OCR occasionally cuts through the top of an ascender or the bottom
    // of a descender. Follow only sparse ink, stopping before horizontal rules.
    func cover(_ r: CGRect, color: Pixel, uneven: Bool, scale: CGFloat, obstacles: [CGRect]) -> CGRect {
        var mask = r
        for above in [true, false] {
            for _ in 0..<Int(ceil(2 * scale)) {
                let y = above ? mask.minY - 1 : mask.maxY
                let strip = CGRect(x: r.minX, y: y, width: r.width, height: 1)
                guard bounds.contains(strip), !obstacles.contains(where: { $0.intersects(strip) }) else { break }
                if !uneven {
                    let xs = Int(r.minX)..<Int(r.maxX)
                    let ink = xs.count { pixel($0, Int(y)).distance(color) > 2 }
                    guard ink > 0, ink * 2 < xs.count else { break }
                }
                mask = mask.union(strip)
            }
        }
        return mask
    }

    /// First non-matching pixel stops expansion, including thin rules or icons
    /// which have no OCR box. The limit also accounts for other translations.
    func margin(_ rect: CGRect, edge: CGRectEdge, limit: CGFloat, color: Pixel) -> CGFloat {
        let vertical = edge == .maxYEdge
        let start = Int(vertical ? rect.maxY : edge == .minXEdge ? rect.minX - 1 : rect.maxX)
        let step = edge == .minXEdge ? -1 : 1
        let range = vertical ? Int(rect.minX)..<Int(rect.maxX) : Int(rect.minY)..<Int(rect.maxY)
        for offset in 0..<max(0, Int(limit)) {
            let axis = start + step * offset
            for cross in range {
                let p = vertical ? pixel(cross, axis) : pixel(axis, cross)
                if p.distance(color) > 8 { return CGFloat(offset) }
            }
        }
        return max(0, floor(limit))
    }
}
