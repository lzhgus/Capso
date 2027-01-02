import CoreText
import Foundation

public enum InPlaceRenderer {
    public static func render(_ image: CGImage, layout: InPlaceLayout) throws -> CGImage {
        let height = CGFloat(image.height)
        guard layout.bounds.size == CGSize(width: image.width, height: image.height) else {
            throw InPlaceLayout.Failure.invalidImage
        }
        guard !layout.placements.isEmpty else { return image }
        let context = try InPlacePixels.canvas(image)
        func flipped(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
        }
        for item in layout.placements {
            for (index, mask) in item.masks.enumerated() {
                let bg = item.backgrounds[index]
                if item.textures[index] {
                    restoreBackground(mask, in: context, bg: bg, fg: item.foregrounds[index])
                } else {
                    context.setFillColor(bg.color())
                    context.fill(flipped(mask))
                }
            }
        }
        for item in layout.placements {
            for (index, line) in item.lines.enumerated() {
                let row = min(index, item.masks.count - 1)
                if item.textures[row] {
                    let rect = line.ink
                    let radius = min(rect.width, rect.height) * 0.14
                    context.setFillColor(item.backgrounds[row].color(alpha: 0.72))
                    context.addPath(CGPath(roundedRect: flipped(rect), cornerWidth: radius, cornerHeight: radius, transform: nil))
                    context.fillPath()
                }
            }
        }
        for item in layout.placements {
            context.saveGState()
            for (index, line) in item.lines.enumerated() {
                context.setFillColor(item.foregrounds[min(index, item.masks.count - 1)].color())
                context.textPosition = CGPoint(x: line.baseline.x, y: height - line.baseline.y)
                let text = InPlaceLayout.Typesetting.attributed(line.text, item.fontSize, item.semibold)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            context.restoreGState()
        }
        if !layout.protected.isEmpty {
            context.clip(to: layout.protected.map(flipped))
            context.setBlendMode(.copy)
            context.draw(image, in: layout.bounds)
        }
        guard let result = context.makeImage() else { throw InPlaceLayout.Failure.invalidImage }
        return result
    }

    // Replace only high-contrast glyphs and their antialiasing fringes.
    // Fill inwards one contour at a time. Averaging neighbours on the
    // previous contour avoids dragging streaks through the photograph.
    private static func restoreBackground(_ rect: CGRect, in context: CGContext, bg: Pixel, fg: Pixel) {
        guard let data = context.data else { return }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let stride = context.bytesPerRow
        let w = Int(rect.width), h = Int(rect.height)
        let origin = Int(rect.minY) * stride + Int(rect.minX) * 4
        var mask = [Bool](repeating: false, count: w * h)
        let threshold = max(24, fg.distance(bg) / 2)
        let radius = max(1, h / 24)
        for y in 0..<h {
            for x in 0..<w {
                let i = origin + y * stride + 4 * x
                let pixel = Pixel(Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
                if pixel.distance(fg) < threshold {
                    for v in max(0, y - radius)...min(y + radius, h - 1) {
                        for u in max(0, x - radius)...min(x + radius, w - 1) {
                            mask[v * w + u] = true
                        }
                    }
                }
            }
        }
        let offsets = [-w - 1, -w, -w + 1, -1, 1, w - 1, w, w + 1]
        let removed = mask.indices.filter { mask[$0] }
        var pending = removed
        while !pending.isEmpty {
            var next: [Int] = []
            for index in pending {
                let x = index % w, y = index / w
                var red = 0, green = 0, blue = 0, count = 0
                for offset in offsets {
                    let neighbor = index + offset
                    guard mask.indices.contains(neighbor), !mask[neighbor],
                          abs(neighbor % w - x) <= 1 else { continue }
                    let i = origin + (neighbor / w) * stride + 4 * (neighbor % w)
                    red += Int(bytes[i])
                    green += Int(bytes[i + 1])
                    blue += Int(bytes[i + 2])
                    count += 1
                }
                if count == 0 {
                    next.append(index)
                } else {
                    let i = origin + y * stride + 4 * x
                    bytes[i] = UInt8(red / count)
                    bytes[i + 1] = UInt8(green / count)
                    bytes[i + 2] = UInt8(blue / count)
                }
            }
            if next.count == pending.count {
                context.setFillColor(bg.color())
                context.fill(CGRect(x: rect.minX, y: CGFloat(context.height) - rect.maxY, width: rect.width, height: rect.height))
                return
            }
            for index in pending { mask[index] = false }
            for index in next { mask[index] = true }
            pending = next
        }

        // Relax seams where two contours met. Untouched pixels remain
        // fixed boundary samples, including the texture inside counters.
        let interior = removed.filter { $0 >= w && $0 < w * (h - 1) && $0 % w > 0 && $0 % w < w - 1 }
        for _ in 0..<4 {
            for index in interior {
                let start = origin + index / w * stride + index % w * 4
                for i in start..<(start + 3) {
                    let horizontal = Int(bytes[i - 4]) + Int(bytes[i + 4])
                    let vertical = Int(bytes[i - stride]) + Int(bytes[i + stride])
                    bytes[i] = UInt8((horizontal + vertical + 2) / 4)
                }
            }
        }
    }
}
