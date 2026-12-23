// Packages/SpeechKit/Tests/SpeechKitTests/UnifiedStreamingSpeechTests.swift

@preconcurrency import AVFoundation
import EditorKit
import Foundation
import os
import Testing
@testable import SpeechKit

private struct MockStreamingSpeechEngine: SpeechRecognitionEngine, StreamingSpeechRecognitionEngine {
    let words: [TranscriptWord]
    let formattedText: String
    let receivedFrames = OSAllocatedUnfairLock(initialState: 0)
    let bufferCount = OSAllocatedUnfairLock(initialState: 0)

    func recognize(
        audioFileURL: URL,
        options: SpeechTranscriptionOptions,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> SpeechRecognitionOutput {
        Issue.record("Legacy file-based recognize(audioFileURL:) should not be called when streaming is supported")
        return SpeechRecognitionOutput(words: words, formattedText: formattedText)
    }

    func recognize(
        stream: @escaping @Sendable (@escaping @Sendable (AVAudioPCMBuffer) -> Void) async throws -> StreamingPCMDecodeResult,
        options: SpeechTranscriptionOptions,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> (output: SpeechRecognitionOutput, decodeResult: StreamingPCMDecodeResult) {
        let decodeResult = try await stream { buffer in
            receivedFrames.withLock { $0 += Int(buffer.frameLength) }
            bufferCount.withLock { $0 += 1 }
        }
        progress?(0.5)
        progress?(1.0)
        return (SpeechRecognitionOutput(words: words, formattedText: formattedText), decodeResult)
    }
}

@Suite("Unified Streaming Speech & Single-Pass Envelope", .serialized)
struct UnifiedStreamingSpeechTests {
    private static func makeWAVFixture(
        sampleRate: Double = 48_000,
        channels: AVAudioChannelCount = 1,
        segments: [(duration: TimeInterval, amplitude: Float, frequency: Double)]
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-stream-test-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: Int(channels),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        )!
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        for seg in segments {
            let frames = Int((seg.duration * sampleRate).rounded())
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
            buf.frameLength = AVAudioFrameCount(frames)
            for ch in 0..<Int(channels) {
                let ptr = buf.floatChannelData![ch]
                for i in 0..<frames {
                    ptr[i] = seg.amplitude > 0
                        ? seg.amplitude * Float(sin(2.0 * .pi * seg.frequency * Double(i) / sampleRate))
                        : 0
                }
            }
            try file.write(from: buf)
        }
        file.close()
        return url
    }

    private static func makeAACFixture(duration: TimeInterval) async throws -> URL {
        let wavURL = try makeWAVFixture(
            sampleRate: 48_000,
            channels: 2,
            segments: (0..<Int(duration / 3.0)).flatMap { _ in
                [
                    (duration: 1.5, amplitude: Float(0.35), frequency: 440.0),
                    (duration: 1.5, amplitude: Float(0.0), frequency: 0.0),
                ]
            }
        )
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let m4aURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-stream-bench-\(UUID().uuidString).m4a")
        let asset = AVURLAsset(url: wavURL)
        let session = try #require(AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A))
        try await session.export(to: m4aURL, as: .m4a)
        return m4aURL
    }

    @Test("streamMono16kAudio produces bit-for-bit identical 10ms RMS envelope to AcousticEditAnalyzer")
    func streamingEnvelopeMatchesAcousticAnalyzerBitForBit() async throws {
        let wavURL = try Self.makeWAVFixture(
            sampleRate: 48_000,
            channels: 2,
            segments: [
                (0.8, 0.35, 440),
                (1.2, 0.0, 0),
                (0.8, 0.25, 660),
            ]
        )
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let analyzer = AcousticEditAnalyzer()
        let baseline = try await analyzer.analyze(mediaURL: wavURL)

        let streamedFrames = OSAllocatedUnfairLock(initialState: 0)
        let extractor = AVAudioTrackExtractor()
        let decodeResult = try await extractor.streamMono16kAudio(
            from: wavURL,
            selection: .microphone,
            captureEnvelope: true,
            envelopeFrameDuration: 0.01
        ) { buffer in
            #expect(buffer.format.sampleRate == 16_000.0)
            #expect(buffer.format.channelCount == 1)
            streamedFrames.withLock { $0 += Int(buffer.frameLength) }
        }

        #expect(streamedFrames.withLock { $0 } == decodeResult.totalSamplesRead)
        #expect(decodeResult.envelopeDBFS == baseline.envelopeDBFS)

        let fromStream = analyzer.analyze(decodeResult: decodeResult)
        #expect(fromStream.candidates.count == baseline.candidates.count)
        for (a, b) in zip(fromStream.candidates, baseline.candidates) {
            #expect(a.kind == b.kind)
            #expect(abs(a.startTime - b.startTime) < 1e-6)
            #expect(abs(a.endTime - b.endTime) < 1e-6)
        }
    }

    @Test("transcribeAndAnalyzeAcoustics runs ONE single AVAssetReader pass with zero temp WAV files")
    func singlePassTranscribeAndAnalyzeAcoustics() async throws {
        let wavURL = try Self.makeWAVFixture(
            sampleRate: 16_000,
            channels: 1,
            segments: [
                (0.6, 0.4, 440),
                (1.0, 0.0, 0),
                (0.6, 0.4, 440),
            ]
        )
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let tempDir = FileManager.default.temporaryDirectory
        let wavFilesBefore = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path))?
                .filter { $0.hasPrefix("capso-speech-") && $0.hasSuffix(".wav") } ?? []
        )

        let executor = SpeechPCMExecutor(maxConcurrentOperations: 2)
        let extractor = AVAudioTrackExtractor(pcmExecutor: executor)
        let words = [
            TranscriptWord(text: "um", startTime: 0.05, endTime: 0.25),
            TranscriptWord(text: "hello", startTime: 0.30, endTime: 0.55),
            TranscriptWord(text: "world.", startTime: 1.70, endTime: 2.10),
        ]
        let mockEngine = MockStreamingSpeechEngine(words: words, formattedText: "um hello world.")
        let transcriber = LocalSpeechTranscriber(extractor: extractor, engine: mockEngine)

        let (transcription, acoustic) = try await transcriber.transcribeAndAnalyzeAcoustics(
            mediaURL: wavURL,
            transcriptionOptions: SpeechTranscriptionOptions(localeIdentifier: "en-US"),
            acousticConfig: AcousticAnalysisConfig(detectSilencePauses: true, detectFillerWords: true, detectRepeatedTakes: false)
        )

        let wavFilesAfter = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path))?
                .filter { $0.hasPrefix("capso-speech-") && $0.hasSuffix(".wav") } ?? []
        )
        #expect(wavFilesAfter == wavFilesBefore, "Streaming path must never create capso-speech-*.wav temp files")

        // Verify SpeechPCMExecutor executed exactly 1 PCM decode pass for BOTH transcription + acoustics.
        let stats = await executor.stats()
        #expect(stats.totalExecutedOperations == 1)
        #expect(mockEngine.receivedFrames.withLock { $0 } >= 34_000)
        #expect(transcription.words.count == 3)
        #expect(acoustic.candidates.contains { $0.kind == .silencePause })
        #expect(acoustic.candidates.contains { $0.kind == .fillerWord })
    }

    @Test("Mix-aware streamMono16kAudio respects AudioTrackMix mutes and throws noAudioTrack when all muted")
    func mixAwareStreaming() async throws {
        let wavURL = try Self.makeWAVFixture(
            sampleRate: 48_000,
            channels: 1,
            segments: [(0.5, 0.4, 440)]
        )
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let extractor = AVAudioTrackExtractor()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let res = try await extractor.streamMono16kAudio(
            from: wavURL,
            audioTracks: [AudioTrackMix(id: 0, label: "Audio", volume: 0.5, isMuted: false)],
            captureEnvelope: true
        ) { buf in
            count.withLock { $0 += Int(buf.frameLength) }
        }
        #expect(count.withLock { $0 } > 7_000)
        #expect(!res.envelopeDBFS.isEmpty)

        await #expect(throws: SpeechTranscriptionError.noAudioTrack) {
            _ = try await extractor.streamMono16kAudio(
                from: wavURL,
                audioTracks: [AudioTrackMix(id: 0, label: "Audio", volume: 1.0, isMuted: true)]
            ) { _ in }
        }
    }

    @Test("AcousticEditAnalyzer.analyze(unifiedAudio:) reuses EditorKit UnifiedAudioAnalyzer envelope with zero extra decode")
    func analyzeFromUnifiedAudioResult() async throws {
        let wavURL = try Self.makeWAVFixture(
            sampleRate: 48_000,
            channels: 1,
            segments: [
                (0.7, 0.35, 440),
                (1.1, 0.0, 0),
                (0.7, 0.35, 440),
            ]
        )
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let unified = try await UnifiedAudioAnalyzer.analyze(url: wavURL)
        let acoustic = AcousticEditAnalyzer().analyze(unifiedAudio: unified)
        let silenceCuts = acoustic.candidates.filter { $0.kind == .silencePause }
        #expect(silenceCuts.count == 1)
        #expect(abs(silenceCuts[0].startTime - 0.78) < 0.08)
        #expect(abs(silenceCuts[0].endTime - 1.72) < 0.08)
    }

    @Test("Benchmark BEFORE (WAV extract + readback + 2nd decode for acoustics) vs AFTER (1-pass streaming + envelope) on 30s AAC")
    func benchmarkLegacyTwoPassWithDiskWAVVsUnifiedStreaming() async throws {
        let m4aURL = try await Self.makeAACFixture(duration: 30.0)
        defer { try? FileManager.default.removeItem(at: m4aURL) }

        let extractor = AVAudioTrackExtractor()
        let analyzer = AcousticEditAnalyzer()

        // Warmup
        _ = try await extractor.streamMono16kAudio(from: m4aURL, selection: .microphone, captureEnvelope: true) { _ in }

        let iterations = 3
        let clock = ContinuousClock()

        // BEFORE: extract temp 16-bit WAV to disk + read back PCM (simulating SFSpeechURLRecognitionRequest) + delete + 2nd AVAssetReader pass for AcousticEditAnalyzer
        let beforeStart = clock.now
        var beforeFrames = 0
        for _ in 0..<iterations {
            let wavURL = try await extractor.extractMono16kAudio(from: m4aURL, selection: .microphone)
            defer { try? FileManager.default.removeItem(at: wavURL) }
            let readFile = try AVAudioFile(forReading: wavURL)
            let chunk = AVAudioPCMBuffer(pcmFormat: readFile.processingFormat, frameCapacity: 8192)!
            while readFile.framePosition < readFile.length {
                try readFile.read(into: chunk)
                if chunk.frameLength == 0 { break }
                beforeFrames &+= Int(chunk.frameLength)
            }
            let acoustic = try await analyzer.analyze(mediaURL: m4aURL)
            beforeFrames &+= acoustic.envelopeDBFS.count
        }
        let beforeElapsed = clock.now - beforeStart
        let beforeMs = (Double(beforeElapsed.components.seconds) * 1000.0 + Double(beforeElapsed.components.attoseconds) / 1e15) / Double(iterations)

        // AFTER: 1-pass streaming AVAudioPCMBuffer + simultaneous 10ms vDSP RMS envelope + pure acoustic analysis (zero temp WAV I/O, zero 2nd decode)
        let afterStart = clock.now
        var afterFrames = 0
        for _ in 0..<iterations {
            let streamed = OSAllocatedUnfairLock(initialState: 0)
            let decodeResult = try await extractor.streamMono16kAudio(
                from: m4aURL,
                selection: .microphone,
                captureEnvelope: true
            ) { buf in
                streamed.withLock { $0 &+= Int(buf.frameLength) }
            }
            let acoustic = analyzer.analyze(decodeResult: decodeResult)
            afterFrames &+= streamed.withLock { $0 } &+ acoustic.envelopeDBFS.count
        }
        let afterElapsed = clock.now - afterStart
        let afterMs = (Double(afterElapsed.components.seconds) * 1000.0 + Double(afterElapsed.components.attoseconds) / 1e15) / Double(iterations)

        let speedup = beforeMs / max(afterMs, 0.001)
        print(String(format: "[BENCH][SpeechKit][UnifiedStream] 30s AAC (PCM stream + 10ms envelope + acoustic): BEFORE(WAV disk + 2-pass)=%.2f ms vs AFTER(1-pass stream)=%.2f ms (%.2fx speedup)", beforeMs, afterMs, speedup))
        #expect(beforeFrames > 0 && afterFrames > 0)
        #expect(afterMs < beforeMs)
    }
}
