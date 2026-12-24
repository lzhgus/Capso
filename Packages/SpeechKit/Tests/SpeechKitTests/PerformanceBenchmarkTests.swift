import AVFoundation
import CapsoTestSupport
import EditorKit
import Foundation
import Testing
import TranslationKit
@testable import SpeechKit

@Suite("SpeechKit Performance Benchmarks", .serialized)
struct SpeechKitPerformanceBenchmarkTests {
    private static func makeBilingualCues(count: Int) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        cues.reserveCapacity(count)
        for i in 0..<count {
            let start = Double(i) * 2.4 + 0.125
            let end = start + 2.15
            cues.append(
                SubtitleCue(
                    startTime: start,
                    endTime: end,
                    primaryText: "Welcome to Capso segment \(i), demonstrating fast subtitle export.",
                    secondaryText: "欢迎来到 Capso 第 \(i) 段，展示极速双语字幕导出功能。"
                )
            )
        }
        return cues
    }

    private static func makeTranscriptWords(count: Int) -> [TranscriptWord] {
        let enVocab = [
            "Capso", "records", "your", "screen", "locally", "with", "fast",
            "hardware", "acceleration,", "clean", "subtitles,", "and", "smart",
            "editing.", "um", "uh", "we", "should", "ship", "this",
        ]
        let zhVocab = [
            "今天", "我们", "一起", "测试", "本地", "语音", "识别", "字幕",
            "自动", "断句，", "以及", "智能", "剪辑。", "嗯", "那个",
        ]
        var words: [TranscriptWord] = []
        words.reserveCapacity(count)
        var t: TimeInterval = 0
        for i in 0..<count {
            let text = (i % 3 == 0) ? zhVocab[i % zhVocab.count] : enVocab[i % enVocab.count]
            let gap: TimeInterval = (i % 37 == 0) ? 0.65 : 0.04
            let dur: TimeInterval = 0.22
            t += gap
            words.append(TranscriptWord(text: text, startTime: t, endTime: t + dur, confidence: 0.94))
            t += dur
        }
        return words
    }

    private static func makeEnvelope(frameCount: Int) -> [Float] {
        // Simulates a 1-hour recording at 10ms frames (360,000 frames) with speech bursts and silence pauses.
        var envelope = [Float](repeating: -14.0, count: frameCount)
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        for i in 0..<frameCount {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let jitter = Float((seed >> 33) & 0xFF) / 255.0
            let phase = i % 500
            if phase >= 380 {
                // 1.2s silence pause around -58..-52 dBFS
                envelope[i] = -58.0 + jitter * 6.0
            } else {
                // Speech energy around -22..-8 dBFS
                envelope[i] = -22.0 + jitter * 14.0
            }
        }
        return envelope
    }

    @Test("Benchmark SRTCodec.serialize and SRTCodec.parse on 3,000 bilingual cues")
    func benchmarkSRTCodecRoundTrip() {
        let cues = Self.makeBilingualCues(count: 3000)
        let exportOpts = SRTExportOptions(mode: .bilingualStacked, lineEnding: "\r\n", includeBOM: true)
        let importOpts = SRTImportOptions(parseBilingualLines: true)
        let iterations = 5

        let sampleSRT = SRTCodec.serialize(cues, options: exportOpts)
        var serializedByteCounts: [Int] = []
        serializedByteCounts.reserveCapacity(1 + iterations)
        let serMedianUs = measureMedianMicroseconds(warmup: 1, iterations: iterations) {
            let s = SRTCodec.serialize(cues, options: exportOpts)
            serializedByteCounts.append(s.utf8.count)
            blackBox(s)
        }
        print(String(format: "[BENCH][SpeechKit] SRTCodec.serialize(3000 bilingual cues x%d): %.3f ms/pass (bytes=%d)", iterations, serMedianUs / 1_000.0, serializedByteCounts.last ?? 0))
        #expect(serializedByteCounts.count == 1 + iterations)
        #expect(serializedByteCounts.allSatisfy { $0 > 0 })

        var parsedCounts: [Int] = []
        parsedCounts.reserveCapacity(1 + iterations)
        let parseMedianUs = measureMedianMicroseconds(warmup: 1, iterations: iterations) {
            let p = SRTCodec.parse(sampleSRT, options: importOpts)
            parsedCounts.append(p.count)
            blackBox(p)
        }
        print(String(format: "[BENCH][SpeechKit] SRTCodec.parse(3000 bilingual cues x%d): %.3f ms/pass (cues=%d)", iterations, parseMedianUs / 1_000.0, parsedCounts.last ?? 0))
        #expect(parsedCounts.count == 1 + iterations)
        #expect(parsedCounts.allSatisfy { $0 == 3000 })
    }

    @Test("Benchmark SubtitleCueSegmenter.segment on 15,000 transcript words")
    func benchmarkCueSegmentation() {
        let words = Self.makeTranscriptWords(count: 15_000)
        let iterations = 5

        let warmupCues = SubtitleCueSegmenter.segment(words: Array(words.prefix(500)))
        #expect(!warmupCues.isEmpty)

        var cueCounts: [Int] = []
        cueCounts.reserveCapacity(iterations)
        let medianUs = measureMedianMicroseconds(warmup: 0, iterations: iterations) {
            let cues = SubtitleCueSegmenter.segment(words: words)
            cueCounts.append(cues.count)
            blackBox(cues)
        }
        let msPerPass = medianUs / 1_000.0
        let wordsPerSec = Double(words.count) / max(msPerPass / 1_000.0, 1e-9)
        print(String(format: "[BENCH][SpeechKit] SubtitleCueSegmenter.segment(15k words x%d): %.3f ms/pass (%.0f words/s, cues=%d)", iterations, msPerPass, wordsPerSec, cueCounts.last ?? 0))
        #expect(cueCounts.count == iterations)
        #expect(cueCounts.allSatisfy { $0 > 0 })
    }

    @Test("Benchmark AcousticEditAnalyzer.estimateSilenceThreshold on 360,000 frames (1 hour)")
    func benchmarkEstimateSilenceThreshold() {
        let envelope = Self.makeEnvelope(frameCount: 360_000)
        let config = AcousticAnalysisConfig.default
        let iterations = 10

        var checksums: [Double] = []
        checksums.reserveCapacity(1 + iterations)
        let medianUs = measureMedianMicroseconds(warmup: 1, iterations: iterations) {
            let (floor, threshold) = AcousticEditAnalyzer.estimateSilenceThreshold(envelopeDBFS: envelope, config: config)
            checksums.append(Double(floor) + Double(threshold))
        }
        let totalChecksum = checksums.reduce(0, +)
        blackBox(totalChecksum)
        print(String(format: "[BENCH][SpeechKit] estimateSilenceThreshold(360k frames x%d): %.3f ms/pass (sum=%.2f)", iterations, medianUs / 1_000.0, totalChecksum))
        #expect(checksums.count == 1 + iterations)
        #expect(checksums.allSatisfy { $0 < 0 })
    }

    @Test("Benchmark AcousticEditAnalyzer.analyze on 360,000 frames + 15,000 words")
    func benchmarkAcousticAnalyzeFull() {
        let envelope = Self.makeEnvelope(frameCount: 360_000)
        let words = Self.makeTranscriptWords(count: 15_000)
        let analyzer = AcousticEditAnalyzer()
        let iterations = 5

        let warmupResult = analyzer.analyze(
            envelopeDBFS: Array(envelope.prefix(10_000)),
            frameDuration: 0.01,
            words: Array(words.prefix(500))
        )
        #expect(!warmupResult.candidates.isEmpty)

        var candidateCounts: [Int] = []
        candidateCounts.reserveCapacity(iterations)
        let medianUs = measureMedianMicroseconds(warmup: 0, iterations: iterations) {
            let res = analyzer.analyze(envelopeDBFS: envelope, frameDuration: 0.01, words: words)
            candidateCounts.append(res.candidates.count)
            blackBox(res)
        }
        print(String(format: "[BENCH][SpeechKit] AcousticEditAnalyzer.analyze(360k frames + 15k words x%d): %.3f ms/pass (candidates=%d)", iterations, medianUs / 1_000.0, candidateCounts.last ?? 0))
        #expect(candidateCounts.count == iterations)
        #expect(candidateCounts.allSatisfy { $0 > 0 })
    }

    @Test("Benchmark AcousticEditAnalyzer.analyze(mediaURL:) on 60s PCM WAV fixture")
    func benchmarkExtractEnvelopeFromWAV() async throws {
        try await withTemporaryDirectory(prefix: "capso-bench-60s") { dir in
            // Generate a 60-second 16kHz mono WAV fixture (30 x 2s chunks alternating tone & silence).
            let segments = (0..<30).map { chunk -> AudioToneSegment in
                chunk % 3 == 1
                    ? .silence(duration: 2.0)
                    : .tone(duration: 2.0, frequency: 440, amplitude: 0.35)
            }
            let url = try makeWAVFile(
                url: dir.url(named: "bench-60s.wav"),
                sampleRate: 16_000,
                channels: 1,
                segments: segments
            )

            let analyzer = AcousticEditAnalyzer()
            let iterations = 5
            var envelopeFrameCounts: [Int] = []
            envelopeFrameCounts.reserveCapacity(1 + iterations)
            let medianUs = try await measureMedianMicroseconds(warmup: 1, iterations: iterations) {
                let res = try await analyzer.analyze(mediaURL: url)
                envelopeFrameCounts.append(res.envelopeDBFS.count)
                blackBox(res)
            }
            print(String(format: "[BENCH][SpeechKit] analyze(mediaURL: 60s WAV x%d): %.3f ms/60s-file (frames=%d)", iterations, medianUs / 1_000.0, envelopeFrameCounts.last ?? 0))
            #expect(envelopeFrameCounts.count == 1 + iterations)
            #expect(envelopeFrameCounts.allSatisfy { $0 >= 5990 })
        }
    }

    // MARK: - Differential & Edge-Case Correctness Tests

    @Test("Differential: estimateSilenceThreshold matches full-sort oracle bit-for-bit")
    func differentialEstimateSilenceThresholdMatchesSortOracle() {
        func oracle(_ envelope: [Float], config: AcousticAnalysisConfig) -> (Float, Float) {
            guard !envelope.isEmpty else {
                return (-120.0, config.fixedSilenceThresholdDBFS ?? config.minAdaptiveThresholdDBFS)
            }
            let sorted = envelope.sorted()
            let noiseIdx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * 0.15)))
            let speechIdx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * 0.90)))
            let noiseFloor = sorted[noiseIdx]
            let speechPeak = sorted[speechIdx]
            if let fixed = config.fixedSilenceThresholdDBFS {
                return (noiseFloor, fixed)
            }
            if speechPeak - noiseFloor < 6.0 {
                if speechPeak <= config.minAdaptiveThresholdDBFS {
                    return (noiseFloor, config.minAdaptiveThresholdDBFS)
                }
                return (noiseFloor, noiseFloor - 6.0)
            }
            let raw = noiseFloor + config.adaptiveNoiseMarginDB
            let capped = min(raw, speechPeak - 6.0)
            let clamped = min(config.maxAdaptiveThresholdDBFS, max(config.minAdaptiveThresholdDBFS, capped))
            return (noiseFloor, clamped)
        }

        let config = AcousticAnalysisConfig.default
        var seed: UInt64 = 0xDEAD_BEEF_CAFE_0001
        func nextUnit() -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Float((seed >> 11) & 0x1F_FFFF) / Float(0x20_0000)
        }

        let specialCases: [[Float]] = [
            [],
            [-40.0],
            [Float](repeating: -120.0, count: 500),
            [Float](repeating: -10.0, count: 500),
            (0..<300).map { -150.0 + Float($0) * 0.6 },
            (0..<500).map { -45.05 + Float($0 % 10) * 0.005 },
        ]
        for env in specialCases {
            let actual = AcousticEditAnalyzer.estimateSilenceThreshold(envelopeDBFS: env, config: config)
            let expected = oracle(env, config: config)
            #expect(actual.noiseFloor == expected.0)
            #expect(actual.threshold == expected.1)
        }

        for trial in 0..<40 {
            let count = 100 + (trial * 97) % 2000
            var env = [Float](repeating: 0, count: count)
            for i in 0..<count {
                env[i] = (nextUnit() < 0.3) ? (-120.0 + nextUnit() * 70.0) : (-40.0 + nextUnit() * 45.0)
            }
            let actual = AcousticEditAnalyzer.estimateSilenceThreshold(envelopeDBFS: env, config: config)
            let expected = oracle(env, config: config)
            #expect(actual.noiseFloor == expected.0, "noiseFloor mismatch on trial \(trial)")
            #expect(actual.threshold == expected.1, "threshold mismatch on trial \(trial)")
        }
    }

    @Test("Edge cases: SRTCodec handles >=100h timestamps, lone CR, and malformed tokens")
    func srtCodecEdgeCases() {
        #expect(SRTCodec.formatTimestamp(105 * 3600 + 2 * 60 + 3.004) == "105:02:03,004")
        #expect(abs((SRTCodec.parseTimestamp("105:02:03,004") ?? -1) - (105 * 3600 + 2 * 60 + 3.004)) < 1e-6)
        #expect(abs((SRTCodec.parseTimestamp("00:00:01.5") ?? -1) - 1.5) < 1e-6)
        #expect(abs((SRTCodec.parseTimestamp("00:00:01,25") ?? -1) - 1.25) < 1e-6)
        #expect(SRTCodec.parseTimestamp("00:00:01,000abc") == nil)
        #expect(SRTCodec.parseTimestamp("00:00:01,1234") == nil)
        #expect(SRTCodec.parseTimestamp("00:60:00,000") == nil)
        #expect(SRTCodec.parseTimestamp("00:00:60,000") == nil)

        let crSRT = "1\r00:00:01,000 --> 00:00:02,000\rHello CR\r\r2\r00:00:03,000 --> 00:00:04,000\rSecond CR\r"
        let parsed = SRTCodec.parse(crSRT)
        #expect(parsed.count == 2)
        #expect(parsed[0].primaryText == "Hello CR")
        #expect(parsed[1].primaryText == "Second CR")
    }

    @Test("Benchmark BEFORE vs AFTER: SubtitleTranslator sequential vs deduplicated concurrent batching")
    func benchmarkSubtitleTranslatorBeforeVsAfter() async throws {
        struct BenchSession: TranslationSessioning {
            let perBatchDelayNs: UInt64
            func translate(_ sources: [String], from: String?, to target: String) async throws -> TranslationSessionResult {
                try await Task.sleep(nanoseconds: perBatchDelayNs)
                return TranslationSessionResult(
                    translations: sources.map { "[\(target)] \($0)" },
                    detectedSource: "en"
                )
            }
            func status(from: String, to: String) async -> LanguagePairStatus { .installed }
        }

        // 360 cues (~15 min video): ~50% repeated conversational phrases, 50% unique lines.
        let repeatedPhrases = [
            "Okay.", "Thank you.", "[Music]", "Right.", "Yeah.",
            "Got it.", "Let's go.", "Sounds good.", "One second.", "Thanks!",
        ]
        var cues: [SubtitleCue] = []
        cues.reserveCapacity(360)
        for i in 0..<360 {
            let text = (i % 2 == 0)
                ? repeatedPhrases[(i / 2) % repeatedPhrases.count]
                : "Unique narrated subtitle cue number \(i) explaining the workflow."
            cues.append(SubtitleCue(startTime: Double(i) * 2.5, endTime: Double(i) * 2.5 + 2.0, primaryText: text))
        }

        let session = BenchSession(perBatchDelayNs: 15_000_000) // 15 ms per batch call
        let translator = SubtitleTranslator(session: session, batchSize: 30)
        let clock = ContinuousClock()

        let tBefore = clock.now
        let beforeRes = try await translator.translate(
            cues: cues,
            from: "en",
            to: "zh-Hans"
        )
        let beforeElapsed = clock.now - tBefore
        let beforeMs = Double(beforeElapsed.components.seconds) * 1000.0 + Double(beforeElapsed.components.attoseconds) / 1e15

        let tAfter = clock.now
        let afterRes = try await translator.translate(
            cues: cues,
            from: "en",
            to: "zh-Hans",
            options: .highThroughput
        )
        let afterElapsed = clock.now - tAfter
        let afterMs = Double(afterElapsed.components.seconds) * 1000.0 + Double(afterElapsed.components.attoseconds) / 1e15
        let speedup = beforeMs / max(afterMs, 1e-6)

        print(String(format: "[BENCH][SpeechKit] SubtitleTranslator(360 cues, 15ms/batch) BEFORE seq: %.2f ms | AFTER dedup+concurrent(4): %.2f ms | speedup: %.2fx", beforeMs, afterMs, speedup))
        #expect(afterRes == beforeRes)
    }
}
