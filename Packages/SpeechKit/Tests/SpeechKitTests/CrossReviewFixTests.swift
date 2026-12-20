// Packages/SpeechKit/Tests/SpeechKitTests/CrossReviewFixTests.swift

import AVFoundation
import EditorKit
import Foundation
import os
import Testing
@testable import SpeechKit

@Suite("SpeechKit Cross-Review Fixes", .serialized)
struct SpeechCrossReviewFixTests {
    // MARK: - Fixture Helper

    private func makeWAVFixture(
        sampleRate: Double = 16_000,
        segments: [(duration: TimeInterval, amplitude: Float, frequency: Double)]
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-speech-cr-\(UUID().uuidString).wav")

        let fileSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!
        let audioFile = try AVAudioFile(
            forWriting: url,
            settings: fileSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        var samples: [Float] = []
        for segment in segments {
            let count = Int((segment.duration * sampleRate).rounded())
            for i in 0..<count {
                if segment.amplitude <= 0 {
                    samples.append(0)
                } else {
                    let phase = 2.0 * Double.pi * segment.frequency * Double(i) / sampleRate
                    samples.append(segment.amplitude * Float(sin(phase)))
                }
            }
        }

        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                buffer.floatChannelData![0].update(from: base, count: samples.count)
            }
        }
        try audioFile.write(from: buffer)
        audioFile.close()
        return url
    }

    // MARK: - SPEC-5: AcousticAnalysisConfig Stage Flags & PCM Short-Circuit

    @Test("AcousticAnalysisConfig flags independently short-circuit silence, filler, and repeated-take stages")
    func configFlagsShortCircuitStages() {
        var envelope = [Float](repeating: -10, count: 100)
        envelope.append(contentsOf: [Float](repeating: -90, count: 120)) // 1.0..2.2s silence
        envelope.append(contentsOf: [Float](repeating: -10, count: 200))

        let words: [TranscriptWord] = [
            TranscriptWord(text: "let's", startTime: 0.0, endTime: 0.2),
            TranscriptWord(text: "ship", startTime: 0.22, endTime: 0.45),
            TranscriptWord(text: "let's", startTime: 0.55, endTime: 0.75),
            TranscriptWord(text: "ship", startTime: 0.77, endTime: 0.95),
            TranscriptWord(text: "um", startTime: 2.3, endTime: 2.5),
            TranscriptWord(text: "now", startTime: 2.6, endTime: 2.9),
        ]

        let analyzer = AcousticEditAnalyzer()

        // Default: all three enabled.
        let allEnabled = analyzer.analyze(envelopeDBFS: envelope, frameDuration: 0.01, words: words)
        #expect(allEnabled.candidates.contains { $0.kind == .silencePause })
        #expect(allEnabled.candidates.contains { $0.kind == .fillerWord })
        #expect(allEnabled.candidates.contains { $0.kind == .repeatedTake })

        // Disable repeated takes only.
        let noRepeats = analyzer.analyze(
            envelopeDBFS: envelope,
            frameDuration: 0.01,
            words: words,
            config: AcousticAnalysisConfig(detectRepeatedTakes: false)
        )
        #expect(noRepeats.candidates.contains { $0.kind == .silencePause })
        #expect(noRepeats.candidates.contains { $0.kind == .fillerWord })
        #expect(!noRepeats.candidates.contains { $0.kind == .repeatedTake })

        // Disable filler words only.
        let noFillers = analyzer.analyze(
            envelopeDBFS: envelope,
            frameDuration: 0.01,
            words: words,
            config: AcousticAnalysisConfig(detectFillerWords: false)
        )
        #expect(noFillers.candidates.contains { $0.kind == .silencePause })
        #expect(!noFillers.candidates.contains { $0.kind == .fillerWord })
        #expect(noFillers.candidates.contains { $0.kind == .repeatedTake })

        // Disable silence pauses only.
        let noSilence = analyzer.analyze(
            envelopeDBFS: envelope,
            frameDuration: 0.01,
            words: words,
            config: AcousticAnalysisConfig(detectSilencePauses: false)
        )
        #expect(!noSilence.candidates.contains { $0.kind == .silencePause })
        #expect(noSilence.candidates.contains { $0.kind == .fillerWord })
        #expect(noSilence.candidates.contains { $0.kind == .repeatedTake })

        // Disable all three.
        let noneEnabled = analyzer.analyze(
            envelopeDBFS: envelope,
            frameDuration: 0.01,
            words: words,
            config: AcousticAnalysisConfig(
                detectSilencePauses: false,
                detectFillerWords: false,
                detectRepeatedTakes: false
            )
        )
        #expect(noneEnabled.candidates.isEmpty)
    }

    @Test("AcousticEditAnalyzer skips full-track PCM decoding when detectSilencePauses is false", .timeLimit(.minutes(1)))
    func disablingSilencePausesSkipsPCMDecoding() async throws {
        let wavURL = try makeWAVFixture(segments: [
            (0.5, 0.4, 440),
            (1.2, 0.0, 0),
            (0.5, 0.4, 440),
        ])
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let executor = SpeechPCMExecutor(maxConcurrentOperations: 2)
        let pcmReadCount = OSAllocatedUnfairLock(initialState: 0)
        let analyzer = AcousticEditAnalyzer(
            pcmExecutor: executor,
            onSampleBufferRead: {
                pcmReadCount.withLock { $0 += 1 }
            }
        )

        let words: [TranscriptWord] = [
            TranscriptWord(text: "um", startTime: 0.1, endTime: 0.3),
            TranscriptWord(text: "we", startTime: 0.4, endTime: 0.6),
            TranscriptWord(text: "can", startTime: 0.65, endTime: 0.85),
            TranscriptWord(text: "we", startTime: 0.95, endTime: 1.15),
            TranscriptWord(text: "can", startTime: 1.2, endTime: 1.4),
        ]

        let result = try await analyzer.analyze(
            mediaURL: wavURL,
            words: words,
            config: AcousticAnalysisConfig(
                detectSilencePauses: false,
                detectFillerWords: true,
                detectRepeatedTakes: true
            )
        )

        #expect(pcmReadCount.withLock { $0 } == 0, "PCM reader must not run when detectSilencePauses == false")
        #expect(await executor.stats().totalExecutedOperations == 0)
        #expect(result.envelopeDBFS.isEmpty)
        #expect(!result.candidates.contains { $0.kind == .silencePause })
        #expect(result.candidates.contains { $0.kind == .fillerWord })
        #expect(result.candidates.contains { $0.kind == .repeatedTake })
    }

    // MARK: - SPEC-6: Bounded SpeechPCMExecutor & Cancellation Propagation

    @Test("SpeechPCMExecutor enforces concurrency cap of 2 and cancels queued waiters cleanly", .timeLimit(.minutes(1)))
    func speechPCMExecutorEnforcesConcurrencyLimitAndCancelsQueued() async throws {
        let executor = SpeechPCMExecutor(maxConcurrentOperations: 2)
        let running = OSAllocatedUnfairLock(initialState: 0)
        let maxObserved = OSAllocatedUnfairLock(initialState: 0)
        let enteredSem = DispatchSemaphore(value: 0)
        let releaseSem = DispatchSemaphore(value: 0)
        let queuedExecuted = OSAllocatedUnfairLock(initialState: false)

        // Start 2 long-running operations that fill both permits.
        let t1 = Task {
            try await executor.run { flag in
                let current = running.withLock { count -> Int in
                    count += 1
                    return count
                }
                maxObserved.withLock { $0 = max($0, current) }
                defer { running.withLock { $0 -= 1 } }
                enteredSem.signal()
                releaseSem.wait()
                try flag.checkCancellation()
                return 1
            }
        }
        let t2 = Task {
            try await executor.run { flag in
                let current = running.withLock { count -> Int in
                    count += 1
                    return count
                }
                maxObserved.withLock { $0 = max($0, current) }
                defer { running.withLock { $0 -= 1 } }
                enteredSem.signal()
                releaseSem.wait()
                try flag.checkCancellation()
                return 2
            }
        }

        // Wait until both permits are actively running on the GCD worker queue.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                enteredSem.wait()
                enteredSem.wait()
                cont.resume()
            }
        }

        // Start a 3rd queued task and cancel it while queued; it must never run its operation.
        let queuedCancelled = Task {
            try await executor.run { _ in
                queuedExecuted.withLock { $0 = true }
                return 3
            }
        }
        // Start a 4th queued task that remains active and should succeed once permits free.
        let queuedActive = Task {
            try await executor.run { _ in
                let current = running.withLock { count -> Int in
                    count += 1
                    return count
                }
                maxObserved.withLock { $0 = max($0, current) }
                defer { running.withLock { $0 -= 1 } }
                return 4
            }
        }

        try await Task.sleep(for: .milliseconds(30))
        queuedCancelled.cancel()
        do {
            _ = try await queuedCancelled.value
            Issue.record("Expected queuedCancelled to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }
        #expect(queuedExecuted.withLock { $0 } == false)

        // Release both active tasks so t1, t2, and queuedActive finish.
        releaseSem.signal()
        releaseSem.signal()

        #expect(try await t1.value == 1)
        #expect(try await t2.value == 2)
        #expect(try await queuedActive.value == 4)

        let stats = await executor.stats()
        #expect(stats.activeOperations == 0)
        #expect(stats.peakConcurrentOperations == 2)
        #expect(maxObserved.withLock { $0 } <= 2)
    }

    @Test("AcousticEditAnalyzer and AVAudioTrackExtractor share bounded PCM executor and abort active reads on cancellation", .timeLimit(.minutes(1)))
    func realPCMOperationsRespectSharedCapAndAbortOnCancel() async throws {
        // 4.0s WAV produces many PCM chunks.
        let wavURL = try makeWAVFixture(segments: [
            (1.5, 0.4, 440),
            (1.0, 0.0, 0),
            (1.5, 0.4, 440),
        ])
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let executor = SpeechPCMExecutor(maxConcurrentOperations: 2)

        // 1. Run 4 concurrent real WAV operations across both analyzer and extractor -> peak <= 2.
        let resultsCount = try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<4 {
                if i % 2 == 0 {
                    group.addTask {
                        let res = try await AcousticEditAnalyzer(pcmExecutor: executor).analyze(mediaURL: wavURL)
                        return res.envelopeDBFS.count
                    }
                } else {
                    group.addTask {
                        let extracted = try await AVAudioTrackExtractor(pcmExecutor: executor)
                            .extractMono16kAudio(from: wavURL, selection: .microphone)
                        defer { try? FileManager.default.removeItem(at: extracted) }
                        return 1
                    }
                }
            }
            var total = 0
            for try await value in group {
                total += value
            }
            return total
        }
        #expect(resultsCount > 0)
        let statsAfterBatch = await executor.stats()
        #expect(statsAfterBatch.activeOperations == 0)
        #expect(statsAfterBatch.peakConcurrentOperations <= 2)

        // 2. Active PCM read cancellation inside AVAudioTrackExtractor aborts cleanly & releases permit.
        let enteredSem = DispatchSemaphore(value: 0)
        let releaseSem = DispatchSemaphore(value: 0)
        let buffersRead = OSAllocatedUnfairLock(initialState: 0)
        let extractor = AVAudioTrackExtractor(
            pcmExecutor: executor,
            onSampleBufferRead: {
                let n = buffersRead.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 {
                    enteredSem.signal()
                    releaseSem.wait()
                }
            }
        )

        let extractTask = Task {
            try await extractor.extractMono16kAudio(from: wavURL, selection: .microphone)
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                enteredSem.wait()
                cont.resume()
            }
        }
        extractTask.cancel()
        releaseSem.signal()

        do {
            let url = try await extractTask.value
            try? FileManager.default.removeItem(at: url)
            Issue.record("Expected SpeechTranscriptionError.cancelled")
        } catch let error as SpeechTranscriptionError {
            #expect(error == .cancelled)
        }
        #expect(await executor.stats().activeOperations == 0)
    }

    // MARK: - ARCH-A1: SpeechRecognitionCancellationCoordinator.registerTaskCancel

    @Test("SpeechRecognitionCancellationCoordinator.registerTaskCancel does not cancel task after synchronous normal completion")
    func registerTaskCancelSkipsCancelWhenAlreadyNormallyTerminated() async throws {
        let cancelCalled = OSAllocatedUnfairLock(initialState: 0)

        let value = try await SpeechRecognitionCancellationCoordinator<String>.run { coordinator in
            // Synchronously complete before registerTaskCancel runs.
            let finished = coordinator.finish(returning: "completed-synchronously")
            #expect(finished)
            return {
                cancelCalled.withLock { $0 += 1 }
            }
        }

        #expect(value == "completed-synchronously")
        #expect(cancelCalled.withLock { $0 } == 0, "Normal synchronous completion must NOT invoke cancelTask()")
    }
}
