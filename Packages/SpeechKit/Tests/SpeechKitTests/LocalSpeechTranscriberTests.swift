// Packages/SpeechKit/Tests/SpeechKitTests/LocalSpeechTranscriberTests.swift

import AVFoundation
import EditorKit
import Foundation
import os
import Testing
@testable import SpeechKit

private struct FakeAudioExtractor: AudioTrackExtracting {
    let createdURL: URL

    func extractMono16kAudio(from mediaURL: URL, selection: AudioTrackSelection) async throws -> URL {
        try Data("fake-wav".utf8).write(to: createdURL)
        return createdURL
    }
}

private struct FakeSpeechEngine: SpeechRecognitionEngine {
    enum Mode: Sendable {
        case words([TranscriptWord], formatted: String)
        case onDeviceUnavailable(String)
    }

    let mode: Mode

    func recognize(
        audioFileURL: URL,
        options: SpeechTranscriptionOptions,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> SpeechRecognitionOutput {
        switch mode {
        case .words(let words, let formatted):
            progress?(0.5)
            progress?(1.0)
            return SpeechRecognitionOutput(words: words, formattedText: formatted)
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

    @Test("pipeline cleans up temp audio on success and failure and surfaces on-device error")
    func pipelineLifecycleAndCleanup() async throws {
        let tempAudio1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-fake-1-\(UUID().uuidString).wav")
        let dummyMedia = FileManager.default.temporaryDirectory
            .appendingPathComponent("dummy.mov")

        let words = [
            TranscriptWord(text: "Local", startTime: 0.0, endTime: 0.3),
            TranscriptWord(text: "speech.", startTime: 0.35, endTime: 0.7),
        ]

        let transcriber = LocalSpeechTranscriber(
            extractor: FakeAudioExtractor(createdURL: tempAudio1),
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
        #expect(!FileManager.default.fileExists(atPath: tempAudio1.path))

        let reported = progressEvents.withLock { $0 }
        #expect(reported.last == 1.0)

        // Verify clear error reporting + cleanup when locale lacks on-device recognition.
        let tempAudio2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-fake-2-\(UUID().uuidString).wav")
        let failingTranscriber = LocalSpeechTranscriber(
            extractor: FakeAudioExtractor(createdURL: tempAudio2),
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
        #expect(!FileManager.default.fileExists(atPath: tempAudio2.path))
    }

    @Test("AVAudioTrackExtractor downmixes 48kHz stereo input to 16kHz mono PCM WAV")
    func avAudioTrackExtractorProduces16kMonoWAV() async throws {
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-stereo-48k-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000.0,
            channels: 2,
            interleaved: false
        ) else {
            Issue.record("Failed to create 48kHz stereo format")
            return
        }

        let file = try AVAudioFile(
            forWriting: sourceURL,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let frameCount: AVAudioFrameCount = 24_000 // 0.5s
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        for ch in 0..<2 {
            let ptr = buffer.floatChannelData![ch]
            for i in 0..<Int(frameCount) {
                ptr[i] = 0.25 * Float(sin(2.0 * Double.pi * 440.0 * Double(i) / 48_000.0))
            }
        }
        try file.write(from: buffer)
        file.close()

        let extractor = AVAudioTrackExtractor()
        let extractedURL = try await extractor.extractMono16kAudio(from: sourceURL, selection: .microphone)
        defer { try? FileManager.default.removeItem(at: extractedURL) }

        let extractedFile = try AVAudioFile(forReading: extractedURL)
        #expect(extractedFile.fileFormat.sampleRate == 16_000.0)
        #expect(extractedFile.fileFormat.channelCount == 1)
        #expect(abs(Double(extractedFile.length) / 16_000.0 - 0.5) < 0.05)
    }

    @Test("AVAudioTrackExtractor selects microphone (track 1), system (track 0), or mixed on dual-track MOV")
    func multiTrackSelectionOnMOV() async throws {
        // Create two 0.5s mono WAV sources: silent system track and 440Hz tone mic track.
        func makeMonoWAV(amplitude: Float) throws -> URL {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-track-\(UUID().uuidString).wav")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000.0,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000.0, channels: 1, interleaved: false)!
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let frames: AVAudioFrameCount = 8_000
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buf.frameLength = frames
            let ptr = buf.floatChannelData![0]
            for i in 0..<Int(frames) {
                ptr[i] = amplitude * Float(sin(2.0 * Double.pi * 440.0 * Double(i) / 16_000.0))
            }
            try file.write(from: buf)
            file.close()
            return url
        }

        let sysWAV = try makeMonoWAV(amplitude: 0.0)
        let micWAV = try makeMonoWAV(amplitude: 0.5)
        let movURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-dualtrack-\(UUID().uuidString).mov")
        defer {
            try? FileManager.default.removeItem(at: sysWAV)
            try? FileManager.default.removeItem(at: micWAV)
            try? FileManager.default.removeItem(at: movURL)
        }

        // Mux both tracks into a QuickTime .mov (track 0 = system, track 1 = microphone).
        let writer = try AVAssetWriter(outputURL: movURL, fileType: .mov)
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let sysInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        let micInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        writer.add(sysInput)
        writer.add(micInput)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        func feed(_ wavURL: URL, into input: AVAssetWriterInput) async throws {
            let asset = AVURLAsset(url: wavURL)
            let track = try await asset.loadTracks(withMediaType: .audio)[0]
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: aacSettings)
            reader.add(out)
            reader.startReading()
            while let sb = out.copyNextSampleBuffer() {
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(2))
                }
                input.append(sb)
            }
            input.markAsFinished()
        }

        try await feed(sysWAV, into: sysInput)
        try await feed(micWAV, into: micInput)
        await writer.finishWriting()
        #expect(writer.status == .completed)

        let extractor = AVAudioTrackExtractor()
        let analyzer = AcousticEditAnalyzer()

        let micExtracted = try await extractor.extractMono16kAudio(from: movURL, selection: .microphone)
        let sysExtracted = try await extractor.extractMono16kAudio(from: movURL, selection: .system)
        let mixExtracted = try await extractor.extractMono16kAudio(from: movURL, selection: .mixed)
        defer {
            try? FileManager.default.removeItem(at: micExtracted)
            try? FileManager.default.removeItem(at: sysExtracted)
            try? FileManager.default.removeItem(at: mixExtracted)
        }

        let micResult = try await analyzer.analyze(mediaURL: micExtracted)
        let sysResult = try await analyzer.analyze(mediaURL: sysExtracted)
        let mixResult = try await analyzer.analyze(mediaURL: mixExtracted)

        let micPeak = micResult.envelopeDBFS.max() ?? -120
        let sysPeak = sysResult.envelopeDBFS.max() ?? -120
        let mixPeak = mixResult.envelopeDBFS.max() ?? -120

        #expect(micPeak > -15)     // Track 1 has the 440Hz tone (~ -9 dBFS)
        #expect(sysPeak < -100)    // Track 0 is silent (-120 dBFS)
        #expect(mixPeak > -20)     // Mixed includes the mic tone
    }

    @Test("supportedLocales exposes non-empty macOS locale catalog with on-device metadata")
    func supportedLocalesMetadata() {
        let locales = LocalSpeechTranscriber.supportedLocales(displayLocale: Locale(identifier: "en_US"))
        #expect(!locales.isEmpty)
        #expect(locales.allSatisfy { !$0.identifier.isEmpty && !$0.displayName.isEmpty })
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
        final class ProgressSpyEngine: SpeechRecognitionEngine, @unchecked Sendable {
            let receivedProgressFlags = OSAllocatedUnfairLock(initialState: [Bool]())

            func recognize(
                audioFileURL: URL,
                options: SpeechTranscriptionOptions,
                progress: (@Sendable (Double) -> Void)?
            ) async throws -> SpeechRecognitionOutput {
                receivedProgressFlags.withLock { $0.append(progress != nil) }
                return SpeechRecognitionOutput(
                    words: [TranscriptWord(text: "hello", startTime: 0, endTime: 0.3)],
                    formattedText: "hello"
                )
            }
        }

        let tempAudio1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-spy-1-\(UUID().uuidString).wav")
        let tempAudio2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-spy-2-\(UUID().uuidString).wav")
        let dummyMedia = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-spy-dummy.mov")
        defer {
            try? FileManager.default.removeItem(at: tempAudio1)
            try? FileManager.default.removeItem(at: tempAudio2)
        }

        let spyEngine = ProgressSpyEngine()
        let transcriber1 = LocalSpeechTranscriber(
            extractor: FakeAudioExtractor(createdURL: tempAudio1),
            engine: spyEngine
        )
        _ = try await transcriber1.transcribe(mediaURL: dummyMedia)

        let transcriber2 = LocalSpeechTranscriber(
            extractor: FakeAudioExtractor(createdURL: tempAudio2),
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
        let runningTask = Task {
            try await SpeechRecognitionCancellationCoordinator<String>.run { coordinator in
                capturedCoordinator.withLock { $0 = coordinator }
                return {
                    activeCancelCount.withLock { $0 += 1 }
                }
            }
        }
        // Wait briefly for start to run.
        while capturedCoordinator.withLock({ $0 == nil }) {
            await Task.yield()
        }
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
