import CoreText
import Foundation

extension InPlaceLayout {
    struct Typesetting {
        let area: Area
        let size: CGFloat
        let drawable: Bool
        let frame: CGRect
        let lines: [Line]
        let truncated: Bool

        static func attributed(_ text: String, _ size: CGFloat, _ bold: Bool) -> NSAttributedString {
            let base = CTFontCreateUIFontForLanguage(.system, size, nil)!
            let font: CTFont
            if bold {
                let weight = [kCTFontTraitsAttribute: [kCTFontWeightTrait: 0.3]] as CFDictionary
                font = CTFontCreateCopyWithAttributes(base, size, nil, CTFontDescriptorCreateWithAttributes(weight))
            } else {
                font = base
            }
            return NSAttributedString(string: text, attributes: [
                .init(kCTFontAttributeName as String): font,
                .init(kCTForegroundColorFromContextAttributeName as String): true
            ])
        }

        static func inkFraction(_ text: String) -> CGFloat {
            let line = CTLineCreateWithAttributedString(attributed(text, 32, false))
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            return min(1, max(0.65, ink.height / 32))
        }

        // OCR line boxes include varying amounts of padding. Correct the height
        // estimate with the source glyph advances, especially for short labels.
        static func estimate(_ text: String, masks: [CGRect], height: CGFloat) -> CGFloat {
            let line = CTLineCreateWithAttributedString(attributed(text, height, false))
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            let measured = masks.reduce(0) { $0 + $1.width }
            return (height * min(1.08, max(0.66, measured / max(1, width)))).rounded()
        }

        static func fit(_ text: String, area: Area, size: CGFloat, minimum: CGFloat, bold: Bool) -> Self {
            let value = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            func attempt(_ size: CGFloat, _ available: CGRect, ellipsis: Bool = false) -> Self? {
                // Path bounds exclude rasterization fringes. Reserve them on
                // all sides during layout instead of clipping the drawn line.
                var region = available.insetBy(dx: 1 + area.padding, dy: 1)
                // Reserve a hanging indent when the original prefix cannot
                // be separated. Break only the translated body, so a marker
                // never ends up on a line of its own.
                let marker = area.redrawMarker.isEmpty ? "" : area.redrawMarker + " "
                var indent: CGFloat = 0
                if !marker.isEmpty {
                    let line = CTLineCreateWithAttributedString(attributed(marker, size, bold))
                    indent = ceil(CTLineGetTypographicBounds(line, nil, nil, nil))
                    region.origin.x += indent
                    region.size.width -= indent
                }
                guard region.width > 0, region.height > 0 else { return nil }
                let string = attributed(value, size, bold)
                let typesetter = CTTypesetterCreateWithAttributedString(string)
                let source = value as NSString
                let compact = ceil(size * 1.06)
                // Keep short controls on one line while a smaller size can
                // still fit. Only use a second line before truncating.
                let limit = area.control && !ellipsis ? 1 : area.maxLines
                let capacity = min(limit, max(1, Int(1 + max(0, region.height - size) / compact)))
                var glyphs: [(String, CGRect)] = []
                var start = 0
                var truncated = false
                func bounds(_ part: String) -> CGRect {
                    let line = CTLineCreateWithAttributedString(attributed(part, size, bold))
                    return CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                }
                while start < string.length && glyphs.count < capacity {
                    let count = CTTypesetterSuggestLineBreak(typesetter, start, region.width)
                    var part = source.substring(with: NSRange(location: start, length: count))
                        .trimmingCharacters(in: .whitespaces)
                    var ink = bounds(part)
                    if count <= 0 || ink.width > region.width || ink.height > region.height
                        || (glyphs.count + 1 == capacity && start + count < string.length) {
                        guard ellipsis else { return nil }
                        truncated = true
                        let prefix = CTTypesetterSuggestClusterBreak(typesetter, start, max(0, region.width - size))
                        part = source.substring(with: NSRange(location: start, length: prefix))
                            .trimmingCharacters(in: .whitespaces)
                        while !part.isEmpty && bounds(part + "…").width > region.width { part.removeLast() }
                        guard !part.isEmpty || !glyphs.isEmpty else { return nil }
                        part += "…"
                        ink = bounds(part)
                        guard ink.height <= region.height, ink.width <= region.width else { return nil }
                    }
                    if glyphs.isEmpty && !marker.isEmpty {
                        part = marker + part
                        ink = bounds(part)
                        guard ink.width <= region.width + indent, ink.height <= region.height else { return nil }
                    }
                    if !ink.isNull { glyphs.append((part, ink)) }
                    if truncated { break }
                    start += count
                }
                guard let top = glyphs.map({ $0.1.maxY }).max(),
                      let bottom = glyphs.map({ $0.1.minY }).min() else { return nil }
                let span = CGFloat(glyphs.count - 1)
                let preferred = area.pitch ?? ceil(size * 1.22)
                let room = region.height - (top - bottom)
                let pitch = span == 0 ? 0 : min(room / span, max(top - bottom + 1, preferred))
                guard room >= 0, span == 0 || pitch >= top - bottom + 1 else { return nil }
                let center = area.firstCenter - (area.control ? span * pitch / 2 : 0)
                let first = area.baseline ?? (center + (top + bottom) / 2)
                let baseline = max(region.minY + top, min(first, region.maxY + bottom - span * pitch))
                var frame = area.original
                var lines: [Line] = []
                for (i, pair) in glyphs.enumerated() {
                    let (line, ink) = pair
                    let x: CGFloat
                    switch area.alignment {
                    case .left: x = region.minX - ink.minX - (i == 0 ? indent : 0)
                    case .center: x = region.midX - ink.midX
                    case .right: x = region.maxX - ink.maxX
                    }
                    let y = baseline + pitch * CGFloat(i)
                    let rect = CGRect(x: x + ink.minX, y: y - ink.maxY, width: ink.width, height: ink.height)
                    let footprint = rect.insetBy(dx: -1 - area.padding, dy: -1 - area.padding)
                        .integral.intersection(available)
                    frame = frame.union(footprint)
                    lines.append(Line(text: line, baseline: CGPoint(x: x, y: y), ink: footprint))
                }
                return Self(area: area, size: size, drawable: true, frame: frame, lines: lines, truncated: truncated)
            }
            if let fit = attempt(size, area.original) {
                if let pitch = area.pitch, fit.lines.count > 1,
                   fit.lines[1].baseline.y - fit.lines[0].baseline.y < pitch {
                    if let spaced = attempt(size, area.vertical) { return spaced }
                }
                return fit
            }
            if area.vertical != area.original, let fit = attempt(size, area.vertical) { return fit }
            var candidate = size
            while candidate > minimum {
                if let fit = attempt(candidate, area.expanded) { return fit }
                candidate -= max(0.5, size * 0.04)
            }
            return attempt(minimum, area.expanded, ellipsis: true)
                ?? Self(area: area, size: minimum, drawable: false, frame: area.original, lines: [], truncated: false)
        }
    }
}
