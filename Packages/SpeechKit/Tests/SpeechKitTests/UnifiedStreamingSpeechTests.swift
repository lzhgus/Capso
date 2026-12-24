// Packages/SpeechKit/Tests/SpeechKitTests/UnifiedStreamingSpeechTests.swift

@preconcurrency import AVFoundation
import CapsoTestSupport
import EditorKit
import Foundation
import os
import SharedKit
import Testing
@testable import SpeechKit

private struct MockStreamingSpeechEngine: StreamingSpeechRecognitionEngine {
    let words: [TranscriptWord]
    let formattedText: String
    let receivedFrames = OSAllocatedUnfairLock(initialState: 0)
    let bufferCount = OSAllocatedUnfairLock(initialState: 0)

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
    private static func makeAACFixture(in dir: TemporaryTestDirectory, duration: TimeInterval) async throws -> URL {
        let wavURL = try makeWAVFile(
            url: dir.url(named: "source.wav"),
            sampleRate: 48_000,
            channels: 2,
            segments: (0..<Int(duration / 3.0)).flatMap { _ in
                [
                    AudioToneSegment.tone(duration: 1.5, frequency: 440, amplitude: 0.35),
                    AudioToneSegment.silence(duration: 1.5),
                ]
            }
        )

        let m4aURL = dir.url(named: "bench.m4a")
        let asset = AVURLAsset(url: wavURL)
        let session = try #require(AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A))
        try await session.export(to: m4aURL, as: .m4a)
        return m4aURL
    }

    @Test("streamMono16kAudio produces bit-for-bit identical 10ms RMS envelope to AcousticEditAnalyzer")
    func streamingEnvelopeMatchesAcousticAnalyzerBitForBit() async throws {
        try await withTemporaryDirectory(prefix: "capso-stream-test") { dir in
            let wavURL = try makeWAVFile(
                url: dir.url(named: "envelope.wav"),
                sampleRate: 48_000,
                channels: 2,
                segments: [
                    .tone(duration: 0.8, frequency: 440, amplitude: 0.35),
                    .silence(duration: 1.2),
                    .tone(duration: 0.8, frequency: 660, amplitude: 0.25),
                ]
            )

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
    }

    @Test("transcribeAndAnalyzeAcoustics runs ONE single AVAssetReader pass with zero temp WAV files")
    func singlePassTranscribeAndAnalyzeAcoustics() async throws {
        try await withTemporaryDirectory(prefix: "capso-stream-test") { dir in
            let wavURL = try makeWAVFile(
                url: dir.url(named: "single-pass.wav"),
                sampleRate: 16_000,
                channels: 1,
                segments: [
                    .tone(duration: 0.6, frequency: 440, amplitude: 0.4),
                    .silence(duration: 1.0),
                    .tone(duration: 0.6, frequency: 440, amplitude: 0.4),
                ]
            )

            let tempDir = FileManager.default.temporaryDirectory
            let wavFilesBefore = Set(
                (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path))?
                    .filter { $0.hasPrefix("capso-speech-") && $0.hasSuffix(".wav") } ?? []
            )

            let executor = BoundedBlockingExecutor(maxConcurrentOperations: 2)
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
    }

    @Test("Mix-aware streamMono16kAudio respects AudioTrackMix mutes and throws noAudioTrack when all muted")
    func mixAwareStreaming() async throws {
        try await withTemporaryDirectory(prefix: "capso-stream-test") { dir in
            let wavURL = try makeWAVFile(
                url: dir.url(named: "mix-aware.wav"),
                sampleRate: 48_000,
                channels: 1,
                duration: 0.5,
                frequency: 440,
                amplitude: 0.4
            )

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
    }

    @Test("AcousticEditAnalyzer.analyze(unifiedAudio:) reuses EditorKit UnifiedAudioAnalyzer envelope with zero extra decode")
    func analyzeFromUnifiedAudioResult() async throws {
        try await withTemporaryDirectory(prefix: "capso-stream-test") { dir in
            let wavURL = try makeWAVFile(
                url: dir.url(named: "unified.wav"),
                sampleRate: 48_000,
                channels: 1,
                segments: [
                    .tone(duration: 0.7, frequency: 440, amplitude: 0.35),
                    .silence(duration: 1.1),
                    .tone(duration: 0.7, frequency: 440, amplitude: 0.35),
                ]
            )

            let unified = try await UnifiedAudioAnalyzer.analyze(url: wavURL)
            let acoustic = AcousticEditAnalyzer().analyze(unifiedAudio: unified)
            let silenceCuts = acoustic.candidates.filter { $0.kind == .silencePause }
            #expect(silenceCuts.count == 1)
            #expect(abs(silenceCuts[0].startTime - 0.78) < 0.08)
            #expect(abs(silenceCuts[0].endTime - 1.72) < 0.08)
        }
    }

    @Test("Benchmark 1-pass streaming + envelope + acoustic analysis on 30s AAC")
    func benchmarkUnifiedStreaming() async throws {
        try await withTemporaryDirectory(prefix: "capso-stream-bench") { dir in
            let m4aURL = try await Self.makeAACFixture(in: dir, duration: 30.0)

            let extractor = AVAudioTrackExtractor()
            let analyzer = AcousticEditAnalyzer()

            var totalFrames = 0
            let medianUs = try await measureMedianMicroseconds(warmup: 1, iterations: 3) {
                let streamed = OSAllocatedUnfairLock(initialState: 0)
                let decodeResult = try await extractor.streamMono16kAudio(
                    from: m4aURL,
                    selection: .microphone,
                    captureEnvelope: true
                ) { buf in
                    streamed.withLock { $0 &+= Int(buf.frameLength) }
                }
                let acoustic = analyzer.analyze(decodeResult: decodeResult)
                totalFrames &+= streamed.withLock { $0 } &+ acoustic.envelopeDBFS.count
            }
            blackBox(totalFrames)
            print(String(format: "[BENCH][SpeechKit][UnifiedStream] 30s AAC (1-pass stream + 10ms envelope + acoustic): %.2f ms", medianUs / 1_000.0))
            #expect(totalFrames > 0)
        }
    }

    // MARK: - Delayed-Start Track & Acoustic Fallback Regression Tests

    private static func makeTwoTrackDelayedMicMOV(
        in dir: TemporaryTestDirectory,
        track0Duration: TimeInterval = 2.0,
        track0Amplitude: Float = 0.35,
        track1Delay: TimeInterval = 1.0,
        track1Duration: TimeInterval = 1.0,
        track1Amplitude: Float = 0.45
    ) async throws -> URL {
        let totalDuration = max(track0Duration, track1Delay + track1Duration)
        return try await makeVideoFile(
            url: dir.url(named: "delayed-mic.mov"),
            duration: totalDuration,
            audioConfig: VideoAudioConfig(tracks: [
                AudioTrackFixtureConfig(
                    sampleRate: 48_000,
                    channels: 1,
                    signal: .sine(frequency: 880, amplitude: track0Amplitude),
                    timeRange: 0...track0Duration
                ),
                AudioTrackFixtureConfig(
                    sampleRate: 48_000,
                    channels: 1,
                    signal: .sine(frequency: 440, amplitude: track1Amplitude),
                    timeRange: track1Delay...(track1Delay + track1Duration)
                ),
            ])
        )
    }

    @Test("Delayed-start single track pads leading silence so timestamps stay aligned and all-muted throws noAudioTrack")
    func delayedStartTrackPreservesLeadingSilenceAndTimestamps() async throws {
        try await withTemporaryDirectory(prefix: "capso-delayed-mic") { dir in
            let movURL = try await Self.makeTwoTrackDelayedMicMOV(
                in: dir,
                track0Duration: 2.0,
                track0Amplitude: 0.35,
                track1Delay: 1.0,
                track1Duration: 1.0,
                track1Amplitude: 0.45
            )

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
    }

    private struct EmptyEnvelopeStreamingEngine: StreamingSpeechRecognitionEngine {
        let words: [TranscriptWord]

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
        try await withTemporaryDirectory(prefix: "capso-fallback") { dir in
            // Track 0 (system) is continuous loud tone 0..2s; Track 1 (mic) has 1.0s silence followed by 1.0s tone.
            let movURL = try await Self.makeTwoTrackDelayedMicMOV(
                in: dir,
                track0Duration: 2.0,
                track0Amplitude: 0.4,
                track1Delay: 1.0,
                track1Duration: 1.0,
                track1Amplitude: 0.4
            )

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
            let wavURL = try makeWAVFile(
                url: dir.url(named: "fallback.wav"),
                sampleRate: 16_000,
                channels: 1,
                segments: [
                    .tone(duration: 0.5, frequency: 440, amplitude: 0.4),
                    .silence(duration: 1.0),
                    .tone(duration: 0.5, frequency: 440, amplitude: 0.4),
                ]
            )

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
        let isFinalFired = AsyncSignal()
        let expectedError = SpeechTranscriptionError.audioExtractionFailed("simulated mid-stream decode failure")

        do {
            _ = try await AppleSpeechRecognitionEngine.runCoordinatedStreamRecognition(
                stream: { _ in
                    // Wait deterministically until recognition has already fired early isFinal,
                    // then fail extraction so the coordinator is already terminated.
                    try await isFinalFired.wait()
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
                        isFinalFired.signal()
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
        let gate = AsyncSignal()
        let expectedError = SpeechTranscriptionError.audioExtractionFailed("late tail decode failure")

        do {
            _ = try await AppleSpeechRecognitionEngine.runCoordinatedStreamRecognition(
                stream: { _ in
                    try await gate.wait()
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
                        gate.signal()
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
