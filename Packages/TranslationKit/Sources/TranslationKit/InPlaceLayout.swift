import CoreGraphics
import Foundation

/// All geometry and sizes are in image pixels, measured from the top left.
/// The layout retains the full translations, but never the screenshot.
public struct InPlaceLayout: Sendable {
    public enum Failure: Error { case invalidImage, invalidGeometry }
    public enum Alignment: Sendable { case left, center, right }

    public struct Placement: Sendable {
        public let block: TranslatedBlock
        public let frame: CGRect
        public let originalFontSize: CGFloat
        public let fontSize: CGFloat
        public let isTruncated: Bool
        public let alignment: Alignment
        public let semibold: Bool
        public let masks: [CGRect]
        public let rounded: Bool
        let background: Pixel
        let foreground: Pixel
        let lines: [Line]
    }

    struct Line: Sendable {
        let text: String
        let baseline: CGPoint
    }

    public let bounds: CGRect
    public let placements: [Placement]

    public static func make(image: CGImage, blocks: [TranslatedBlock], scale: CGFloat) throws -> Self {
        guard scale.isFinite, scale > 0 else { throw Failure.invalidGeometry }
        let pixels = try InPlacePixels(image)
        defer { withExtendedLifetime(pixels) {} }
        let boxes = blocks.map { $0.source.frame.integral.intersection(pixels.bounds) }
        let regions = try blocks.map { block in
            try block.translation.map { _ in try Region(block.source, pixels: pixels) }
        }
        let bodySizes = regions.compactMap { $0 }.flatMap {
            Array(repeating: $0.size, count: $0.masks.count)
        }.sorted()
        guard !bodySizes.isEmpty else { return Self(bounds: pixels.bounds, placements: []) }
        let body = bodySizes[(bodySizes.count - 1) / 2]
        var placements: [Placement] = []
        var occupied = boxes
        for (index, block) in blocks.enumerated() {
            guard let translation = block.translation, let region = regions[index] else { continue }
            let masks = region.masks
            let bg = region.background
            let uneven = region.uneven
            let original = masks.reduce(CGRect.null) { $0.union($1) }
            let obstacles = occupied.enumerated().compactMap { $0.offset == index ? nil : $0.element }
            let area = Area(original: original, masks: masks, height: region.height, obstacles: obstacles,
                            pixels: pixels, color: bg, uneven: uneven, scale: scale)
            let bold = region.size > body * 1.2
                || (masks.count == 1 && area.alignment == .center)
            let minimum = 9 * scale
            // Stabilize the small OCR size differences across repeated labels.
            let label = masks.count == 1 && bodySizes.count >= 4 && abs(region.size - body) <= body * 0.14
            let size = max(minimum, label ? body : region.size)
            let fit = Typesetting.fit(translation, area: area, size: size, minimum: max(minimum, size * 0.7), bold: bold)
            // If OCR itself supplied overlapping regions, do not paint over
            // a second block (including a skipped region) or guess ownership.
            guard !obstacles.contains(where: { $0.intersects(fit.frame) }) else {
                throw Failure.invalidGeometry
            }
            let covers = masks.map { pixels.cover($0, color: bg, uneven: uneven, scale: scale, obstacles: obstacles) }
            occupied[index] = covers.reduce(boxes[index].union(fit.frame)) { $0.union($1) }
            placements.append(Placement(
                block: block, frame: fit.frame, originalFontSize: size, fontSize: fit.size,
                isTruncated: fit.truncated, alignment: area.alignment, semibold: bold,
                masks: covers, rounded: uneven, background: bg, foreground: pixels.foreground(masks, on: bg),
                lines: fit.lines
            ))
        }
        return Self(bounds: pixels.bounds, placements: placements)
    }

    private struct Region {
        let background: Pixel
        let uneven: Bool
        let masks: [CGRect]
        let height: CGFloat
        let size: CGFloat

        init(_ source: TranslationBlock, pixels: InPlacePixels) throws {
            let frames = source.lineFrames.map { $0.integral.intersection(pixels.bounds) }
            guard !frames.isEmpty, frames.allSatisfy({ !$0.isEmpty }) else { throw Failure.invalidGeometry }
            let (bg, textured) = pixels.background(frames)
            background = bg
            uneven = textured
            masks = textured ? frames : frames.map { pixels.excludingIcon($0, bg) }
            height = source.lineFrames.map(\.height).sorted()[frames.count / 2]
            // An icon interpreted as a bullet contributes neither a glyph nor
            // its gap to the source font estimate.
            let removedIcon = masks[0].minX - frames[0].minX > height * 0.75
            let text = removedIcon ? source.text.dropFirst().trimmingCharacters(in: .whitespaces) : source.text
            let widths = zip(masks, source.lineFrames).map { $0.intersection($1) }
            size = Typesetting.estimate(text, masks: widths, height: height)
        }
    }

    struct Area {
        let original: CGRect
        let expanded: CGRect
        let firstHeight: CGFloat
        let alignment: Alignment

        init(original: CGRect, masks: [CGRect], height: CGFloat, obstacles: [CGRect],
             pixels: InPlacePixels, color: Pixel, uneven: Bool, scale: CGFloat) {
            self.original = original
            firstHeight = masks[0].height
            let multi = masks.count > 1
            var align = Alignment.left
            if multi {
                func spread(_ key: KeyPath<CGRect, CGFloat>) -> CGFloat {
                    let xs = masks.map { $0[keyPath: key] }
                    return xs.max()! - xs.min()!
                }
                if spread(\.minX) > height * 0.35 {
                    if spread(\.midX) < height * 0.3 { align = .center }
                    else if spread(\.maxX) < height * 0.3 { align = .right }
                }
            }
            guard !uneven else {
                expanded = original
                alignment = align
                return
            }
            var left = original.minX, right = pixels.bounds.width - original.maxX
            for other in obstacles where other.minY < original.maxY && other.maxY > original.minY {
                if other.midX < original.midX { left = min(left, original.minX - other.maxX) }
                else { right = min(right, other.minX - original.maxX) }
            }
            let l = pixels.margin(original, edge: .minXEdge, limit: left, color: color)
            let r = pixels.margin(original, edge: .maxXEdge, limit: right, color: color)
            if !multi, min(l, r) > height * 0.25, abs(l - r) <= max(3 * scale, min(l, r) * 0.18) {
                align = .center
            }
            alignment = align
            let pad = ceil(8 * scale)
            var rect = original
            if align == .center {
                rect = rect.insetBy(dx: -max(0, min(l, r) - pad), dy: 0)
            } else if align == .left {
                rect.size.width += max(0, r - pad)
            }
            var below = pixels.bounds.height - rect.maxY
            for other in obstacles where other.minX < rect.maxX && other.maxX > rect.minX && other.maxY > rect.maxY {
                below = min(below, other.minY - rect.maxY)
            }
            let down = pixels.margin(rect, edge: .maxYEdge, limit: below, color: color)
            rect.size.height += max(0, down - pad)
            expanded = rect
        }
    }
}
