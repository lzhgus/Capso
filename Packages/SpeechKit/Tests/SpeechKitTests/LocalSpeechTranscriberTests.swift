// Packages/SpeechKit/Tests/SpeechKitTests/LocalSpeechTranscriberTests.swift

import AVFoundation
import CapsoTestSupport
import EditorKit
import Foundation
import os
import Testing
@testable import SpeechKit

private struct FakeAudioExtractor: StreamingAudioTrackExtracting {
    func streamMono16kAudio(
        from mediaURL: URL,
        selection: AudioTrackSelection,
        captureEnvelope: Bool,
        envelopeFrameDuration: TimeInterval,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) async throws -> StreamingPCMDecodeResult {
        StreamingPCMDecodeResult(
            envelopeDBFS: [],
            frameDuration: envelopeFrameDuration,
            totalDuration: 0.7,
            totalSamplesRead: 11_200
        )
    }
}

private struct FakeSpeechEngine: StreamingSpeechRecognitionEngine {
    enum Mode: Sendable {
        case words([TranscriptWord], formatted: String)
        case onDeviceUnavailable(String)
    }

    let mode: Mode

    func recognize(
        stream: @escaping @Sendable (@escaping @Sendable (AVAudioPCMBuffer) -> Void) async throws -> StreamingPCMDecodeResult,
        options: SpeechTranscriptionOptions,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> (output: SpeechRecognitionOutput, decodeResult: StreamingPCMDecodeResult) {
        let decodeResult = try await stream { _ in }
        switch mode {
        case .words(let words, let formatted):
            progress?(0.5)
            progress?(1.0)
            return (SpeechRecognitionOutput(words: words, formattedText: formatted), decodeResult)
        case .onDeviceUnavailable(let locale):
            throw SpeechTranscriptionError.onDeviceRecognitionUnavailable(localeIdentifier: locale)
        }
    }
}

@Suite("LocalSpeechTranscriber & CueSegmentation")
struct LocalSpeechTranscriberTests {
    @Test("segments CJK words respecting 18-character max line length without extra spaces")
    func cjkLineLengthSegmentation() {
        // 24 Chinese characters split into 2-char tokens with continuous timing (no pause > 0.45s)
        let tokens = ["今天", "我们", "一起", "测试", "本地", "语音", "识别", "字幕", "自动", "智能", "断句", "功能"]
        let words = tokens.enumerated().map { idx, token in
            TranscriptWord(
                text: token,
                startTime: Double(idx) * 0.25,
                endTime: Double(idx) * 0.25 + 0.20
            )
        }

        let cues = SubtitleCueSegmenter.segment(words: words)
        #expect(cues.count == 2)
        #expect(cues[0].primaryText == "今天我们一起测试本地语音识别字幕自动")
        #expect(cues[0].primaryText.count == 18)
        #expect(cues[1].primaryText == "智能断句功能")
        #expect(cues[1].primaryText.count == 6)
    }

    @Test("segments Latin words respecting 44-character max line length")
    func latinLineLengthSegmentation() {
        let tokens = [
            "Capso", "automatically", "transcribes", "recordings", "locally",
            "without", "sending", "your", "private", "audio", "anywhere",
        ]
        let words = tokens.enumerated().map { idx, token in
            TranscriptWord(
                text: token,
                startTime: Double(idx) * 0.25,
                endTime: Double(idx) * 0.25 + 0.20
            )
        }

        let cues = SubtitleCueSegmenter.segment(words: words)
        #expect(cues.count >= 2)
        for cue in cues {
            #expect(cue.primaryText.count <= 44)
        }
        let rejoined = cues.map(\.primaryText).joined(separator: " ")
        #expect(rejoined == tokens.joined(separator: " "))
    }

    @Test("splits cues on pause gaps exceeding 0.45s and on sentence-ending punctuation")
    func pauseGapAndPunctuationSplits() {
        let words = [
            TranscriptWord(text: "Hello", startTime: 0.0, endTime: 0.3),
            TranscriptWord(text: "world.", startTime: 0.35, endTime: 0.7),
            // Strong punctuation ends cue 1 even though next gap is tiny (0.1s)
            TranscriptWord(text: "Short", startTime: 0.8, endTime: 1.0),
            TranscriptWord(text: "phrase", startTime: 1.05, endTime: 1.3),
            // Pause gap = 1.9 - 1.3 = 0.6s (> 0.45s) forces cue break
            TranscriptWord(text: "After", startTime: 1.9, endTime: 2.1),
            TranscriptWord(text: "pause", startTime: 2.15, endTime: 2.4),
        ]

        let cues = SubtitleCueSegmenter.segment(words: words)
        #expect(cues.count == 3)
        #expect(cues[0].primaryText == "Hello world.")
        #expect(cues[1].primaryText == "Short phrase")
        #expect(cues[2].primaryText == "After pause")
    }

    @Test("pipeline reports progress, segments words, and surfaces on-device error")
    func pipelineLifecycleAndCleanup() async throws {
        let dummyMedia = FileManager.default.temporaryDirectory
            .appendingPathComponent("dummy.mov")

        let words = [
            TranscriptWord(text: "Local", startTime: 0.0, endTime: 0.3),
            TranscriptWord(text: "speech.", startTime: 0.35, endTime: 0.7),
        ]

        let transcriber = LocalSpeechTranscriber(
            extractor: FakeAudioExtractor(),
            engine: FakeSpeechEngine(mode: .words(words, formatted: "Local speech."))
        )

        let progressEvents = OSAllocatedUnfairLock(initialState: [Double]())
        let result = try await transcriber.transcribe(
            mediaURL: dummyMedia,
            options: SpeechTranscriptionOptions(localeIdentifier: "en-US")
        ) { p in
            progressEvents.withLock { $0.append(p) }
        }

        #expect(result.words.count == 2)
        #expect(result.cues.count == 1)
        #expect(result.cues[0].primaryText == "Local speech.")

        let reported = progressEvents.withLock { $0 }
        #expect(reported.last == 1.0)

        // Verify clear error reporting when locale lacks on-device recognition.
        let failingTranscriber = LocalSpeechTranscriber(
            extractor: FakeAudioExtractor(),
            engine: FakeSpeechEngine(mode: .onDeviceUnavailable("xx-XX"))
        )

        do {
            _ = try await failingTranscriber.transcribe(
                mediaURL: dummyMedia,
                options: SpeechTranscriptionOptions(localeIdentifier: "xx-XX", requireOnDevice: true)
            )
            Issue.record("Expected onDeviceRecognitionUnavailable")
        } catch let error as SpeechTranscriptionError {
            #expect(error == .onDeviceRecognitionUnavailable(localeIdentifier: "xx-XX"))
        }
    }

    @Test("AVAudioTrackExtractor downmixes 48kHz stereo input to 16kHz mono PCM buffers")
    func avAudioTrackExtractorProduces16kMonoPCMStream() async throws {
        try await withTemporaryDirectory(prefix: "capso-stereo-48k") { dir in
            let sourceURL = try makeWAVFile(
                url: dir.url(named: "stereo-48k.wav"),
                sampleRate: 48_000,
                channels: 2,
                duration: 0.5,
                frequency: 440,
                amplitude: 0.25
            )

            let extractor = AVAudioTrackExtractor()
            let streamedStats = OSAllocatedUnfairLock(initialState: (frames: 0, sampleRates: Set<Double>(), channels: Set<AVAudioChannelCount>()))
            let decodeResult = try await extractor.streamMono16kAudio(
                from: sourceURL,
                selection: .microphone,
                captureEnvelope: false
            ) { buf in
                let frames = Int(buf.frameLength)
                let sampleRate = buf.format.sampleRate
                let channels = buf.format.channelCount
                streamedStats.withLock { s in
                    s.frames += frames
                    s.sampleRates.insert(sampleRate)
                    s.channels.insert(channels)
                }
            }

            let stats = streamedStats.withLock { $0 }
            #expect(stats.sampleRates == [16_000.0])
            #expect(stats.channels == [1])
            #expect(abs(Double(stats.frames) / 16_000.0 - 0.5) < 0.05)
            #expect(abs(decodeResult.totalDuration - 0.5) < 0.05)
        }
    }

    @Test("AVAudioTrackExtractor selects microphone (track 1), system (track 0), or mixed on dual-track MOV")
    func multiTrackSelectionOnMOV() async throws {
        try await withTemporaryDirectory(prefix: "capso-dualtrack") { dir in
            // Track 0 = silent system audio, Track 1 = 440Hz tone microphone audio.
            let movURL = try await makeVideoFile(
                url: dir.url(named: "dualtrack.mov"),
                duration: 0.5,
                audioConfig: VideoAudioConfig(tracks: [
                    AudioTrackFixtureConfig(sampleRate: 48_000, channels: 1, signal: .silence),
                    AudioTrackFixtureConfig(sampleRate: 48_000, channels: 1, signal: .sine(frequency: 440, amplitude: 0.5)),
                ])
            )

            let extractor = AVAudioTrackExtractor()

            let micResult = try await extractor.streamMono16kAudio(from: movURL, selection: .microphone, captureEnvelope: true) { _ in }
            let sysResult = try await extractor.streamMono16kAudio(from: movURL, selection: .system, captureEnvelope: true) { _ in }
            let mixResult = try await extractor.streamMono16kAudio(from: movURL, selection: .mixed, captureEnvelope: true) { _ in }

            let micPeak = micResult.envelopeDBFS.max() ?? -120
            let sysPeak = sysResult.envelopeDBFS.max() ?? -120
            let mixPeak = mixResult.envelopeDBFS.max() ?? -120

            #expect(micPeak > -15)     // Track 1 has the 440Hz tone (~ -9 dBFS)
            #expect(sysPeak < -100)    // Track 0 is silent (-120 dBFS)
            #expect(mixPeak > -20)     // Mixed includes the mic tone
        }
    }

    @Test("normalizedSpeechLocaleID maps macOS locale identifiers to curated BCP-47 picker options")
    func normalizedSpeechLocaleIDMapping() {
        let availableIDs = LocalSpeechTranscriber.speechLocaleOptions.map(\.id)
        #expect(!availableIDs.isEmpty)
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("en_US", availableIDs: availableIDs) == "en-US")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("en_GB", availableIDs: availableIDs) == "en-GB")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("en_US@calendar=gregorian", availableIDs: availableIDs) == "en-US")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("zh_CN", availableIDs: availableIDs) == "zh-Hans-CN")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("zh_SG", availableIDs: availableIDs) == "zh-Hans-CN")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("zh_Hans_CN", availableIDs: availableIDs) == "zh-Hans-CN")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("zh_TW", availableIDs: availableIDs) == "zh-Hant-TW")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("zh_HK", availableIDs: availableIDs) == "zh-Hant-TW")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("ja_JP", availableIDs: availableIDs) == "ja-JP")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("en_AU", availableIDs: availableIDs) == "en-US")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("pt_BR", availableIDs: availableIDs) == "en-US")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("  fr_FR ", availableIDs: availableIDs) == "fr-FR")
        #expect(LocalSpeechTranscriber.normalizedSpeechLocaleID("unknown", availableIDs: []) == "en-US")
    }

    // MARK: - P1-22 Cancellation State Machine & Partial Results Optimization Tests

    @Test("LocalSpeechTranscriber passes nil progress to engine when caller omits progress handler")
    func transcriberOmitsEngineProgressWhenCallerPassesNil() async throws {
        final class ProgressSpyEngine: StreamingSpeechRecognitionEngine, @unchecked Sendable {
            let receivedProgressFlags = OSAllocatedUnfairLock(initialState: [Bool]())

            func recognize(
                stream: @escaping @Sendable (@escaping @Sendable (AVAudioPCMBuffer) -> Void) async throws -> StreamingPCMDecodeResult,
                options: SpeechTranscriptionOptions,
                progress: (@Sendable (Double) -> Void)?
            ) async throws -> (output: SpeechRecognitionOutput, decodeResult: StreamingPCMDecodeResult) {
                receivedProgressFlags.withLock { $0.append(progress != nil) }
                let decodeResult = try await stream { _ in }
                return (
                    SpeechRecognitionOutput(
                        words: [TranscriptWord(text: "hello", startTime: 0, endTime: 0.3)],
                        formattedText: "hello"
                    ),
                    decodeResult
                )
            }
        }

        let dummyMedia = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-spy-dummy.mov")

        let spyEngine = ProgressSpyEngine()
        let transcriber1 = LocalSpeechTranscriber(
            extractor: FakeAudioExtractor(),
            engine: spyEngine
        )
        _ = try await transcriber1.transcribe(mediaURL: dummyMedia)

        let transcriber2 = LocalSpeechTranscriber(
            extractor: FakeAudioExtractor(),
            engine: spyEngine
        )
        _ = try await transcriber2.transcribe(mediaURL: dummyMedia) { _ in }

        let flags = spyEngine.receivedProgressFlags.withLock { $0 }
        #expect(flags == [false, true])
    }

    @Test("SpeechRecognitionCancellationCoordinator handles pre-cancel, late-bound task cancel, and concurrent races")
    func speechCancellationCoordinatorRaceSafety() async throws {
        // 1. Pre-cancelled task never invokes start closure.
        let startInvoked = OSAllocatedUnfairLock(initialState: false)
        let preCancelledTask = Task {
            try await SpeechRecognitionCancellationCoordinator<String>.run { _ in
                startInvoked.withLock { $0 = true }
                return {}
            }
        }
        preCancelledTask.cancel()
        do {
            _ = try await preCancelledTask.value
            Issue.record("Expected SpeechTranscriptionError.cancelled for pre-cancelled task")
        } catch let error as SpeechTranscriptionError {
            #expect(error == .cancelled)
        }
        #expect(startInvoked.withLock { $0 } == false)

        // 2. Cancel racing before registerTaskCancel immediately cancels the late-bound task handle.
        let lateCancelCount = OSAllocatedUnfairLock(initialState: 0)
        do {
            _ = try await SpeechRecognitionCancellationCoordinator<String>.run { coordinator in
                // Simulate cancellation firing while recognizer.recognitionTask(...) is still constructing.
                coordinator.cancel()
                return {
                    lateCancelCount.withLock { $0 += 1 }
                }
            }
            Issue.record("Expected SpeechTranscriptionError.cancelled for mid-registration cancel")
        } catch let error as SpeechTranscriptionError {
            #expect(error == .cancelled)
        }
        #expect(lateCancelCount.withLock { $0 } == 1)

        // 3. Cancel when recognizer never calls back resumes immediately and drops late callbacks.
        let activeCancelCount = OSAllocatedUnfairLock(initialState: 0)
        let capturedCoordinator = OSAllocatedUnfairLock<SpeechRecognitionCancellationCoordinator<String>?>(initialState: nil)
        let started = AsyncSignal()
        let runningTask = Task {
            try await SpeechRecognitionCancellationCoordinator<String>.run { coordinator in
                capturedCoordinator.withLock { $0 = coordinator }
                started.signal()
                return {
                    activeCancelCount.withLock { $0 += 1 }
                }
            }
        }
        try await started.wait()
        runningTask.cancel()
        do {
            _ = try await runningTask.value
            Issue.record("Expected SpeechTranscriptionError.cancelled")
        } catch let error as SpeechTranscriptionError {
            #expect(error == .cancelled)
        }
        #expect(activeCancelCount.withLock { $0 } == 1)

        // Late final/error callbacks after cancellation must be ignored cleanly.
        if let coord = capturedCoordinator.withLock({ $0 }) {
            #expect(!coord.isActive)
            #expect(coord.finish(returning: "late") == false)
            #expect(coord.finish(throwing: SpeechTranscriptionError.recognitionFailed("late")) == false)
        }

        // 4. Stress concurrent race between cancel(), finish(returning:), and finish(throwing:) across 50 rounds.
        for _ in 0..<50 {
            let cancelHits = OSAllocatedUnfairLock(initialState: 0)
            let beforeResumeHits = OSAllocatedUnfairLock(initialState: 0)

            let outcome: Result<String, Error> = await {
                do {
                    let value = try await SpeechRecognitionCancellationCoordinator<String>.run { coordinator in
                        DispatchQueue.global().async {
                            coordinator.cancel()
                        }
                        DispatchQueue.global().async {
                            coordinator.finish(returning: "ok") {
                                beforeResumeHits.withLock { $0 += 1 }
                            }
                        }
                        DispatchQueue.global().async {
                            coordinator.finish(throwing: SpeechTranscriptionError.recognitionFailed("err"))
                        }
                        return {
                            cancelHits.withLock { $0 += 1 }
                        }
                    }
                    return .success(value)
                } catch {
                    return .failure(error)
                }
            }()

            switch outcome {
            case .success(let value):
                #expect(value == "ok")
                #expect(beforeResumeHits.withLock { $0 } == 1)
            case .failure(let error):
                #expect(beforeResumeHits.withLock { $0 } == 0)
                if let speechErr = error as? SpeechTranscriptionError {
                    #expect(speechErr == .cancelled || speechErr == .recognitionFailed("err"))
                } else {
                    Issue.record("Unexpected error: \(error)")
                }
            }
        }
    }
}
