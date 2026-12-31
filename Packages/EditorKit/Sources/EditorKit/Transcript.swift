import Foundation

/// Recognition in source time. The two arrays stay in lockstep even when a
/// correction replaces several words with a single spelling.
public struct Transcript: Codable, Equatable, Sendable {
    public let locale: String
    public let engine: String
    public let trackIDs: [Int]
    public private(set) var texts: [String]
    private var corrected: Bool?
    public var hasCorrections: Bool { corrected == true }
    /// Interleaved start and end seconds, in recognition order.
    public let times: [TimeInterval]

    public let detector: Int?
    public let breakWords: [Int]?
    public let breakTimes: [Double]?

    public init?(locale: String, engine: String = "transcriber", trackIDs: [Int],
                 texts: [String], times: [TimeInterval], detector: Int? = nil,
                 breakWords: [Int]? = nil, breakTimes: [Double]? = nil) {
        guard times.count == texts.count * 2 else { return nil }
        var previous = 0.0
        for index in texts.indices {
            let start = times[2 * index], end = times[2 * index + 1]
            guard start >= previous, end >= start, end.isFinite else { return nil }
            previous = start
        }
        self.locale = locale
        self.engine = engine
        self.trackIDs = trackIDs
        self.texts = texts
        self.times = times
        // Invalid or future metadata disables selection, never reading or correction.
        if detector == PauseDetector.version, let breakWords, let breakTimes,
           breakTimes.count == 2 * breakWords.count,
           breakWords.indices.allSatisfy({ i in
               let k = breakWords[i], left = breakTimes[2 * i], right = breakTimes[2 * i + 1]
               return (0...texts.count).contains(k) && left >= 0 && right.isFinite && left <= right
                   && (k == 0 ? left == 0 && right > 0 : left > 0)
                   && (i == 0 || (k > breakWords[i - 1] && left > breakTimes[2 * i - 1]))
           }) {
            self.detector = detector
            self.breakWords = breakWords
            self.breakTimes = breakTimes
        } else {
            self.detector = nil
            self.breakWords = nil
            self.breakTimes = nil
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = try Self(
            locale: c.decode(String.self, forKey: .locale),
            engine: c.decode(String.self, forKey: .engine),
            trackIDs: c.decode([Int].self, forKey: .trackIDs),
            texts: c.decode([String].self, forKey: .texts),
            times: c.decode([TimeInterval].self, forKey: .times),
            detector: try? c.decode(Int.self, forKey: .detector),
            breakWords: try? c.decode([Int].self, forKey: .breakWords),
            breakTimes: try? c.decode([Double].self, forKey: .breakTimes)
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .times, in: c, debugDescription: "Invalid transcript times")
        }
        self = value
        if (try? c.decode(Bool.self, forKey: .corrected)) == true { corrected = true }
    }

    public func start(at index: Int) -> TimeInterval { times[2 * index] }
    public func end(at index: Int) -> TimeInterval { times[2 * index + 1] }

    mutating func replaceText(in range: Range<Int>, with text: String) {
        guard let first = range.first else { return }
        if texts[first] != text || range.dropFirst().contains(where: { !texts[$0].isEmpty }) {
            corrected = true
        }
        texts[first] = text
        for index in range.dropFirst() { texts[index] = "" }
    }
}

extension Transcript {
    /// Chinese and Japanese are written without spaces.
    public static func separator(between left: String, and right: String) -> String {
        let isSpaceless = [left.unicodeScalars.last, right.unicodeScalars.first].contains { scalar in
            guard let value = scalar?.value else { return false }
            return (0x3000...0x30FF).contains(value) || (0x3400...0x9FFF).contains(value)
                || (0xFF00...0xFF65).contains(value)
        }
        return isSpaceless ? "" : " "
    }

    public func joinedText(in indices: Range<Int>) -> String {
        var result = ""
        var previous = ""
        for word in texts[indices] where !word.isEmpty {
            if !previous.isEmpty { result += Self.separator(between: previous, and: word) }
            result += word
            previous = word
        }
        return result
    }

    func words(in cue: CaptionCue) -> Range<Int> {
        func lowerBound(_ time: Double) -> Int {
            var low = 0, high = texts.count
            while low < high {
                let mid = (low + high) / 2
                if (start(at: mid) + end(at: mid)) / 2 < time { low = mid + 1 } else { high = mid }
            }
            return low
        }
        let first = lowerBound(cue.startTime)
        return first..<max(first, lowerBound(cue.endTime))
    }

    public struct Unit: Equatable, Sendable {
        public let words: Range<Int>
        public let range: TrimRegion.TimeRange
        public var isGap: Bool { words.isEmpty }

        public func isGapDeleted(in cuts: [TrimRegion]) -> Bool {
            guard isGap else { return false }
            let merged = TrimRegion.merging(cuts, with: [], duration: range.end)
            return TrimRegion.isDeleted(start: range.start, end: range.end, in: merged[...])
        }
    }

    public func hasSelectableUnits(duration: Double) -> Bool {
        guard let breakWords, let last = breakTimes?.last else { return false }
        return duration.isFinite && last <= duration && (breakWords.last == texts.count) == (last == duration)
    }

    /// A transcript with no usable breaks is readable but has no selectable units.
    public func units(duration: Double) -> [Unit] {
        guard hasSelectableUnits(duration: duration), let breakWords, let breakTimes else { return [] }
        var result: [Unit] = []
        result.reserveCapacity(breakWords.count * 2 + 1)
        var start = 0.0, word = 0
        for (i, next) in breakWords.enumerated() {
            let left = breakTimes[2 * i], right = breakTimes[2 * i + 1]
            if word < next { result.append(Unit(words: word..<next, range: .init(start: start, end: left))) }
            if left < right { result.append(Unit(words: next..<next, range: .init(start: left, end: right))) }
            start = right
            word = next
        }
        if word < texts.count {
            result.append(Unit(words: word..<texts.count, range: .init(start: start, end: duration)))
        }
        return result
    }

    public func selectedRanges(_ selection: IndexSet, duration: Double) -> [TrimRegion.TimeRange] {
        let units = units(duration: duration)
        guard let last = selection.last, last < units.count else { return [] }
        return selection.rangeView.map {
            .init(start: units[$0.lowerBound].range.start, end: units[$0.upperBound - 1].range.end)
        }
    }

    /// Measure speech, excluding any trailing pause carried by a selection.
    public func deletedWords(in cuts: [TrimRegion]) -> [Bool] {
        let removed = TrimRegion.merging(cuts, with: [], duration: .infinity)
        var first = 0
        return texts.indices.map { index in
            let start = start(at: index)
            while first < removed.count && removed[first].endTime <= start { first += 1 }
            let end = end(at: index)
            return TrimRegion.isDeleted(start: start, end: end, in: removed[first...])
        }
    }
}

extension TrimRegion {
    /// Count the union of removed time, including multiple cuts inside one word.
    static func isDeleted(start: Double, end: Double, in cuts: ArraySlice<TrimRegion>) -> Bool {
        var duration = 0.0
        for cut in cuts {
            if cut.endTime <= start { continue }
            if end == start { return cut.startTime <= start }
            if cut.startTime >= end { break }
            duration += min(end, cut.endTime) - max(start, cut.startTime)
        }
        return duration > (end - start) / 2
    }
}

public enum TranscriptEdit: Sendable {
    case cut([TrimRegion.TimeRange])
    case restore([TrimRegion.TimeRange])
    case setText(Int, String)
}

public enum TranscriptEditError: Error {
    case invalidRange, invalidWord, insufficientMedia, exportInProgress
}

public struct TranscriptChanges: Sendable {
    public let cut: [TrimRegion.TimeRange]
    public let restored: [TrimRegion.TimeRange]
}

extension RecordingProject {
    /// Evaluate on a copy so a failed operation cannot leave a partial batch.
    public func applyingTranscriptEdits(
        _ edits: [TranscriptEdit]
    ) throws -> (project: Self, changes: TranscriptChanges) {
        var next = self
        let original = TrimRegion.merging(trimRegions, with: [], duration: videoDuration)
        var cuts = original
        for edit in edits {
            switch edit {
            case .cut(let ranges), .restore(let ranges):
                let regions = try ranges.map { range in
                    guard range.start >= 0, range.end <= videoDuration, range.end > range.start
                    else { throw TranscriptEditError.invalidRange }
                    return TrimRegion(startTime: range.start, endTime: range.end)
                }
                if case .cut = edit {
                    cuts = TrimRegion.merging(cuts, with: regions, duration: videoDuration)
                } else {
                    let removed = TrimRegion.merging(regions, with: [], duration: videoDuration)
                    cuts = TrimRegion.subtracting(removed, from: cuts)
                }
            case .setText(let index, let text):
                try next.correctWord(at: index, to: text)
            }
        }

        let changes = TranscriptChanges(
            cut: TrimRegion.subtracting(original, from: cuts).map(\.range),
            restored: TrimRegion.subtracting(cuts, from: original).map(\.range)
        )
        if !changes.cut.isEmpty {
            let remaining = videoDuration - cuts.reduce(0) { $0 + $1.duration }
            guard remaining >= SilenceDetector.minimumRemainingDuration - 1e-9
            else { throw TranscriptEditError.insufficientMedia }
        }
        if !changes.cut.isEmpty || !changes.restored.isEmpty { next.trimRegions = cuts }
        return (next, changes)
    }

    private mutating func correctWord(at index: Int, to text: String) throws {
        guard let transcript, transcript.texts.indices.contains(index) else { throw TranscriptEditError.invalidWord }
        let old = transcript.texts[index]
        for i in captions.indices where transcript.words(in: captions[i]).contains(index) {
            var characters = Array(captions[i].text)
            guard let owners = CaptionVisibility.align(characters, cue: captions[i], transcript: transcript),
                  let first = owners.firstIndex(of: index), let last = owners.lastIndex(of: index) else { continue }
            // A separator is owned by the preceding word for deletion, but is
            // not part of its spelling. Preserve unrelated edits in this cue.
            let after = characters[last].isWhitespace ? last : last + 1
            guard String(characters[first..<after]) == old else { continue }
            var range = first..<after
            if text.isEmpty {
                if after < characters.count, characters[after].isWhitespace { range = first..<(after + 1) }
                else if first > 0, characters[first - 1].isWhitespace { range = (first - 1)..<after }
            }
            characters.replaceSubrange(range, with: text)
            captions[i].text = String(characters)
        }
        self.transcript?.replaceText(in: index..<(index + 1), with: text)
    }
}
