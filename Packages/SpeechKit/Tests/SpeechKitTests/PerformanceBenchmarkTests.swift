import AVFoundation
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
        let clock = ContinuousClock()

        let sampleSRT = SRTCodec.serialize(cues, options: exportOpts)
        _ = SRTCodec.parse(sampleSRT, options: importOpts)

        let t0 = clock.now
        var serializedBytes = 0
        for _ in 0..<iterations {
            let s = SRTCodec.serialize(cues, options: exportOpts)
            serializedBytes += s.utf8.count
        }
        let serializeElapsed = clock.now - t0
        let serMs = Double(serializeElapsed.components.seconds) * 1000.0 + Double(serializeElapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][SpeechKit] SRTCodec.serialize(3000 bilingual cues x%d): %.3f ms (%.3f ms/pass, bytes=%d)", iterations, serMs, serMs / Double(iterations), serializedBytes / iterations))

        let t1 = clock.now
        var parsedCount = 0
        for _ in 0..<iterations {
            let p = SRTCodec.parse(sampleSRT, options: importOpts)
            parsedCount += p.count
        }
        let parseElapsed = clock.now - t1
        let parseMs = Double(parseElapsed.components.seconds) * 1000.0 + Double(parseElapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][SpeechKit] SRTCodec.parse(3000 bilingual cues x%d): %.3f ms (%.3f ms/pass, cues=%d)", iterations, parseMs, parseMs / Double(iterations), parsedCount / iterations))
        #expect(parsedCount == 3000 * iterations)
    }

    @Test("Benchmark SubtitleCueSegmenter.segment on 15,000 transcript words")
    func benchmarkCueSegmentation() {
        let words = Self.makeTranscriptWords(count: 15_000)
        let iterations = 5
        let clock = ContinuousClock()

        _ = SubtitleCueSegmenter.segment(words: Array(words.prefix(500)))

        let start = clock.now
        var totalCues = 0
        for _ in 0..<iterations {
            totalCues += SubtitleCueSegmenter.segment(words: words).count
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        let wordsPerSec = Double(words.count * iterations) / (ms / 1000.0)
        print(String(format: "[BENCH][SpeechKit] SubtitleCueSegmenter.segment(15k words x%d): %.3f ms (%.3f ms/pass, %.0f words/s, cues=%d)", iterations, ms, ms / Double(iterations), wordsPerSec, totalCues / iterations))
        #expect(totalCues > 0)
    }

    @Test("Benchmark AcousticEditAnalyzer.estimateSilenceThreshold on 360,000 frames (1 hour)")
    func benchmarkEstimateSilenceThreshold() {
        let envelope = Self.makeEnvelope(frameCount: 360_000)
        let config = AcousticAnalysisConfig.default
        let iterations = 10
        let clock = ContinuousClock()

        _ = AcousticEditAnalyzer.estimateSilenceThreshold(envelopeDBFS: envelope, config: config)

        let start = clock.now
        var checksum: Double = 0
        for _ in 0..<iterations {
            let (floor, threshold) = AcousticEditAnalyzer.estimateSilenceThreshold(envelopeDBFS: envelope, config: config)
            checksum += Double(floor) + Double(threshold)
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][SpeechKit] estimateSilenceThreshold(360k frames x%d): %.3f ms (%.3f ms/pass, sum=%.2f)", iterations, ms, ms / Double(iterations), checksum))
        #expect(checksum < 0)
    }

    @Test("Benchmark AcousticEditAnalyzer.analyze on 360,000 frames + 15,000 words")
    func benchmarkAcousticAnalyzeFull() {
        let envelope = Self.makeEnvelope(frameCount: 360_000)
        let words = Self.makeTranscriptWords(count: 15_000)
        let analyzer = AcousticEditAnalyzer()
        let iterations = 5
        let clock = ContinuousClock()

        _ = analyzer.analyze(envelopeDBFS: Array(envelope.prefix(10_000)), frameDuration: 0.01, words: Array(words.prefix(500)))

        let start = clock.now
        var totalCandidates = 0
        for _ in 0..<iterations {
            let res = analyzer.analyze(envelopeDBFS: envelope, frameDuration: 0.01, words: words)
            totalCandidates += res.candidates.count
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][SpeechKit] AcousticEditAnalyzer.analyze(360k frames + 15k words x%d): %.3f ms (%.3f ms/pass, candidates=%d)", iterations, ms, ms / Double(iterations), totalCandidates / iterations))
        #expect(totalCandidates > 0)
    }

    @Test("Benchmark AcousticEditAnalyzer.analyze(mediaURL:) on 60s PCM WAV fixture")
    func benchmarkExtractEnvelopeFromWAV() async throws {
        // Generate a 60-second 16kHz mono WAV fixture once
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-bench-60s-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        let sampleRate: Double = 16_000
        let totalFrames = Int(60.0 * sampleRate) // 960,000 samples
        let fileSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let audioFile = try AVAudioFile(forWriting: url, settings: fileSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunkFrames = 32_000
        let pcmBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames))!
        pcmBuf.frameLength = AVAudioFrameCount(chunkFrames)
        let ptr = pcmBuf.floatChannelData![0]
        for chunk in 0..<(totalFrames / chunkFrames) {
            let isSilence = (chunk % 3 == 1)
            for i in 0..<chunkFrames {
                ptr[i] = isSilence ? 0 : 0.35 * Float(sin(2.0 * Double.pi * 440.0 * Double(i) / sampleRate))
            }
            try audioFile.write(from: pcmBuf)
        }
        audioFile.close()

        let analyzer = AcousticEditAnalyzer()
        _ = try await analyzer.analyze(mediaURL: url)

        let iterations = 5
        let clock = ContinuousClock()
        let start = clock.now
        var totalEnvelopeFrames = 0
        for _ in 0..<iterations {
            let res = try await analyzer.analyze(mediaURL: url)
            totalEnvelopeFrames += res.envelopeDBFS.count
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][SpeechKit] analyze(mediaURL: 60s WAV x%d): %.3f ms (%.3f ms/60s-file, frames=%d)", iterations, ms, ms / Double(iterations), totalEnvelopeFrames / iterations))
        #expect(totalEnvelopeFrames >= 5990 * iterations)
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
