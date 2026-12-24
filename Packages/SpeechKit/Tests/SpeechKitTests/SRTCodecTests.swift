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
    func bomAndCRLFHandling() {
        let cues = [
            SubtitleCue(startTime: 0.5, endTime: 1.75, primaryText: "First cue"),
            SubtitleCue(startTime: 2.0, endTime: 3.5, primaryText: "Second cue"),
        ]

        let serialized = SRTCodec.serialize(
            cues,
            options: SRTExportOptions(mode: .primaryOnly, lineEnding: "\r\n", includeBOM: true)
        )
        #expect(serialized.hasPrefix("\u{FEFF}"))
        #expect(serialized.contains("\r\n"))

        let decoded = SRTCodec.parse(serialized)
        #expect(decoded.count == 2)
        #expect(decoded[0].primaryText == "First cue")
        #expect(decoded[1].primaryText == "Second cue")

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

    @Test("rejects out-of-range huge hours, clamps extreme formatTimestamp/serialize inputs, and round-trips max supported timestamp")
    func hugeHoursDoNotOverflowTrap() throws {
        // Above maxSupportedHours (999_999) -> rejected cleanly so parse -> serialize can never overflow Int.
        #expect(SRTCodec.parseTimestamp("1000000:00:00,000") == nil)
        #expect(SRTCodec.parseTimestamp("99999999999999999:01:02,345") == nil)
        #expect(SRTCodec.parseTimestamp("99999999999999999999999:00:00,000") == nil)

        // SRT document containing huge timestamps skips those blocks cleanly.
        let hugeSRT = """
        1
        99999999999999999:01:02,345 --> 99999999999999999:01:05,000
        Overflow cue

        2
        00:00:01,000 --> 00:00:02,000
        Safe cue
        """
        let parsedHuge = SRTCodec.parse(hugeSRT)
        #expect(parsedHuge.count == 1)
        #expect(parsedHuge[0].primaryText == "Safe cue")

        // Extreme TimeInterval values in formatTimestamp and serialize must never trap.
        #expect(SRTCodec.formatTimestamp(.nan) == "00:00:00,000")
        #expect(SRTCodec.formatTimestamp(.infinity) == "00:00:00,000")
        #expect(SRTCodec.formatTimestamp(-.infinity) == "00:00:00,000")
        #expect(SRTCodec.formatTimestamp(Double.greatestFiniteMagnitude) == "999999:59:59,999")
        #expect(SRTCodec.formatTimestamp(3_600_000_000.0) == "999999:59:59,999")
        #expect(SRTCodec.formatTimestamp(1e20) == "999999:59:59,999")

        let extremeCue = SubtitleCue(startTime: 1e20, endTime: Double.greatestFiniteMagnitude, primaryText: "Clamped")
        let serializedExtreme = SRTCodec.serialize([extremeCue])
        #expect(serializedExtreme.contains("999999:59:59,999 --> 999999:59:59,999"))

        // Valid max timestamp round-trips parse -> serialize -> parse accurately.
        let maxTimestamp = "999999:59:59,999"
        let parsedMax = try #require(SRTCodec.parseTimestamp(maxTimestamp))
        #expect(SRTCodec.formatTimestamp(parsedMax) == maxTimestamp)

        let maxSRT = "1\n999999:59:58,500 --> 999999:59:59,999\nMax boundary cue\n"
        let parsedMaxCues = SRTCodec.parse(maxSRT)
        #expect(parsedMaxCues.count == 1)
        let reserialized = SRTCodec.serialize(parsedMaxCues)
        #expect(reserialized == maxSRT)
        let reparsed = SRTCodec.parse(reserialized)
        #expect(reparsed.count == 1)
        #expect(abs(reparsed[0].startTime - parsedMaxCues[0].startTime) < 1e-6)
        #expect(abs(reparsed[0].endTime - parsedMaxCues[0].endTime) < 1e-6)
        #expect(reparsed[0].primaryText == "Max boundary cue")
    }

    @Test("handles Unicode horizontal whitespace (U+3000, U+00A0) in separator lines, timestamps, and cue text")
    func unicodeHorizontalWhitespaceHandling() {
        let srt = [
            "\u{3000}1\u{00A0}",
            "\u{3000}00:00:01,000\u{3000}-->\u{00A0}00:00:02,500\u{3000}X1:100",
            "\u{3000}第一句字幕\u{00A0}",
            "\u{3000}\u{00A0}",
            "2",
            "00:00:03,000 --> 00:00:04,500",
            "第二句字幕",
        ].joined(separator: "\n")

        let parsed = SRTCodec.parse(srt)
        #expect(parsed.count == 2)
        #expect(parsed[0].primaryText == "第一句字幕")
        #expect(abs(parsed[0].startTime - 1.0) < 1e-6)
        #expect(abs(parsed[0].endTime - 2.5) < 1e-6)
        #expect(parsed[1].primaryText == "第二句字幕")
        #expect(abs(parsed[1].startTime - 3.0) < 1e-6)
        #expect(abs(parsed[1].endTime - 4.5) < 1e-6)
    }

    @Test("normalizes embedded CRLF and lone CR in primary and secondary text for both LF and CRLF outputs")
    func embeddedCRLFAndCRNormalization() {
        let cues = [
            SubtitleCue(
                startTime: 1.0,
                endTime: 3.0,
                primaryText: "Line 1\r\nLine 2\rLine 3",
                secondaryText: "译文一\r\n译文二\r译文三"
            ),
        ]

        // LF output must contain zero CR bytes (0x0D) and preserve all line breaks cleanly.
        let lfSRT = SRTCodec.serialize(
            cues,
            options: SRTExportOptions(mode: .bilingualStacked, lineEnding: "\n")
        )
        #expect(!lfSRT.utf8.contains(0x0D))
        #expect(lfSRT == "1\n00:00:01,000 --> 00:00:03,000\nLine 1\nLine 2\nLine 3\n译文一\n译文二\n译文三\n")

        // CRLF output must normalize every line break to CRLF without doubled CR (\r\r\n).
        let crlfSRT = SRTCodec.serialize(
            cues,
            options: SRTExportOptions(mode: .bilingualStacked, lineEnding: "\r\n")
        )
        #expect(!crlfSRT.contains("\r\r\n"))
        #expect(crlfSRT == "1\r\n00:00:01,000 --> 00:00:03,000\r\nLine 1\r\nLine 2\r\nLine 3\r\n译文一\r\n译文二\r\n译文三\r\n")

        // Parsing both outputs yields identical cues.
        let parsedLF = SRTCodec.parse(lfSRT, options: SRTImportOptions(parseBilingualLines: false))
        let parsedCRLF = SRTCodec.parse(crlfSRT, options: SRTImportOptions(parseBilingualLines: false))
        #expect(parsedLF.count == 1)
        #expect(parsedCRLF.count == 1)
        #expect(parsedLF[0].primaryText == "Line 1\nLine 2\nLine 3\n译文一\n译文二\n译文三")
        #expect(parsedCRLF[0].primaryText == parsedLF[0].primaryText)
    }
}
