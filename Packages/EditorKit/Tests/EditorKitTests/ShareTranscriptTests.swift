import Foundation
import Testing
@testable import EditorKit

@Suite("Share transcript")
struct ShareTranscriptTests {
    private func project(_ words: [String], times: [Double]? = nil, duration: Double? = nil) -> RecordingProject {
        let times = times ?? words.indices.flatMap { [Double($0), Double($0 + 1)] }
        let transcript = Transcript(locale: "en_US", trackIDs: [0], texts: words, times: times)
        return RecordingProject(sourceVideoURL: URL(fileURLWithPath: "/test.mov"),
                                videoDuration: duration ?? times.last ?? 0,
                                videoSize: .zero, recordingAreaSize: .zero, transcript: transcript)
    }

    private func speed(_ start: Double, _ end: Double, rate: Double = 2, muted: Bool = true) -> RecordingEffectSegment {
        .init(startTime: start, endTime: end, payload: .speed(.init(rate: rate, muteAudio: muted)))
    }

    @Test func automaticTitleUsesFirstRemainingSentenceAndNeverPersists() throws {
        var p = project(["Hidden", "first.", "Kept", "second.", "Other", "topic."])
        p.addChapter(at: 4)
        p.addChapter(at: 0)
        p.addChapter(at: 0)
        #expect(p.chapterTitles() == ["Hidden first.", "Other topic."])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(p)
        let file = String(decoding: data, as: UTF8.self)
        #expect(!file.contains("Hidden first.") && !file.contains("Other topic."))
        let reopened = try JSONDecoder().decode(RecordingProject.self, from: data)
        #expect(reopened.chapterTitles() == p.chapterTitles())
        #expect(reopened.chapters.allSatisfy { $0.title == nil })
        p.trimRegions = [.init(startTime: 0, endTime: 2)]
        #expect(p.chapterTitles() == ["Kept second.", "Other topic."])
        p.trimRegions = []
        p.effectSegments = [speed(0, 2)]
        #expect(p.chapterTitles() == ["Kept second.", "Other topic."])
        p = try p.applyingTranscriptEdits([.setText(2, "Corrected")]).project
        #expect(p.chapterTitles().first == "Corrected second.")
        p.renameChapter(at: 0, to: "My title")
        p.effectSegments = [speed(0, 6)]
        let share = try #require(p.shareTranscript())
        #expect(share.chapters.map(\.title) == ["My title", "Chapter 2"])
        #expect(p.chapterTitles() == share.chapters.map(\.title))
        #expect(share.lines.isEmpty)
        p.trimRegions = [.init(startTime: 0, endTime: 5)]
        let remaining = try #require(p.shareTranscript())
        #expect(remaining.chapters == [.init(start: 0, title: "Chapter 1")])
        #expect(p.chapterTitles() == ["My title", "Chapter 1"])
        p.renameChapter(at: 0, to: "  \n")
        #expect(p.chapters.map(\.sourceTime) == [4])
    }

    @Test func playbackTimeAndWireFormat() throws {
        var p = project(["First.", "Cut.", "Removed.", "Last."], duration: 5)
        p.addChapter(at: 0)
        p.addChapter(at: 2)
        p.trimRegions = [.init(startTime: 1, endTime: 3)]
        p.effectSegments = [speed(0, 1, rate: 3, muted: false)]
        p.captions = [.init(startTime: 0, endTime: 1, text: "User caption", recognizedText: "Private")]
        let share = try #require(p.shareTranscript())
        let bytes = try share.encoded()
        let expected = Data(#"{"v":1,"lang":"en-US","cc":false,"lines":[[0,0.33,"First."],[0.33,1.33,"Last."]],"chapters":[[0,"First."],[0.33,"Last."]]}"#.utf8)
        let object = try #require(JSONSerialization.jsonObject(with: bytes) as? NSDictionary)
        #expect(try object.isEqual(JSONSerialization.jsonObject(with: expected)))
        p.captionStyle.enabled = false
        #expect(p.shareTranscript()?.cc == true)
        p.captionStyle.enabled = true
        p.captions[0].startTime = 1
        p.captions[0].endTime = 2
        #expect(p.shareTranscript()?.cc == true)
        p.transcript = nil
        #expect(p.shareTranscript() == nil)
    }

    @Test func roundedLinesMayCoincideButOnlyTheLaterChapterSurvives() throws {
        var p = project(["First.", "Second.", "Last."], times: [0, 0.001, 0.001, 0.003, 0.003, 1])
        p.addChapter(at: 0, title: "Discard")
        p.addChapter(at: 0.003)
        let result = try #require(p.shareTranscript())
        #expect(result.lines.map(\.start) == [0, 0, 0])
        #expect(result.lines.map(\.end) == [0, 0, 1])
        #expect(result.lines.map(\.text) == ["First.", "Second.", "Last."])
        #expect(result.chapters == [.init(start: 0, title: "Last.")])
        _ = try result.encoded()
    }

    @Test func suggestUsesDetectedInteriorGapsInSourceTime() throws {
        var p = project(["Intro"], duration: 600)
        let ends = [20.0, 30, 60, 63] + (3...18).map { Double($0 * 30) }
        let words = Array(repeating: "Word", count: ends.count + 1)
        let pauses = ends.enumerated().flatMap { i, end in [end - (i == 2 ? 1.99 : 2), end] }
        p.transcript = try #require(Transcript(locale: "en", trackIDs: [], texts: words,
            times: ([0] + ends).flatMap { [$0, $0 + 0.5] }, detector: PauseDetector.version,
            breakWords: Array(1...ends.count), breakTimes: pauses))
        p.effectSegments = [speed(0, 600, rate: 4, muted: false)]
        p.suggestChapters()
        #expect(p.chapters.count == 12)
        #expect(p.chapters.prefix(4).map(\.sourceTime) == [0, 30, 63, 120])
        #expect(p.chapters.allSatisfy { $0.title == nil })
        p.renameChapter(at: 30, to: "Handwritten")
        p.suggestChapters()
        #expect(p.chapters[1].title == "Handwritten")
        #expect(p.chapters.count == 12)
    }

    @Test func limitsDoNotTruncate() throws {
        func data(lines: Int = 1, length: Int = 1, chapters: Int = 1, title: Int = 1) throws -> Data {
            let text = String(repeating: "t", count: length)
            let name = String(repeating: "a", count: title)
            return try ShareTranscript(lang: "en", cc: true,
                lines: (0..<lines).map { .init(start: Double($0), end: Double($0 + 1), text: text) },
                chapters: (0..<chapters).map { .init(start: Double($0), title: name) }).encoded()
        }
        _ = try data(lines: 4000, chapters: 100, title: 120)
        _ = try data(length: 600)
        #expect(throws: ShareTranscript.Limit.lineCount) { try data(lines: 4001) }
        #expect(throws: ShareTranscript.Limit.lineLength) { try data(length: 601) }
        #expect(throws: ShareTranscript.Limit.chapterCount) { try data(chapters: 101) }
        #expect(throws: ShareTranscript.Limit.titleLength) { try data(title: 121) }
        #expect(throws: ShareTranscript.Limit.fileSize) { try data(lines: 500, length: 600) }
    }
}

extension ShareTranscriptTests {
    @Test func randomEditsNeverPublishHiddenWordsOrCaptionMetadata() throws {
        var seed: UInt64 = 0x9f5a_1b71
        func random(_ upper: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % upper
        }
        let words = (0..<24).map { String(format: "word%03d.", $0) }
        let rates = [0.5, 1.0, 2.0, 4.0, 8.0]
        let original = project(words)
        for trial in 0..<3_000 {
            var p = original
            p.captions = [.init(startTime: 0, endTime: 24, text: "Independent", recognizedText: "Original")]
            p.captionStyle.enabled = false
            var lines: [ShareTranscript.Line] = []
            var chapters: [ShareTranscript.Chapter] = []
            var elapsed = 0.0
            var hidden: [String] = []
            var index = 0
            // Compute the oracle directly from one-second source cells. Do not
            // consult the speed map, transcript filter or generated headings.
            while index < words.count {
                p.addChapter(at: Double(index))
                let start = elapsed
                let end = min(words.count, index + 1 + random(7))
                let first = lines.count
                while index < end {
                    let time = Double(index)
                    let word = words[index]
                    let rate = rates[random(rates.count)]
                    let muted = random(3) == 0
                    let cut = random(3) == 0
                    p.effectSegments.append(speed(time, time + 1, rate: rate, muted: muted))
                    if cut { p.trimRegions.append(.init(startTime: time, endTime: time + 1)) }
                    if cut || muted { hidden.append(word) }
                    else {
                        lines.append(.init(start: (elapsed * 100).rounded() / 100,
                                           end: ((elapsed + 1 / rate) * 100).rounded() / 100, text: word))
                    }
                    if !cut { elapsed += 1 / rate }
                    index += 1
                }
                if elapsed > start {
                    let title = first < lines.count ? lines[first].text : String(localized: "Chapter \(chapters.count + 1)")
                    chapters.append(.init(start: (start * 100).rounded() / 100, title: title))
                }
            }
            let result = try #require(p.shareTranscript())
            let json = String(decoding: try result.encoded(), as: UTF8.self)
            guard result.lines == lines, result.chapters == chapters, result.cc,
                  !json.contains("Original"), !json.contains("Independent"),
                  !hidden.contains(where: { json.contains($0) }) else {
                Issue.record("Unexpected public text or time in project \(trial)")
                return
            }
        }
    }

    @Test func laterSpeedOverrideAndDeletedWordsInsideOneSentence() throws {
        var p = project(["甲", "乙", "丙", "丁"])
        p.addChapter(at: 0)
        p.trimRegions = [.init(startTime: 0.9, endTime: 2)]
        p.effectSegments = [speed(0, 4), speed(2, 3, rate: 0.5, muted: false)]
        let result = try #require(p.shareTranscript())
        #expect(result.lines == [.init(start: 0.45, end: 2.45, text: "丙")])
        #expect(result.chapters.map(\.title) == ["丙"])
        p.audioTracks = [.init(id: 0, label: "", isMuted: true)]
        #expect(p.shareTranscript()?.lines.isEmpty == true)
        #expect(p.chapterTitles() == ["Chapter 1"])
    }

    @Test func mixedTranscriptCannotAttributeSpeechToIndividualTracks() throws {
        var p = project(["Private", "conversation."])
        p.audioTracks = [.init(id: 0, label: "Mic"), .init(id: 1, label: "System", isMuted: true)]
        p.addChapter(at: 0)
        #expect(p.chapterTitles() == ["Private conversation."])
        p.transcript = Transcript(locale: "en", trackIDs: [0, 1], texts: ["Private", "conversation."],
                                  times: [0, 1, 1, 2])
        let share = try #require(p.shareTranscript())
        #expect(share.lines.isEmpty)
        #expect(p.chapterTitles() == ["Chapter 1"])
        #expect(!String(decoding: try share.encoded(), as: UTF8.self).contains("Private"))
        p.audioTracks[1].isMuted = false
        #expect(p.chapterTitles() == ["Private conversation."])
    }

    @Test func overlappingWordsCanEndOutOfOrderAcrossMultipleEdits() throws {
        var p = project(["Long", "short", "last."], times: [0, 5, 1, 2, 4, 4.5], duration: 6)
        p.trimRegions = [.init(startTime: 0, endTime: 0.5), .init(startTime: 2.25, endTime: 3.5)]
        p.effectSegments = [speed(1, 4, muted: false)]
        let visible = try #require(p.visibleTranscript)
        for (i, word) in visible.words.enumerated() {
            let transcript = try #require(p.transcript)
            #expect(word.start == p.speedMap.effectiveTime(forSourceTime: transcript.start(at: i)))
            #expect(word.end == p.speedMap.effectiveTime(forSourceTime: transcript.end(at: i)))
        }
        #expect(visible.words.count == 3)
        #expect(p.shareTranscript()?.lines.first?.end == 2.38)
    }

    @Test func projectWithoutChaptersStaysByteIdentical() throws {
        var p = project(["Hello", "world."])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let before = try encoder.encode(p)
        #expect(!String(decoding: before, as: UTF8.self).contains("\"chapters\""))
        p.addChapter(at: 0)
        p.addChapter(at: 1, title: "Custom")
        let withChapters = try encoder.encode(p)
        let reopened = try JSONDecoder().decode(RecordingProject.self, from: withChapters)
        #expect(reopened == p)
        p.removeAllChapters()
        #expect(try encoder.encode(p) == before)
    }

    @Test func sharingIsPerRecordingAndMutedSourcesNeverLeaveTheProject() throws {
        var p = project(["One", "two."])
        p.addChapter(at: 0, title: "Manual")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let off = try encoder.encode(p)
        #expect(!String(decoding: off, as: UTF8.self).contains("showTranscriptOnSharePage"))
        #expect(try p.transcriptForUpload() == nil)
        p.showTranscriptOnSharePage = true
        p = try JSONDecoder().decode(RecordingProject.self, from: encoder.encode(p))
        #expect(p.showTranscriptOnSharePage && p.chapters.first?.title == "Manual")
        let data = try #require(try p.transcriptForUpload(cc: false))
        #expect(String(decoding: data, as: UTF8.self).contains(#""cc":false"#))
        var muted = p
        muted.audioTracks = [.init(id: 0, label: "Mic", volume: 0), .init(id: 1, label: "System")]
        #expect(muted.hasMutedTranscriptSource)
        #expect(muted.visibleTranscript?.words.isEmpty == true)
        #expect(try muted.transcriptForUpload() == nil)
        muted.audioTracks[0].volume = 1
        muted.audioTracks[1].isMuted = true
        #expect(try muted.transcriptForUpload() != nil)
        muted.audioTracks[0].isMuted = true
        #expect(muted.isAllAudioMuted)
        #expect(muted.visibleTranscript?.words.isEmpty == true)
        #expect(try muted.transcriptForUpload() == nil)
        muted.audioTracks = []
        muted.effectSegments = [speed(0, 2)]
        #expect(try muted.transcriptForUpload() == nil)
        p.showTranscriptOnSharePage = false
        #expect(try encoder.encode(p) == off)
    }

    @Test func splitsLongSpeechAtWordsWithoutChangingWordsOrTheirTimes() throws {
        let a = String(repeating: "x", count: 597)
        let words = [a, "ok", "Next", "word"]
        var p = project(words)
        p.showTranscriptOnSharePage = true
        p.effectSegments = [speed(0, 4, muted: false)]
        let lines = try #require(p.shareTranscript()).lines
        #expect(lines.map(\.text) == [a + " ok", "Next word"])
        #expect(lines.map(\.start) == [0, 1])
        #expect(lines.map(\.end) == [1, 2])
        #expect(try p.transcriptForUpload() != nil)
        let han = [String(repeating: "词", count: 599), "🙂", "尾"]
        let chinese = try #require(project(han).shareTranscript()).lines
        #expect(chinese.count == 2)
        #expect(chinese.map(\.text).joined() == han.joined())
        #expect(chinese.map(\.start) == [0, 1])
    }

    @Test func titleEntryRespectsUTF16AndNeverBreaksACharacter() {
        let prefix = String(repeating: "a", count: 119)
        var p = project(["One"])
        p.addChapter(at: 0, title: prefix + "🙂")
        #expect(p.chapters.first?.title == prefix)
        p.renameChapter(at: 0, to: String(repeating: "🙂", count: 61))
        #expect(p.chapters.first?.title == String(repeating: "🙂", count: 60))
    }

    @Test func uploadLanguageAcceptsRecognitionAndLegacyLocaleIdentifiers() throws {
        for (locale, expected) in [("en_US", "en-US"), ("zh-Hans-CN", "zh-Hans-CN"), ("ja-JP", "ja-JP"),
                                   ("fr_CA@calendar=gregorian", "fr-CA"), ("de_123456789", "de"),
                                   ("en_US.UTF-8", "en"), ("", "und"), ("@calendar=test", "und"),
                                   ("1x_9", "und"), ("日本語", "und")] {
            var p = project(["Hello"])
            p.transcript = Transcript(locale: locale, trackIDs: [0], texts: ["Hello"], times: [0, 1])
            let document = try #require(p.shareTranscript())
            #expect(document.lang == expected)
            #expect(p.transcript?.locale == locale)
        }
    }
}
