// Packages/SpeechKit/Tests/SpeechKitTests/SubtitleTranslatorTests.swift

import EditorKit
import Foundation
import os
import Testing
import TranslationKit
@testable import SpeechKit

private actor MockTranslationSession: TranslationSessioning {
    enum Behavior: Sendable {
        case success
        case mismatchCount
        case offlinePackNeeded
        case sessionFailure(String)
    }

    var behavior: Behavior = .success
    var pairStatus: LanguagePairStatus = .installed
    var detectedSource: String = "en"
    var recordedBatches: [[String]] = []
    var recordedTargets: [String] = []

    func setBehavior(_ newBehavior: Behavior) { behavior = newBehavior }
    func setPairStatus(_ newStatus: LanguagePairStatus) { pairStatus = newStatus }
    func setDetectedSource(_ code: String) { detectedSource = code }

    func translate(
        _ sources: [String],
        from: String?,
        to target: String
    ) async throws -> TranslationSessionResult {
        recordedBatches.append(sources)
        recordedTargets.append(target)

        switch behavior {
        case .success:
            return TranslationSessionResult(
                translations: sources.map { "[\(target)] \($0)" },
                detectedSource: detectedSource
            )
        case .mismatchCount:
            return TranslationSessionResult(
                translations: Array(sources.dropLast()),
                detectedSource: detectedSource
            )
        case .offlinePackNeeded:
            throw TranslationError.needsLanguagePackDownloadOffline
        case .sessionFailure(let msg):
            throw TranslationError.sessionFailed(
                underlying: NSError(domain: "MockTranslation", code: 500, userInfo: [NSLocalizedDescriptionKey: msg])
            )
        }
    }

    func status(from: String, to: String) async -> LanguagePairStatus {
        pairStatus
    }
}

@Suite("SubtitleTranslator")
struct SubtitleTranslatorTests {
    @Test("batches 75 cues into chunks of 30, preserves order, and reports progress")
    func batchesAndPreservesOrderAndProgress() async throws {
        let mock = MockTranslationSession()
        let translator = SubtitleTranslator(session: mock, batchSize: 30)

        let cues = (0..<75).map { idx in
            SubtitleCue(
                startTime: Double(idx),
                endTime: Double(idx) + 0.8,
                primaryText: "English subtitle line number \(idx)"
            )
        }

        let progressBox = OSAllocatedUnfairLock(initialState: [Double]())
        let result = try await translator.translate(
            cues: cues,
            from: "en",
            to: "zh-Hans"
        ) { value in
            progressBox.withLock { $0.append(value) }
        }

        let batches = await mock.recordedBatches
        #expect(batches.map(\.count) == [30, 30, 15])

        #expect(result.cues.count == 75)
        #expect(result.targetLanguage == "zh-Hans")
        #expect(result.detectedSourceLanguage == "en")

        for idx in 0..<75 {
            #expect(result.cues[idx].id == cues[idx].id)
            #expect(result.cues[idx].primaryText == cues[idx].primaryText)
            #expect(result.cues[idx].secondaryText == "[zh-Hans] English subtitle line number \(idx)")
        }

        let updates = progressBox.withLock { $0 }
        #expect(updates.count == 3)
        #expect(abs(updates[0] - (30.0 / 75.0)) < 1e-6)
        #expect(abs(updates[1] - (60.0 / 75.0)) < 1e-6)
        #expect(abs(updates[2] - 1.0) < 1e-6)
    }

    @Test("skips whitespace-only cues during translation while keeping their slots intact")
    func preservesEmptyCueSlots() async throws {
        let mock = MockTranslationSession()
        let translator = SubtitleTranslator(session: mock, batchSize: 10)

        let cues = [
            SubtitleCue(startTime: 0, endTime: 1, primaryText: "First sentence."),
            SubtitleCue(startTime: 1, endTime: 2, primaryText: "   "),
            SubtitleCue(startTime: 2, endTime: 3, primaryText: "Second sentence."),
        ]

        let result = try await translator.translate(cues: cues, from: "en", to: "ja")
        let batches = await mock.recordedBatches
        #expect(batches == [["First sentence.", "Second sentence."]])
        #expect(result.cues.count == 3)
        #expect(result.cues[0].secondaryText == "[ja] First sentence.")
        #expect(result.cues[1].secondaryText == nil)
        #expect(result.cues[2].secondaryText == "[ja] Second sentence.")
    }

    @Test("surfaces missing offline language pack status cleanly via preflight and requireInstalledPack")
    func surfacesMissingOfflineLanguagePack() async {
        let mock = MockTranslationSession()
        await mock.setPairStatus(.supported)
        let translator = SubtitleTranslator(session: mock)

        let cues = [
            SubtitleCue(startTime: 0, endTime: 2, primaryText: "Hello world from macOS offline translation."),
        ]

        let preflight = await translator.preflight(cues: cues, sourceLanguage: "en", targetLanguage: "zh-Hans")
        #expect(preflight.sourceLanguage == "en")
        #expect(preflight.status == .supported)

        do {
            _ = try await translator.translate(
                cues: cues,
                from: "en",
                to: "zh-Hans",
                requireInstalledPack: true
            )
            Issue.record("Expected languagePackUnavailable error")
        } catch let error as SubtitleTranslationError {
            #expect(error == .languagePackUnavailable(source: "en", target: "zh-Hans", status: .supported))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("propagates session errors, count mismatches, and source-equals-target")
    func propagatesErrors() async {
        let mock = MockTranslationSession()
        let translator = SubtitleTranslator(session: mock)
        let cues = [
            SubtitleCue(startTime: 0, endTime: 1, primaryText: "Hello"),
            SubtitleCue(startTime: 1, endTime: 2, primaryText: "World"),
        ]

        // 1. Offline download error
        await mock.setBehavior(.offlinePackNeeded)
        do {
            _ = try await translator.translate(cues: cues, from: "en", to: "zh-Hans")
            Issue.record("Expected needsLanguagePackDownloadOffline")
        } catch TranslationError.needsLanguagePackDownloadOffline {
            // expected
        } catch {
            Issue.record("Wrong error: \(error)")
        }

        // 2. Count mismatch
        await mock.setBehavior(.mismatchCount)
        do {
            _ = try await translator.translate(cues: cues, from: "en", to: "zh-Hans")
            Issue.record("Expected translationCountMismatch")
        } catch let TranslationError.translationCountMismatch(expected, got) {
            #expect(expected == 2)
            #expect(got == 1)
        } catch {
            Issue.record("Wrong error: \(error)")
        }

        // 3. Explicit source == target
        await mock.setBehavior(.success)
        do {
            _ = try await translator.translate(cues: cues, from: "en", to: "en")
            Issue.record("Expected sourceEqualsTarget")
        } catch let TranslationError.sourceEqualsTarget(lang) {
            #expect(lang == "en")
        } catch {
            Issue.record("Wrong error: \(error)")
        }
    }
}
