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
                    } else if layout.paragraphBreak(in: column, at: index) {
                        inList = false
                        output.append("\n\n")
                    } else if preserve || block.structured || line.list
                                || previous.evidence == .syntax || line.evidence == .syntax
                                || !layout.canJoin(previous, line)
                                || layout.hasRoomForNextWord(previous, line)
                                || (blocks.count > 1 && index == 1 && isHeading(column)) {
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
        let columnRight: CGFloat?

        init(_ block: ReadingBlock, height: CGFloat, code: Bool, multiPane: Bool) {
            let lines = block.lines
            self.height = height
            columnRight = block.columnRight
            left = lines.map(\.frame.minX).min() ?? 0
            right = lines.map(\.frame.maxX).max() ?? 0
            let measure = right - left
            var gaps: [CGFloat] = []
            var bodyGaps: [CGFloat] = []
            var fullLines = 0
            for (i, line) in lines.enumerated() {
                let full = multiPane && !block.structured && line.frame.width >= measure * 0.85 && line.text.count >= 8
                if full { fullLines += 1 }
                guard i + 1 < lines.count else { break }
                let gap = lines[i + 1].frame.midY - line.frame.midY
                if gap <= height * 0.5 { continue }
                gaps.append(gap)
                if full { bodyGaps.append(gap) }
            }
            gaps.sort()
            pane = multiPane && fullLines * 2 <= lines.count
            // Prefer pitch after full body lines. A heading and its margins
            // would otherwise skew the spacing estimate for a short article.
            if bodyGaps.count >= 4 {
                bodyGaps.sort()
                pitch = bodyGaps[(bodyGaps.count - 1) / 2]
                breakRatio = 1.4
            } else if gaps.count < 3 || !pane || block.structured {
                pitch = gaps.count >= 2 ? gaps[(gaps.count - 1) / 2] : nil
                breakRatio = gaps.count == 2 || code || (pane && block.structured) ? 1.75 : 1.4
            } else if gaps.count < 8 {
                // Short cards need more tolerance for heading and link margins.
                pitch = gaps[gaps.count / 2]
                breakRatio = 1.5
            } else {
                // In long panels, section breaks can outnumber wraps.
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

        func paragraphBreak(in lines: [Line], at index: Int) -> Bool {
            let previous = lines[index - 1], current = lines[index]
            // A smaller vote count can sit slightly above its title. Use the
            // title's center for the distance between successive entries.
            var center = current.frame.midY
            if pane, index + 1 < lines.count, abs(lines[index + 1].frame.midY - center) <= height * 0.5,
               current.text.allSatisfy(\.isNumber) {
                center = lines[index + 1].frame.midY
            }
            let gap = center - previous.frame.midY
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
            // First-line and hanging indents move the leading edge. Centered
            // text can move it even further while keeping a common axis.
            let centered = abs(a.midX - b.midX) <= height * 0.5 && (!pane || b.midY - a.midY <= height * 1.5)
            if abs(a.minX - b.minX) > height * 3 && !centered {
                // A short last line of right-aligned text shares the trailing
                // edge. Don't bridge an empty row or a spaced paragraph end.
                let gap = b.midY - a.midY
                guard abs(a.maxX - b.maxX) <= height * 3, gap <= height * 2 else { return false }
                if gap > height * 1.5, let end = previous.text.last, ".。?!？！؟".contains(end) { return false }
            }
            // A form's description can end at the right edge just before
            // the next field returns to the label column.
            if pane, a.minX - b.minX > height * 1.5, let end = previous.text.last,
               ".。?!？！".contains(end) { return false }
            return !pane || max(a.height, b.height) < min(a.height, b.height) * 1.7
        }

        func hasRoomForNextWord(_ previous: Line, _ current: Line) -> Bool {
            let remaining = right - previous.frame.maxX
            guard !previous.softBreak, !previous.text.hasSuffix("-"), let first = current.text.first else { return false }
            let shortLabel = columnRight != nil && first.isUppercase && current.frame.width < (right - left) * 0.5
            guard shortLabel || remaining > max(height * 1.5, (right - left) * (pane ? 0.2 : 0.15)) else { return false }
            let count = isCJK(first) ? 1 : current.text.prefix(while: { !$0.isWhitespace }).count
            let wordWidth = current.frame.width * CGFloat(count) / CGFloat(current.text.count)
            // Short labels often occupy their own row in a card. Use the
            // grid edge with a small allowance for padded OCR bounds.
            if shortLabel, let columnRight, columnRight - previous.frame.maxX >= wordWidth - height * 0.25 {
                return true
            }
            return remaining > wordWidth + height
        }
    }

    // A heading can nearly fill a card. Look for a change of type size
    // and a larger gap before the first line of an independently wrapped body.
    private static func isHeading(_ lines: [Line]) -> Bool {
        guard lines.count >= 3 else { return false }
        let title = lines[0], body = lines[1], next = lines[2]
        guard body.text.first?.isUppercase == true, title.text.last?.isLetter == true,
              next.frame.midY > body.frame.maxY,
              title.frame.height > body.frame.height,
              body.frame.midY - title.frame.midY > (next.frame.midY - body.frame.midY) * 1.2 else { return false }
        let titleAdvance = title.frame.width / CGFloat(title.text.count)
        let bodyAdvance = body.frame.width / CGFloat(body.text.count)
        return titleAdvance > bodyAdvance * 1.15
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

    // Short lines can be wrapped prose in a narrow pane. Look for repeated
    // full lines followed by a sentence ending or a shorter continuation.
    private static func looksWrapped(_ lines: [Line]) -> Bool {
        guard lines.count >= 3, let last = lines.last, let width = lines.map(\.frame.width).max() else {
            return false
        }
        // A short heading does not participate in the paragraph's line fill.
        let body = lines.dropFirst(lines[0].frame.width < width * 0.5 ? 1 : 0).dropLast()
        for line in body {
            if let end = line.text.last, ",，、;；".contains(end) { return true }
        }
        let full = body.count { $0.frame.width >= width * 0.8 && $0.text.count >= 8 }
        guard full >= 2, full * 2 >= body.count else { return false }
        if let end = last.text.last, ".。?!？！؟".contains(end) { return true }
        guard let first = last.text.first, last.frame.width < width * 0.85 else { return false }
        return first.isLowercase || isCJK(first)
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
        // Cards can share baselines just like a table. Require evidence
        // down most columns so that a single description field is safe.
        if full.count >= 3 {
            let wrapped = (0..<count).count { index in looksWrapped(full.map { $0[index] }) }
            guard wrapped * 2 <= count else { return false }
        }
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
        let columnRight: CGFloat?

        init(_ lines: [Line], structured: Bool = false, columnRight: CGFloat? = nil) {
            self.lines = lines
            self.structured = structured
            self.columnRight = columnRight
        }
    }

    // Project the boxes onto each axis. Recompute rows after a vertical cut:
    // neighbouring panes often have unrelated baselines and line spacing.
    private static func readingBlocks(
        _ rows: [[Line]], height: CGFloat, depth: Int = 0, columnRight: CGFloat? = nil
    ) -> [ReadingBlock] {
        let lines = rows.flatMap { $0 }
        if isTabular(rows, height: height) {
            return [ReadingBlock(lines, structured: true)]
        }
        let multiple = rows.contains { $0.count > 1 }
        // Limit recursion on pathological, deeply nested stair-step layouts.
        if depth < 12, lines.count >= 3, rows.count > 1,
           multiple || lines.contains(where: { abs($0.frame.minX - lines[0].frame.minX) > height * 3 }) {
            let columns = verticalSlices(lines, height: height)
            if columns.isEmpty, let table = embeddedTable(rows, height: height) {
                let before = Array(rows[..<table.lowerBound])
                let after = Array(rows[table.upperBound...])
                return [before, Array(rows[table]), after].filter { !$0.isEmpty }.flatMap {
                    readingBlocks($0, height: height, depth: depth + 1)
                }
            }
            let bands = horizontalSlices(rows, height: height, alternating: columns.isEmpty && !multiple)
            // A wide heading can bridge a gutter. A common horizontal gap
            // across several panes also starts a new row of cards.
            let grid = bands.count { band in band.contains { $0.count > 1 } } > 1
            if !bands.isEmpty && (columns.isEmpty || grid) {
                return bands.flatMap { readingBlocks($0, height: height, depth: depth + 1, columnRight: columnRight) }
            }
            if !columns.isEmpty {
                // Equally spaced columns reveal how far a short card could
                // have extended. Leave a gutter before the next column.
                let starts = columns.map { $0[0].frame.minX }
                let strides = zip(starts, starts.dropFirst()).map { $1 - $0 }
                let regular = strides.count >= 2 && strides.allSatisfy { abs($0 - strides[0]) <= height }
                return columns.enumerated().flatMap { index, column in
                    let edge = index < strides.count ? starts[index + 1] : starts[index] + strides[index - 1]
                    return readingBlocks(physicalRows(column, height: height), height: height, depth: depth + 1,
                                         columnRight: regular ? edge - height : nil)
                }
            }
        }
        let compact = rows.count >= 3 && lines.allSatisfy {
            $0.frame.width < height * 12 && $0.text.count <= 20
        }
        let menu = rows.count > 1 && !lines.contains(where: \.list)
            && (depth == 0 ? looksLikeMenu(lines) : compact && !looksWrapped(lines))
        return [ReadingBlock(lines, structured: menu, columnRight: columnRight)]
    }

    // A full-width note can close every gutter below a table. Isolate the
    // aligned run before deciding how to read the addresses or prose around it.
    private static func embeddedTable(_ rows: [[Line]], height: CGFloat) -> Range<Int>? {
        var start = 0
        while start < rows.count {
            let count = rows[start].count
            var end = start + 1
            while end < rows.count, rows[end].count == count { end += 1 }
            if count >= 3, end - start >= 3, end - start < rows.count,
               isTabular(Array(rows[start..<end]), height: height) {
                return start..<end
            }
            start = end
        }
        return nil
    }

    private static func verticalSlices(_ lines: [Line], height: CGFloat) -> [[Line]] {
        let ordered = lines.sorted { $0.frame.minX < $1.frame.minX }
        var right = ordered[0].frame.maxX
        var slices: [[Line]] = []
        var start = 0
        for i in 1..<ordered.count {
            let box = ordered[i].frame
            // Vision slightly pads some boxes. Permit a small overlap only
            // when a second line supports the same new column edge.
            let gap = box.minX - right
            let aligned = i + 1 < ordered.count && ordered[i + 1].frame.minX - box.minX <= height * 1.5
            if gap >= height * 0.5 || (aligned && gap >= -height * 0.25) {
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
            let rows = physicalRows(labels + cells, height: height)
            if isTabular(rows, height: height) { return true }
            // Standalone help text below a form can be much wider than
            // the labels. Verify that every value still has a paired label.
            let pairs = rows.filter { $0.count == 2 }
            return pairs.count == cells.count && isTabular(pairs, height: height)
        }

        // Votes and line numbers precede the entries they describe. Each
        // number must have a neighbour, but entries may span several rows.
        func isNumberColumn(_ numbers: [Line], before entries: [Line]) -> Bool {
            guard numbers.allSatisfy({ $0.frame.width < height * 5 && $0.text.allSatisfy(\.isNumber) }) else {
                return false
            }
            let rows = physicalRows(numbers + entries, height: height)
            let sources = Set(numbers.map(\.source))
            return rows.count { $0.count == 2 && sources.contains($0[0].source)
                && !sources.contains($0[1].source) } == numbers.count
        }

        var columns: [[Line]] = []
        for slice in slices {
            if let left = columns.last, isValueColumn(slice, beside: left)
                || isNumberColumn(left, before: slice) || !hasParallelLines(left, slice) {
                columns[columns.count - 1] += slice
            } else {
                columns.append(slice)
            }
        }
        guard columns.count > 1, columns.allSatisfy({ $0.count >= 2 }) else { return [] }
        return columns
    }

    // Alternating bubbles can span the same vertical range without any two
    // lines being side by side. Compare individual boxes, allowing staggered baselines.
    private static func hasParallelLines(_ left: [Line], _ right: [Line]) -> Bool {
        let a = left.map(\.frame).sorted { $0.minY < $1.minY }
        let b = right.map(\.frame).sorted { $0.minY < $1.minY }
        var i = 0, j = 0
        while i < a.count && j < b.count {
            if a[i].maxY <= b[j].minY {
                i += 1
            } else if b[j].maxY <= a[i].minY {
                j += 1
            } else {
                return true
            }
        }
        return false
    }

    private static func horizontalSlices(_ rows: [[Line]], height: CGFloat, alternating: Bool) -> [[[Line]]] {
        var bands: [[[Line]]] = []
        var start = 0
        var bottom = rows[0].map(\.frame.maxY).max() ?? 0
        for i in 1..<rows.count {
            let previous = rows[i - 1][0].frame, current = rows[i][0].frame
            let switchesSide = alternating && (current.minX > previous.maxX || previous.minX > current.maxX)
            if switchesSide || rows[i].allSatisfy({ $0.frame.minY - bottom > height * 1.75 }) {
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
        // OCR can remove the space after a dash or read an enumeration
        // comma as an ASCII comma. Keep this local to image translation.
        let dash = trimmed.first == "-" && trimmed.dropFirst().first?.isLetter == true
        let digits = trimmed.prefix(while: \.isNumber)
        let suffix = trimmed[digits.endIndex...]
        let numbered = !digits.isEmpty && (suffix.hasPrefix(", ") || suffix.hasPrefix("）"))
        let prefix = symbol || dash ? trimmed.prefix(1) : (numbered ? trimmed.prefix(digits.count + 1) : nil)
        guard let marker = prefix ?? TranslationTextLayout.listMarker(in: trimmed) else {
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
        let result = tidy(lines)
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
                // Short, widely spaced labels can share a prose paragraph
                // but need independent masks (e.g. two switches in a list).
                let height = max(frame.height, last.height)
                let distinctLabels = frame.minY - last.maxY > height * 0.72 && min(frame.width, last.width) < height * 9
                if isolated || separate || distinctLabels || separator.contains("\n") || separator.contains("\t") {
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
