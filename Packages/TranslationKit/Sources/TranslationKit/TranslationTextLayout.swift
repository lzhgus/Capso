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
    private static let numberedLineRegex = try! NSRegularExpression(pattern: #"^\d+[.)、]\s*"#, options: [])
    private static let listPrefixes = ["• ", "- ", "* ", "– ", "— "]
    private static let codePrefixes = [
        "let ", "var ", "func ", "class ", "struct ", "enum ", "if ",
        "for ", "while ", "guard ", "return ", "print(", "{", "}", "//",
    ]
    private static let cjkPunctuation = Set("，。！？、；：（）【】《》“”‘’」』〉》")

    public static func compose(_ sourceLines: [TranslationTextLine]) -> String {
        let lines = sourceLines.compactMap { sourceLine -> Line? in
            var text = sourceLine.text.trimmingCharacters(in: .newlines)
            while text.last?.isWhitespace == true {
                text.removeLast()
            }
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return Line(text: text, frame: sourceLine.frame)
        }
        guard !lines.isEmpty else { return "" }

        guard lines.contains(where: { !$0.frame.isEmpty }) else {
            return lines.map(\.text).joined(separator: "\n")
        }

        let heights = lines.map(\.frame.height).filter { $0 > 0 }.sorted()
        let medianHeight = heights[heights.count / 2]
        let rowOrdered = rowOrder(lines: lines, tolerance: medianHeight * 0.5)
        let sorted = readingOrder(
            lines: lines,
            rowOrderedFallback: rowOrdered,
            medianHeight: medianHeight
        )

        var paragraphs: [String] = []
        var current = sorted[0].text
        var previousStructured = isStructured(sorted[0].text)

        for index in sorted.indices.dropFirst() {
            let previous = sorted[index - 1]
            let line = sorted[index]
            let currentStructured = isStructured(line.text)
            if startsNewParagraph(after: previous, before: line, medianHeight: medianHeight) {
                paragraphs.append(current)
                current = line.text
                previousStructured = currentStructured
                continue
            }

            let separator = previousStructured || currentStructured
                ? "\n"
                : naturalJoiner(between: previous.text, and: line.text)
            current += separator + line.text
            previousStructured = currentStructured
        }

        paragraphs.append(current)
        return paragraphs.joined(separator: "\n\n")
    }

    /// Strict-weak-ordering row sort: sorts by `minY`, clusters lines within
    /// `tolerance` of the row's `midY` anchor, and sorts each row by `minX`.
    private static func rowOrder(lines: [Line], tolerance: CGFloat) -> [Line] {
        guard lines.count > 1 else { return lines }
        let byY = lines.sorted {
            if $0.frame.minY != $1.frame.minY {
                return $0.frame.minY < $1.frame.minY
            }
            return $0.frame.minX < $1.frame.minX
        }
        var ordered: [Line] = []
        ordered.reserveCapacity(byY.count)
        var rowStart = 0
        while rowStart < byY.count {
            let anchorMidY = byY[rowStart].frame.midY
            var rowEnd = rowStart + 1
            while rowEnd < byY.count && abs(byY[rowEnd].frame.midY - anchorMidY) <= tolerance {
                rowEnd += 1
            }
            if rowEnd - rowStart > 1 {
                ordered.append(contentsOf: byY[rowStart..<rowEnd].sorted { $0.frame.minX < $1.frame.minX })
            } else {
                ordered.append(byY[rowStart])
            }
            rowStart = rowEnd
        }
        return ordered
    }

    private static func readingOrder(
        lines: [Line],
        rowOrderedFallback: [Line],
        medianHeight: CGFloat
    ) -> [Line] {
        guard lines.count >= 4 else { return rowOrderedFallback }

        let xTolerance = max(48, medianHeight * 3)
        var columns: [Column] = []
        for line in lines.sorted(by: {
            $0.frame.minX == $1.frame.minX
                ? $0.frame.minY < $1.frame.minY
                : $0.frame.minX < $1.frame.minX
        }) {
            let nearest = columns.indices.min {
                abs(columns[$0].anchorX - line.frame.minX)
                    < abs(columns[$1].anchorX - line.frame.minX)
            }
            if let nearest,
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

        let verticalGap = current.frame.minY - previous.frame.maxY
        return verticalGap > medianHeight * 0.65
    }

    private static func naturalJoiner(between left: String, and right: String) -> String {
        guard let last = left.last, let first = right.first else { return "" }
        return isCJK(last) && isCJK(first) ? "" : " "
    }

    private static func isStructured(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if listPrefixes.contains(where: trimmed.hasPrefix) {
            return true
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if numberedLineRegex.firstMatch(in: trimmed, range: range) != nil {
            return true
        }

        return text.hasPrefix("\t")
            || text.hasPrefix("    ")
            || codePrefixes.contains(where: trimmed.hasPrefix)
    }

    private static func isCJK(_ character: Character) -> Bool {
        if cjkPunctuation.contains(character) { return true }

        return character.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x3040...0x30FF, 0xAC00...0xD7AF:
                return true
            default:
                return false
            }
        }
    }

    private struct Line {
        let text: String
        let frame: CGRect
    }

    private struct Column {
        private var sumX: CGFloat
        private(set) var anchorX: CGFloat
        private var minY: CGFloat
        private var maxY: CGFloat
        private(set) var lines: [Line]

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

        var verticalRange: ClosedRange<CGFloat> {
            minY...maxY
        }
    }
}
