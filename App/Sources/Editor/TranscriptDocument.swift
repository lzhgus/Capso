import EditorKit
import Foundation

/// UTF-16 ranges address the text view. Only the original unit indices address edits.
struct TranscriptDocument {
    struct Span {
        let words: Range<Int>
        let time: TrimRegion.TimeRange
        let characters: NSRange
        let rowTime: Double
        var isGap: Bool { words.isEmpty }
    }

    struct ChapterAction: Equatable, Sendable {
        let time: Double
        let title: String? // nil for the add button after a pause
        let characters: NSRange
    }

    private(set) var chapterActions: [ChapterAction] = []
    let transcript: Transcript
    let duration: Double
    private let passages: [Transcript.Passage]
    var canCut: Bool { transcript.hasSelectableUnits(duration: duration) }
    private(set) var string = ""
    private(set) var spans: [Span] = []
    private(set) var wordRanges: [NSRange] = []
    private(set) var timestamps: [NSRange] = []
    private(set) var dividers: [NSRange] = []
    private(set) var removed: [Bool] = []
    private(set) var deleted: [Bool] = []

    init(_ transcript: Transcript, duration: Double, chapterProject: RecordingProject? = nil) {
        let chapters = chapterProject.map { project in
            zip(project.chapters, project.chapterTitles()).map { (time: $0.sourceTime, title: $1) }
        } ?? []
        let showChapters = chapterProject != nil
        self.transcript = transcript
        self.duration = duration
        passages = transcript.passages(duration: duration)
        var offset = 0
        func append(_ text: String) -> NSRange {
            let range = NSRange(location: offset, length: text.utf16.count)
            string += text
            offset += range.length
            return range
        }
        var chapter = 0, rowTime = 0.0
        func heading() {
            if offset > 0 { _ = append("\n") }
            let title = chapters[chapter].title.components(separatedBy: .newlines).joined(separator: " ")
            let range = append("\t" + title)
            chapterActions.append(.init(time: chapters[chapter].time, title: title, characters: range))
            chapter += 1
        }
        for passage in passages {
            let words = passage.unit.words, time = passage.unit.range
            let before = chapter
            if showChapters && !words.isEmpty {
                while chapter < chapters.count && chapters[chapter].time < time.end { heading() }
            }
            if passage.startsRow || before != chapter {
                if offset > 0 { _ = append("\n") }
                rowTime = time.start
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
            spans.append(Span(words: words, time: time, characters: NSRange(location: start, length: offset - start),
                              rowTime: rowTime))
            if showChapters && words.isEmpty && time.end < duration && chapters.count < 100 &&
                !chapters.contains(where: { $0.time == time.end }) {
                _ = append("  ")
                let label = String(localized: "Chapter").replacingOccurrences(of: " ", with: "\u{a0}")
                let range = append(" ＋\u{a0}" + label + " ")
                chapterActions.append(.init(time: time.end, title: nil, characters: range))
            }
        }
        if showChapters {
            while chapter < chapters.count { heading() }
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
                return passages[index].unit.isGapDeleted(in: overlapping)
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
