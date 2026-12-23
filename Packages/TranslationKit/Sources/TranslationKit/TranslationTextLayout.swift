import Foundation
import CoreGraphics

public struct TranslationTextLine: Sendable {
    public let text: String
    public let frame: CGRect

    public init(text: String, frame: CGRect) {
        self.text = text
        self.frame = frame
    }
}

/// Reconstructs readable source text from OCR regions without flattening
/// visually separate paragraphs, columns, lists, or code into one sentence.
public enum TranslationTextLayout {
    public static func compose(_ sourceLines: [TranslationTextLine]) -> String {
        guard !sourceLines.isEmpty else { return "" }

        var lines: [Line] = []
        lines.reserveCapacity(sourceLines.count)
        var hasNonEmptyFrame = false
        var totalUTF8 = 0

        for sourceLine in sourceLines {
            guard let cleaned = cleanSourceLineText(sourceLine.text) else { continue }
            if !sourceLine.frame.isEmpty {
                hasNonEmptyFrame = true
            }
            totalUTF8 &+= cleaned.utf8.count
            lines.append(Line(text: cleaned, frame: sourceLine.frame))
        }
        guard !lines.isEmpty else { return "" }

        guard hasNonEmptyFrame else {
            var out = ""
            out.reserveCapacity(totalUTF8 + lines.count)
            for idx in lines.indices {
                if idx > 0 { out.append("\n") }
                out.append(lines[idx].text)
            }
            return out
        }

        var heights: [CGFloat] = []
        heights.reserveCapacity(lines.count)
        for line in lines where line.frame.height > 0 {
            heights.append(line.frame.height)
        }
        heights.sort()
        let medianHeight = heights[heights.count / 2]

        // Only compute rowOrder fallback when multi-column readingOrder does not apply.
        let sorted = columnReadingOrder(lines: lines, medianHeight: medianHeight)
            ?? rowOrder(lines: lines, tolerance: medianHeight * 0.5)

        var output = ""
        output.reserveCapacity(totalUTF8 + sorted.count * 2)
        output.append(sorted[0].text)
        var previousStructured = isStructured(sorted[0].text)

        for index in 1..<sorted.count {
            let previous = sorted[index - 1]
            let line = sorted[index]
            let currentStructured = isStructured(line.text)
            if startsNewParagraph(after: previous, before: line, medianHeight: medianHeight) {
                output.append("\n\n")
                output.append(line.text)
                previousStructured = currentStructured
                continue
            }

            if previousStructured || currentStructured {
                output.append("\n")
            } else if needsNaturalSpace(between: previous.text, and: line.text) {
                output.append(" ")
            }
            output.append(line.text)
            previousStructured = currentStructured
        }

        return output
    }

    @inline(__always)
    private static func isNewlineByte(_ b: UInt8) -> Bool {
        b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    @inline(__always)
    private static func cleanSourceLineText(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let utf8 = raw.utf8
        var start = utf8.startIndex
        let end = utf8.endIndex

        // Trim leading newlines (matches trimmingCharacters(in: .newlines)).
        while start < end {
            let b = utf8[start]
            if isNewlineByte(b) {
                start = utf8.index(after: start)
            } else if b < 0x80 {
                break
            } else {
                let scalar = raw.unicodeScalars[start]
                let v = scalar.value
                if v == 0x0085 || v == 0x2028 || v == 0x2029 {
                    start = raw.unicodeScalars.index(after: start)
                } else {
                    break
                }
            }
        }

        // Trim trailing whitespace and newlines (matches trimmingCharacters(in: .newlines) + while last?.isWhitespace).
        var trimEnd = end
        while trimEnd > start {
            let prev = utf8.index(before: trimEnd)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 || isNewlineByte(b) {
                trimEnd = prev
            } else if b < 0x80 {
                break
            } else {
                let scalarIdx = raw.unicodeScalars.index(before: trimEnd)
                if raw.unicodeScalars[scalarIdx].properties.isWhitespace {
                    trimEnd = scalarIdx
                } else {
                    break
                }
            }
        }

        guard start < trimEnd else { return nil }

        // Ensure remaining slice is not purely horizontal whitespace.
        var scan = start
        var hasNonWhitespace = false
        while scan < trimEnd {
            let b = utf8[scan]
            if b == 0x20 || b == 0x09 {
                scan = utf8.index(after: scan)
            } else if b < 0x80 {
                hasNonWhitespace = true
                break
            } else {
                if !raw.unicodeScalars[scan].properties.isWhitespace {
                    hasNonWhitespace = true
                    break
                }
                scan = raw.unicodeScalars.index(after: scan)
            }
        }
        guard hasNonWhitespace else { return nil }

        if start == raw.startIndex && trimEnd == raw.endIndex {
            return raw
        }
        return String(raw[start..<trimEnd])
    }

    /// Strict-weak-ordering row sort: sorts by `minY`, clusters lines within
    /// `tolerance` of the row's `midY` anchor, and sorts each row by `minX`.
    private static func rowOrder(lines: [Line], tolerance: CGFloat) -> [Line] {
        let count = lines.count
        guard count > 1 else { return lines }

        struct SortEntry {
            let minY: CGFloat
            let midY: CGFloat
            let minX: CGFloat
            let index: Int
        }

        var entries: [SortEntry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            let f = lines[i].frame
            entries.append(SortEntry(minY: f.minY, midY: f.midY, minX: f.minX, index: i))
        }

        entries.sort {
            if $0.minY != $1.minY { return $0.minY < $1.minY }
            return $0.minX < $1.minX
        }

        var rowStart = 0
        while rowStart < count {
            let anchorMidY = entries[rowStart].midY
            var rowEnd = rowStart + 1
            while rowEnd < count && abs(entries[rowEnd].midY - anchorMidY) <= tolerance {
                rowEnd &+= 1
            }
            if rowEnd - rowStart > 1 {
                entries[rowStart..<rowEnd].sort { $0.minX < $1.minX }
            }
            rowStart = rowEnd
        }

        var ordered: [Line] = []
        ordered.reserveCapacity(count)
        for i in 0..<count {
            ordered.append(lines[entries[i].index])
        }
        return ordered
    }

    /// Returns column-ordered lines when a multi-column layout is detected, or `nil`
    /// so `compose` can fall back to `rowOrder`.
    private static func columnReadingOrder(
        lines: [Line],
        medianHeight: CGFloat
    ) -> [Line]? {
        let count = lines.count
        guard count >= 4 else { return nil }

        struct XEntry {
            let minX: CGFloat
            let minY: CGFloat
            let index: Int
        }
        var byX: [XEntry] = []
        byX.reserveCapacity(count)
        for i in 0..<count {
            let f = lines[i].frame
            byX.append(XEntry(minX: f.minX, minY: f.minY, index: i))
        }
        byX.sort {
            $0.minX == $1.minX ? $0.minY < $1.minY : $0.minX < $1.minX
        }

        let xTolerance = max(48, medianHeight * 3)
        var columns: [Column] = []
        columns.reserveCapacity(min(count, 16))

        // Because `byX` is sorted by ascending `minX` and each column's `anchorX` is the
        // running mean of its lines' `minX` (always <= current `minX`), `columns` stays
        // strictly ordered by `anchorX` and the nearest column is mathematically guaranteed
        // to be `columns.last` in O(1) time.
        for entry in byX {
            let line = lines[entry.index]
            if let lastIdx = columns.indices.last,
               entry.minX - columns[lastIdx].anchorX <= xTolerance {
                columns[lastIdx].append(line)
            } else {
                columns.append(Column(line: line))
            }
        }

        // Every column must have >= 2 lines (original: strongColumns.reduce(0) == lines.count)
        guard columns.count >= 2 else { return nil }
        for column in columns {
            if column.lines.count < 2 {
                return nil
            }
        }
        guard hasVerticallyOverlappingColumns(columns, tolerance: medianHeight) else {
            return nil
        }

        // `columns` is already sorted by ascending `anchorX` by construction.
        var result: [Line] = []
        result.reserveCapacity(count)
        for var column in columns {
            column.lines.sort {
                $0.frame.minY == $1.frame.minY
                    ? $0.frame.minX < $1.frame.minX
                    : $0.frame.minY < $1.frame.minY
            }
            result.append(contentsOf: column.lines)
        }
        return result
    }

    /// O(C log C) sweep-line check for whether any two columns overlap vertically within `tolerance`.
    private static func hasVerticallyOverlappingColumns(
        _ columns: [Column],
        tolerance: CGFloat
    ) -> Bool {
        guard columns.count >= 2 else { return false }
        var ranges: [(minY: CGFloat, maxY: CGFloat)] = []
        ranges.reserveCapacity(columns.count)
        for col in columns {
            ranges.append((col.minY, col.maxY))
        }
        ranges.sort { $0.minY < $1.minY }

        var maxUpper = ranges[0].maxY
        for i in 1..<ranges.count {
            if ranges[i].minY <= maxUpper + tolerance {
                return true
            }
            if ranges[i].maxY > maxUpper {
                maxUpper = ranges[i].maxY
            }
        }
        return false
    }

    @inline(__always)
    private static func startsNewParagraph(
        after previous: Line,
        before current: Line,
        medianHeight: CGFloat
    ) -> Bool {
        if current.frame.minY < previous.frame.minY - medianHeight * 0.5 {
            return true
        }
        let sameRow = abs(previous.frame.midY - current.frame.midY) <= medianHeight * 0.5
        if sameRow {
            let horizontalGap = current.frame.minX - previous.frame.maxX
            return horizontalGap > medianHeight * 3
        }

        let verticalGap = current.frame.minY - previous.frame.maxY
        return verticalGap > medianHeight * 0.65
    }

    @inline(__always)
    private static func needsNaturalSpace(between left: String, and right: String) -> Bool {
        guard let last = left.last, let first = right.first else { return false }
        return !(isCJK(last) && isCJK(first))
    }

    private static func isStructured(_ text: String) -> Bool {
        let utf8 = text.utf8
        let end = utf8.endIndex
        guard !utf8.isEmpty else { return false }

        // Check leading indentation directly on raw text bytes: "\t" or "    ".
        let rawFirst = utf8[utf8.startIndex]
        if rawFirst == 0x09 { return true }
        if rawFirst == 0x20 {
            var spCount = 0
            var idx = utf8.startIndex
            while idx < end && utf8[idx] == 0x20 {
                spCount &+= 1
                idx = utf8.index(after: idx)
                if spCount == 4 { return true }
            }
        }

        // Advance past leading horizontal whitespace.
        var cur = utf8.startIndex
        while cur < end {
            let b = utf8[cur]
            if b == 0x20 || b == 0x09 {
                cur = utf8.index(after: cur)
            } else if b < 0x80 {
                break
            } else {
                let v = text.unicodeScalars[cur].value
                if v == 0x00A0 || v == 0x1680 || (v >= 0x2000 && v <= 0x200A)
                    || v == 0x202F || v == 0x205F || v == 0x3000 {
                    cur = text.unicodeScalars.index(after: cur)
                } else {
                    break
                }
            }
        }
        guard cur < end else { return false }

        let b0 = utf8[cur]
        let slice = text[cur..<end]

        // First-byte dispatch covering listPrefixes, numberedLineRegex, and codePrefixes.
        switch b0 {
        case 0x2D, 0x2A: // "- ", "* "
            let next = utf8.index(after: cur)
            return next < end && utf8[next] == 0x20
        case 0x30...0x39: // ^\d+[.)、]\s*
            var digitCur = cur
            while digitCur < end && utf8[digitCur] >= 0x30 && utf8[digitCur] <= 0x39 {
                digitCur = utf8.index(after: digitCur)
            }
            guard digitCur < end else { return false }
            let sep = utf8[digitCur]
            if sep == 0x2E || sep == 0x29 { return true }
            if sep == 0xE3 {
                let i1 = utf8.index(after: digitCur)
                if i1 < end && utf8[i1] == 0x80 {
                    let i2 = utf8.index(after: i1)
                    if i2 < end && utf8[i2] == 0x81 { return true }
                }
            }
            return false
        case 0x7B, 0x7D: // "{", "}"
            return true
        case 0x2F: // "//"
            let next = utf8.index(after: cur)
            return next < end && utf8[next] == 0x2F
        case 0x6C: // "let "
            return slice.hasPrefix("let ")
        case 0x76: // "var "
            return slice.hasPrefix("var ")
        case 0x66: // "func ", "for "
            return slice.hasPrefix("func ") || slice.hasPrefix("for ")
        case 0x63: // "class "
            return slice.hasPrefix("class ")
        case 0x73: // "struct "
            return slice.hasPrefix("struct ")
        case 0x65: // "enum "
            return slice.hasPrefix("enum ")
        case 0x69: // "if "
            return slice.hasPrefix("if ")
        case 0x77: // "while "
            return slice.hasPrefix("while ")
        case 0x67: // "guard "
            return slice.hasPrefix("guard ")
        case 0x72: // "return "
            return slice.hasPrefix("return ")
        case 0x70: // "print("
            return slice.hasPrefix("print(")
        case 0xE2:
            // "• " (E2 80 A2 20), "– " (E2 80 93 20), "— " (E2 80 94 20)
            let i1 = utf8.index(after: cur)
            guard i1 < end, utf8[i1] == 0x80 else { return false }
            let i2 = utf8.index(after: i1)
            guard i2 < end else { return false }
            let b2 = utf8[i2]
            if b2 == 0xA2 || b2 == 0x93 || b2 == 0x94 {
                let i3 = utf8.index(after: i2)
                return i3 < end && utf8[i3] == 0x20
            }
            return false
        default:
            if b0 >= 0x80 {
                // Rare non-ASCII Unicode decimal digit followed by [.)、]
                let scalars = text.unicodeScalars
                var sc = cur
                var count = 0
                while sc < end && scalars[sc].properties.numericType == .decimal {
                    count &+= 1
                    sc = scalars.index(after: sc)
                }
                if count > 0 && sc < end {
                    let sepVal = scalars[sc].value
                    return sepVal == 0x2E || sepVal == 0x29 || sepVal == 0x3001
                }
            }
            return false
        }
    }

    @inline(__always)
    private static func isCJK(_ character: Character) -> Bool {
        var isFirst = true
        for scalar in character.unicodeScalars {
            let v = scalar.value
            if isFirst && character.unicodeScalars.count == 1 {
                switch v {
                case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x3040...0x30FF, 0xAC00...0xD7AF,
                     0xFF0C, 0x3002, 0xFF01, 0xFF1F, 0x3001, 0xFF1B, 0xFF1A,
                     0xFF08, 0xFF09, 0x3010, 0x3011, 0x300A, 0x300B,
                     0x201C, 0x201D, 0x2018, 0x2019, 0x300D, 0x300F, 0x3009:
                    return true
                default:
                    return false
                }
            }
            isFirst = false
            switch v {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x3040...0x30FF, 0xAC00...0xD7AF:
                continue
            default:
                return false
            }
        }
        return !isFirst
    }

    private struct Line {
        let text: String
        let frame: CGRect
    }

    private struct Column {
        private var sumX: CGFloat
        private(set) var anchorX: CGFloat
        private(set) var minY: CGFloat
        private(set) var maxY: CGFloat
        var lines: [Line]

        init(line: Line) {
            sumX = line.frame.minX
            anchorX = line.frame.minX
            minY = line.frame.minY
            maxY = line.frame.maxY
            lines = [line]
        }

        mutating func append(_ line: Line) {
            lines.append(line)
            sumX += line.frame.minX
            anchorX = sumX / CGFloat(lines.count)
            minY = min(minY, line.frame.minY)
            maxY = max(maxY, line.frame.maxY)
        }
    }
}
