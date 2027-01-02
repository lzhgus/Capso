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
        for item in layout.placements where item.rounded {
            for rect in item.masks { restoreBackground(rect, in: context, fallback: item.background) }
        }
        for item in layout.placements {
            context.setFillColor(item.background.color(alpha: item.rounded ? 0.72 : 1))
            for rect in item.masks {
                if item.rounded {
                    let radius = min(rect.width, rect.height) * 0.14
                    context.addPath(CGPath(roundedRect: flipped(rect), cornerWidth: radius, cornerHeight: radius, transform: nil))
                    context.fillPath()
                } else {
                    context.fill(flipped(rect))
                }
            }
        }
        for item in layout.placements {
            context.saveGState()
            context.clip(to: flipped(item.frame))
            context.setFillColor(item.foreground.color())
            for line in item.lines {
                context.textPosition = CGPoint(x: line.baseline.x, y: height - line.baseline.y)
                let text = InPlaceLayout.Typesetting.attributed(line.text, item.fontSize, item.semibold)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            context.restoreGState()
        }
        guard let result = context.makeImage() else { throw InPlaceLayout.Failure.invalidImage }
        return result
    }

    // Remove the source glyphs before drawing a translucent backing. Interpolate
    // the local colors above and below each column so the original text cannot
    // show through. The renderer owns this RGBA buffer.
    private static func restoreBackground(_ rect: CGRect, in context: CGContext, fallback: Pixel) {
        guard let data = context.data else { return }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let stride = context.bytesPerRow
        let top = Int(rect.minY), bottom = Int(rect.maxY)
        let height = bottom - top + 1
        let channels = [fallback.red, fallback.green, fallback.blue]
        // Local averaging prevents high-frequency texture on the sampling
        // rows from being stretched into vertical streaks.
        let radius = max(1, height / 5)
        func sample(_ y: Int, _ x: Int, _ channel: Int) -> Int {
            guard y >= 0, y < context.height else { return channels[channel] }
            let range = max(0, x - radius)...min(context.width - 1, x + radius)
            var sum = 0
            for column in range { sum += Int(bytes[y * stride + column * 4 + channel]) }
            return sum / range.count
        }
        for x in Int(rect.minX)..<Int(rect.maxX) {
            for channel in 0..<3 {
                let offset = x * 4 + channel
                let a = sample(top - 1, x, channel)
                let b = sample(bottom, x, channel)
                for y in top..<bottom {
                    let i = y * stride + offset
                    bytes[i] = UInt8(a + (b - a) * (y - top + 1) / height)
                }
            }
        }
    }
}
