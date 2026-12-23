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

    // MARK: - Delayed-Start Track & Acoustic Fallback Regression Tests

    private static func makePCM16SampleBuffer(
        sampleRate: Double,
        duration: TimeInterval,
        ptsSeconds: TimeInterval,
        amplitude: Float,
        frequency: Double
    ) throws -> CMSampleBuffer {
        let frameCount = Int((duration * sampleRate).rounded())
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        #expect(fmtStatus == noErr)
        let formatDescription = try #require(formatDesc)

        var samples = [Int16](repeating: 0, count: frameCount)
        if amplitude > 0 {
            let peak = Double(Int16.max) * Double(amplitude)
            for i in 0..<frameCount {
                let val = sin(2.0 * .pi * frequency * Double(i) / sampleRate) * peak
                samples[i] = Int16(clamping: Int(val.rounded()))
            }
        }

        let byteCount = frameCount * MemoryLayout<Int16>.size
        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        #expect(allocStatus == kCMBlockBufferNoErr)
        let block = try #require(blockBuffer)
        let copyStatus = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        #expect(copyStatus == kCMBlockBufferNoErr)

        var sampleBuffer: CMSampleBuffer?
        let pts = CMTime(seconds: ptsSeconds, preferredTimescale: CMTimeScale(sampleRate))
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        #expect(sbStatus == noErr)
        return try #require(sampleBuffer)
    }

    private static func makeTwoTrackDelayedMicMOV(
        track0Duration: TimeInterval = 2.0,
        track0Amplitude: Float = 0.35,
        track1Delay: TimeInterval = 1.0,
        track1Duration: TimeInterval = 1.0,
        track1Amplitude: Float = 0.45
    ) async throws -> URL {
        let sampleRate = 16_000.0
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-delayed-mic-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        let input0 = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
        input0.expectsMediaDataInRealTime = false
        let input1 = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
        input1.expectsMediaDataInRealTime = false
        writer.add(input0)
        writer.add(input1)

        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let sb0 = try makePCM16SampleBuffer(
            sampleRate: sampleRate,
            duration: track0Duration,
            ptsSeconds: 0.0,
            amplitude: track0Amplitude,
            frequency: 880.0
        )
        let sb1 = try makePCM16SampleBuffer(
            sampleRate: sampleRate,
            duration: track1Duration,
            ptsSeconds: track1Delay,
            amplitude: track1Amplitude,
            frequency: 440.0
        )

        #expect(input0.append(sb0))
        input0.markAsFinished()
        #expect(input1.append(sb1))
        input1.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return url
    }

    @Test("Delayed-start single track pads leading silence so timestamps stay aligned and all-muted throws noAudioTrack")
    func delayedStartTrackPreservesLeadingSilenceAndTimestamps() async throws {
        let movURL = try await Self.makeTwoTrackDelayedMicMOV(
            track0Duration: 2.0,
            track0Amplitude: 0.35,
            track1Delay: 1.0,
            track1Duration: 1.0,
            track1Amplitude: 0.45
        )
        defer { try? FileManager.default.removeItem(at: movURL) }

        let extractor = AVAudioTrackExtractor()
        let collectedSamples = OSAllocatedUnfairLock(initialState: [Float]())
        let decodeResult = try await extractor.streamMono16kAudio(
            from: movURL,
            audioTracks: [
                AudioTrackMix(id: 0, label: "System", volume: 1.0, isMuted: true),
                AudioTrackMix(id: 1, label: "Microphone", volume: 1.0, isMuted: false),
            ],
            captureEnvelope: true
        ) { buffer in
            guard let channel = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            let chunk = Array(UnsafeBufferPointer(start: channel, count: count))
            collectedSamples.withLock {
                $0.append(contentsOf: chunk)
            }
        }

        let samples = collectedSamples.withLock { $0 }
        #expect(samples.count == decodeResult.totalSamplesRead)
        // Total duration ~2.0s at 16 kHz (~32,000 samples).
        #expect(samples.count >= 30_000)

        // Around 0.5s (sample 8,000): must be silent leading padding.
        let peakAtHalfSecond = samples[6_000..<10_000].reduce(Float(0)) { max($0, abs($1)) }
        #expect(peakAtHalfSecond < 1e-4)

        // Around 1.5s (sample 24,000): must contain audible 440 Hz signal from delayed mic track.
        let peakAtOneAndHalfSeconds = samples[22_000..<26_000].reduce(Float(0)) { max($0, abs($1)) }
        #expect(peakAtOneAndHalfSeconds > 0.2)

        // All tracks muted -> must throw SpeechTranscriptionError.noAudioTrack.
        await #expect(throws: SpeechTranscriptionError.noAudioTrack) {
            _ = try await extractor.streamMono16kAudio(
                from: movURL,
                audioTracks: [
                    AudioTrackMix(id: 0, label: "System", volume: 1.0, isMuted: true),
                    AudioTrackMix(id: 1, label: "Microphone", volume: 1.0, isMuted: true),
                ]
            ) { _ in }
        }
    }

    private struct EmptyEnvelopeStreamingEngine: SpeechRecognitionEngine, StreamingSpeechRecognitionEngine {
        let words: [TranscriptWord]

        func recognize(
            audioFileURL: URL,
            options: SpeechTranscriptionOptions,
            progress: (@Sendable (Double) -> Void)?
        ) async throws -> SpeechRecognitionOutput {
            SpeechRecognitionOutput(words: words, formattedText: "")
        }

        func recognize(
            stream: @escaping @Sendable (@escaping @Sendable (AVAudioPCMBuffer) -> Void) async throws -> StreamingPCMDecodeResult,
            options: SpeechTranscriptionOptions,
            progress: (@Sendable (Double) -> Void)?
        ) async throws -> (output: SpeechRecognitionOutput, decodeResult: StreamingPCMDecodeResult) {
            // Simulate early isFinal returning an empty envelope.
            return (
                SpeechRecognitionOutput(words: words, formattedText: ""),
                StreamingPCMDecodeResult(envelopeDBFS: [], frameDuration: 0.01, totalDuration: 0, totalSamplesRead: 0)
            )
        }
    }

    @Test("transcribeAndAnalyzeAcoustics falls back to analyzer.analyze(mediaURL:) when trackSelection differs or envelope is empty")
    func transcribeAndAnalyzeAcousticsFallbackOnTrackMismatchOrEmptyEnvelope() async throws {
        // Track 0 (system) is continuous loud tone 0..2s; Track 1 (mic) has 1.0s silence followed by 1.0s tone.
        let movURL = try await Self.makeTwoTrackDelayedMicMOV(
            track0Duration: 2.0,
            track0Amplitude: 0.4,
            track1Delay: 1.0,
            track1Duration: 1.0,
            track1Amplitude: 0.4
        )
        defer { try? FileManager.default.removeItem(at: movURL) }

        let extractor = AVAudioTrackExtractor()
        let mockEngine = MockStreamingSpeechEngine(words: [], formattedText: "")
        let transcriber = LocalSpeechTranscriber(extractor: extractor, engine: mockEngine)

        // 1. Mismatched trackSelection: transcription uses .system (no silence), acoustics requests .microphone (1.0s silence).
        let (_, mismatchAcoustic) = try await transcriber.transcribeAndAnalyzeAcoustics(
            mediaURL: movURL,
            transcriptionOptions: SpeechTranscriptionOptions(localeIdentifier: "en-US", trackSelection: .system),
            acousticConfig: AcousticAnalysisConfig(
                minSilenceDuration: 0.45,
                trackSelection: .microphone,
                detectSilencePauses: true,
                detectFillerWords: false,
                detectRepeatedTakes: false
            )
        )
        #expect(!mismatchAcoustic.envelopeDBFS.isEmpty)
        #expect(mismatchAcoustic.candidates.contains { $0.kind == .silencePause })

        // 2. Empty envelope returned by streaming engine -> falls back to analyzer.analyze(mediaURL:).
        let wavURL = try Self.makeWAVFixture(
            sampleRate: 16_000,
            channels: 1,
            segments: [
                (0.5, 0.4, 440),
                (1.0, 0.0, 0),
                (0.5, 0.4, 440),
            ]
        )
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let emptyEnvelopeTranscriber = LocalSpeechTranscriber(
            extractor: extractor,
            engine: EmptyEnvelopeStreamingEngine(words: [])
        )
        let (_, fallbackAcoustic) = try await emptyEnvelopeTranscriber.transcribeAndAnalyzeAcoustics(
            mediaURL: wavURL,
            transcriptionOptions: SpeechTranscriptionOptions(localeIdentifier: "en-US", trackSelection: .microphone),
            acousticConfig: AcousticAnalysisConfig(
                minSilenceDuration: 0.45,
                trackSelection: .microphone,
                detectSilencePauses: true,
                detectFillerWords: false,
                detectRepeatedTakes: false
            )
        )
        #expect(!fallbackAcoustic.envelopeDBFS.isEmpty)
        #expect(fallbackAcoustic.candidates.contains { $0.kind == .silencePause })
    }

    @Test("StreamingFeederState cancels late-registered task immediately after termination")
    func streamingFeederStateCancelsLateRegistration() async {
        let state = StreamingFeederState<Void>()
        state.terminateAndCancel()

        let cancelled = AsyncStream<Bool>.makeStream()
        let lateTask = Task<Void, Error> {
            let wasCancelled = Task.isCancelled
            cancelled.continuation.yield(wasCancelled)
            cancelled.continuation.finish()
        }
        state.register(lateTask)
        _ = try? await lateTask.value

        var observed = false
        for await flag in cancelled.stream {
            observed = flag
        }
        #expect(lateTask.isCancelled || observed)
    }

    @Test("Early isFinal followed by deterministic extraction error propagates feeder error when awaiting envelope completion")
    func earlyIsFinalFollowedByExtractionErrorPropagatesError() async {
        let isFinalFired = AsyncStream<Void>.makeStream()
        let expectedError = SpeechTranscriptionError.audioExtractionFailed("simulated mid-stream decode failure")

        do {
            _ = try await AppleSpeechRecognitionEngine.runCoordinatedStreamRecognition(
                stream: { _ in
                    // Wait deterministically until recognition has already fired early isFinal,
                    // then fail extraction so the coordinator is already terminated.
                    for await _ in isFinalFired.stream { break }
                    throw expectedError
                },
                estimatedDuration: 2.0,
                awaitStreamCompletionForEnvelope: true,
                appendBuffer: { _ in },
                endAudio: {},
                startRecognition: { _, _, onFinal, _ in
                    Task {
                        onFinal(SpeechRecognitionOutput(
                            words: [TranscriptWord(text: "hello", startTime: 0.0, endTime: 0.4)],
                            formattedText: "hello"
                        ))
                        isFinalFired.continuation.yield(())
                        isFinalFired.continuation.finish()
                    }
                    return {}
                }
            )
            Issue.record("Expected extraction error to propagate after early isFinal when awaiting envelope completion")
        } catch let error as SpeechTranscriptionError {
            #expect(error == expectedError)
        } catch {
            Issue.record("Expected SpeechTranscriptionError, got \(error)")
        }
    }

    @Test("ASTRA3-6: recognition error triggered synchronously inside endAudio() never masks feeder extraction error")
    func endAudioTriggeredRecognitionErrorDoesNotMaskExtractionError() async {
        let expectedError = SpeechTranscriptionError.audioExtractionFailed("corrupt sample buffer")
        let onErrorBox = OSAllocatedUnfairLock<(@Sendable (Error) -> Void)?>(initialState: nil)

        do {
            _ = try await AppleSpeechRecognitionEngine.runCoordinatedStreamRecognition(
                stream: { _ in
                    throw expectedError
                },
                estimatedDuration: 2.0,
                awaitStreamCompletionForEnvelope: false,
                appendBuffer: { _ in },
                endAudio: {
                    // Simulate SFSpeechRecognizer synchronously reporting an error when endAudio() is called.
                    onErrorBox.withLock { $0 }?(SpeechTranscriptionError.recognitionFailed("No speech detected"))
                },
                startRecognition: { _, _, _, onError in
                    onErrorBox.withLock { $0 = onError }
                    return {}
                }
            )
            Issue.record("Expected audioExtractionFailed to win over endAudio-triggered recognitionFailed")
        } catch let error as SpeechTranscriptionError {
            #expect(error == expectedError)
        } catch {
            Issue.record("Expected SpeechTranscriptionError, got \(error)")
        }
    }

    @Test("ASTRA3-6: late onError after onFinal does not clear pending feeder or suppress feeder extraction error")
    func lateOnErrorAfterOnFinalStillAwaitsAndPropagatesFeederError() async {
        let gate = AsyncStream<Void>.makeStream()
        let expectedError = SpeechTranscriptionError.audioExtractionFailed("late tail decode failure")

        do {
            _ = try await AppleSpeechRecognitionEngine.runCoordinatedStreamRecognition(
                stream: { _ in
                    for await _ in gate.stream { break }
                    throw expectedError
                },
                estimatedDuration: 2.0,
                awaitStreamCompletionForEnvelope: true,
                appendBuffer: { _ in },
                endAudio: {},
                startRecognition: { _, _, onFinal, onError in
                    Task {
                        onFinal(SpeechRecognitionOutput(
                            words: [TranscriptWord(text: "hi", startTime: 0.0, endTime: 0.2)],
                            formattedText: "hi"
                        ))
                        // Late onError fires after onFinal already won termination.
                        onError(SpeechTranscriptionError.recognitionFailed("stale late error"))
                        gate.continuation.yield(())
                        gate.continuation.finish()
                    }
                    return {}
                }
            )
            Issue.record("Expected feeder extraction error to still propagate after late onError")
        } catch let error as SpeechTranscriptionError {
            #expect(error == expectedError)
        } catch {
            Issue.record("Expected SpeechTranscriptionError, got \(error)")
        }
    }

    @Test("Leading silence PTS conversion rejects corrupt huge timestamps without Int overflow trap")
    func leadingSilencePTSGuardRejectsHugeCorruptTimestamps() throws {
        #expect(try AVAudioTrackExtractor.validatedLeadingSilenceSampleCount(ptsSeconds: 0.0) == 0)
        #expect(try AVAudioTrackExtractor.validatedLeadingSilenceSampleCount(ptsSeconds: -1.5) == 0)
        #expect(try AVAudioTrackExtractor.validatedLeadingSilenceSampleCount(ptsSeconds: .nan) == 0)
        #expect(try AVAudioTrackExtractor.validatedLeadingSilenceSampleCount(ptsSeconds: .infinity) == 0)
        // ASTRA3-2: tiny valid positive PTS (e.g. 1 sample at 48 kHz) rounds to 0 samples at 16 kHz cleanly.
        #expect(try AVAudioTrackExtractor.validatedLeadingSilenceSampleCount(ptsSeconds: 1.0 / 48_000.0) == 0)
        #expect(try AVAudioTrackExtractor.validatedLeadingSilenceSampleCount(ptsSeconds: 1.0) == 16_000)

        #expect(throws: SpeechTranscriptionError.self) {
            _ = try AVAudioTrackExtractor.validatedLeadingSilenceSampleCount(
                ptsSeconds: AVAudioTrackExtractor.maxLeadingSilenceSeconds + 1.0
            )
        }
        #expect(throws: SpeechTranscriptionError.self) {
            _ = try AVAudioTrackExtractor.validatedLeadingSilenceSampleCount(
                ptsSeconds: Double.greatestFiniteMagnitude
            )
        }
        #expect(throws: SpeechTranscriptionError.self) {
            _ = try AVAudioTrackExtractor.validatedLeadingSilenceSampleCount(ptsSeconds: 1e18)
        }
        #expect(throws: SpeechTranscriptionError.self) {
            _ = try AVAudioTrackExtractor.validatedLeadingSilenceSampleCount(ptsSeconds: 1.0, sampleRate: 1e20)
        }
    }
}
