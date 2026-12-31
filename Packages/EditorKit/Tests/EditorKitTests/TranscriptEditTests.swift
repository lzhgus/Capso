import Foundation
import Testing
@testable import EditorKit

@Suite("Transcript edits")
struct TranscriptEditTests {
    typealias Span = TrimRegion.TimeRange

    private func project(_ locale: String = "zh-CN") -> RecordingProject {
        RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "video.mov"), videoDuration: 6, videoSize: .zero, recordingAreaSize: .zero,
            transcript: Transcript(locale: locale, trackIDs: [0], texts: ["甲", "乙", "丙", "丁"],
                                   times: [0, 0.4, 0.5, 1, 3, 3.5, 4.5, 5],
                                   detector: 1, breakWords: [1, 2], breakTimes: [0.5, 0.5, 1.15, 2.85]),
            captions: [CaptionCue(startTime: 0, endTime: 1, text: "甲乙"), CaptionCue(startTime: 3, endTime: 5, text: "改写")]
        )
    }

    @Test func correctionsSurviveOpeningAndIgnoreMalformedFlags() throws {
        let p = project()
        let same = try p.applyingTranscriptEdits([.setText(0, "甲")]).project
        let original = try #require(same.transcript)
        let encoder = JSONEncoder()
        #expect(!String(decoding: try encoder.encode(original), as: UTF8.self).contains("corrected"))
        let changed = try p.applyingTranscriptEdits([.setText(0, "新")]).project
        let data = try encoder.encode(changed.transcript)
        let decoded = try JSONDecoder().decode(Transcript.self, from: data)
        #expect(decoded.hasCorrections)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["corrected"] = ["invalid"]
        let recovered = try JSONDecoder().decode(Transcript.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(!recovered.hasCorrections)
        #expect(recovered.texts == decoded.texts)
        #expect(recovered.units(duration: 6) == decoded.units(duration: 6))
    }

    @Test func selectionAndComposition() throws {
        let p = project()
        let t = try #require(p.transcript)
        #expect(project("en").transcript?.units(duration: 6) == t.units(duration: 6))
        #expect(t.selectedRanges([4], duration: 6).isEmpty)
        let all = t.selectedRanges([0, 1, 3], duration: 6)
        #expect(all == [Span(start: 0, end: 1.15), Span(start: 2.85, end: 6)])
        let a = try p.applyingTranscriptEdits([.cut(t.selectedRanges([0], duration: 6))])
        let b = try a.project.applyingTranscriptEdits([.cut(t.selectedRanges([1, 3], duration: 6))])
        let gap = t.units(duration: 6)[2]
        #expect(!gap.isGapDeleted(in: b.project.trimRegions))
        #expect(gap.isGapDeleted(in: [.init(startTime: 1.2, endTime: 2.8)]))
        #expect(throws: TranscriptEditError.self) {
            try p.applyingTranscriptEdits([.cut(t.selectedRanges([0, 1, 2, 3], duration: 6))])
        }
        let both = try p.applyingTranscriptEdits([.cut(all)])
        #expect(b.project.trimRegions.map(\.range) == both.changes.cut)
        #expect(b.changes.cut == [Span(start: 0.5, end: 1.15), Span(start: 2.85, end: 6)])
        #expect(try b.project.applyingTranscriptEdits([.restore(all)]).project == p)
        #expect(try p.applyingTranscriptEdits([.cut(all), .restore(all)]).changes.cut.isEmpty)
    }

    @Test func splitAndCountDisjointCuts() throws {
        let p = project()
        let t = try #require(p.transcript)
        let cut = try p.applyingTranscriptEdits([.cut([Span(start: 0, end: 0.4)])]).project
        let restore = [Span(start: 0.1, end: 0.25)]
        let split = try cut.applyingTranscriptEdits([.restore(restore)])
        #expect(split.changes.restored == restore)
        #expect(split.project.trimRegions.map(\.range) == [Span(start: 0, end: 0.1), Span(start: 0.25, end: 0.4)])
        #expect(split.project.trimRegions.first?.id == cut.trimRegions.first?.id)
        #expect(Set(split.project.trimRegions.map(\.id)).count == 2)
        #expect(t.deletedWords(in: split.project.trimRegions) == [true, false, false, false])
        let short = TrimRegion(startTime: 0, endTime: 0.15)
        #expect(t.deletedWords(in: [short, short, TrimRegion(startTime: 3.5, endTime: 4.5)]) == Array(repeating: false, count: 4))
    }

    @Test func independentRecognitionAndCorrection() throws {
        for delta in [-0.06, 0.06] {
            var p = project()
            p.transcript = Transcript(locale: "en", trackIDs: [0], texts: ["last", "one", "two", "end"],
                                      times: [0, 0.9, 1 + delta, 1.5 + delta, 1.5 + delta, 2, 2, 2.5])
            p.captions = [.init(startTime: 0, endTime: 1, text: "last"),
                          .init(startTime: 1, endTime: 2.5, text: "one too end")]
            let edit = try p.applyingTranscriptEdits([.setText(0, "first"), .setText(1, "new"), .setText(2, "XX")])
            #expect(edit.project.captions.map(\.text) == ["first", "new too end"])
            #expect(edit.project.transcript?.texts[2] == "XX")
            p.trimRegions = [.init(startTime: 0.93, endTime: 1.5)]
            #expect(p.visibleCaptions.map(\.text) == ["last", "too end"])
        }
    }

    @Test func correctionAndValidation() throws {
        let p = project()
        let edited = try p.applyingTranscriptEdits([.setText(0, "A"), .setText(1, ""), .setText(2, "B")]).project
        #expect(edited.captions.map(\.text) == ["A", "改写"])
        #expect(edited.transcript?.texts == ["A", "", "B", "丁"])
        #expect(edited.transcript?.times == p.transcript?.times)
        for invalid in [TranscriptEdit.cut([Span(start: 0, end: 5.81)]), .setText(4, "X"),
                        .restore([Span(start: .nan, end: 3)])] {
            #expect(throws: TranscriptEditError.self) { try p.applyingTranscriptEdits([.setText(1, ""), invalid]) }
        }
        #expect(try p.applyingTranscriptEdits([.cut([Span(start: 0, end: 5.8)])]).changes.cut.count == 1)
    }
}
