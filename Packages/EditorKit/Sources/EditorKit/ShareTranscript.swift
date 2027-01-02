import Foundation

/// The complete public document. Only playback times and display text are encoded.
public struct ShareTranscript: Sendable {
    static let lineLimit = 600

    public enum Limit: Error, Equatable {
        case fileSize, lineCount, lineLength, chapterCount, titleLength
    }

    public struct Line: Sendable, Equatable, Encodable {
        public let start: Double
        public let end: Double
        public let text: String

        public func encode(to encoder: Encoder) throws {
            var row = encoder.unkeyedContainer()
            try row.encode(start)
            try row.encode(end)
            try row.encode(text)
        }
    }

    public struct Chapter: Sendable, Equatable, Encodable {
        public let start: Double
        public let title: String

        public func encode(to encoder: Encoder) throws {
            var row = encoder.unkeyedContainer()
            try row.encode(start)
            try row.encode(title)
        }
    }

    public let lang: String
    public let cc: Bool
    public let lines: [Line]
    public let chapters: [Chapter]

    public func encoded(cc override: Bool? = nil) throws -> Data {
        guard lines.count <= 4_000 else { throw Limit.lineCount }
        guard chapters.count <= 100 else { throw Limit.chapterCount }
        guard lines.allSatisfy({ $0.text.utf16.count <= Self.lineLimit }) else { throw Limit.lineLength }
        guard chapters.allSatisfy({ $0.title.utf16.count <= TranscriptChapter.titleLimit }) else { throw Limit.titleLength }
        struct Document: Encodable {
            let v = 1
            let lang: String
            let cc: Bool
            let lines: [Line]
            let chapters: [Chapter]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Document(lang: lang, cc: override ?? cc, lines: lines, chapters: chapters))
        guard data.count <= 256 * 1024 else { throw Limit.fileSize }
        return data
    }
}

extension RecordingProject {
    /// The CC option belongs to the uploaded video, even after local caption edits.
    public func transcriptForUpload(cc: Bool? = nil) throws -> Data? {
        guard showTranscriptOnSharePage, let document = shareTranscript(), !document.lines.isEmpty else { return nil }
        return try document.encoded(cc: cc)
    }

    // Recognition supplies a BCP 47 tag. Older projects can contain a
    // Foundation locale identifier with region separators and ICU keywords.
    private static func shareLanguage(_ identifier: String) -> String {
        let tag = identifier.prefix { $0 != "@" }.replacingOccurrences(of: "_", with: "-")
        if tag.wholeMatch(of: /[a-zA-Z]{1,8}(-[a-zA-Z0-9]{1,8})*/) != nil { return tag }
        let language = tag.prefix { $0 != "-" }
        return language.wholeMatch(of: /[a-zA-Z]{1,8}/) == nil ? "und" : String(language)
    }

    public func shareTranscript() -> ShareTranscript? {
        guard let transcript else { return nil }
        let contents = chapterContents(transcript)
        return ShareTranscript(
            lang: Self.shareLanguage(transcript.locale),
            cc: !captionStyle.enabled || captionVisibility.timeline.isEmpty,
            lines: contents.lines, chapters: contents.headings.map(\.chapter)
        )
    }

    /// Includes headings for sections still editable in the source even when
    /// they have no playback time. Those headings never enter the public file.
    public func chapterTitles() -> [String] {
        guard !chapters.isEmpty, let transcript else { return [] }
        let headings = chapterContents(transcript).headings
        var titles = chapters.enumerated().map { $0.element.title ?? Self.numberedChapter($0.offset + 1) }
        for heading in headings { titles[heading.index] = heading.chapter.title }
        return titles
    }

    private static func numberedChapter(_ number: Int) -> String {
        String(localized: "Chapter \(number)")
    }

    private func chapterContents(_ transcript: Transcript) -> (
        lines: [ShareTranscript.Line], headings: [(index: Int, chapter: ShareTranscript.Chapter)]
    ) {
        let map = speedMap
        func rounded(_ seconds: Double) -> Double { (seconds * 100).rounded() / 100 }
        let starts = chapters.map { map.effectiveTime(forSourceTime: $0.sourceTime) }
        let duration = map.effectiveDuration
        let passages = transcript.passages(duration: videoDuration)
        var lines: [ShareTranscript.Line] = []
        var titles = Array<String?>(repeating: nil, count: chapters.count)
        var passage = 0, chapter = -1
        var start = 0.0, end = 0.0
        var text = "", previous = ""
        var length = 0
        var title = "", wordCount = 0

        func finishLine() {
            guard !text.isEmpty else { return }
            lines.append(.init(start: rounded(start), end: rounded(end), text: text))
            if !title.isEmpty { titles[chapter] = title }
            text = ""
            length = 0
            previous = ""
            title = ""
            wordCount = 0
        }

        forEachVisibleWord(in: map) { i, word in
            while passage < passages.count && passages[passage].unit.words.upperBound <= i {
                passage += 1
                if passage < passages.count && passages[passage].startsRow { finishLine() }
            }
            while chapter + 1 < chapters.count && chapters[chapter + 1].sourceTime <= transcript.start(at: i) {
                finishLine()
                chapter += 1
            }
            var separator = previous.isEmpty ? "" : Transcript.separator(between: previous, and: word.text)
            let size = word.text.utf16.count
            if length + separator.utf16.count + size > ShareTranscript.lineLimit {
                finishLine()
                separator = ""
            }
            length += separator.utf16.count + size
            if text.isEmpty {
                start = word.start
                end = word.end
            }
            end = max(end, word.end)
            text += separator
            text += word.text
            previous = word.text
            // Titles are drawn exclusively from the first retained line.
            if chapter >= 0, chapters[chapter].title == nil, titles[chapter] == nil, wordCount < 6 {
                title += separator
                title += word.text
                wordCount += 1
            }
        }
        finishLine()

        var headings: [(Int, ShareTranscript.Chapter)] = []
        for i in chapters.indices {
            let next = i + 1 < starts.count ? starts[i + 1] : duration
            guard starts[i] < next else { continue }
            let time = rounded(starts[i])
            // A later chapter at the same centisecond supersedes its predecessor.
            if headings.last?.1.start == time { headings.removeLast() }
            let automatic = titles[i].map { TranscriptChapter.limitedTitle(String($0.prefix(48))) }
            let title = chapters[i].title ?? automatic ?? Self.numberedChapter(headings.count + 1)
            headings.append((i, .init(start: time, title: title)))
        }
        return (lines, headings)
    }
}
