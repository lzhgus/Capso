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
        let backgrounds: [Pixel]
        let textures: [Bool]
        let foregrounds: [Pixel]
        var foreground: Pixel { foregrounds[0] }
        let lines: [Line]
    }

    struct Line: Sendable {
        let text: String
        let baseline: CGPoint
        let ink: CGRect
    }

    let protected: [CGRect]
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
        let raw = blocks.map { block in
            block.source.lineFrames.map { $0.integral.intersection(pixels.bounds) }.filter { !$0.isEmpty }
        }
        // A disconnected group is not a drawable rectangle. Do not let its
        // bounding box cut through unrelated text between the source lines.
        let sourceBoxes = raw.map { lines in
            guard zip(lines, lines.dropFirst()).allSatisfy({ $0.maxX > $1.minX && $1.maxX > $0.minX }) else {
                return CGRect.null
            }
            return lines.reduce(CGRect.null) { $0.union($1) }
        }
        let fixed = blocks.indices.filter { sourceBoxes[$0].isEmpty || blocks[$0].translation == nil }
            .flatMap { raw[$0] }
        let boxes = separate(sourceBoxes).map { original in
            // Never split a protected line. Trim only shared OCR padding
            // from an adjacent drawable box, keeping every protected pixel.
            var rect = original
            for other in fixed where rect.intersects(other) {
                let overlap = other.intersection(rect)
                if overlap.height < rect.height * 0.35 && !overlap.isEmpty {
                    rect = rect.divided(atDistance: overlap.height, from: other.midY < rect.midY ? .minYEdge : .maxYEdge).remainder
                }
            }
            return rect
        }
        let regions = blocks.indices.compactMap {
            Region(index: $0, block: blocks[$0], box: boxes[$0], pixels: pixels, scale: scale)
        }
        let styles = Region.styles(regions, scale: scale, headers: pixels.boldHeaders(boxes))
        var occupied = blocks.indices.map { boxes[$0].isEmpty || blocks[$0].translation == nil ? raw[$0] : [boxes[$0]] }
        var drafts: [Draft] = []
        var sizes: [Int: CGFloat] = [:]
        for (index, style) in styles.enumerated() {
            let region = regions[index]
            let obstacles = occupied.indices.filter { $0 != region.index }.flatMap { occupied[$0] }
            let area = Area(region, style: style, obstacles: obstacles, pixels: pixels, scale: scale)
            let fit = Typesetting.fit(region.text, area: area, size: style.size,
                                      minimum: max(9 * scale, style.size * 0.7), bold: style.bold)
            guard fit.drawable, !obstacles.contains(where: { $0.intersects(fit.frame) }) else { continue }
            let masks = region.masks.indices.map {
                pixels.cover(region.masks[$0], color: region.backgrounds[$0], uneven: region.textures[$0],
                             scale: scale, obstacles: obstacles)
            }
            guard !masks.contains(where: { mask in obstacles.contains { $0.intersects(mask) } }) else { continue }
            occupied[region.index] = [masks.reduce(boxes[region.index].union(fit.frame)) { $0.union($1) }]
            sizes[style.group] = min(sizes[style.group] ?? fit.size, fit.size)
            drafts.append(Draft(region: region, style: style, masks: masks, fit: fit))
        }
        // A failed fit makes its original, untrimmed line boxes immutable.
        // Reject any dependent ink before restoring shared OCR padding.
        let planned = Set(drafts.map(\.region.index))
        var protected = blocks.indices.filter { !planned.contains($0) }.flatMap { raw[$0] }
        var placements = drafts.map { $0.place(groupSize: sizes[$0.style.group]!) }
        while !protected.isEmpty {
            let previous = placements.count
            placements.removeAll { item in
                guard item.lines.contains(where: { line in protected.contains { $0.intersects(line.ink) } }) else {
                    return false
                }
                protected += item.block.source.lineFrames.map { $0.integral.intersection(pixels.bounds) }
                return true
            }
            if placements.count == previous { break }
        }
        let placed = Set(placements.map(\.block.id))
        let unplaced = blocks.filter { $0.translation != nil && !placed.contains($0.id) }
        let masks = placements.flatMap(\.masks)
        let shared = protected.filter { box in masks.contains { $0.intersects(box) } }
        return Self(protected: shared, bounds: pixels.bounds, placements: placements, unplaced: unplaced)
    }

    private struct Draft {
        let region: Region
        let style: Style
        let masks: [CGRect]
        let fit: Typesetting

        func place(groupSize: CGFloat) -> Placement {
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
                masks: masks, rounded: region.uneven, backgrounds: region.backgrounds,
                textures: region.textures, foregrounds: region.foregrounds, lines: result.lines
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
        var bold: Bool
        let left: CGFloat
        let button: Bool
        var baseline: CGFloat? = nil
        var centered = false
    }

    struct Region {
        let index: Int
        let block: TranslatedBlock
        let text: String
        let redrawMarker: String
        let backgrounds: [Pixel]
        let textures: [Bool]
        let foregrounds: [Pixel]
        var background: Pixel { backgrounds[0] }
        var uneven: Bool { textures.contains(true) }
        let masks: [CGRect]
        let height: CGFloat
        let visualSize: CGFloat
        let size: CGFloat
        let button: Bool
        let badge: CGRect?
        let stroke: CGFloat?
        let lightInk: Bool
        let original: CGRect
        let pitch: CGFloat?
        var left: CGFloat { masks[0].minX }

        init?(index: Int, block: TranslatedBlock, box: CGRect, pixels: InPlacePixels, scale: CGFloat) {
            guard let translation = block.translation, !box.isEmpty else { return nil }
            self.index = index
            self.block = block
            text = translation
            let source = block.source
            let frames = source.lineFrames.map { $0.integral.intersection(box) }
            guard !frames.isEmpty, frames.allSatisfy({ !$0.isEmpty }) else { return nil }
            var colors = frames.map { frame in
                let tone = pixels.background([frame])
                guard tone.uneven, frame.height < 12 * scale else { return tone }
                let wider = frame.insetBy(dx: -ceil(3 * scale), dy: -ceil(3 * scale)).intersection(pixels.bounds)
                let outer = pixels.background([wider])
                return outer.color.distance(tone.color) < 8 ? outer : tone
            }
            // A tight chip can touch the sampling ring and mimic texture.
            let chip = frames.count == 1 && source.listPrefix.isEmpty
                ? pixels.badge(frames[0], color: colors[0].color) : nil
            if chip != nil { colors[0].uneven = false }
            backgrounds = colors.map(\.color)
            textures = colors.map(\.uneven)
            let (bg, textured) = colors[0]
            let prefix = source.listPrefix
            var lines = frames
            var marker = ""
            if !textured || !prefix.isEmpty {
                let body = pixels.textFrame(frames[0], color: bg, prefix: prefix, nextLine: frames.dropFirst().first)
                if body.isEmpty {
                    marker = prefix.trimmingCharacters(in: .whitespaces)
                } else {
                    lines[0] = body
                }
            }
            redrawMarker = marker
            foregrounds = lines.indices.map { pixels.foreground([lines[$0]], on: colors[$0].color) }
            masks = lines
            original = lines.reduce(CGRect.null) { $0.union($1) }
            height = max(9 * scale, source.lineFrames.map(\.height).sorted()[frames.count / 2])
            let gaps = zip(frames, frames.dropFirst()).map { $1.midY - $0.midY }.sorted()
            pitch = gaps.isEmpty ? nil : gaps[(gaps.count - 1) / 2]
            let icon = prefix.isEmpty && lines[0].minX - frames[0].minX > height * 0.75
            let content = icon ? source.text.dropFirst().trimmingCharacters(in: .whitespaces)
                : (marker.isEmpty ? source.body : source.text)
            let widths = zip(lines, source.lineFrames).map { $0.intersection($1) }
            let estimate = Typesetting.estimate(content, masks: widths, height: height)
            // A padded first box can include the next line's ascenders.
            // Measure a clean sibling instead of treating both lines as one tall glyph.
            let sample = textured ? colors.firstIndex { !$0.uneven } ?? 0 : 0
            let surface = colors[sample]
            lightInk = foregrounds[sample].luminance > surface.color.luminance
            let metrics = pixels.strokes(lines[sample], on: surface.color, foreground: foregrounds[sample])
            stroke = surface.uneven ? nil : metrics?.width
            if let ink = metrics, ink.height > height * 0.4,
               !surface.uneven || ink.height < lines[sample].height * 0.95 {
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
                badge = chip
                button = badge != nil || (min(l, r) > height * 0.25 && max(l, r) < height * 6
                    && abs(l - r) <= ceil(max(height * 0.23, min(l, r) * 0.18))
                    && pixels.enclosed(original, color: bg, left: l, right: r))
            } else {
                badge = nil
                button = false
            }
        }

        // A tight OCR box can cap a heading's size at the body size. Look
        // for a gap in the actual ink heights above the column median.
        // Require independent support from the advance estimate and strokes
        // so raster fringes or a tall label alone cannot split a menu.
        private static func headings(in column: [Int], regions: [Region], scale: CGFloat) -> [Int] {
            guard column.count >= 3 else { return [] }
            let sorted = column.sorted { regions[$0].visualSize < regions[$1].visualSize }
            func gap(_ i: Int) -> CGFloat {
                regions[sorted[i]].visualSize - regions[sorted[i - 1]].visualSize
            }
            let upper = (sorted.count / 2 + 1)..<sorted.count
            guard let split = upper.max(by: { gap($0) < gap($1) }) else { return [] }
            let lower = sorted.prefix(split)
            let typical = regions[sorted[split / 2]].visualSize
            let spread = regions[sorted[split - 1]].visualSize - regions[sorted[0]].visualSize
            guard gap(split) > max(2 * scale, typical * 0.15, spread) else { return [] }
            let strokes = lower.compactMap { regions[$0].stroke }.sorted()
            guard !strokes.isEmpty else { return [] }
            let size = lower.map { regions[$0].size }.sorted()[split / 2]
            return sorted[split...].filter {
                let r = regions[$0]
                return r.size > size * 1.14 && (r.stroke ?? 0) > strokes[strokes.count / 2] * 1.18
            }
        }

        static func styles(_ regions: [Region], scale: CGFloat, headers: Set<Int>) -> [Style] {
            guard !regions.isEmpty else { return [] }
            let heights = regions.flatMap { Array(repeating: $0.visualSize, count: $0.masks.count) }.sorted()
            let body = heights[(heights.count - 1) / 2]
            var styles: [Int: Style] = [:]
            var prominent = Set<Int>()
            // A shared left edge and similar line heights are more stable than
            // OCR text advances (short words and ellipses are particularly noisy).
            for i in regions.indices.sorted(by: { regions[$0].left < regions[$1].left }) where styles[i] == nil {
                let r = regions[i]
                let column = regions.indices.filter { j in
                    let other = regions[j]
                    guard styles[j] == nil, abs(other.left - r.left) <= max(4 * scale, r.height * 0.23)
                    else { return false }
                    let sameSurface = other.background.distance(r.background) < 12
                    let distinctInk = other.foregrounds[0].distance(r.foregrounds[0]) > 40
                    let reliableInk = (r.stroke != nil && other.stroke != nil) || (!r.uneven && !other.uneven)
                    if sameSurface && reliableInk && distinctInk { return false }
                    if !r.uneven && !other.uneven && other.background.distance(r.background) > 100
                        && abs(r.size - other.size) > scale { return false }
                    return other.block.source.listPrefix.isEmpty == r.block.source.listPrefix.isEmpty
                }
                let comparable = column.filter { regions[$0].lightInk == r.lightInk }
                prominent.formUnion(headings(in: comparable, regions: regions, scale: scale))
                let isHeading = prominent.contains(i)
                let group = column.filter { j in
                    let other = regions[j]
                    let similar = max(r.visualSize, other.visualSize) <= 1.32 * min(r.visualSize, other.visualSize)
                    let uniform = max(r.height, other.height) <= 1.36 * min(r.height, other.height)
                        && max(r.size, other.size) <= 1.25 * min(r.size, other.size)
                    return (similar || uniform) && prominent.contains(j) == isHeading
                }
                let median = (group.count - 1) / 2
                let size = group.map {
                    let region = regions[$0]
                    return isHeading ? max(region.size, region.visualSize.rounded(.down)) : region.size
                }.sorted()[group.count / 2]
                let left = group.map { regions[$0].left }.sorted()[median]
                let button = group.allSatisfy { regions[$0].button } && !regions.contains { other in
                    !other.button && abs(other.left - r.left) < 4 * scale
                        && abs(other.height - r.height) < r.height * 0.3
                }
                let repeatedBadge = group.count(where: { regions[$0].badge != nil }) >= 2
                let heading = isHeading || (group.map { regions[$0].visualSize }.sorted()[median] > body * 1.3
                    && size > body * 1.14)
                for j in group {
                    let centered = button || (repeatedBadge && regions[j].badge != nil)
                    let compact = (regions[j].badge?.height ?? .infinity) < size * 1.85
                    styles[j] = Style(group: i, size: max(9 * scale, size),
                                      bold: (button && !compact) || (heading && regions[j].masks.count == 1)
                                        || headers.contains(regions[j].index),
                                      left: left, button: centered)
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
            var result = regions.indices.map { styles[$0]! }
            applyWeights(regions, styles: &result, scale: scale)
            alignCenteredLabels(regions, styles: &result, scale: scale)
            alignRows(regions, styles: &result, scale: scale)
            return result
        }

        // The size group can contain both senders and subjects. Split only
        // on a clear stroke gap, then classify each run by its median. Light
        // ink has different antialiasing, especially at one pixel per point.
        private static func applyWeights(_ regions: [Region], styles: inout [Style], scale: CGFloat) {
            let samples = regions.indices.compactMap { i -> (index: Int, width: CGFloat)? in
                // Below the layout minimum a single pixel can dominate the measurement.
                guard regions[i].size >= 9 * scale, let width = regions[i].stroke,
                      regions[i].block.source.body.count > 2 else { return nil }
                return (i, width)
            }.sorted { $0.width < $1.width }
            var grouped = Set<Int>()
            for (i, _) in samples where !styles[i].bold && !grouped.contains(i) {
                let r = regions[i]
                let paragraph = r.masks.count > 1
                let peers = samples.filter { j, _ in
                    let other = regions[j]
                    return other.lightInk == r.lightInk && abs(other.size - r.size) <= r.size * 0.22
                }
                // Four other measurements are needed for a normal-weight reference.
                guard peers.count >= 5 else { continue }
                let regular = peers[(peers.count - 2) / 3].width
                let family = peers.filter { j, _ in
                    let other = regions[j]
                    return styles[i].group == styles[j].group && !styles[j].bold && !grouped.contains(j)
                        && (other.masks.count > 1) == paragraph && other.background.distance(r.background) < 12
                        && other.foregrounds[0].distance(r.foregrounds[0]) < 16
                }
                var start = 0
                for end in family.indices {
                    if end + 1 < family.count {
                        let a = family[end].width, b = family[end + 1].width
                        if b < a * 1.18 || b - a < 0.4 * scale { continue }
                    }
                    let width = family[(start + end) / 2].width
                    let bold = width > regular * (paragraph ? 1.35 : 1.18)
                        && width - regular > (paragraph ? 0.55 : 0.32) * scale
                    for (j, _) in family[start...end] {
                        grouped.insert(j)
                        styles[j].bold = bold
                    }
                    start = end + 1
                }
            }
        }

        // A banner title and subtitle may be separate blocks. Parse list
        // markers once per label, then compare only nearby horizontal centers.
        private static func alignCenteredLabels(_ regions: [Region], styles: inout [Style], scale: CGFloat) {
            let labels = regions.indices.filter {
                regions[$0].masks.count == 1 && regions[$0].block.source.listPrefix.isEmpty
            }.sorted { regions[$0].original.midX < regions[$1].original.midX }
            let maxOffset = max(2 * scale, (labels.map { regions[$0].height }.max() ?? 0) * 0.14)
            for (offset, i) in labels.enumerated() {
                let a = regions[i]
                for j in labels.dropFirst(offset + 1) {
                    let b = regions[j]
                    let dx = b.original.midX - a.original.midX
                    if dx > maxOffset { break }
                    let height = max(a.height, b.height)
                    let dy = abs(a.original.midY - b.original.midY)
                    guard dx <= max(2 * scale, height * 0.14),
                          dy > height * 0.7, dy < height * 4,
                          abs(a.left - b.left) > height * 0.4 else { continue }
                    styles[i].centered = true
                    styles[j].centered = true
                }
            }
        }

        // Repeated headings above aligned paragraphs provide stronger
        // evidence than one short label's noisy stroke measurement.
        private func headsParagraph(in regions: [Region], size: CGFloat, scale: CGFloat) -> Bool {
            guard let stroke else { return false }
            return regions.contains { body in
                let gap = body.original.minY - original.maxY
                guard body.masks.count > 1, gap >= -scale, gap < height,
                      abs(left - body.left) < 4 * scale, lightInk == body.lightInk,
                      let regular = body.stroke else { return false }
                return size > body.visualSize * 1.14 && stroke > regular * 1.1
            }
        }

        private static func alignRows(_ regions: [Region], styles: inout [Style], scale: CGFloat) {
            // Keep the column grouping before assigning a common row baseline.
            // A weak sample in one row can use the same title in another row.
            let columns = styles.map(\.group)
            let headingColumns = Set(regions.indices.compactMap { i -> Int? in
                guard regions[i].masks.count == 1, !styles[i].button,
                      regions[i].headsParagraph(in: regions, size: styles[i].size, scale: scale) else { return nil }
                return columns[i]
            })
            var visited = Set<Int>()
            for i in regions.indices where !visited.contains(i) {
                let first = regions[i]
                guard first.masks.count == 1, !first.button, first.block.source.listPrefix.isEmpty else { continue }
                let row = regions.indices.filter { j in
                    let other = regions[j]
                    return other.masks.count == 1 && !other.button && !visited.contains(j)
                        && other.block.source.listPrefix.isEmpty
                        && abs(other.original.midY - first.original.midY) < first.height * 0.38
                        && abs(other.size - first.size) <= max(2 * scale, first.size * 0.22)
                        && other.background.distance(first.background) <= 10
                }.sorted { regions[$0].left < regions[$1].left }
                guard row.count >= 3 else { continue }
                var group = [i]
                for j in row where regions[j].left > first.left {
                    let gap = regions[j].left - regions[group.last!].original.maxX
                    guard gap >= 0, gap < 3 * first.height else { break }
                    group.append(j)
                }
                if group.count < 3 {
                    // Repeated card headings can be far apart but have a
                    // common column pitch and matching text colour.
                    let gaps = zip(row, row.dropFirst()).map { regions[$1].left - regions[$0].left }
                    guard gaps.max()! - gaps.min()! < first.height,
                          row.allSatisfy({ regions[$0].foregrounds[0].distance(first.foregrounds[0]) <= 15 }) else { continue }
                    group = row
                }
                let mid = group.map { regions[$0].original.midY }.sorted()[group.count / 2]
                let size = group.map { regions[$0].size }.sorted()[group.count / 2]
                let bold = group.count(where: { styles[$0].bold }) * 2 > group.count
                    || group.count(where: { headingColumns.contains(columns[$0]) }) * 2 > group.count
                for j in group {
                    visited.insert(j)
                    styles[j] = Style(group: i, size: max(9 * scale, size), bold: bold,
                                      left: regions[j].left, button: false, baseline: floor(mid + size * 0.32))
                }
            }
        }
    }
}
