import Foundation

/// Source seconds are stable across cuts and speed changes. A missing title
/// means that the editor must derive it from the currently retained speech.
public struct TranscriptChapter: Codable, Equatable, Identifiable, Sendable {
    public let sourceTime: Double
    public var id: Double { sourceTime }
    public let title: String?

    public static let titleLimit = 120

    public static func limitedTitle(_ text: String) -> String {
        guard text.utf16.count > titleLimit else { return text }
        var remaining = titleLimit
        return String(text.prefix { character in
            remaining -= character.utf16.count
            return remaining >= 0
        })
    }
}

extension RecordingProject {
    public mutating func addChapter(at time: Double, title: String? = nil) {
        guard time >= 0, time < videoDuration, time.isFinite else { return }
        let index = chapters.firstIndex { $0.sourceTime >= time } ?? chapters.count
        guard index == chapters.count || chapters[index].sourceTime != time else { return }
        let trimmed = title.map { TranscriptChapter.limitedTitle($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        chapters.insert(.init(sourceTime: time, title: trimmed == "" ? nil : trimmed), at: index)
    }

    public mutating func renameChapter(at time: Double, to title: String) {
        guard let index = chapters.firstIndex(where: { $0.sourceTime == time }) else { return }
        let value = TranscriptChapter.limitedTitle(title.trimmingCharacters(in: .whitespacesAndNewlines))
        if value.isEmpty {
            chapters.remove(at: index)
        } else {
            chapters[index] = .init(sourceTime: time, title: value)
        }
    }

    public mutating func removeAllChapters() {
        chapters.removeAll()
    }

    /// Keep the user's own titles when refreshing suggestions. Only interior
    /// pauses can start a new chapter; trailing silence has no next sentence.
    public mutating func suggestChapters() {
        guard let transcript, !transcript.texts.isEmpty else { return }
        chapters.removeAll { $0.title == nil }
        guard chapters.count < 12 else { return }
        addChapter(at: 0)
        for unit in transcript.units(duration: videoDuration) where unit.isGap && unit.range.duration >= 2 {
            guard chapters.count < 12 else { break }
            let time = unit.range.end
            guard unit.words.lowerBound > 0, unit.words.lowerBound < transcript.texts.count,
                  chapters.allSatisfy({ abs($0.sourceTime - time) >= 30 }) else { continue }
            addChapter(at: time)
        }
    }
}

extension Transcript {
    /// The editor can show several selectable units on the same line.
    /// Sharing uses those same line breaks without including the pause labels.
    public struct Passage: Sendable {
        public let unit: Unit
        public let startsRow: Bool
    }

    public func passages(duration: Double) -> [Passage] {
        var parts = units(duration: duration)
        if parts.isEmpty {
            // Older transcripts have no pause metadata and remain read-only.
            var first = 0
            for i in texts.indices {
                if i + 1 == texts.count || end(at: i) - start(at: first) >= 5 || endsSentence(i) {
                    parts.append(Unit(words: first..<(i + 1), range: .init(start: start(at: first), end: end(at: i))))
                    first = i + 1
                }
            }
        }
        var rowStart = 0.0, length = 0
        var result: [Passage] = []
        result.reserveCapacity(parts.count)
        for unit in parts {
            let previous = result.last?.unit
            let newRow = previous == nil || previous?.isGap == true || (!unit.isGap &&
                (unit.range.start - rowStart >= 5 || length >= 55 || previous?.words.last.map(endsSentence) == true))
            result.append(Passage(unit: unit, startsRow: newRow))
            guard !unit.isGap else { continue }
            if newRow {
                rowStart = unit.range.start
                length = String(Int(rowStart / 60)).utf16.count + 4 // m:ss and tab
            } else {
                length += 3 // divider
            }
            var last = ""
            for text in texts[unit.words] where !text.isEmpty {
                if !last.isEmpty { length += Self.separator(between: last, and: text).utf16.count }
                length += text.utf16.count
                last = text
            }
        }
        return result
    }

    private func endsSentence(_ index: Int) -> Bool {
        texts[index].last.map { "。！？.!?".contains($0) } == true
    }
}
