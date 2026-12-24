// Packages/SpeechKit/Tests/SpeechKitTests/AcousticEditAnalyzerTests.swift

import AVFoundation
import EditorKit
import Foundation
import Testing
@testable import SpeechKit

@Suite("AcousticEditAnalyzer")
struct AcousticEditAnalyzerTests {
    // MARK: - Fixture Generators

    /// Writes a mono 16kHz 16-bit PCM audio fixture (.wav or .caf) constructed from timed segments.
    private func makeAudioFixture(
        fileExtension: String = "wav",
        sampleRate: Double = 16_000,
        segments: [(duration: TimeInterval, amplitude: Float, frequency: Double)]
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-acoustic-test-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)

        let fileSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]

        guard let processingFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "AcousticEditAnalyzerTests", code: 1)
        }

        let audioFile = try AVAudioFile(
            forWriting: url,
            settings: fileSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        var totalSamples: [Float] = []
        for segment in segments {
            let count = Int((segment.duration * sampleRate).rounded())
            for i in 0..<count {
                if segment.amplitude <= 0 {
                    totalSamples.append(0)
                } else {
                    let phase = 2.0 * Double.pi * segment.frequency * Double(i) / sampleRate
                    totalSamples.append(segment.amplitude * Float(sin(phase)))
                }
            }
        }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: processingFormat,
            frameCapacity: AVAudioFrameCount(totalSamples.count)
        ), let channelData = buffer.floatChannelData else {
            throw NSError(domain: "AcousticEditAnalyzerTests", code: 2)
        }

        buffer.frameLength = AVAudioFrameCount(totalSamples.count)
        totalSamples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                channelData[0].update(from: base, count: totalSamples.count)
            }
        }

        try audioFile.write(from: buffer)
        return url
    }

    // MARK: - Silence Pause Tests (Real WAV / CAF Fixtures)

    @Test("detects 1.2s silence gaps in synthetic PCM WAV fixture with exact 80ms padding")
    func detectsSilenceGapsWithPaddingInWAV() async throws {
        // Timeline:
        // 0.00 - 1.00: 440Hz tone (speech)
        // 1.00 - 2.20: 1.20s silence -> expected cut [1.08, 2.12]
        // 2.20 - 3.20: 440Hz tone (speech)
        // 3.20 - 3.50: 0.30s short pause (< 0.45s) -> MUST NOT cut
        // 3.50 - 4.50: 440Hz tone (speech)
        // 4.50 - 5.70: 1.20s silence -> expected cut [4.58, 5.62]
        // 5.70 - 6.70: 440Hz tone (speech)
        let wavURL = try makeAudioFixture(
            fileExtension: "wav",
            sampleRate: 16_000,
            segments: [
                (1.0, 0.5, 440),
                (1.2, 0.0, 0),
                (1.0, 0.5, 440),
                (0.3, 0.0, 0),
                (1.0, 0.5, 440),
                (1.2, 0.0, 0),
                (1.0, 0.5, 440),
            ]
        )
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let analyzer = AcousticEditAnalyzer()
        let result = try await analyzer.analyze(mediaURL: wavURL)

        let silenceCuts = result.candidates.filter { $0.kind == .silencePause }
        #expect(silenceCuts.count == 2)
        #expect(silenceCuts.allSatisfy { $0.isSelected })

        // First gap: [1.00, 2.20] with 80ms padding -> [1.08, 2.12]
        #expect(abs(silenceCuts[0].startTime - 1.08) <= 0.015)
        #expect(abs(silenceCuts[0].endTime - 2.12) <= 0.015)
        #expect(abs(silenceCuts[0].duration - 1.04) <= 0.02)

        // Second gap: [4.50, 5.70] with 80ms padding -> [4.58, 5.62]
        #expect(abs(silenceCuts[1].startTime - 4.58) <= 0.015)
        #expect(abs(silenceCuts[1].endTime - 5.62) <= 0.015)
        #expect(abs(silenceCuts[1].duration - 1.04) <= 0.02)

        // Envelope should have ~670 frames for 6.7s at 10ms resolution.
        #expect(result.envelopeDBFS.count >= 665 && result.envelopeDBFS.count <= 675)
    }

    @Test("adapts noise floor on CAF fixture with -46 dBFS room tone")
    func adaptsNoiseFloorOnRoomToneCAF() async throws {
        // -46 dBFS tone ≈ amplitude 0.007, speech burst ≈ amplitude 0.35 (~ -12 dBFS RMS)
        let cafURL = try makeAudioFixture(
            fileExtension: "caf",
            sampleRate: 16_000,
            segments: [
                (1.0, 0.35, 300),
                (1.2, 0.005, 60), // ~-49 dBFS room hum
                (1.0, 0.35, 300),
            ]
        )
        defer { try? FileManager.default.removeItem(at: cafURL) }

        let analyzer = AcousticEditAnalyzer()
        let result = try await analyzer.analyze(mediaURL: cafURL)

        let silenceCuts = result.candidates.filter { $0.kind == .silencePause }
        #expect(silenceCuts.count == 1)
        #expect(abs(silenceCuts[0].startTime - 1.08) <= 0.02)
        #expect(abs(silenceCuts[0].endTime - 2.12) <= 0.02)
        #expect(result.estimatedNoiseFloorDBFS < -42)
        #expect(result.silenceThresholdDBFS > result.estimatedNoiseFloorDBFS)
    }

    @Test("cross-references transcript words so quiet spoken words are not cut as silence")
    func spokenWordProtectsQuietRegion() {
        // 3.0s of low-energy frames (-90 dBFS) flanked by speech (-10 dBFS)
        var envelope = [Float](repeating: -10, count: 100) // 0.0 - 1.0
        envelope.append(contentsOf: [Float](repeating: -90, count: 200)) // 1.0 - 3.0
        envelope.append(contentsOf: [Float](repeating: -10, count: 100)) // 3.0 - 4.0

        // Quiet non-filler word right in the middle [1.7, 2.3] splits silence into two 0.7s spans.
        let words = [
            TranscriptWord(text: "whisper", startTime: 1.7, endTime: 2.3, confidence: 0.9),
        ]

        let analyzer = AcousticEditAnalyzer()
        let result = analyzer.analyze(envelopeDBFS: envelope, frameDuration: 0.01, words: words)

        let silenceCuts = result.candidates.filter { $0.kind == .silencePause }
        #expect(silenceCuts.count == 2)
        // Neither silence cut may overlap the spoken word [1.7, 2.3].
        for cut in silenceCuts {
            let overlapsWord = cut.startTime < 2.3 && cut.endTime > 1.7
            #expect(!overlapsWord)
        }
    }

    // MARK: - Filler Word & Repeated Take Detection

    @Test("detects Chinese and English filler words as opt-in candidates")
    func detectsZHAndENFillers() {
        let words: [TranscriptWord] = [
            TranscriptWord(text: "今天", startTime: 0.0, endTime: 0.3),
            TranscriptWord(text: "嗯，", startTime: 0.35, endTime: 0.55),
            TranscriptWord(text: "那个", startTime: 0.6, endTime: 0.85),
            TranscriptWord(text: "我们", startTime: 0.9, endTime: 1.2),
            TranscriptWord(text: "um", startTime: 1.3, endTime: 1.5),
            TranscriptWord(text: "uh,", startTime: 1.6, endTime: 1.8),
            TranscriptWord(text: "like", startTime: 1.9, endTime: 2.1),
            TranscriptWord(text: "testing", startTime: 2.2, endTime: 2.6),
            TranscriptWord(text: "呃", startTime: 2.7, endTime: 2.9),
            TranscriptWord(text: "啊", startTime: 3.0, endTime: 3.2),
        ]

        let analyzer = AcousticEditAnalyzer()
        let result = analyzer.analyze(
            envelopeDBFS: [Float](repeating: -12, count: 350),
            frameDuration: 0.01,
            words: words
        )

        let fillers = result.candidates.filter { $0.kind == .fillerWord }
        #expect(fillers.count == 7)
        #expect(fillers.allSatisfy { !$0.isSelected })
        #expect(fillers.compactMap(\.transcriptExcerpt) == ["嗯，", "那个", "um", "uh,", "like", "呃", "啊"])
        #expect(fillers.first?.label == "Filler: 嗯，")
        #expect(fillers.map(\.startTime) == [0.35, 0.6, 1.3, 1.6, 1.9, 2.7, 3.0])
    }

    @Test("token normalization preserves U+200B zero-width space boundaries instead of stripping them")
    func zeroWidthSpaceIsNotTreatedAsWhitespace() {
        let words: [TranscriptWord] = [
            TranscriptWord(text: "\u{200B}um\u{200B}", startTime: 0.0, endTime: 0.3),
            TranscriptWord(text: "  UM, ", startTime: 0.4, endTime: 0.7),
        ]

        let analyzer = AcousticEditAnalyzer()
        let result = analyzer.analyze(
            envelopeDBFS: [Float](repeating: -12, count: 100),
            frameDuration: 0.01,
            words: words
        )

        let fillers = result.candidates.filter { $0.kind == .fillerWord }
        #expect(fillers.count == 1)
        #expect(fillers.first?.transcriptExcerpt == "  UM, ")
    }

    @Test("detects adjacent repeated English and Chinese takes including filler-bridged restarts")
    func detectsRepeatedTakes() {
        let words: [TranscriptWord] = [
            // English exact restart: "let's check" repeated
            TranscriptWord(text: "let's", startTime: 0.0, endTime: 0.25),
            TranscriptWord(text: "check", startTime: 0.26, endTime: 0.50),
            TranscriptWord(text: "let's", startTime: 0.70, endTime: 0.95),
            TranscriptWord(text: "check", startTime: 0.96, endTime: 1.20),
            TranscriptWord(text: "this", startTime: 1.25, endTime: 1.45),
            // Filler-bridged restart: "we should" + "um" + "we should"
            TranscriptWord(text: "we", startTime: 2.0, endTime: 2.2),
            TranscriptWord(text: "should", startTime: 2.25, endTime: 2.5),
            TranscriptWord(text: "um", startTime: 2.55, endTime: 2.75),
            TranscriptWord(text: "we", startTime: 2.85, endTime: 3.05),
            TranscriptWord(text: "should", startTime: 3.1, endTime: 3.35),
            TranscriptWord(text: "ship", startTime: 3.4, endTime: 3.7),
            // Chinese repeated multi-character phrase token
            TranscriptWord(text: "今天我们", startTime: 4.0, endTime: 4.5),
            TranscriptWord(text: "今天我们", startTime: 4.6, endTime: 5.1),
            TranscriptWord(text: "发布新版本", startTime: 5.2, endTime: 5.8),
        ]

        let analyzer = AcousticEditAnalyzer()
        let result = analyzer.analyze(
            envelopeDBFS: [Float](repeating: -12, count: 600),
            frameDuration: 0.01,
            words: words
        )

        let repeats = result.candidates.filter { $0.kind == .repeatedTake }
        #expect(repeats.count == 3)
        #expect(repeats.allSatisfy { !$0.isSelected })
        #expect(repeats.first?.transcriptExcerpt == "let's check")
        #expect(repeats[1].transcriptExcerpt == "we should")
        #expect(repeats.last?.transcriptExcerpt == "今天我们")

        #expect(abs(repeats[0].startTime - 0.0) < 1e-6)
        #expect(abs(repeats[0].endTime - 0.50) < 1e-6)

        #expect(abs(repeats[1].startTime - 2.0) < 1e-6)
        #expect(abs(repeats[1].endTime - 2.75) < 1e-6)

        #expect(abs(repeats[2].startTime - 4.0) < 1e-6)
        #expect(abs(repeats[2].endTime - 4.5) < 1e-6)
    }

    // MARK: - TrimRegion Conversion

    @Test("converts selected candidates into merged TrimRegions and calculates total time saved")
    func convertsSelectedCandidatesToMergedTrimRegions() {
        let candidates: [AcousticCutCandidate] = [
            AcousticCutCandidate(kind: .silencePause, startTime: 1.0, endTime: 2.0, label: "S1", isSelected: true),
            // Overlaps/touches S1 within mergeGap (0.01s) -> should merge to [1.0, 2.4]
            AcousticCutCandidate(kind: .fillerWord, startTime: 2.01, endTime: 2.4, label: "F1", isSelected: true),
            // Unselected -> ignored
            AcousticCutCandidate(kind: .fillerWord, startTime: 3.0, endTime: 3.5, label: "F2", isSelected: false),
            // Selected beyond videoDuration -> clamped to 6.0
            AcousticCutCandidate(kind: .silencePause, startTime: 5.2, endTime: 6.5, label: "S2", isSelected: true),
        ]

        let existing = [
            TrimRegion(startTime: 4.0, endTime: 4.5),
        ]

        let converted = AcousticEditAnalyzer.makeTrimRegions(
            from: candidates,
            existingRegions: existing,
            videoDuration: 6.0
        )

        #expect(converted.trimRegions.count == 3)
        #expect(abs(converted.trimRegions[0].startTime - 1.0) < 1e-6)
        #expect(abs(converted.trimRegions[0].endTime - 2.4) < 1e-6)
        #expect(abs(converted.trimRegions[1].startTime - 4.0) < 1e-6)
        #expect(abs(converted.trimRegions[1].endTime - 4.5) < 1e-6)
        #expect(abs(converted.trimRegions[2].startTime - 5.2) < 1e-6)
        #expect(abs(converted.trimRegions[2].endTime - 6.0) < 1e-6)

        // 1.4 + 0.5 + 0.8 = 2.7s
        #expect(abs(converted.totalTimeSaved - 2.7) < 1e-6)
    }

    // MARK: - P0-5 & P1-23 Performance & Differential Regression Tests

    @Test("detectRepeatedTakes scales linearly on 10,000 words and preserves exact matches")
    func detectRepeatedTakesLinearOn10kWords() {
        var words: [TranscriptWord] = []
        words.reserveCapacity(10_050)

        var t: TimeInterval = 0
        var expectedRepeats = 0
        for i in 0..<10_000 {
            if i == 1_000 || i == 5_000 || i == 9_000 {
                // Inject exact 3-word repeated phrase: "we should ship" repeated twice
                let phrase = ["we", "should", "ship"]
                for token in phrase {
                    words.append(TranscriptWord(text: token, startTime: t, endTime: t + 0.15, confidence: 0.95))
                    t += 0.18
                }
                for token in phrase {
                    words.append(TranscriptWord(text: token, startTime: t, endTime: t + 0.15, confidence: 0.95))
                    t += 0.18
                }
                expectedRepeats += 1
            } else if i == 3_000 {
                // Inject filler-bridged repeat: "let's test" + "um" + "let's test"
                words.append(TranscriptWord(text: "let's", startTime: t, endTime: t + 0.15, confidence: 0.9))
                t += 0.18
                words.append(TranscriptWord(text: "test", startTime: t, endTime: t + 0.15, confidence: 0.9))
                t += 0.18
                words.append(TranscriptWord(text: "um", startTime: t, endTime: t + 0.15, confidence: 0.9))
                t += 0.18
                words.append(TranscriptWord(text: "let's", startTime: t, endTime: t + 0.15, confidence: 0.9))
                t += 0.18
                words.append(TranscriptWord(text: "test", startTime: t, endTime: t + 0.15, confidence: 0.9))
                t += 0.18
                expectedRepeats += 1
            } else {
                // Unique non-repeating token
                words.append(TranscriptWord(text: "word\(i)", startTime: t, endTime: t + 0.12, confidence: 0.95))
                t += 0.15
            }
        }

        var config = AcousticAnalysisConfig.default
        config.detectSilencePauses = false
        config.detectFillerWords = false
        let analyzer = AcousticEditAnalyzer()

        let clock = ContinuousClock()
        let start = clock.now
        let candidates = analyzer.analyze(envelopeDBFS: [], words: words, config: config)
            .candidates
            .filter { $0.kind == .repeatedTake }
        let elapsed = clock.now - start

        #expect(candidates.count == expectedRepeats)
        #expect(elapsed < .seconds(2), "10k-word repeated take detection should be linear O(N), took \(elapsed)")
    }

    @Test("subtractIntervals matches brute-force reference across edge cases and randomized inputs")
    func subtractIntervalsDifferentialAgainstOracle() {
        func referenceSubtract(
            _ intervals: [(TimeInterval, TimeInterval)],
            removing exclusions: [(TimeInterval, TimeInterval)]
        ) -> [(TimeInterval, TimeInterval)] {
            let valid = exclusions.filter { $0.1 > $0.0 }.sorted { $0.0 < $1.0 }
            guard !valid.isEmpty else { return intervals }
            var output: [(TimeInterval, TimeInterval)] = []
            for (intervalStart, intervalEnd) in intervals {
                guard intervalEnd > intervalStart else { continue }
                var pieces: [(TimeInterval, TimeInterval)] = [(intervalStart, intervalEnd)]
                for (exStart, exEnd) in valid {
                    var nextPieces: [(TimeInterval, TimeInterval)] = []
                    for (pStart, pEnd) in pieces {
                        if exEnd <= pStart || exStart >= pEnd {
                            nextPieces.append((pStart, pEnd))
                        } else {
                            if exStart > pStart { nextPieces.append((pStart, exStart)) }
                            if exEnd < pEnd { nextPieces.append((exEnd, pEnd)) }
                        }
                    }
                    pieces = nextPieces
                    if pieces.isEmpty { break }
                }
                output.append(contentsOf: pieces)
            }
            return output
        }

        func assertMatches(
            _ intervals: [(TimeInterval, TimeInterval)],
            _ exclusions: [(TimeInterval, TimeInterval)]
        ) {
            let actual = AcousticEditAnalyzer.subtractIntervals(intervals, removing: exclusions)
            let expected = referenceSubtract(intervals, removing: exclusions)
            #expect(actual.count == expected.count)
            for (a, b) in zip(actual, expected) {
                #expect(abs(a.0 - b.0) < 1e-9)
                #expect(abs(a.1 - b.1) < 1e-9)
            }
        }

        // Edge cases: spanning exclusion across 3 intervals, touching edges, nested, zero-length, unsorted.
        assertMatches(
            [(0.0, 2.0), (3.0, 5.0), (6.0, 8.0)],
            [(1.5, 6.5), (6.5, 6.5), (0.0, 0.5), (4.0, 4.5), (7.5, 9.0)]
        )
        assertMatches(
            [(1.0, 10.0)],
            [(5.0, 6.0), (2.0, 3.0), (2.5, 4.0), (1.0, 1.0), (9.5, 10.0)]
        )
        assertMatches([], [(1.0, 2.0)])
        assertMatches([(1.0, 2.0)], [])

        // Deterministic PRNG differential fuzzing (50 randomized scenarios).
        var seed: UInt64 = 0xCAFE_BABE_1234_5678
        func nextUnit() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double((seed >> 11) & 0x1F_FFFF) / Double(0x20_0000)
        }

        for _ in 0..<50 {
            var intervals: [(TimeInterval, TimeInterval)] = []
            var cursor = 0.0
            for _ in 0..<12 {
                cursor += 0.1 + nextUnit() * 1.5
                let len = 0.2 + nextUnit() * 3.0
                intervals.append((cursor, cursor + len))
                cursor += len
            }

            var exclusions: [(TimeInterval, TimeInterval)] = []
            for _ in 0..<25 {
                let start = nextUnit() * (cursor + 2.0)
                let len = nextUnit() * 4.0
                exclusions.append((start, start + len))
            }

            assertMatches(intervals, exclusions)
        }

        // Scale check: 1,000 silence intervals with 20,000 word exclusions must stay linear.
        let largeIntervals: [(TimeInterval, TimeInterval)] = (0..<1_000).map { i in
            (Double(i) * 2.0, Double(i) * 2.0 + 1.5)
        }
        let largeExclusions: [(TimeInterval, TimeInterval)] = (0..<20_000).map { j in
            let s = Double(j) * 0.1
            return (s, s + 0.04)
        }
        let clock = ContinuousClock()
        let t0 = clock.now
        let subtracted = AcousticEditAnalyzer.subtractIntervals(largeIntervals, removing: largeExclusions)
        let elapsed = clock.now - t0
        #expect(!subtracted.isEmpty)
        #expect(elapsed < .seconds(1), "subtractIntervals should run linearly on 20k exclusions, took \(elapsed)")
    }

    @Test("AcousticEditAnalyzer honors task cancellation cleanly during WAV analysis")
    func analyzeMediaURLHonorsCancellation() async throws {
        let wavURL = try makeAudioFixture(
            fileExtension: "wav",
            sampleRate: 16_000,
            segments: [(2.0, 0.3, 440)]
        )
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let task = Task {
            try await AcousticEditAnalyzer().analyze(mediaURL: wavURL)
        }
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError from cancelled AcousticEditAnalyzer.analyze")
        } catch is CancellationError {
            // Expected
        }
    }
}
