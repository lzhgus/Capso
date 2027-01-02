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
        let isCode: Bool
        /// UTF-16 ranges in reading order, excluding separators and inferred indentation.
        public let spans: [(source: Int, range: NSRange)]
    }

    public static func compose(_ sourceLines: [TranslationTextLine]) -> String {
        tidy(sourceLines).text
    }

    public static func tidy(_ sourceLines: [TranslationTextLine], keepLineBreaks: Bool = false) -> Result {
        analyze(sourceLines, keepLineBreaks: keepLineBreaks, overlay: false)
    }

    private static func analyze(
        _ sourceLines: [TranslationTextLine], keepLineBreaks: Bool, overlay: Bool
    ) -> Result {
        let lines = sourceLines.enumerated().compactMap { Line(source: $0, line: $1) }
        let heights = lines.map(\.frame.height).filter { $0 > 0 }.sorted()
        let height = heights.isEmpty ? 0 : heights[heights.count / 2]
        let code = isCode(lines, height: height)
        let rows = height > 0 ? physicalRows(lines, height: height) : []
        let tabular = !code && isTabular(rows, height: height)
            && !(overlay && hasWrappedColumns(rows))
        let rowOrder = rows.flatMap { $0 }
        let columns: [[Line]]
        if height == 0 {
            columns = [lines]
        } else if tabular || code {
            columns = [rowOrder]
        } else {
            columns = readingColumns(rowOrder, height: height)
        }
        let menu = !code && columns.count == 1 && rows.count > 1
            && !lines.contains(where: \.list) && looksLikeMenu(lines)
        let preserve = keepLineBreaks || height == 0 || code || tabular || menu || lines.allSatisfy(\.list)
        var output = Output()
        output.spans.reserveCapacity(lines.count)
        for column in columns {
            let layout = ColumnLayout(column, height: height, code: code)
            var inList = false
            for (index, line) in column.enumerated() {
                var indent = layout.indent(line)
                if index == 0 {
                    if !output.spans.isEmpty { output.append(keepLineBreaks ? "\n" : "\n\n") }
                } else {
                    let previous = column[index - 1]
                    let sameRow = abs(previous.frame.midY - line.frame.midY) <= height * 0.5
                    if height == 0 || (keepLineBreaks && !code && !menu && !tabular) {
                        output.append("\n")
                    } else if sameRow && (tabular || menu) {
                        output.append("\t")
                    } else if sameRow && code {
                        // Vision can split a single statement into multiple boxes.
                        indent = 0
                        if line.frame.minX > previous.frame.maxX { output.append(" ") }
                    } else if line.list && inList {
                        output.append("\n")
                    } else if layout.paragraphBreak(previous, line) {
                        inList = false
                        output.append("\n\n")
                    } else if preserve || line.list || previous.evidence == .syntax || line.evidence == .syntax
                                || layout.hasRoomForNextWord(previous, line) {
                        output.append("\n")
                    } else {
                        output.join(previous, line)
                    }
                }
                if line.list { inList = true }
                output.append(line, indent: indent)
            }
        }
        return Result(text: output.text, keptOriginalLines: preserve, isCode: code, spans: output.spans)
    }

    private struct Output {
        var text = ""
        var spans: [(source: Int, range: NSRange)] = []
        private var offset = 0

        mutating func append(_ value: String) {
            text += value
            offset += value.utf16.count
        }

        mutating func append(_ line: Line, indent: Int) {
            if indent > 0 { append(String(repeating: " ", count: indent)) }
            spans.append((line.source, NSRange(location: offset, length: line.text.utf16.count)))
            append(line.text)
        }

        mutating func join(_ previous: Line, _ line: Line) {
            if previous.softBreak { return }
            if previous.text.last == "-", line.text.first?.isLowercase == true {
                if isSplitWord(previous.text, line.text) {
                    text.removeLast()
                    spans[spans.count - 1].range.length -= 1
                    offset -= 1
                }
                return
            }
            append(naturalJoiner(between: previous.text, and: line.text))
        }
    }

    /// Estimate the normal baseline pitch from line centers. Glyph bounds
    /// vary with ascenders and descenders even within a single paragraph.
    private struct ColumnLayout {
        let height: CGFloat
        let pitch: CGFloat?
        let breakRatio: CGFloat
        let left: CGFloat
        let right: CGFloat
        let advance: CGFloat
        let indentStep: Int
        let hasBraces: Bool

        init(_ lines: [Line], height: CGFloat, code: Bool) {
            self.height = height
            left = lines.map(\.frame.minX).min() ?? 0
            right = lines.map(\.frame.maxX).max() ?? 0
            let gaps = zip(lines, lines.dropFirst()).map { $1.frame.midY - $0.frame.midY }
                .filter { $0 > height * 0.5 }.sorted()
            // Use the lower median to avoid learning paragraph gaps as leading.
            pitch = gaps.count >= 2 ? gaps[(gaps.count - 1) / 2] : nil
            // Two measurements alone cannot establish a rhythm. In short
            // selections and monospaced code require nearly a full empty row.
            breakRatio = gaps.count == 2 || code ? 1.75 : 1.4
            advance = code && height > 0 ? medianAdvance(lines) : 0
            hasBraces = code && lines.contains { $0.text.hasSuffix("{") }
            if advance > 0, let indented = lines.first(where: { [left, advance] in
                $0.frame.minX - left > advance * 1.5
            }) {
                indentStep = Int(min(120, ((indented.frame.minX - left) / advance).rounded()))
            } else {
                indentStep = 1
            }
        }

        func indent(_ line: Line) -> Int {
            guard advance > 0, line.text.first?.isWhitespace != true else { return 0 }
            let spaces = min(120, (line.frame.minX - left) / advance)
            // A short token's box can be one character off the established grid.
            let snapped = Int((spaces / CGFloat(indentStep)).rounded()) * indentStep
            return abs(CGFloat(snapped) - spaces) <= 1.5 ? snapped : Int(spaces.rounded())
        }

        func paragraphBreak(_ previous: Line, _ current: Line) -> Bool {
            let gap = current.frame.midY - previous.frame.midY
            if gap <= height * 0.5 {
                return current.frame.minX - previous.frame.maxX > height * 3
            }
            guard let pitch else { return false }
            // A solitary closing brace is often missing from OCR. At a dedent
            // allow one skipped row, without fabricating the missing character.
            if hasBraces, indent(current) < indent(previous), !current.text.hasPrefix("}"), !previous.text.hasPrefix("}") {
                return gap > pitch * 2.5
            }
            return gap > pitch * breakRatio
        }

        func hasRoomForNextWord(_ previous: Line, _ current: Line) -> Bool {
            let remaining = right - previous.frame.maxX
            guard !previous.softBreak, !previous.text.hasSuffix("-"),
                  remaining > max(height * 1.5, (right - left) * 0.15),
                  let first = current.text.first else { return false }
            let count = isCJK(first) ? 1 : current.text.prefix(while: { !$0.isWhitespace }).count
            let wordWidth = current.frame.width * CGFloat(count) / CGFloat(current.text.count)
            return remaining > wordWidth + height
        }
    }

    private static func isCode(_ lines: [Line], height: CGFloat) -> Bool {
        guard let first = lines.first else { return false }
        if first.text.hasPrefix("#!/") || first.text.hasPrefix(">>> ")
            || first.text.firstMatch(of: #/^[%$]\s+[a-zA-Z_./]/#) != nil { return true }

        let statements = lines.count { $0.evidence == .syntax }
        guard statements > 0, statements > lines.count(where: \.list) else { return false }
        // A statement counts twice, a damaged fragment once. Give the block
        // at most two extra votes for distinct indentation levels.
        let fragments = lines.count { $0.evidence == .fragment }
        let left = lines.map(\.frame.minX).min() ?? 0
        let indent = lines.map { $0.frame.minX - left }.filter { $0 >= height }
        var score = 2 * statements + fragments
        if height > 0, let shallow = indent.min(), let deep = indent.max() {
            score += deep - shallow >= height ? 2 : 1
        }
        // Short selections need corroboration for a single ambiguous line.
        return lines.count < 4 ? score > lines.count : score >= lines.count
    }

    private enum CodeEvidence {
        case none, fragment, syntax

        // Compile once: a single screenshot can contain hundreds of statements.
        private static let assignment = try! NSRegularExpression(
            pattern: #"^(?:(?:let|var|const)\s+)?[a-zA-Z_$][\w.$]*\s*[-+*/]?=(?!=)"#
        )
        private static let field = try! NSRegularExpression(
            pattern: #"^(?:(?:let|var|const)\s+\w+|["'“][^:]+["'”])\s*:"#
        )
        private static let pythonBlock = try! NSRegularExpression(
            pattern: #"^(?:for\s+\w+\s+in\s+.+|(?:if|while)\s+(?:not\s+)?[\w.]+(?:\s*[<>=!].+)?|else)\s*:$"#
        )
        // Accept OCR spaces around member access. A lone word followed by
        // a spaced parenthetical explanation is ambiguous, e.g. "Total (USD)".
        private static let call = try! NSRegularExpression(
            pattern: #"^[a-zA-Z_]\w*(?:\s*\(\s*\)|(?:(?:\s*\.\s*\w+)+\s*)?\(.*\))$"#
        )

        init(_ text: Substring) {
            if text.hasSuffix("{") || text.hasPrefix("//")
                || text.hasPrefix("func ") || text.hasPrefix("def ") || text.hasPrefix("function ")
                || text.hasPrefix("import ") || text.hasSuffix("; then") || text.hasSuffix("; do")
                || (text.hasSuffix(">") && (text.hasPrefix("<") || text.hasPrefix("‹"))) {
                self = .syntax
                return
            }

            func matches(_ pattern: NSRegularExpression) -> Bool {
                pattern.firstMatch(in: String(text), range: NSRange(location: 0, length: text.utf16.count)) != nil
            }
            let symbols = text.utf8.count { "();<=>[]{}|:$\"".utf8.contains($0) }
            // An English clause can end with a semicolon too.
            if (text.hasSuffix(";") && (symbols >= 2 || !text.contains(" ")))
                || (text.utf8.contains(UInt8(ascii: "=")) && matches(Self.assignment))
                || (text.utf8.contains(UInt8(ascii: ":")) && (matches(Self.field) || matches(Self.pythonBlock)))
                || (text.hasSuffix(")") && matches(Self.call)) {
                self = .syntax
                return
            }

            let control: [Substring] = ["}", "]", "else", "end", "fi", "done", "return", "pass", "break", "continue"]
            self = symbols >= 2 || control.contains(text) ? .fragment : .none
        }
    }

    private static func medianAdvance(_ lines: [Line]) -> CGFloat {
        let widths = lines.filter { $0.frame.width > 0 }.map { $0.frame.width / CGFloat($0.text.count) }.sorted()
        return widths.isEmpty ? 0 : widths[widths.count / 2]
    }

    private static func looksLikeMenu(_ lines: [Line]) -> Bool {
        guard lines.count > 1 else { return false }
        let labels = lines.filter { line in
            guard line.text.utf8.count <= 32, let last = line.text.last, !line.softBreak else { return false }
            if line.text.hasSuffix("...") { return true }
            guard !".。?!！？:：,，-".contains(last) else { return false }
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

    private static func physicalRows(_ lines: [Line], height: CGFloat) -> [[Line]] {
        var rows: [[Line]] = []
        for line in lines.sorted(by: { $0.frame.midY < $1.frame.midY }) {
            if let first = rows.last?.first, line.frame.midY - first.frame.midY <= height * 0.5 {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        for i in rows.indices where rows[i].count > 1 {
            rows[i].sort { $0.frame.minX < $1.frame.minX }
        }
        return rows
    }

    /// Repeated short cells share a row. Long, independently wrapped text
    /// shares a column, even when the baselines happen to align.
    private static func isTabular(_ rows: [[Line]], height: CGFloat) -> Bool {
        guard rows.count >= 2, let count = rows.map(\.count).max(), count >= 2 else { return false }
        let full = rows.filter { $0.count == count }
        guard full.count >= 2 else { return false }
        for index in 0..<count {
            let anchor = full[0][index].frame
            guard full.allSatisfy({ row in
                let box = row[index].frame
                return min(abs(box.minX - anchor.minX), abs(box.maxX - anchor.maxX)) < height
            }) else { return false }
        }
        let cells = full.joined()
        let short = cells.count { $0.text.count <= 18 && $0.frame.width < height * 10 }
        guard short * 2 > full.count * count else { return false }
        if count >= 3 { return full.count * 2 > rows.count }
        // A menu can have a sparse column of shortcut glyphs. OCR often
        // substitutes letters and digits for the modifier symbols.
        let compact = full.allSatisfy { $0[1].frame.width < height * 3 }
        let shortLabels = rows.allSatisfy { $0[0].frame.width < height * 10 }
        guard shortLabels else { return false }
        if compact { return true }
        return full.count == rows.count && rows.count >= 3
            && full.allSatisfy { $0[1].frame.width < height * 10 }
    }

    // Short CJK columns can fit the cell-width threshold. Two independent
    // sentence endings below long rows are stronger evidence of prose.
    private static func hasWrappedColumns(_ rows: [[Line]]) -> Bool {
        guard rows.count >= 3, rows.allSatisfy({ $0.count == 2 }) else { return false }
        return (0..<2).allSatisfy { index in
            rows.contains { $0[index].text.count >= 10 }
                && rows.contains { $0[index].text.last.map { "。？！".contains($0) } == true }
        }
    }

    private static func readingColumns(_ lines: [Line], height: CGFloat) -> [[Line]] {
        guard lines.count >= 4, let left = lines.map(\.frame.minX).min(),
              lines.contains(where: { $0.frame.minX - left > height * 3 }) else { return [lines] }
        var columns: [Column] = []
        for line in lines.sorted(by: { $0.frame.minX < $1.frame.minX }) {
            if let last = columns.indices.last, line.frame.minX - columns[last].anchorX <= height * 3 {
                columns[last].append(line)
            } else {
                columns.append(Column(line: line))
            }
        }
        guard columns.count > 1, columns.allSatisfy({ $0.lines.count >= 2 }) else { return [lines] }
        for (left, right) in zip(columns, columns.dropFirst()) {
            // Indentation alone is not a gutter.
            guard left.lines.allSatisfy({ $0.frame.maxX <= right.anchorX }),
                  left.verticalRange.overlaps(right.verticalRange) else { return [lines] }
        }
        return columns.map { $0.lines.sorted { $0.frame.midY < $1.frame.midY } }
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

    fileprivate static func listMarker(in text: Substring) -> Substring? {
        if ["•", "- ", "* ", "– ", "— ", "▪", "◦"].contains(where: text.hasPrefix) {
            return text.prefix(1)
        }
        let digits = text.prefix(while: \.isNumber)
        guard !digits.isEmpty, let next = text.dropFirst(digits.count).first, ".)、".contains(next) else {
            return nil
        }
        return text.prefix(digits.count + 1)
    }

    private struct Line {
        let source: Int
        let text: String
        let frame: CGRect
        let softBreak: Bool
        let list: Bool
        let evidence: CodeEvidence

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
            list = listMarker(in: trimmed) != nil
            evidence = CodeEvidence(trimmed)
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

/// One independently replaceable region, in top-left image pixels.
public struct TranslationBlock: Sendable, Identifiable {
    public let id: Int
    public let text: String
    public let lineFrames: [CGRect]
    public let frame: CGRect
    public let isCode: Bool

    // Keep the recognized prefix for copying, but translate only the body.
    var listPrefix: String {
        let trimmed = text.drop(while: \.isWhitespace)
        let symbol = trimmed.first.map { "▲▼△▽▶◀◆◇■□●○⬢·▸✓✔✕★☆↑↓→←".contains($0) } ?? false
        guard let marker = symbol ? trimmed.prefix(1) : TranslationTextLayout.listMarker(in: trimmed) else {
            return ""
        }
        let rest = trimmed[marker.endIndex...]
        if marker.last == ".", rest.first?.isNumber == true { return "" }
        return String(text[..<rest.drop(while: \.isWhitespace).startIndex])
    }

    var body: String {
        String(text.dropFirst(listPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension TranslationTextLayout {
    /// Read back the exact UTF-16 spans produced by tidy, including its
    /// dehyphenation. Only the overlay needs to separate adjacent controls
    /// and isolated non-translatable labels even when prose would join them.
    public static func blocks(_ lines: [TranslationTextLine]) -> [TranslationBlock] {
        let result = analyze(lines, keepLineBreaks: false, overlay: true)
        let output = result.text as NSString
        var blocks: [TranslationBlock] = []
        var frames: [CGRect] = []
        var start = 0
        var end = 0
        var isolated = false
        var code = false
        func finish() {
            guard !frames.isEmpty else { return }
            blocks.append(TranslationBlock(
                id: blocks.count, text: output.substring(with: NSRange(location: start, length: end - start)),
                lineFrames: frames, frame: frames.reduce(.null) { $0.union($1) }, isCode: code
            ))
            frames.removeAll()
        }
        for (source, range) in result.spans {
            let frame = lines[source].frame
            let text = output.substring(with: range).trimmingCharacters(in: .whitespaces)
            let syntax = result.isCode || CodeEvidence(text[...]) == .syntax
            let separate = syntax || TranslationBatch.isLiteral(text)
            if let last = frames.last {
                let separator = output.substring(with: NSRange(location: end, length: range.location - end))
                if isolated || separate || separator.contains("\n") || separator.contains("\t")
                    || frame.midY - last.midY < min(frame.height, last.height) * 0.5
                    || (frame.minY - last.maxY > max(frame.height, last.height) * 0.72
                        && min(frame.width, last.width) < max(frame.height, last.height) * 9) {
                    finish()
                }
            }
            if frames.isEmpty { start = range.location }
            frames.append(frame)
            end = range.upperBound
            code = syntax
            isolated = separate
        }
        finish()
        return blocks
    }
}
