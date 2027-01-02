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
    public struct Result: Sendable {
        public let text: String
        public let keptOriginalLines: Bool
        /// UTF-16 ranges in reading order, excluding separators and inferred indentation.
        public let spans: [(source: Int, range: NSRange)]
    }

    public static func compose(_ sourceLines: [TranslationTextLine]) -> String {
        tidy(sourceLines).text
    }

    public static func tidy(_ sourceLines: [TranslationTextLine], keepLineBreaks: Bool = false) -> Result {
        let lines = sourceLines.enumerated().compactMap { Line(source: $0, line: $1) }
        let heights = lines.map(\.frame.height).filter { $0 > 0 }.sorted()
        let height = heights.isEmpty ? 0 : heights[heights.count / 2]
        let code = isCode(lines, height: height)
        let sorted = height > 0 ? readingOrder(lines: lines, medianHeight: height) : lines
        let columns = zip(sorted, sorted.dropFirst()).contains { $1.frame.midY < $0.frame.midY - height * 0.5 }
        let preserve = keepLineBreaks || height == 0 || code
            || (!columns && looksLikeMenu(lines)) || lines.allSatisfy(\.list)
        let left = code ? lines.map(\.frame.minX).min() ?? 0 : 0
        let advance = code ? medianAdvance(lines) : 0
        var result = ""
        var spans: [(Int, NSRange)] = []
        spans.reserveCapacity(lines.count)
        var offset = 0
        for (index, line) in sorted.enumerated() {
            if index > 0 {
                let previous = sorted[index - 1]
                let separator: String
                if keepLineBreaks || height == 0 {
                    separator = "\n"
                } else if startsNewParagraph(after: previous, before: line, medianHeight: height) {
                    separator = "\n\n"
                } else if preserve || previous.structured || line.structured {
                    separator = "\n"
                } else if previous.softBreak {
                    separator = ""
                } else if previous.text.last == "-", line.text.first?.isLowercase == true {
                    if isSplitWord(previous.text, line.text) {
                        result.removeLast()
                        spans[spans.count - 1].1.length -= 1
                        offset -= 1
                    }
                    separator = ""
                } else {
                    separator = naturalJoiner(between: previous.text, and: line.text)
                }
                result += separator
                offset += separator.utf16.count
            }
            if advance > 0, line.text.first?.isWhitespace != true {
                let spaces = Int(min(120, ((line.frame.minX - left) / advance).rounded()))
                result += String(repeating: " ", count: spaces)
                offset += spaces
            }
            let length = line.text.utf16.count
            spans.append((line.source, NSRange(location: offset, length: length)))
            result += line.text
            offset += length
        }
        return Result(text: result, keptOriginalLines: preserve, spans: spans)
    }

    private static func isCode(_ lines: [Line], height: CGFloat) -> Bool {
        if lines.filter(\.code).count * 2 > lines.count { return true }
        guard lines.count >= 3, height > 0, let left = lines.map(\.frame.minX).min(),
              lines.contains(where: { $0.frame.minX - left >= height }) else { return false }
        return lines.filter { $0.symbols >= 2 }.count * 2 > lines.count
    }

    private static func medianAdvance(_ lines: [Line]) -> CGFloat {
        let widths = lines.filter { $0.frame.width > 0 }.map { $0.frame.width / CGFloat($0.text.count) }.sorted()
        return widths.isEmpty ? 0 : widths[widths.count / 2]
    }

    private static func looksLikeMenu(_ lines: [Line]) -> Bool {
        guard lines.count > 1 else { return false }
        let labels = lines.filter { line in
            guard line.text.utf8.count <= 32, let last = line.text.last,
                  !".。?!！？:：,，-".contains(last), !line.softBreak else { return false }
            return line.text.count <= (isCJK(last) ? 6 : 18)
        }
        guard labels.count * 2 > lines.count else { return false }
        // Many similarly long lines followed by a shorter one suggest wrapped prose.
        let width = lines.map(\.frame.width).max() ?? 0
        let full = lines.dropLast().filter { $0.frame.width >= width * 0.85 && $0.text.count >= 8 }
        return full.count < lines.count - 1 || (lines.last?.frame.width ?? 0) >= width * 0.85
    }

    /// Only remove a visible hyphen for a recognizable word ending. Ordinary
    /// lowercase continuations can be compounds, so keep their spelling intact.
    private static func isSplitWord(_ left: String, _ right: String) -> Bool {
        let suffix = right.prefix(while: \.isLetter)
        switch suffix {
        case "tion", "tions", "sion", "sions", "ment", "ments", "ness", "ity", "ities", "ing", "ly":
            return left.dropLast().suffix(3).allSatisfy(\.isLetter)
        default:
            return false
        }
    }

    private static func readingOrder(
        lines: [Line],
        medianHeight: CGFloat
    ) -> [Line] {
        let rowOrderedFallback = lines.sorted {
            if abs($0.frame.midY - $1.frame.midY) <= medianHeight * 0.5 {
                return $0.frame.minX < $1.frame.minX
            }
            return $0.frame.minY < $1.frame.minY
        }
        guard lines.count >= 4 else { return rowOrderedFallback }

        let xTolerance = medianHeight * 3
        var columns: [Column] = []
        for line in lines.sorted(by: {
            $0.frame.minX == $1.frame.minX
                ? $0.frame.minY < $1.frame.minY
                : $0.frame.minX < $1.frame.minX
        }) {
            // Sorted by x, so only the rightmost column can be closest.
            if let nearest = columns.indices.last,
               abs(columns[nearest].anchorX - line.frame.minX) <= xTolerance {
                columns[nearest].append(line)
            } else {
                columns.append(Column(line: line))
            }
        }

        let strongColumns = columns.filter { $0.lines.count >= 2 }
        guard strongColumns.count >= 2,
              strongColumns.reduce(0, { $0 + $1.lines.count }) == lines.count,
              hasVerticallyOverlappingColumns(strongColumns, tolerance: medianHeight) else {
            return rowOrderedFallback
        }

        return strongColumns.sorted { $0.anchorX < $1.anchorX }.flatMap { column in
            column.lines.sorted {
                $0.frame.minY == $1.frame.minY
                    ? $0.frame.minX < $1.frame.minX
                    : $0.frame.minY < $1.frame.minY
            }
        }
    }

    private static func hasVerticallyOverlappingColumns(
        _ columns: [Column],
        tolerance: CGFloat
    ) -> Bool {
        for leftIndex in columns.indices {
            for rightIndex in columns.indices where rightIndex > leftIndex {
                let leftRange = columns[leftIndex].verticalRange
                let rightRange = columns[rightIndex].verticalRange
                if min(leftRange.upperBound, rightRange.upperBound)
                    - max(leftRange.lowerBound, rightRange.lowerBound) >= -tolerance {
                    return true
                }
            }
        }
        return false
    }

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

        if previous.frame.height > current.frame.height * 1.35 { return true }
        let verticalGap = current.frame.minY - previous.frame.maxY
        return verticalGap > medianHeight * 0.65
    }

    private static func naturalJoiner(between left: String, and right: String) -> String {
        guard let last = left.last, let first = right.first else { return "" }
        return isCJK(last) && isCJK(first) ? "" : " "
    }

    private static func isCJK(_ character: Character) -> Bool {
        guard !character.isASCII else { return false }
        let punctuation = "，。！？、；：（）【】《》“”‘’」』〉》"
        if punctuation.contains(character) { return true }

        return character.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x3040...0x30FF, 0x20000...0x323AF:
                return true
            default:
                return false
            }
        }
    }

    private struct Line {
        let source: Int
        let text: String
        let frame: CGRect
        let softBreak: Bool
        let list: Bool
        let code: Bool
        let symbols: Int
        var structured: Bool { code || list }

        init?(source: Int, line: TranslationTextLine) {
            var value = line.text
            while value.first?.isNewline == true { value.removeFirst() }
            while value.last?.isWhitespace == true { value.removeLast() }
            softBreak = value.last == "\u{ad}"
            if value.utf8.contains(0xC2) { value = value.replacingOccurrences(of: "\u{ad}", with: "") }
            guard !value.isEmpty else { return nil }
            self.source = source
            text = value
            frame = line.frame
            let trimmed = value.drop(while: \.isWhitespace)
            let number = trimmed.prefix(while: \.isNumber)
            list = ["•", "- ", "* ", "– ", "— ", "▪", "◦"].contains(where: trimmed.hasPrefix)
                || (!number.isEmpty && trimmed.dropFirst(number.count).first.map { ".)、".contains($0) } == true)
            symbols = value.utf8.reduce(0) { $0 + ("();<=>[]{}|".utf8.contains($1) ? 1 : 0) }
            code = value.hasPrefix("\t") || value.hasPrefix("    ")
                || ["let ", "var ", "func ", "class ", "struct ", "enum ", "guard ", "return ",
                    "print(", "{", "}", "//", "$ ", "% ", ">>> ", "#!/"].contains(where: trimmed.hasPrefix)
                || trimmed.hasSuffix(";") || trimmed.hasSuffix("{") || (symbols > 0 && trimmed.contains(" = "))
                || (trimmed.hasSuffix(")") && trimmed.contains("(") && !trimmed.contains(" "))
        }
    }

    private struct Column {
        private(set) var anchorX: CGFloat
        private(set) var lines: [Line]

        init(line: Line) {
            anchorX = line.frame.minX
            lines = [line]
        }

        mutating func append(_ line: Line) {
            lines.append(line)
            anchorX += (line.frame.minX - anchorX) / CGFloat(lines.count)
        }

        var verticalRange: ClosedRange<CGFloat> {
            let minimum = lines.map(\.frame.minY).min() ?? 0
            let maximum = lines.map(\.frame.maxY).max() ?? 0
            return minimum...maximum
        }
    }
}
