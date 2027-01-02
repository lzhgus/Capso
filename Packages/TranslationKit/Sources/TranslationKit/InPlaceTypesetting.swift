import CoreText
import Foundation

extension InPlaceLayout {
    struct Typesetting {
        let size: CGFloat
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
            func attempt(_ size: CGFloat, _ region: CGRect, ellipsis: Bool = false) -> Self {
                let string = attributed(value, size, bold)
                let typesetter = CTTypesetterCreateWithAttributedString(string)
                let pitch = ceil(size * 1.22)
                let capacity = max(1, Int(1 + max(0, region.height - size) / pitch))
                var glyphs: [(String, CGRect)] = []
                var start = 0
                var truncated = false
                func bounds(_ part: String) -> CGRect {
                    let line = CTLineCreateWithAttributedString(attributed(part, size, bold))
                    return CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                }
                let source = value as NSString
                while start < string.length && glyphs.count < capacity {
                    let count = CTTypesetterSuggestLineBreak(typesetter, start, region.width)
                    var part = source.substring(with: NSRange(location: start, length: count))
                        .trimmingCharacters(in: .whitespaces)
                    var ink = bounds(part)
                    let overflow = count <= 0 || ink.width > region.width || ink.height > region.height
                    if overflow || (glyphs.count + 1 == capacity && start + count < string.length) {
                        truncated = true
                        guard ellipsis else { break }
                        let available = max(0, region.width - size)
                        let prefix = CTTypesetterSuggestClusterBreak(typesetter, start, available)
                        part = source.substring(with: NSRange(location: start, length: prefix))
                            .trimmingCharacters(in: .whitespaces)
                        while !part.isEmpty && bounds(part + "…").width > region.width { part.removeLast() }
                        part += "…"
                        ink = bounds(part)
                        if ink.height > region.height { part = "…"; ink = bounds(part) }
                    }
                    if !ink.isNull { glyphs.append((part, ink)) }
                    if truncated { break }
                    start += count
                }
                let extent = pitch * CGFloat(max(0, glyphs.count - 1))
                let center = region.minY + min(area.firstHeight, region.height - extent) / 2
                var frame = area.original
                var lines: [Line] = []
                for (i, pair) in glyphs.enumerated() {
                    let (line, ink) = pair
                    let x: CGFloat
                    switch area.alignment {
                    case .left: x = region.minX - ink.minX
                    case .center: x = region.midX - ink.midX
                    case .right: x = region.maxX - ink.maxX
                    }
                    let baseline = center + pitch * CGFloat(i) + ink.midY
                    let y = min(region.maxY + ink.minY, max(region.minY + ink.maxY, baseline))
                    let rect = CGRect(x: x + ink.minX, y: y - ink.maxY, width: ink.width, height: ink.height)
                    frame = frame.union(rect.integral.intersection(region))
                    lines.append(Line(text: line, baseline: CGPoint(x: x, y: y)))
                }
                return Self(size: size, frame: frame, lines: lines, truncated: truncated)
            }
            let original = attempt(size, area.original)
            if !original.truncated { return original }
            var candidate = size
            while candidate > minimum {
                let fit = attempt(candidate, area.expanded)
                if !fit.truncated { return fit }
                candidate -= max(0.5, size * 0.04)
            }
            return attempt(minimum, area.expanded, ellipsis: true)
        }
    }
}
