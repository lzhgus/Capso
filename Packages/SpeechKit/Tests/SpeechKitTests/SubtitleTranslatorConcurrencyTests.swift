import CapsoTestSupport
import EditorKit
import Foundation
import os
import Testing
import TranslationKit
@testable import SpeechKit

private final class ConcurrentMockTranslationSession: TranslationSessioning, @unchecked Sendable {
    private struct State {
        var activeCalls = 0
        var peakConcurrency = 0
        var totalBatches = 0
        var totalTextsTranslated = 0
        var recordedBatches: [[String]] = []
        var failBatchContaining: String?
        var mismatchBatchContaining: String?
    }

    private let concurrencyBarrier: (gate: AsyncGate, threshold: Int)?
    private let detectedSource: String
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        requiredConcurrency: Int? = nil,
        detectedSource: String = "en",
        failBatchContaining: String? = nil,
        mismatchBatchContaining: String? = nil
    ) {
        self.concurrencyBarrier = requiredConcurrency.map { (AsyncGate(isOpen: false), $0) }
        self.detectedSource = detectedSource
        self.state.withLock {
            $0.failBatchContaining = failBatchContaining
            $0.mismatchBatchContaining = mismatchBatchContaining
        }
    }

    var peakConcurrency: Int { state.withLock { $0.peakConcurrency } }
    var totalBatches: Int { state.withLock { $0.totalBatches } }
    var totalTextsTranslated: Int { state.withLock { $0.totalTextsTranslated } }
    var recordedBatches: [[String]] { state.withLock { $0.recordedBatches } }

    func translate(
        _ sources: [String],
        from: String?,
        to target: String
    ) async throws -> TranslationSessionResult {
        let (shouldFail, shouldMismatch, currentActive) = state.withLock { s -> (Bool, Bool, Int) in
            s.activeCalls += 1
            if s.activeCalls > s.peakConcurrency {
                s.peakConcurrency = s.activeCalls
            }
            s.totalBatches += 1
            s.totalTextsTranslated += sources.count
            s.recordedBatches.append(sources)
            return (
                s.failBatchContaining.map { sources.contains($0) } ?? false,
                s.mismatchBatchContaining.map { sources.contains($0) } ?? false,
                s.activeCalls
            )
        }
        defer {
            state.withLock { $0.activeCalls -= 1 }
        }

        if let barrier = concurrencyBarrier {
            if currentActive >= barrier.threshold {
                barrier.gate.open()
            } else {
                _ = try await barrier.gate.wait(timeout: .seconds(1))
            }
        }
        try Task.checkCancellation()

        if shouldFail {
            throw TranslationError.sessionFailed(
                underlying: NSError(domain: "ConcurrentMock", code: 500, userInfo: [NSLocalizedDescriptionKey: "injected"])
            )
        }
        if shouldMismatch {
            return TranslationSessionResult(
                translations: Array(sources.dropLast()),
                detectedSource: detectedSource
            )
        }
        return TranslationSessionResult(
            translations: sources.map { "[\(target)] \($0)" },
            detectedSource: detectedSource
        )
    }

    func status(from: String, to: String) async -> LanguagePairStatus {
        .installed
    }
}

@Suite("SubtitleTranslator Deduplication & Concurrent Batching")
struct SubtitleTranslatorConcurrencyTests {

    @Test("deduplicateIdenticalTexts coalesces repeated cues and restores exact indices")
    func deduplicationRestoresExactIndices() async throws {
        let session = ConcurrentMockTranslationSession()
        let translator = SubtitleTranslator(session: session, batchSize: 4)

        let cues = [
            SubtitleCue(startTime: 0, endTime: 1, primaryText: "Okay."),
            SubtitleCue(startTime: 1, endTime: 2, primaryText: "   "),
            SubtitleCue(startTime: 2, endTime: 3, primaryText: "Thank you."),
            SubtitleCue(startTime: 3, endTime: 4, primaryText: "Okay."),
            SubtitleCue(startTime: 4, endTime: 5, primaryText: "[Music]"),
            SubtitleCue(startTime: 5, endTime: 6, primaryText: "Unique line A"),
            SubtitleCue(startTime: 6, endTime: 7, primaryText: "Thank you."),
            SubtitleCue(startTime: 7, endTime: 8, primaryText: "Unique line B"),
            SubtitleCue(startTime: 8, endTime: 9, primaryText: "[Music]"),
            SubtitleCue(startTime: 9, endTime: 10, primaryText: "Okay."),
        ]

        let progressValues = OSAllocatedUnfairLock(initialState: [Double]())
        let result = try await translator.translate(
            cues: cues,
            from: "en",
            to: "zh-Hans",
            deduplicateIdenticalTexts: true,
            maxConcurrentBatches: 1
        ) { p in
            progressValues.withLock { $0.append(p) }
        }

        // 9 non-empty cues collapsed to 5 unique strings -> 2 batches of [4, 1].
        #expect(session.totalTextsTranslated == 5)
        #expect(session.totalBatches == 2)
        #expect(session.recordedBatches == [
            ["Okay.", "Thank you.", "[Music]", "Unique line A"],
            ["Unique line B"],
        ])

        #expect(result.cues.count == cues.count)
        for i in cues.indices {
            #expect(result.cues[i].id == cues[i].id)
            if i == 1 {
                #expect(result.cues[i].secondaryText == nil)
            } else {
                #expect(result.cues[i].secondaryText == "[zh-Hans] \(cues[i].primaryText)")
            }
        }

        let progress = progressValues.withLock { $0 }
        #expect(progress.count == 2)
        // Batch 1 covers 8 cues (3*"Okay." + 2*"Thank you." + 2*"[Music]" + 1*"Unique line A"), batch 2 covers 1.
        #expect(abs(progress[0] - (8.0 / 9.0)) < 1e-6)
        #expect(abs(progress[1] - 1.0) < 1e-6)
    }

    @Test("high-throughput API bounds concurrent batches and preserves exact cue ordering")
    func boundedConcurrentBatches() async throws {
        let session = ConcurrentMockTranslationSession(requiredConcurrency: 2)
        let translator = SubtitleTranslator(session: session, batchSize: 10)

        // 160 cues: 80 unique + 80 repeated conversational cues -> 8 unique batches.
        let repeated = ["Okay.", "Thank you.", "[Music]", "Right."]
        var cues: [SubtitleCue] = []
        cues.reserveCapacity(160)
        for i in 0..<160 {
            let text = (i % 2 == 0) ? repeated[(i / 2) % repeated.count] : "Distinct sentence number \(i)"
            cues.append(SubtitleCue(startTime: Double(i), endTime: Double(i) + 0.8, primaryText: text))
        }

        let progressBox = OSAllocatedUnfairLock(initialState: [Double]())
        let result = try await translator.translate(
            cues: cues,
            from: "en",
            to: "ja",
            deduplicate: true,
            maxConcurrentBatches: 4
        ) { value in
            progressBox.withLock { $0.append(value) }
        }

        // 84 unique strings -> 9 batches (8x10 + 4).
        #expect(session.totalTextsTranslated == 84)
        #expect(session.totalBatches == 9)
        #expect(session.peakConcurrency >= 2)
        #expect(session.peakConcurrency <= 4)

        #expect(result.cues.count == cues.count)
        for i in cues.indices {
            #expect(result.cues[i].id == cues[i].id)
            #expect(result.cues[i].secondaryText == "[ja] \(cues[i].primaryText)")
        }

        let updates = progressBox.withLock { $0 }
        #expect(updates.last.map { abs($0 - 1.0) < 1e-6 } == true)
        // Progress must be monotonically non-decreasing.
        for i in 1..<updates.count {
            #expect(updates[i] >= updates[i - 1])
        }
    }

    @Test("options preset .highThroughput matches explicit deduplicate + concurrency behavior")
    func highThroughputPreset() async throws {
        let session = ConcurrentMockTranslationSession(requiredConcurrency: 2)
        let translator = SubtitleTranslator(session: session, batchSize: 5)

        let cues = (0..<40).map { i in
            SubtitleCue(startTime: Double(i), endTime: Double(i) + 0.5, primaryText: "Line \(i % 20)")
        }

        let result = try await translator.translate(
            cues: cues,
            from: "en",
            to: "fr",
            options: .highThroughput
        )

        #expect(session.totalTextsTranslated == 20)
        #expect(session.totalBatches == 4)
        #expect(session.peakConcurrency >= 2)
        #expect(session.peakConcurrency <= 4)
        for i in cues.indices {
            #expect(result.cues[i].secondaryText == "[fr] Line \(i % 20)")
        }
    }

    @Test("concurrent mode propagates batch failure and count mismatch cleanly")
    func concurrentErrorPropagation() async {
        let cues = (0..<30).map { i in
            SubtitleCue(startTime: Double(i), endTime: Double(i) + 0.5, primaryText: "Cue \(i)")
        }

        let failingSession = ConcurrentMockTranslationSession(failBatchContaining: "Cue 15")
        let failingTranslator = SubtitleTranslator(session: failingSession, batchSize: 5)
        do {
            _ = try await failingTranslator.translate(
                cues: cues,
                from: "en",
                to: "zh-Hans",
                deduplicate: true,
                maxConcurrentBatches: 4
            )
            Issue.record("Expected sessionFailed error")
        } catch TranslationError.sessionFailed {
            // expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let mismatchSession = ConcurrentMockTranslationSession(mismatchBatchContaining: "Cue 20")
        let mismatchTranslator = SubtitleTranslator(session: mismatchSession, batchSize: 5)
        do {
            _ = try await mismatchTranslator.translate(
                cues: cues,
                from: "en",
                to: "zh-Hans",
                deduplicate: false,
                maxConcurrentBatches: 4
            )
            Issue.record("Expected translationCountMismatch")
        } catch TranslationError.translationCountMismatch {
            // expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
