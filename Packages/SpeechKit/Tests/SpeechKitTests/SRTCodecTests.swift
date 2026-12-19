// Packages/SpeechKit/Tests/SpeechKitTests/SRTCodecTests.swift

import EditorKit
import Foundation
import Testing
@testable import SpeechKit

@Suite("SRTCodec")
struct SRTCodecTests {
    @Test("formats timestamps accurately without 1000ms overflow")
    func timestampFormattingEdgeCases() {
        #expect(SRTCodec.formatTimestamp(0) == "00:00:00,000")
        #expect(SRTCodec.formatTimestamp(-5) == "00:00:00,000")
        #expect(SRTCodec.formatTimestamp(1.9999) == "00:00:02,000")
        #expect(SRTCodec.formatTimestamp(3661.256) == "01:01:01,256")
    }

    @Test("single-language SRT round-trip preserves order, timing, and text")
    func singleLanguageRoundTrip() throws {
        let cues = [
            SubtitleCue(startTime: 0.25, endTime: 2.1, primaryText: "Welcome to Capso."),
            SubtitleCue(startTime: 2.5, endTime: 5.005, primaryText: "本地语音识别字幕测试。"),
            SubtitleCue(startTime: 61.125, endTime: 65.999, primaryText: "Line one\nLine two"),
        ]

        let serialized = SRTCodec.serialize(cues)
        let parsed = SRTCodec.parse(serialized)

        #expect(parsed.count == 3)
        for (original, decoded) in zip(cues, parsed) {
            #expect(abs(original.startTime - decoded.startTime) < 0.002)
            #expect(abs(original.endTime - decoded.endTime) < 0.002)
            #expect(original.primaryText == decoded.primaryText)
            #expect(decoded.secondaryText == nil)
        }
    }

    @Test("bilingual stacked SRT export and import round-trip")
    func bilingualStackedRoundTrip() {
        let cues = [
            SubtitleCue(
                startTime: 0.0,
                endTime: 2.0,
                primaryText: "你好，欢迎使用 Capso。",
                secondaryText: "Hello, welcome to Capso."
            ),
            SubtitleCue(
                startTime: 2.5,
                endTime: 4.8,
                primaryText: "Only primary here",
                secondaryText: nil
            ),
        ]

        let srt = SRTCodec.serialize(cues, options: SRTExportOptions(mode: .bilingualStacked))
        let parsed = SRTCodec.parse(srt, options: SRTImportOptions(parseBilingualLines: true))

        #expect(parsed.count == 2)
        #expect(parsed[0].primaryText == "你好，欢迎使用 Capso。")
        #expect(parsed[0].secondaryText == "Hello, welcome to Capso.")
        #expect(parsed[1].primaryText == "Only primary here")
        #expect(parsed[1].secondaryText == nil)
    }

    @Test("handles UTF-8 BOM and CRLF line endings cleanly")
    func bomAndCRLFHandling() throws {
        let cues = [
            SubtitleCue(startTime: 0.5, endTime: 1.75, primaryText: "First cue"),
            SubtitleCue(startTime: 2.0, endTime: 3.5, primaryText: "Second cue"),
        ]

        let data = SRTCodec.serializeData(
            cues,
            options: SRTExportOptions(mode: .primaryOnly, lineEnding: "\r\n", includeBOM: true)
        )
        #expect(data.starts(with: [0xEF, 0xBB, 0xBF]))

        let decodedFromData = try SRTCodec.parse(data: data)
        #expect(decodedFromData.count == 2)
        #expect(decodedFromData[0].primaryText == "First cue")
        #expect(decodedFromData[1].primaryText == "Second cue")

        let bomString = "\u{FEFF}1\r\n00:00:01,000 --> 00:00:02,500\r\nHello BOM\r\n\r\n"
        let decodedFromString = SRTCodec.parse(bomString)
        #expect(decodedFromString.count == 1)
        #expect(decodedFromString[0].primaryText == "Hello BOM")
        #expect(abs(decodedFromString[0].startTime - 1.0) < 1e-6)
        #expect(abs(decodedFromString[0].endTime - 2.5) < 1e-6)
    }

    @Test("resiliently parses malformed SRT while skipping broken blocks")
    func malformedInputResilience() {
        let messySRT = """
        garbage header without timing

        1
        00:00:01,000 --> 00:00:02,500 X1:100 X2:400
        Valid cue with trailing positioning tags

        2
        00:00:05,000 --> 00:00:03,000
        Reversed timestamp should be skipped

        3
        00:65:00,000 --> 00:66:00,000
        Out of range minutes should be skipped

        4
        00:00:04,000 --> 00:00:05,000

        00:00:06.250 --> 00:00:08.5
        Cue missing sequence number with dot separator

        notanumber
        00:00:09,000 --> 00:00:10,000
        Bad sequence number should be skipped
        """

        let parsed = SRTCodec.parse(messySRT)
        #expect(parsed.count == 2)
        #expect(parsed[0].primaryText == "Valid cue with trailing positioning tags")
        #expect(abs(parsed[0].startTime - 1.0) < 1e-6)
        #expect(abs(parsed[0].endTime - 2.5) < 1e-6)

        #expect(parsed[1].primaryText == "Cue missing sequence number with dot separator")
        #expect(abs(parsed[1].startTime - 6.25) < 1e-6)
        #expect(abs(parsed[1].endTime - 8.5) < 1e-6)
    }

    @Test("rejects invalid UTF-8 data with SRTCodecError.invalidUTF8Data")
    func invalidUTF8Throws() {
        let badData = Data([0xFF, 0xFE, 0x80, 0x81])
        #expect(throws: SRTCodecError.invalidUTF8Data) {
            _ = try SRTCodec.parse(data: badData)
        }
    }

    @Test("writes and reads SRT file on disk")
    func diskRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-srt-test-\(UUID().uuidString)")
            .appendingPathExtension("srt")
        defer { try? FileManager.default.removeItem(at: url) }

        let cues = [
            SubtitleCue(startTime: 1.2, endTime: 3.4, primaryText: "主字幕", secondaryText: "Secondary"),
        ]
        try SRTCodec.write(cues, to: url, options: SRTExportOptions(mode: .bilingualStacked, includeBOM: true))
        let loaded = try SRTCodec.read(from: url, options: SRTImportOptions(parseBilingualLines: true))
        #expect(loaded.count == 1)
        #expect(loaded[0].primaryText == "主字幕")
        #expect(loaded[0].secondaryText == "Secondary")
    }
}
