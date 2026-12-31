import Foundation
import Testing
@testable import EditorKit

struct TranscriptAssemblerTests {
    typealias Span = TrimRegion.TimeRange
    private func assemble(_ pauses: [Span], end: Double = 0.5, start: Double = 5,
                          inside: IndexSet = []) throws -> Transcript {
        let assembler = TranscriptAssembler(pauses: pauses)
        return try #require(assembler.assemble(words: [("甲", 0.1, end - 0.1), ("乙", start, 0.4)],
                                               duration: 6, locale: "zh", trackIDs: [1]) { _ in inside })
    }

    @Test func clockAndOwnership() throws {
        let span = Span(start: 1, end: 1.4)
        let a = TranscriptAssembler(pauses: [span, Span(start: 2, end: 3)])
        #expect(a.insertionSamples == [57600, 120000])
        #expect(a.sourceTime(for: 1) == 1)
        #expect(a.sourceTime(for: 1.9) == 1.2)
        #expect(abs(a.sourceTime(for: 2.3) - 1.5) < 1e-9)
        #expect(a.sourceTime(for: 3.7) == 2.5)
        #expect(abs(a.sourceTime(for: 5) - 3.4) < 1e-9)
        for end in [1.99, 2.07, 2.08] {
            let t = try assemble([span], end: end, start: 1.98)
            #expect(t.breakWords == [1])
            #expect(t.breakTimes == [1.2, 1.2])
            #expect(t.end(at: 0) == 1)
            #expect(t.start(at: 1) == 1.4)
            #expect(t.end(at: 1) >= t.start(at: 1))
        }
        let after = try assemble([span], end: 2.09)
        #expect(after.breakWords == [0])
        #expect(after.start(at: 0) == 1.4)
        #expect(after.end(at: 0) >= after.start(at: 0))
    }

    @Test func groupAndCollapse() throws {
        let long = try assemble([.init(start: 1, end: 3.5)])
        #expect(long.breakTimes == [1.15, 3.35])
        let group = try assemble([.init(start: 1, end: 1.2), .init(start: 1.7, end: 2)])
        #expect(group.breakWords == [1])
        #expect(group.breakTimes == [1.1, 1.85])
        #expect(group.units(duration: 6).map(\.isGap) == [false, true, false])
        let short = try assemble([.init(start: 1, end: 1.16), .init(start: 1.18, end: 1.38)])
        #expect(short.breakTimes == [1.28, 1.28])
        let second = try assemble([.init(start: 1, end: 2)])
        #expect(second.breakTimes == [1.15, 1.85])
    }

    @Test func endsAndUnselectableSpeech() throws {
        let head = try assemble([.init(start: 0, end: 1)], end: 2)
        #expect(head.breakTimes == [0, 0.85])
        #expect(head.units(duration: 6).first?.isGap == true)
        let tail = try assemble([.init(start: 4, end: 6)], start: 2)
        #expect(tail.breakTimes == [4.15, 6])
        #expect(tail.units(duration: 6).last?.isGap == true)
        #expect(try assemble([.init(start: 0, end: 0.2)], end: 2).units(duration: 6).isEmpty)
        let none = try assemble([])
        #expect(none.detector == 1 && none.breakWords == [])
        #expect(none.units(duration: 6).isEmpty)
        #expect(none.selectedRanges([0], duration: 6).isEmpty)
        #expect(TranscriptAssembler(pauses: []).assemble(words: [], duration: 1, locale: "en", trackIDs: []) { _ in [] } == nil)
    }

    @Test func cuttingAnyPassageDeletesExactlyItsWords() throws {
        let assembler = TranscriptAssembler(pauses: [
            .init(start: 1, end: 1.4), .init(start: 2, end: 3), .init(start: 4, end: 4.2)
        ])
        // Overlapping words, unordered ends, point words, and recognition beyond the video.
        for shift in 0..<24 {
            var words: [TranscriptAssembler.Word] = []
            for i in 0..<24 {
                let start = Double(i) * 0.35
                let length = (i + shift) % 6 == 0 ? 3.5 : Double(i % 3) * 0.15
                words.append(("word", start, length))
            }
            let t = try #require(assembler.assemble(words: words, duration: 5, locale: "en", trackIDs: [0]) { _ in [] })
            let units = t.units(duration: 5)
            #expect(units.count >= 3)
            for unit in units {
                let cut = TrimRegion(startTime: unit.range.start, endTime: unit.range.end)
                #expect(t.deletedWords(in: [cut]) == words.indices.map { unit.words.contains($0) })
                for i in unit.words {
                    #expect(t.start(at: i) >= unit.range.start)
                    #expect(t.end(at: i) <= unit.range.end)
                }
            }
        }
    }

    @Test func unusableBreaksDoNotDisableEarlierPassages() throws {
        let assembler = TranscriptAssembler(pauses: [
            .init(start: 1, end: 1.4), .init(start: 2, end: 3), .init(start: 4, end: 5)
        ])
        let t = try #require(assembler.assemble(
            words: [("one", 0, 0.3), ("two", 2.4, 0.2), ("three", 5, 0.2), ("four", 8, 0.3)],
            duration: 2.5, locale: "en", trackIDs: [0]) { _ in [] })
        #expect(t.breakTimes == [1.2, 1.2])
        #expect(t.hasSelectableUnits(duration: 2.5))
        #expect(t.units(duration: 2.5).last?.range.end == 2.5)
        for duration in [1.0, 1.2, 2.5, .infinity] {
            #expect(t.hasSelectableUnits(duration: duration) == !t.units(duration: duration).isEmpty)
        }
        #expect(!t.hasSelectableUnits(duration: 1.2))
    }

    @Test func submillisecondMediaEndSurvivesSave() throws {
        let duration = 3.000167
        let assembler = TranscriptAssembler(pauses: [.init(start: 1.01, end: 3)])
        let t = try #require(assembler.assemble(words: [("one", 0, 0.6)], duration: duration,
                                                locale: "en", trackIDs: [0]) { _ in [] })
        let saved = try JSONDecoder().decode(Transcript.self, from: JSONEncoder().encode(t))
        #expect(saved.breakTimes == [1.16, duration])
        #expect(saved.units(duration: duration).last?.range.end == duration)
    }

    @Test func insideSystemWord() throws {
        let pause = Span(start: 1, end: 1.4)
        #expect(try assemble([pause], inside: [1]).breakWords == [])
        let english = TranscriptAssembler(pauses: [pause]).assemble(
            words: [("one", 0.1, 0.2), ("two", 3, 0.3)], duration: 4, locale: "en", trackIDs: [0]
        ) { text in
            #expect(text == "one two")
            return [1, 2, 5, 6]
        }
        #expect(english?.breakWords == [1])
    }

    @Test func damagedBreaksPreserveWords() throws {
        let original = try assemble([.init(start: 1, end: 1.4)])
        let data = try JSONEncoder().encode(original)
        #expect(try JSONDecoder().decode(Transcript.self, from: data) == original)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for (key, value) in [("detector", 2 as Any), ("breakWords", [1, 1]), ("breakTimes", [1, 0]),
                             ("breakWords", [3]), ("breakTimes", [1]), ("breakWords", "bad"),
                             ("breakTimes", NSNull())] {
            var invalid = fields
            invalid[key] = value
            if value as? [Int] == [1, 1] { invalid["breakTimes"] = [1, 1, 2, 2] }
            let broken = try JSONSerialization.data(withJSONObject: invalid)
            let restored = try JSONDecoder().decode(Transcript.self, from: broken)
            #expect(restored.texts == original.texts)
            #expect(restored.detector == nil && restored.units(duration: 6).isEmpty)
        }
        #expect(Transcript(locale: "en", trackIDs: [], texts: ["text"], times: [0, 1])?.detector == nil)
    }
}
