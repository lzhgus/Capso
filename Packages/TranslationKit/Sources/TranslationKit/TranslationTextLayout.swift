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
        let lines = sourceLines.enumerated().compactMap { Line(source: $0, line: $1) }
        let heights = lines.map(\.frame.height).filter { $0 > 0 }.sorted()
        let height = heights.isEmpty ? 0 : heights[heights.count / 2]
        let code = isCode(lines, height: height)
        let rows = height > 0 ? physicalRows(lines, height: height) : []
        let blocks: [ReadingBlock]
        if height == 0 || code {
            blocks = [ReadingBlock(height == 0 ? lines : rows.flatMap { $0 })]
        } else {
            blocks = readingBlocks(rows, height: height)
        }
        let preserve = keepLineBreaks || height == 0 || code || lines.allSatisfy(\.list)
        var output = Output()
        output.spans.reserveCapacity(lines.count)
        for block in blocks {
            let column = block.lines
            let layout = ColumnLayout(block, height: height, code: code, multiPane: blocks.count > 1)
            var inList = false
            for (index, line) in column.enumerated() {
                var indent = layout.indent(line)
                if index == 0 {
                    if !output.spans.isEmpty { output.append(keepLineBreaks ? "\n" : "\n\n") }
                } else {
                    let previous = column[index - 1]
                    let sameRow = abs(previous.frame.midY - line.frame.midY) <= height * 0.5
                    if sameRow && (block.structured || blocks.count > 1) {
                        output.append("\t")
                    } else if height == 0 || (keepLineBreaks && !code && !block.structured) {
                        output.append("\n")
                    } else if sameRow && code {
                        // Vision can split a single statement into multiple boxes.
                        indent = 0
                        if line.frame.minX > previous.frame.maxX { output.append(" ") }
                    } else if line.list && inList {
                        output.append("\n")
                    } else if layout.paragraphBreak(previous, line) {
                        inList = false
                        output.append("\n\n")
                    } else if preserve || block.structured || line.list
                                || previous.evidence == .syntax || line.evidence == .syntax
                                || !layout.canJoin(previous, line)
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
        let kept = preserve || (blocks.count == 1 && blocks[0].structured)
        return Result(text: output.text, keptOriginalLines: kept, isCode: code, spans: output.spans)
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
        let pane: Bool

        init(_ block: ReadingBlock, height: CGFloat, code: Bool, multiPane: Bool) {
            let lines = block.lines
            self.height = height
            left = lines.map(\.frame.minX).min() ?? 0
            right = lines.map(\.frame.maxX).max() ?? 0
            let gaps = zip(lines, lines.dropFirst()).map { $1.frame.midY - $0.frame.midY }
                .filter { $0 > height * 0.5 }.sorted()
            let measure = right - left
            let prose = multiPane && lines.count(where: {
                $0.frame.width >= measure * 0.85 && $0.text.count >= 8
            }) * 2 > lines.count
            pane = multiPane && (block.structured || !prose)
            // In panels, paragraph breaks can outnumber wraps. Use the lower
            // quartile once there are at least two samples per quartile.
            // Short cards need more tolerance for heading and link margins.
            if gaps.count < 3 || !pane || block.structured {
                pitch = gaps.count >= 2 ? gaps[(gaps.count - 1) / 2] : nil
                breakRatio = gaps.count == 2 || code || (pane && block.structured) ? 1.75 : 1.4
            } else if gaps.count < 8 {
                pitch = gaps[gaps.count / 2]
                breakRatio = 1.5
            } else {
                pitch = gaps[gaps.count / 4]
                breakRatio = 1.4
            }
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
            if pane, gap > height * 2, let end = previous.text.last,
               ".。?!？！".contains(end), current.frame.width > (right - left) * 0.8 {
                return true
            }
            // A solitary closing brace is often missing from OCR. At a dedent
            // allow one skipped row, without fabricating the missing character.
            if hasBraces, indent(current) < indent(previous), !current.text.hasPrefix("}"), !previous.text.hasPrefix("}") {
                return gap > pitch * 2.5
            }
            return gap > pitch * breakRatio
        }

        // Layout detection is best effort. Even in an unsplittable block,
        // never flow into a neighbour just because it is next in reading order.
        func canJoin(_ previous: Line, _ current: Line) -> Bool {
            let a = previous.frame, b = current.frame
            let overlap = min(a.maxX, b.maxX) - max(a.minX, b.minX)
            guard overlap > 0, overlap >= min(a.width, b.width) * 0.5,
                  b.midY - a.midY > height * 0.5 else { return false }
            guard abs(a.minX - b.minX) <= height * 1.5 else { return false }
            return !pane || max(a.height, b.height) < min(a.height, b.height) * 1.7
        }

        func hasRoomForNextWord(_ previous: Line, _ current: Line) -> Bool {
            let remaining = right - previous.frame.maxX
            guard !previous.softBreak, !previous.text.hasSuffix("-"),
                  remaining > max(height * 1.5, (right - left) * (pane ? 0.2 : 0.15)),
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
        if rows.count == 1, let row = rows.first, row.count == 2 {
            let value = row[1].text
            return value.allSatisfy(\.isNumber) || value.contains("⌘")
        }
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
        if count >= 3 {
            // A row of oversized values or a row of wrapped descriptions
            // indicates aligned cards rather than short table cells.
            guard !full.contains(where: { row in
                row.allSatisfy { $0.frame.height > height * 1.5 || $0.text.count > 18 }
            }) else { return false }
            return full.count * 2 > rows.count
        }
        // A menu can have a sparse column of shortcut glyphs. OCR often
        // substitutes letters and digits for the modifier symbols.
        let valueWidth = full.count >= 3 ? height * 5 : height * 3
        let compact = full.allSatisfy { $0[1].frame.width < valueWidth }
        let shortLabels = rows.allSatisfy { $0[0].frame.width < height * 10 }
        guard shortLabels else { return false }
        if compact { return true }
        return full.count == rows.count && rows.count >= 3
            && full.allSatisfy { $0[1].frame.width < height * 10 }
    }

    private struct ReadingBlock {
        let lines: [Line]
        let structured: Bool

        init(_ lines: [Line], structured: Bool = false) {
            self.lines = lines
            self.structured = structured
        }
    }

    // Project the boxes onto each axis. Recompute rows after a vertical cut:
    // neighbouring panes often have unrelated baselines and line spacing.
    private static func readingBlocks(_ rows: [[Line]], height: CGFloat, depth: Int = 0) -> [ReadingBlock] {
        let lines = rows.flatMap { $0 }
        if isTabular(rows, height: height) {
            return [ReadingBlock(lines, structured: true)]
        }
        let multiple = rows.contains { $0.count > 1 }
        // Limit recursion on pathological, deeply nested stair-step layouts.
        if depth < 12, lines.count >= 4, rows.count > 1,
           multiple || lines.contains(where: { abs($0.frame.minX - lines[0].frame.minX) > height * 3 }) {
            let columns = verticalSlices(lines, height: height)
            let bands = horizontalSlices(rows, height: height)
            // A wide heading can bridge a gutter. A common horizontal gap
            // across several panes also starts a new row of cards.
            let grid = bands.count { band in band.contains { $0.count > 1 } } > 1
            if !bands.isEmpty && (columns.isEmpty || grid) {
                return bands.flatMap { readingBlocks($0, height: height, depth: depth + 1) }
            }
            if !columns.isEmpty {
                return columns.flatMap {
                    readingBlocks(physicalRows($0, height: height), height: height, depth: depth + 1)
                }
            }
        }
        let compact = rows.count >= 3 && lines.allSatisfy {
            $0.frame.width < height * 10 && $0.text.count <= 20
        }
        let menu = rows.count > 1 && !lines.contains(where: \.list)
            && (depth == 0 ? looksLikeMenu(lines) : compact)
        return [ReadingBlock(lines, structured: menu)]
    }

    private static func verticalSlices(_ lines: [Line], height: CGFloat) -> [[Line]] {
        let ordered = lines.sorted { $0.frame.minX < $1.frame.minX }
        var right = ordered[0].frame.maxX
        var slices: [[Line]] = []
        var start = 0
        for i in 1..<ordered.count {
            let box = ordered[i].frame
            if box.minX - right >= height {
                slices.append(Array(ordered[start..<i]))
                start = i
            }
            right = max(right, box.maxX)
        }
        guard start > 0 else { return [] }
        slices.append(Array(ordered[start...]))
        // Counts and shortcuts belong to the labels immediately to their left.
        func isValueColumn(_ cells: [Line], beside labels: [Line]) -> Bool {
            guard cells.allSatisfy({ $0.frame.width < height * 5 }) else { return false }
            if cells.count == 1 {
                return labels.contains { abs($0.frame.midY - cells[0].frame.midY) <= height * 0.5 }
            }
            return isTabular(physicalRows(labels + cells, height: height), height: height)
        }

        var columns: [[Line]] = []
        for slice in slices {
            if let left = columns.last, isValueColumn(slice, beside: left) {
                columns[columns.count - 1] += slice
            } else {
                columns.append(slice)
            }
        }
        // Staggered baselines are fine, but vertically disjoint messages
        // are a sequence, even if their horizontal extents never intersect.
        guard columns.count > 1, columns.allSatisfy({ $0.count >= 2 }) else { return [] }
        let bounds = columns.map { column in
            column.reduce(CGRect.null) { $0.union($1.frame) }
        }
        for (a, b) in zip(bounds, bounds.dropFirst()) where min(a.maxY, b.maxY) <= max(a.minY, b.minY) {
            return []
        }
        return columns
    }

    private static func horizontalSlices(_ rows: [[Line]], height: CGFloat) -> [[[Line]]] {
        var bands: [[[Line]]] = []
        var start = 0
        var bottom = rows[0].map(\.frame.maxY).max() ?? 0
        for i in 1..<rows.count {
            if rows[i].allSatisfy({ $0.frame.minY - bottom > height * 1.75 }) {
                bands.append(Array(rows[start..<i]))
                start = i
            }
            for line in rows[i] { bottom = max(bottom, line.frame.maxY) }
        }
        guard start > 0 else { return [] }
        bands.append(Array(rows[start...]))
        return bands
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
            let number = trimmed.prefix(while: \.isNumber)
            list = ["•", "- ", "* ", "– ", "— ", "▪", "◦"].contains(where: trimmed.hasPrefix)
                || (!number.isEmpty && trimmed.dropFirst(number.count).first.map { ".)、".contains($0) } == true)
            evidence = CodeEvidence(trimmed)
        }
    }
}
