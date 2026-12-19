import Foundation
import NaturalLanguage
import Observation
import SpeechKit
import SwiftUI
import Translation
import TranslationKit

/// `@MainActor` host bridge connecting SwiftUI's `.translationTask` modifier in `RecordingEditorView`
/// to `SpeechKit.SubtitleTranslator` via `TranslationKit.TranslationSessioning`.
///
/// Uses macOS 15+ native on-device `Translation` framework exclusively — zero external APIs.
@MainActor
@Observable
final class AppleTranslationSessionBridge {
    var configuration: TranslationSession.Configuration?
    private(set) var isAttached = false

    private struct PendingRequest {
        let sources: [String]
        let continuation: CheckedContinuation<TranslationSessionResult, Error>
    }

    @ObservationIgnored private var pendingRequest: PendingRequest?

    func markAttached(_ attached: Bool) {
        isAttached = attached
        if !attached {
            cancelPending()
        }
    }

    func cancelPending() {
        guard let pending = pendingRequest else { return }
        pendingRequest = nil
        pending.continuation.resume(throwing: CancellationError())
    }

    func translate(
        _ sources: [String],
        from sourceLanguage: String?,
        to targetLanguage: String
    ) async throws -> TranslationSessionResult {
        guard !sources.isEmpty else {
            return TranslationSessionResult(translations: [], detectedSource: sourceLanguage ?? "")
        }

        let resolvedSourceCode = sourceLanguage ?? Self.detectDominantLanguage(in: sources)

        if isAttached {
            cancelPending()
            let sourceLang = resolvedSourceCode.map { Locale.Language(identifier: $0) }
            let targetLang = Locale.Language(identifier: targetLanguage)

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.pendingRequest = PendingRequest(sources: sources, continuation: continuation)
                    let nextConfig = TranslationSession.Configuration(source: sourceLang, target: targetLang)
                    if self.configuration == nextConfig {
                        self.configuration?.invalidate()
                    } else {
                        self.configuration = nextConfig
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelPending()
                }
            }
        }

        // Headless fallback on macOS 26+ when no SwiftUI window is attached.
        if #available(macOS 26.0, *), let sourceCode = resolvedSourceCode {
            let sourceLang = Locale.Language(identifier: sourceCode)
            let targetLang = Locale.Language(identifier: targetLanguage)
            let availability = LanguageAvailability()
            let status = await availability.status(from: sourceLang, to: targetLang)
            switch status {
            case .installed:
                let session = TranslationSession(installedSource: sourceLang, target: targetLang)
                nonisolated(unsafe) let activeSession = session
                return try await Self.executeBatch(sources, using: activeSession, fallbackSource: sourceCode)
            case .supported:
                throw SubtitleTranslationError.languagePackUnavailable(
                    source: sourceCode,
                    target: targetLanguage,
                    status: .supported
                )
            case .unsupported:
                throw SubtitleTranslationError.languagePackUnavailable(
                    source: sourceCode,
                    target: targetLanguage,
                    status: .unsupported
                )
            @unknown default:
                throw SubtitleTranslationError.languagePackUnavailable(
                    source: sourceCode,
                    target: targetLanguage,
                    status: .unsupported
                )
            }
        }

        throw TranslationError.sessionFailed(
            underlying: EditorServiceError.serviceUnavailable(
                "Open the editor window to run macOS offline translation."
            )
        )
    }

    func handleTranslationTask(session: TranslationSession) async {
        guard let pending = pendingRequest else { return }
        pendingRequest = nil

        nonisolated(unsafe) let activeSession = session
        let fallbackSource = session.sourceLanguage?.minimalIdentifier ?? ""
        do {
            let result = try await Self.executeBatch(
                pending.sources,
                using: activeSession,
                fallbackSource: fallbackSource
            )
            pending.continuation.resume(returning: result)
        } catch {
            pending.continuation.resume(throwing: error)
        }
    }

    private nonisolated static func executeBatch(
        _ sources: [String],
        using session: TranslationSession,
        fallbackSource: String
    ) async throws -> TranslationSessionResult {
        let requests = sources.enumerated().map { index, text in
            TranslationSession.Request(sourceText: text, clientIdentifier: String(index))
        }
        let responses = try await session.translations(from: requests)

        var ordered = Array(repeating: "", count: sources.count)
        var detectedSource = fallbackSource

        for (offset, response) in responses.enumerated() {
            let index = response.clientIdentifier.flatMap(Int.init) ?? offset
            if index >= 0, index < ordered.count {
                ordered[index] = response.targetText
            }
            if detectedSource.isEmpty {
                detectedSource = response.sourceLanguage.minimalIdentifier
            }
        }

        return TranslationSessionResult(
            translations: ordered,
            detectedSource: detectedSource
        )
    }

    private static func detectDominantLanguage(in sources: [String]) -> String? {
        let combined = sources
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !combined.isEmpty else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(combined)
        return recognizer.dominantLanguage?.rawValue
    }
}

/// Real `TranslationKit.TranslationSessioning` implementation backed by Apple's macOS 15+
/// native offline `Translation` framework (`LanguageAvailability` + `TranslationSession`).
final class AppleTranslationSession: TranslationSessioning, Sendable {
    private let bridge: AppleTranslationSessionBridge

    init(bridge: AppleTranslationSessionBridge) {
        self.bridge = bridge
    }

    func status(from: String, to: String) async -> LanguagePairStatus {
        let availability = LanguageAvailability()
        let result = await availability.status(
            from: Locale.Language(identifier: from),
            to: Locale.Language(identifier: to)
        )
        switch result {
        case .installed:
            return .installed
        case .supported:
            return .supported
        case .unsupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }

    func translate(
        _ sources: [String],
        from: String?,
        to target: String
    ) async throws -> TranslationSessionResult {
        try await bridge.translate(sources, from: from, to: target)
    }
}
