// Packages/SpeechKit/Sources/SpeechKit/SubtitleTranslator.swift

import EditorKit
import Foundation
import NaturalLanguage
import TranslationKit

/// Errors specific to subtitle translation preflight or language pack state.
public enum SubtitleTranslationError: Error, Sendable, Equatable, LocalizedError {
    /// Required macOS offline translation pack is not installed or the language pair is unsupported.
    case languagePackUnavailable(source: String, target: String, status: LanguagePairStatus)

    public var errorDescription: String? {
        switch self {
        case .languagePackUnavailable(let source, let target, let status):
            switch status {
            case .supported:
                return "Offline translation language pack for \(source) -> \(target) needs to be downloaded."
            case .unsupported:
                return "macOS Translation does not support translating from \(source) to \(target)."
            case .installed:
                return "Translation pack for \(source) -> \(target) is already installed."
            }
        }
    }
}

/// Output of batch bilingual subtitle translation.
public struct SubtitleTranslationResult: Sendable, Equatable {
    /// Translated cues in the exact order of input cues, with `secondaryText` populated.
    public let cues: [SubtitleCue]
    /// Detected or explicitly supplied source BCP-47 language code.
    public let detectedSourceLanguage: String?
    /// Target BCP-47 language code.
    public let targetLanguage: String

    public init(
        cues: [SubtitleCue],
        detectedSourceLanguage: String?,
        targetLanguage: String
    ) {
        self.cues = cues
        self.detectedSourceLanguage = detectedSourceLanguage
        self.targetLanguage = targetLanguage
    }
}

/// Preflight check result describing the detected source language and macOS offline pack status.
public struct SubtitleLanguagePairPreflight: Sendable, Equatable {
    public let sourceLanguage: String?
    public let targetLanguage: String
    public let status: LanguagePairStatus?

    public init(sourceLanguage: String?, targetLanguage: String, status: LanguagePairStatus?) {
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.status = status
    }
}

/// Zero-config bilingual subtitle translator backed directly by `TranslationKit.TranslationSessioning`
/// (macOS 15 native offline translation). Translates `[SubtitleCue]` in bounded batches into
/// `secondaryText`, preserving order and reporting progress.
public actor SubtitleTranslator {
    private let session: any TranslationSessioning
    public let batchSize: Int

    public init(session: any TranslationSessioning, batchSize: Int = 30) {
        self.session = session
        self.batchSize = max(1, batchSize)
    }

    /// Checks whether the macOS offline translation pack for `(sourceLanguage, targetLanguage)` is installed.
    public func languagePairStatus(
        from sourceLanguage: String,
        to targetLanguage: String
    ) async -> LanguagePairStatus {
        await session.status(from: sourceLanguage, to: targetLanguage)
    }

    /// Detects the dominant language across cues using `NLLanguageRecognizer` and checks
    /// the corresponding macOS offline language pack status.
    public func preflight(
        cues: [SubtitleCue],
        sourceLanguage: String? = nil,
        targetLanguage: String
    ) async -> SubtitleLanguagePairPreflight {
        let resolvedSource = normalizeExplicitLanguage(sourceLanguage)
            ?? Self.detectSourceLanguage(for: cues)
        guard let source = resolvedSource else {
            return SubtitleLanguagePairPreflight(
                sourceLanguage: nil,
                targetLanguage: targetLanguage,
                status: nil
            )
        }
        let status = await session.status(from: source, to: targetLanguage)
        return SubtitleLanguagePairPreflight(
            sourceLanguage: source,
            targetLanguage: targetLanguage,
            status: status
        )
    }

    /// Batch-translates `cues` into `secondaryText` in original order.
    ///
    /// - Parameters:
    ///   - cues: Subtitle cues whose `primaryText` will be translated.
    ///   - sourceLanguage: Optional BCP-47 source language code. If `nil`, auto-detected via `NLLanguageRecognizer`.
    ///   - targetLanguage: Target BCP-47 language code (e.g., `"en"`, `"zh-Hans"`, `"ja"`).
    ///   - requireInstalledPack: When `true`, preflights `session.status(from:to:)` and throws
    ///     ``SubtitleTranslationError/languagePackUnavailable(source:target:status:)`` if not `.installed`.
    ///   - progress: Optional progress callback invoked with values in `0.0...1.0` as each batch completes.
    public func translate(
        cues: [SubtitleCue],
        from sourceLanguage: String? = nil,
        to targetLanguage: String,
        requireInstalledPack: Bool = false,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SubtitleTranslationResult {
        guard !cues.isEmpty else {
            progress?(1.0)
            return SubtitleTranslationResult(
                cues: [],
                detectedSourceLanguage: normalizeExplicitLanguage(sourceLanguage),
                targetLanguage: targetLanguage
            )
        }

        let translatableIndices = cues.indices.filter {
            !cues[$0].primaryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        guard !translatableIndices.isEmpty else {
            progress?(1.0)
            return SubtitleTranslationResult(
                cues: cues,
                detectedSourceLanguage: normalizeExplicitLanguage(sourceLanguage),
                targetLanguage: targetLanguage
            )
        }

        let explicitSource = normalizeExplicitLanguage(sourceLanguage)
        let preDetectedSource = explicitSource ?? Self.detectSourceLanguage(for: cues)

        if let explicit = explicitSource, Self.languagesMatch(explicit, targetLanguage) {
            throw TranslationError.sourceEqualsTarget(language: targetLanguage)
        }

        if requireInstalledPack, let source = preDetectedSource {
            let pairStatus = await session.status(from: source, to: targetLanguage)
            if pairStatus != .installed {
                throw SubtitleTranslationError.languagePackUnavailable(
                    source: source,
                    target: targetLanguage,
                    status: pairStatus
                )
            }
        }

        var updatedCues = cues
        var resolvedDetectedSource = preDetectedSource
        let totalCount = translatableIndices.count
        var completedCount = 0

        var cursor = 0
        while cursor < totalCount {
            try Task.checkCancellation()

            let end = min(cursor + batchSize, totalCount)
            let batchIndices = Array(translatableIndices[cursor..<end])
            let batchTexts = batchIndices.map { cues[$0].primaryText }

            let batchResult = try await session.translate(
                batchTexts,
                from: preDetectedSource,
                to: targetLanguage
            )

            guard batchResult.translations.count == batchTexts.count else {
                throw TranslationError.translationCountMismatch(
                    expected: batchTexts.count,
                    got: batchResult.translations.count
                )
            }

            if Self.languagesMatch(batchResult.detectedSource, targetLanguage) {
                throw TranslationError.sourceEqualsTarget(language: targetLanguage)
            }

            if !batchResult.detectedSource.isEmpty {
                resolvedDetectedSource = batchResult.detectedSource
            }

            for (cueIndex, translatedText) in zip(batchIndices, batchResult.translations) {
                updatedCues[cueIndex].secondaryText = translatedText
            }

            completedCount += batchIndices.count
            progress?(Double(completedCount) / Double(totalCount))
            cursor = end
        }

        return SubtitleTranslationResult(
            cues: updatedCues,
            detectedSourceLanguage: resolvedDetectedSource,
            targetLanguage: targetLanguage
        )
    }

    /// Detects the dominant BCP-47 language code across a list of subtitle cues.
    public static func detectSourceLanguage(for cues: [SubtitleCue]) -> String? {
        let combined = cues
            .map { $0.primaryText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !combined.isEmpty else { return nil }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(combined)
        guard let dominant = recognizer.dominantLanguage else { return nil }
        return canonicalBCP47(from: dominant.rawValue)
    }

    // MARK: - Private Helpers

    private func normalizeExplicitLanguage(_ code: String?) -> String? {
        guard let trimmed = code?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return Self.canonicalBCP47(from: trimmed)
    }

    private static func canonicalBCP47(from raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "_", with: "-")
        let lower = normalized.lowercased()
        if lower == "zh-hans" || lower.hasPrefix("zh-hans-") || lower == "zh-cn" || lower == "zh-sg" {
            return "zh-Hans"
        }
        if lower == "zh-hant" || lower.hasPrefix("zh-hant-") || lower == "zh-tw" || lower == "zh-hk" || lower == "zh-mo" {
            return "zh-Hant"
        }
        if lower == "pt" || lower == "pt-br" {
            return "pt-BR"
        }
        if let first = normalized.split(separator: "-").first, !first.isEmpty {
            return String(first).lowercased()
        }
        return normalized
    }

    private static func languagesMatch(_ lhs: String, _ rhs: String) -> Bool {
        canonicalBCP47(from: lhs).caseInsensitiveCompare(canonicalBCP47(from: rhs)) == .orderedSame
    }
}
