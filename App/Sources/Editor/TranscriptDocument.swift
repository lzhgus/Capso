import EditorKit
import Foundation

/// UTF-16 ranges address the text view. Only the original unit indices address edits.
struct TranscriptDocument {
    struct Span {
        let words: Range<Int>
        let time: TrimRegion.TimeRange
        let characters: NSRange
        var isGap: Bool { words.isEmpty }
    }

    let transcript: Transcript
    let duration: Double
    private let units: [Transcript.Unit]
    var canCut: Bool { !units.isEmpty }
    private(set) var string = ""
    private(set) var spans: [Span] = []
    private(set) var wordRanges: [NSRange] = []
    private(set) var timestamps: [NSRange] = []
    private(set) var dividers: [NSRange] = []
    private(set) var removed: [Bool] = []
    private(set) var deleted: [Bool] = []

    init(_ transcript: Transcript, duration: Double) {
        self.transcript = transcript
        self.duration = duration
        units = transcript.units(duration: duration)
        var offset = 0
        func append(_ text: String) -> NSRange {
            let range = NSRange(location: offset, length: text.utf16.count)
            string += text
            offset += range.length
            return range
        }
        var rowStart = 0, startTime = 0.0
        func add(_ words: Range<Int>, _ time: TrimRegion.TimeRange) {
            let newRow = spans.isEmpty || spans.last?.isGap == true ||
                (!words.isEmpty && (time.start - startTime >= 5 || offset - rowStart >= 55 ||
                    spans.last.flatMap { $0.words.last }.flatMap { transcript.texts[$0].last }
                        .map { "。！？.!?".contains($0) } == true))
            if newRow {
                if !spans.isEmpty { _ = append("\n") }
                startTime = time.start
                rowStart = offset
                let stamp = append(Self.clock(time.start) + "\t")
                timestamps.append(stamp)
            } else if words.isEmpty {
                _ = append("\u{2028}")
            } else {
                let divider = append(" │ ")
                dividers.append(divider)
            }
            let start = offset
            if words.isEmpty {
                let seconds = time.duration.formatted(.number.precision(.fractionLength(1)))
                let label = String(localized: "Pause \(seconds) s").replacingOccurrences(of: " ", with: "\u{a0}")
                _ = append(" " + label + " ")
            } else {
                var previous = ""
                for word in words {
                    let text = transcript.texts[word]
                    if !previous.isEmpty && !text.isEmpty {
                        _ = append(Transcript.separator(between: previous, and: text))
                    }
                    let range = append(text)
                    wordRanges.append(range)
                    if !text.isEmpty { previous = text }
                }
                if start == offset { _ = append("…") }
            }
            spans.append(Span(words: words, time: time, characters: NSRange(location: start, length: offset - start)))
        }
        if canCut {
            for unit in units { add(unit.words, unit.range) }
        } else {
            // Read-only passages still need timestamps and double-click correction.
            var first = 0
            for i in transcript.texts.indices {
                if i + 1 == transcript.texts.count || transcript.end(at: i) - transcript.start(at: first) >= 5 ||
                    transcript.texts[i].last.map({ "。！？.!?".contains($0) }) == true {
                    add(first..<(i + 1), .init(start: transcript.start(at: first), end: transcript.end(at: i)))
                    first = i + 1
                }
            }
        }
    }

    static func clock(_ time: Double) -> String {
        let s = Int(time)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    mutating func updateCuts(_ cuts: [TrimRegion]) {
        removed = transcript.deletedWords(in: cuts)
        deleted = spans.enumerated().map { index, span in
            if span.isGap {
                let overlapping = cuts.filter { $0.endTime > span.time.start && $0.startTime < span.time.end }
                return units[index].isGapDeleted(in: overlapping)
            }
            return span.words.allSatisfy { removed[$0] }
        }
    }

    func index(at time: Double) -> Int? {
        let i = firstIndex { spans[$0].time.end > time }
        return i < spans.count && spans[i].time.start <= time ? i : nil
    }

    func index(atCharacter offset: Int) -> Int? {
        let i = firstIndex { NSMaxRange(spans[$0].characters) > offset }
        return i < spans.count ? i : spans.indices.last
    }

    private func firstIndex(where matches: (Int) -> Bool) -> Int {
        var low = 0, high = spans.count
        while low < high {
            let mid = (low + high) / 2
            if matches(mid) { high = mid } else { low = mid + 1 }
        }
        return low
    }

    func retainedText(in selection: ClosedRange<Int>) -> String {
        guard spans.indices.contains(selection.upperBound) else { return "" }
        var text = "", previous = ""
        for span in spans[selection] {
            for i in span.words where !removed[i] && !transcript.texts[i].isEmpty {
                let word = transcript.texts[i]
                if !previous.isEmpty { text += Transcript.separator(between: previous, and: word) }
                text += word
                previous = word
            }
        }
        return text
    }
}
