import CoreGraphics
import Foundation

/// Geometry and sizes are in image pixels, measured from the top left.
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
        let ink: CGRect
    }

    public let bounds: CGRect
    public let placements: [Placement]
    /// Requested translations that could not be placed safely. These pixels
    /// stay original. Excludes intentionally untranslated URLs, code, etc.
    public let unplaced: [TranslatedBlock]

    public static func make(image: CGImage, blocks: [TranslatedBlock], scale: CGFloat) throws -> Self {
        guard scale.isFinite, scale > 0, scale <= CGFloat(max(image.width, image.height)) else {
            throw Failure.invalidGeometry
        }
        let pixels = try InPlacePixels(image)
        defer { withExtendedLifetime(pixels) {} }
        let boxes = separate(blocks.map { $0.source.frame.integral.intersection(pixels.bounds) })
        let regions = blocks.indices.compactMap {
            Region(index: $0, block: blocks[$0], box: boxes[$0], pixels: pixels)
        }
        let styles = Region.styles(regions, scale: scale, headers: pixels.boldHeaders(boxes))
        var occupied = boxes
        var drafts: [Draft] = []
        var sizes: [Int: CGFloat] = [:]
        for (index, style) in styles.enumerated() {
            let region = regions[index]
            let obstacles = occupied.enumerated().compactMap { $0.offset == region.index ? nil : $0.element }
            let area = Area(region, style: style, obstacles: obstacles, pixels: pixels, scale: scale)
            let fit = Typesetting.fit(region.text, area: area, size: style.size,
                                      minimum: max(9 * scale, style.size * 0.7), bold: style.bold)
            guard fit.drawable, !obstacles.contains(where: { $0.intersects(fit.frame) }) else { continue }
            let masks = region.masks.map {
                pixels.cover($0, color: region.background, uneven: region.uneven, scale: scale, obstacles: obstacles)
            }
            occupied[region.index] = masks.reduce(occupied[region.index].union(fit.frame)) { $0.union($1) }
            sizes[style.group] = min(sizes[style.group] ?? fit.size, fit.size)
            drafts.append(Draft(region: region, style: style, masks: masks, fit: fit))
        }
        let placements = drafts.map { $0.place(groupSize: sizes[$0.style.group]!, pixels: pixels) }
        let placed = Set(drafts.map(\.region.index))
        let unplaced = blocks.indices.filter { blocks[$0].translation != nil && !placed.contains($0) }.map { blocks[$0] }
        return Self(bounds: pixels.bounds, placements: placements, unplaced: unplaced)
    }

    private struct Draft {
        let region: Region
        let style: Style
        let masks: [CGRect]
        let fit: Typesetting

        func place(groupSize: CGFloat, pixels: InPlacePixels) -> Placement {
            var result = fit
            if groupSize < fit.size {
                // Keep the same reserved rectangle. Shrinking one label may
                // not consume space already assigned to a later neighbour.
                let smaller = Typesetting.fit(region.text, area: fit.area, size: groupSize,
                                              minimum: groupSize, bold: style.bold)
                if smaller.drawable && fit.frame.contains(smaller.frame) { result = smaller }
            }
            return Placement(
                block: region.block, frame: result.frame, originalFontSize: style.size, fontSize: result.size,
                isTruncated: result.truncated, alignment: result.area.alignment, semibold: style.bold,
                masks: masks, rounded: region.uneven, background: region.background,
                foreground: pixels.foreground(region.masks, on: region.background), lines: result.lines
            )
        }
    }

    /// Split intersecting OCR padding on the axis of least relative overlap.
    /// Nested/ambiguous boxes remain obstacles. The caller skips just those
    /// whose final footprints still collide.
    private static func separate(_ input: [CGRect]) -> [CGRect] {
        var boxes = input
        for i in boxes.indices {
            for j in boxes.indices where j > i {
                let a = boxes[i], b = boxes[j]
                let overlap = a.intersection(b)
                guard !overlap.isEmpty else { continue }
                let x = overlap.width / min(a.width, b.width)
                let y = overlap.height / min(a.height, b.height)
                guard min(x, y) < 0.65 else { continue }
                let horizontal = x < y
                let cut = (horizontal ? overlap.midX : overlap.midY).rounded()
                let (first, second) = (horizontal ? a.midX < b.midX : a.midY < b.midY) ? (i, j) : (j, i)
                if horizontal {
                    boxes[first].size.width = cut - boxes[first].minX
                    boxes[second].size.width = boxes[second].maxX - cut
                    boxes[second].origin.x = cut
                } else {
                    boxes[first].size.height = cut - boxes[first].minY
                    boxes[second].size.height = boxes[second].maxY - cut
                    boxes[second].origin.y = cut
                }
            }
        }
        return boxes
    }

    struct Style {
        let group: Int
        let size: CGFloat
        let bold: Bool
        let left: CGFloat
        let button: Bool
    }

    struct Region {
        let index: Int
        let block: TranslatedBlock
        let text: String
        let background: Pixel
        let uneven: Bool
        let masks: [CGRect]
        let height: CGFloat
        let visualSize: CGFloat
        let size: CGFloat
        let button: Bool
        let original: CGRect
        let pitch: CGFloat?
        var left: CGFloat { masks[0].minX }

        init?(index: Int, block: TranslatedBlock, box: CGRect, pixels: InPlacePixels) {
            guard let translation = block.translation, !box.isEmpty else { return nil }
            self.index = index
            self.block = block
            text = translation
            let source = block.source
            let frames = source.lineFrames.map { $0.integral.intersection(box) }
            guard !frames.isEmpty, frames.allSatisfy({ !$0.isEmpty }) else { return nil }
            let (bg, textured) = pixels.background(frames)
            background = bg
            uneven = textured
            let prefix = source.listPrefix
            var lines = frames
            if !textured || !prefix.isEmpty {
                lines[0] = pixels.textFrame(frames[0], color: bg, prefix: prefix)
                guard !lines[0].isEmpty else { return nil }
            }
            masks = lines
            original = lines.reduce(CGRect.null) { $0.union($1) }
            height = source.lineFrames.map(\.height).sorted()[frames.count / 2]
            let gaps = zip(frames, frames.dropFirst()).map { $1.midY - $0.midY }.sorted()
            pitch = gaps.isEmpty ? nil : gaps[(gaps.count - 1) / 2]
            let icon = prefix.isEmpty && lines[0].minX - frames[0].minX > height * 0.75
            let content = icon ? source.text.dropFirst().trimmingCharacters(in: .whitespaces) : source.body
            let widths = zip(lines, source.lineFrames).map { $0.intersection($1) }
            let estimate = Typesetting.estimate(content, masks: widths, height: height)
            if let ink = pixels.strokes(lines[0], on: bg), ink.height > height * 0.4,
               !textured || ink.height < lines[0].height * 0.95 {
                let fraction = Typesetting.inkFraction(content)
                visualSize = ink.height / fraction
                size = max(estimate * 0.8, min(estimate, visualSize * 1.08)).rounded()
            } else {
                visualSize = estimate
                size = estimate
            }
            if !textured, frames.count == 1, prefix.isEmpty {
                let l = pixels.margin(original, edge: .minXEdge, limit: original.minX, color: bg)
                let r = pixels.margin(original, edge: .maxXEdge, limit: pixels.bounds.width - original.maxX, color: bg)
                button = min(l, r) > height * 0.25 && abs(l - r) <= max(height * 0.16, min(l, r) * 0.18)
                    && pixels.enclosed(original, color: bg, left: l, right: r)
            } else {
                button = false
            }
        }

        static func styles(_ regions: [Region], scale: CGFloat, headers: Set<Int>) -> [Style] {
            guard !regions.isEmpty else { return [] }
            let heights = regions.flatMap { Array(repeating: $0.visualSize, count: $0.masks.count) }.sorted()
            let body = heights[(heights.count - 1) / 2]
            var styles: [Int: Style] = [:]
            // A shared left edge and similar line heights are more stable than
            // OCR text advances (short words and ellipses are particularly noisy).
            for i in regions.indices.sorted(by: { regions[$0].left < regions[$1].left }) where styles[i] == nil {
                let r = regions[i]
                let group = regions.indices.filter { j in
                    let other = regions[j]
                    let similar = max(r.visualSize, other.visualSize) <= 1.32 * min(r.visualSize, other.visualSize)
                    let uniform = max(r.height, other.height) <= 1.36 * min(r.height, other.height)
                        && max(r.size, other.size) <= 1.25 * min(r.size, other.size)
                    return styles[j] == nil && abs(other.left - r.left) <= max(4 * scale, r.height * 0.23)
                        && (similar || uniform)
                        && other.block.source.listPrefix.isEmpty == r.block.source.listPrefix.isEmpty
                }
                let median = (group.count - 1) / 2
                let size = group.map { regions[$0].size }.sorted()[median]
                let left = group.map { regions[$0].left }.sorted()[median]
                let button = group.allSatisfy { regions[$0].button }
                let heading = group.map { regions[$0].visualSize }.sorted()[median] > body * 1.3 && size > body * 1.14
                for j in group {
                    styles[j] = Style(group: i, size: max(9 * scale, size), bold: button || heading || headers.contains(regions[j].index),
                                      left: left, button: button)
                }
            }
            // A single indented line between two tightly spaced siblings
            // inherits their typography, while retaining its own indentation.
            for i in regions.indices.dropFirst().dropLast() {
                let above = regions[i - 1], current = regions[i], below = regions[i + 1]
                let style = styles[i - 1]!
                let indent = current.left - style.left
                let before = current.original.midY - above.original.midY
                let after = below.original.midY - current.original.midY
                guard style.group == styles[i + 1]?.group, !style.button, !current.button,
                      current.masks.count == 1, indent > 0, indent < 3 * current.height,
                      min(before, after) > 0, max(before, after) < 2.2 * current.height,
                      abs(before - after) < current.height * 0.4,
                      abs(current.visualSize - above.visualSize) < current.height * 0.4 else { continue }
                styles[i] = Style(group: style.group, size: style.size, bold: style.bold,
                                  left: styles[i]!.left, button: false)
            }
            return regions.indices.map { styles[$0]! }
        }
    }
}
