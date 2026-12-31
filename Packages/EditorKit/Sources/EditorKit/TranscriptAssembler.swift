import Foundation

/// Recognition runs on a longer clock. All persisted times are on the original clock.
public struct TranscriptAssembler: Sendable {
    public typealias Word = (text: String, start: Double, duration: Double)
    public static let padding = 0.8
    public static let paddingSamples = Int(padding * Double(PauseDetector.sampleRate))
    public let pauses: [TrimRegion.TimeRange]

    public init(pauses: [TrimRegion.TimeRange]) {
        self.pauses = pauses
    }

    public var insertionSamples: [Int] {
        pauses.map { Int((($0.start + $0.end) * 0.5 * Double(PauseDetector.sampleRate)).rounded()) }
    }

    private func insertedEnd(_ index: Int) -> Double {
        let pause = pauses[index]
        return (pause.start + pause.end) / 2 + Double(index + 1) * Self.padding
    }

    public func sourceTime(for time: Double) -> Double {
        var low = 0, high = pauses.count
        while low < high {
            let i = (low + high) / 2
            if time > insertedEnd(i) { low = i + 1 } else { high = i }
        }
        let source = time - Double(low) * Self.padding
        guard low < pauses.count else { return source }
        return min(source, (pauses[low].start + pauses[low].end) / 2)
    }

    /// The tokenizer returns UTF-16 offsets strictly inside a system word.
    public func assemble(
        words: [Word], duration: Double, locale: String, trackIDs: [Int],
        insideTokens: (String) -> IndexSet
    ) -> Transcript? {
        guard !words.isEmpty, duration.isFinite, duration > 0 else { return nil }
        var fullText = ""
        var offset = 0
        var offsets: [Int] = []
        var times: [Double] = []
        for (i, word) in words.enumerated() {
            guard word.start.isFinite, word.duration.isFinite else { return nil }
            if i > 0 {
                let space = Transcript.separator(between: words[i - 1].text, and: word.text)
                fullText += space
                offset += space.utf16.count
            }
            offsets.append(offset)
            offset += word.text.utf16.count
            fullText += word.text
            times.append(sourceTime(for: word.start))
            times.append(sourceTime(for: word.start + word.duration))
        }
        let inside = insideTokens(fullText)
        // Ends can be out of order even if starts are ordered. Only the count
        // matters for assignment; preserve the recognizer's order for the text.
        let ends = words.map { $0.start + $0.duration }.sorted()
        var groups: [(index: Int, pauses: [TrimRegion.TimeRange])] = []
        var k = 0
        for (i, pause) in pauses.enumerated() {
            let limit = insertedEnd(i) + 0.08
            while k < ends.count && ends[k] <= limit { k += 1 }
            if k < words.count && inside.contains(offsets[k]) { continue }
            if groups.last?.index != k { groups.append((k, [])) }
            groups[groups.count - 1].pauses.append(pause)
        }

        var breakWords: [Int] = []
        var breakTimes: [Double] = []
        let config = SilenceDetectionConfig.default
        for (index, group) in groups {
            guard let first = group.first, let last = group.last else { continue }
            if index > 0 {
                times[2 * index - 1] = min(times[2 * index - 1], first.start)
                times[2 * index - 2] = min(times[2 * index - 2], first.start)
            }
            if index < words.count { times[2 * index] = max(times[2 * index], last.end) }

            var left = first.duration < config.minimumSilenceDuration - 1e-9
                ? (first.start + first.end) / 2 : first.start + config.padding
            var right = last.duration < config.minimumSilenceDuration - 1e-9
                ? (last.start + last.end) / 2 : last.end - config.padding
            if index == 0 { left = 0 }
            if index == words.count { right = duration }
            if right - left < 0.3 - 1e-9 {
                guard index > 0, index < words.count,
                      let longest = group.max(by: { $0.duration < $1.duration }) else { continue }
                left = (longest.start + longest.end) / 2
                right = left
            }
            // Store source seconds to millisecond precision. Never round the
            // actual end of the media, which may fall between milliseconds.
            left = (left * 1000).rounded() / 1000
            right = index == words.count ? duration : (right * 1000).rounded() / 1000
            // A longer audio track must not leave a zero-length final passage.
            guard left < duration, index == words.count || right < duration else { continue }
            breakWords.append(index)
            breakTimes.append(left)
            breakTimes.append(right)
        }

        // Recognition may overlap a pause by several words. A point word at
        // the exclusive end would survive deletion of its entire passage.
        var word = 0
        var lower = 0.0
        for i in 0...breakWords.count {
            let limit = i < breakWords.count ? breakWords[i] : words.count
            let upper = i < breakWords.count ? breakTimes[2 * i] : duration
            while word < limit {
                let start = min(upper.nextDown, max(lower, times[2 * word]))
                times[2 * word] = start
                times[2 * word + 1] = min(upper, max(start, times[2 * word + 1]))
                lower = start
                word += 1
            }
            if i < breakWords.count { lower = breakTimes[2 * i + 1] }
        }
        return Transcript(locale: locale, trackIDs: trackIDs, texts: words.map(\.text), times: times,
                          detector: PauseDetector.version, breakWords: breakWords, breakTimes: breakTimes)
    }
}
