import CoreText
import Foundation

/// Maps OCR line boxes to the UTF-16 offsets used by the text editor.
/// The fallback recognizer also supplies only line boxes. Fit glyph advances
/// to each box so both recognition paths have the same hit testing.
public struct OCRSelection {
    private struct Line {
        let box: CGRect
        let range: NSRange
        let layout: CTLine
        let scale: CGFloat

        func x(_ offset: Int) -> CGFloat {
            box.minX + CTLineGetOffsetForStringIndex(layout, offset - range.location, nil) * scale
        }
    }

    private let text: NSString
    private let lines: [Line]

    public init(text: String, spans: [(region: TextRegion, range: NSRange)]) {
        let source = text as NSString
        self.text = source
        let font = CTFontCreateUIFontForLanguage(.system, 16, nil)!
        lines = spans.compactMap { region, range in
            let box = region.boundingBox
            guard !region.isQRCode, !box.isEmpty, range.length > 0, NSMaxRange(range) <= source.length else { return nil }
            let string = NSAttributedString(string: source.substring(with: range), attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
            let layout = CTLineCreateWithAttributedString(string)
            let width = CTLineGetTypographicBounds(layout, nil, nil, nil)
            guard width > 0 else { return nil }
            return Line(box: box, range: range, layout: layout, scale: box.width / width)
        }
    }

    public func range(from start: CGPoint, to end: CGPoint) -> NSRange? {
        guard let first = lines.first(where: { $0.box.contains(start) }),
              let last = lines.min(by: { distance(end, $0.box) < distance(end, $1.box) }) else { return nil }
        return NSUnionRange(token(at: start, in: first), token(at: end, in: last))
    }

    public func rects(for range: NSRange) -> [CGRect] {
        lines.compactMap { line in
            let overlap = NSIntersectionRange(range, line.range)
            guard overlap.length > 0 else { return nil }
            let a = line.x(overlap.location)
            let b = line.x(NSMaxRange(overlap))
            return CGRect(x: min(a, b), y: line.box.minY, width: abs(b - a), height: line.box.height)
        }
    }

    private func distance(_ point: CGPoint, _ box: CGRect) -> CGFloat {
        let dx = max(0, box.minX - point.x, point.x - box.maxX)
        let dy = max(0, box.minY - point.y, point.y - box.maxY)
        return dx * dx + dy * dy
    }

    private func token(at point: CGPoint, in line: Line) -> NSRange {
        let x = (point.x - line.box.minX) / line.scale
        let insertion = CTLineGetStringIndexForPosition(line.layout, CGPoint(x: x, y: 0))
        var index = line.range.location + max(0, insertion)
        if index > line.range.location && line.x(index) > point.x { index -= 1 }
        index = min(index, NSMaxRange(line.range) - 1)
        var range = text.rangeOfComposedCharacterSequence(at: index)
        // Expand Latin words across a removed line-end hyphen. Keep Han and
        // other grapheme clusters (including surrogate pairs) individually selectable.
        guard isWord(index) else { return range }
        while range.location > 0, isWord(range.location - 1) {
            range.location -= 1
            range.length += 1
        }
        while NSMaxRange(range) < text.length, isWord(NSMaxRange(range)) { range.length += 1 }
        return range
    }

    private func isWord(_ index: Int) -> Bool {
        switch text.character(at: index) {
        case 48...57, 65...90, 97...122, 95, 0xC0...0x24F: true
        default: false
        }
    }
}
