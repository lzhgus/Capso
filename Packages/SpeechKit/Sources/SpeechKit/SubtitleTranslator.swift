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

/// Execution options for ``SubtitleTranslator``.
public struct SubtitleTranslationOptions: Sendable, Equatable {
    /// When `true`, identical cue `primaryText` strings are coalesced and translated once,
    /// then fanned back out to every original cue index.
    public let deduplicateIdenticalTexts: Bool
    /// Maximum number of translation batches executed concurrently via bounded `TaskGroup`.
    public let maxConcurrentBatches: Int

    public init(
        deduplicateIdenticalTexts: Bool = false,
        maxConcurrentBatches: Int = 1
    ) {
        self.deduplicateIdenticalTexts = deduplicateIdenticalTexts
        self.maxConcurrentBatches = max(1, maxConcurrentBatches)
    }

    /// Sequential execution without deduplication (backward-compatible default).
    public static let standard = SubtitleTranslationOptions(
        deduplicateIdenticalTexts: false,
        maxConcurrentBatches: 1
    )

    /// High-throughput preset: deduplicates repeated cue strings and translates up to 4 batches concurrently.
    public static let highThroughput = SubtitleTranslationOptions(
        deduplicateIdenticalTexts: true,
        maxConcurrentBatches: 4
    )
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

    /// Batch-translates `cues` into `secondaryText` in original order.
    ///
    /// - Parameters:
    ///   - cues: Subtitle cues whose `primaryText` will be translated.
    ///   - sourceLanguage: Optional BCP-47 source language code. If `nil`, auto-detected via `NLLanguageRecognizer`.
    ///   - targetLanguage: Target BCP-47 language code (e.g., `"en"`, `"zh-Hans"`, `"ja"`).
    ///   - requireInstalledPack: When `true`, preflights `session.status(from:to:)` and throws
    ///     ``SubtitleTranslationError/languagePackUnavailable(source:target:status:)`` if not `.installed`.
    ///   - deduplicateIdenticalTexts: When `true`, identical `primaryText` strings are translated once
    ///     and mapped back to all matching cue indices. Default is `false`.
    ///   - maxConcurrentBatches: Maximum in-flight translation batches (`>= 1`). Default is `1` (sequential).
    ///   - progress: Optional progress callback invoked with values in `0.0...1.0` as each batch completes.
    public func translate(
        cues: [SubtitleCue],
        from sourceLanguage: String? = nil,
        to targetLanguage: String,
        requireInstalledPack: Bool = false,
        deduplicateIdenticalTexts: Bool = false,
        maxConcurrentBatches: Int = 1,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SubtitleTranslationResult {
        try await translateInternal(
            cues: cues,
            from: sourceLanguage,
            to: targetLanguage,
            requireInstalledPack: requireInstalledPack,
            deduplicateIdenticalTexts: deduplicateIdenticalTexts,
            maxConcurrentBatches: maxConcurrentBatches,
            progress: progress
        )
    }

    /// Batch-translates `cues` using a ``SubtitleTranslationOptions`` preset (e.g. `.highThroughput`).
    public func translate(
        cues: [SubtitleCue],
        from sourceLanguage: String? = nil,
        to targetLanguage: String,
        requireInstalledPack: Bool = false,
        options: SubtitleTranslationOptions,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SubtitleTranslationResult {
        try await translateInternal(
            cues: cues,
            from: sourceLanguage,
            to: targetLanguage,
            requireInstalledPack: requireInstalledPack,
            deduplicateIdenticalTexts: options.deduplicateIdenticalTexts,
            maxConcurrentBatches: options.maxConcurrentBatches,
            progress: progress
        )
    }

    /// High-throughput convenience overload enabling cue deduplication and bounded concurrent batching.
    public func translate(
        cues: [SubtitleCue],
        from sourceLanguage: String? = nil,
        to targetLanguage: String,
        requireInstalledPack: Bool = false,
        deduplicate: Bool,
        maxConcurrentBatches: Int = 4,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SubtitleTranslationResult {
        try await translateInternal(
            cues: cues,
            from: sourceLanguage,
            to: targetLanguage,
            requireInstalledPack: requireInstalledPack,
            deduplicateIdenticalTexts: deduplicate,
            maxConcurrentBatches: maxConcurrentBatches,
            progress: progress
        )
    }

    private struct WorkBatch: Sendable {
        let texts: [String]
        let cueIndexGroups: [[Int]]
        let cueCount: Int
    }

    private struct BatchExecutionResult: Sendable {
        let batchIndex: Int
        let translations: [String]
        let detectedSource: String
    }

    private func translateInternal(
        cues: [SubtitleCue],
        from sourceLanguage: String?,
        to targetLanguage: String,
        requireInstalledPack: Bool,
        deduplicateIdenticalTexts: Bool,
        maxConcurrentBatches: Int,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> SubtitleTranslationResult {
        guard !cues.isEmpty else {
            progress?(1.0)
            return SubtitleTranslationResult(
                cues: [],
                detectedSourceLanguage: normalizeExplicitLanguage(sourceLanguage),
                targetLanguage: targetLanguage
            )
        }

        var translatableIndices: [Int] = []
        translatableIndices.reserveCapacity(cues.count)
        for idx in cues.indices {
            if !Self.isWhitespaceOnly(cues[idx].primaryText) {
                translatableIndices.append(idx)
            }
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
        let preDetectedSource = explicitSource ?? Self.detectSourceLanguage(for: cues, nonEmptyIndices: translatableIndices)

        if let explicit = explicitSource, Self.languagesMatch(explicit, targetLanguage) {
            throw TranslationError.sourceEqualsTarget(language: targetLanguage)
        }

        let session = self.session
        let batchSize = self.batchSize
        let concurrency = max(1, maxConcurrentBatches)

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

        // Partition translatable cues into batches (optionally deduplicating identical strings).
        let batches = Self.buildBatches(
            cues: cues,
            translatableIndices: translatableIndices,
            batchSize: batchSize,
            deduplicateIdenticalTexts: deduplicateIdenticalTexts
        )

        var updatedCues = cues
        var resolvedDetectedSource = preDetectedSource
        let totalCount = translatableIndices.count
        var completedCount = 0

        if concurrency == 1 || batches.count <= 1 {
            for batch in batches {
                try Task.checkCancellation()

                let batchResult = try await session.translate(
                    batch.texts,
                    from: preDetectedSource,
                    to: targetLanguage
                )

                guard batchResult.translations.count == batch.texts.count else {
                    throw TranslationError.translationCountMismatch(
                        expected: batch.texts.count,
                        got: batchResult.translations.count
                    )
                }

                if Self.languagesMatch(batchResult.detectedSource, targetLanguage) {
                    throw TranslationError.sourceEqualsTarget(language: targetLanguage)
                }

                if !batchResult.detectedSource.isEmpty {
                    resolvedDetectedSource = batchResult.detectedSource
                }

                for (cueGroup, translatedText) in zip(batch.cueIndexGroups, batchResult.translations) {
                    for cueIndex in cueGroup {
                        updatedCues[cueIndex].secondaryText = translatedText
                    }
                }

                completedCount += batch.cueCount
                progress?(Double(completedCount) / Double(totalCount))
            }
        } else {
            var detectedSources = [String?](repeating: nil, count: batches.count)

            try await withThrowingTaskGroup(of: BatchExecutionResult.self) { group in
                var nextSubmit = 0
                let initialWindow = min(concurrency, batches.count)

                while nextSubmit < initialWindow {
                    let batchIndex = nextSubmit
                    let batchTexts = batches[batchIndex].texts
                    nextSubmit += 1
                    group.addTask {
                        try Task.checkCancellation()
                        let result = try await session.translate(
                            batchTexts,
                            from: preDetectedSource,
                            to: targetLanguage
                        )
                        guard result.translations.count == batchTexts.count else {
                            throw TranslationError.translationCountMismatch(
                                expected: batchTexts.count,
                                got: result.translations.count
                            )
                        }
                        if Self.languagesMatch(result.detectedSource, targetLanguage) {
                            throw TranslationError.sourceEqualsTarget(language: targetLanguage)
                        }
                        return BatchExecutionResult(
                            batchIndex: batchIndex,
                            translations: result.translations,
                            detectedSource: result.detectedSource
                        )
                    }
                }

                do {
                    for try await output in group {
                        let batch = batches[output.batchIndex]
                        if !output.detectedSource.isEmpty {
                            detectedSources[output.batchIndex] = output.detectedSource
                        }
                        for (cueGroup, translatedText) in zip(batch.cueIndexGroups, output.translations) {
                            for cueIndex in cueGroup {
                                updatedCues[cueIndex].secondaryText = translatedText
                            }
                        }

                        completedCount += batch.cueCount
                        progress?(Double(completedCount) / Double(totalCount))

                        if nextSubmit < batches.count {
                            try Task.checkCancellation()
                            let submitIndex = nextSubmit
                            let submitTexts = batches[submitIndex].texts
                            nextSubmit += 1
                            group.addTask {
                                try Task.checkCancellation()
                                let result = try await session.translate(
                                    submitTexts,
                                    from: preDetectedSource,
                                    to: targetLanguage
                                )
                                guard result.translations.count == submitTexts.count else {
                                    throw TranslationError.translationCountMismatch(
                                        expected: submitTexts.count,
                                        got: result.translations.count
                                    )
                                }
                                if Self.languagesMatch(result.detectedSource, targetLanguage) {
                                    throw TranslationError.sourceEqualsTarget(language: targetLanguage)
                                }
                                return BatchExecutionResult(
                                    batchIndex: submitIndex,
                                    translations: result.translations,
                                    detectedSource: result.detectedSource
                                )
                            }
                        }
                    }
                } catch {
                    group.cancelAll()
                    throw error
                }
            }

            // Preserve deterministic detectedSource ordering (last non-empty batch result).
            for source in detectedSources {
                if let source, !source.isEmpty {
                    resolvedDetectedSource = source
                }
            }
        }

        return SubtitleTranslationResult(
            cues: updatedCues,
            detectedSourceLanguage: resolvedDetectedSource,
            targetLanguage: targetLanguage
        )
    }

    private static func buildBatches(
        cues: [SubtitleCue],
        translatableIndices: [Int],
        batchSize: Int,
        deduplicateIdenticalTexts: Bool
    ) -> [WorkBatch] {
        var batches: [WorkBatch] = []
        if !deduplicateIdenticalTexts {
            let total = translatableIndices.count
            batches.reserveCapacity((total + batchSize - 1) / batchSize)
            var cursor = 0
            while cursor < total {
                let end = min(cursor + batchSize, total)
                let slice = translatableIndices[cursor..<end]
                var texts: [String] = []
                var groups: [[Int]] = []
                texts.reserveCapacity(slice.count)
                groups.reserveCapacity(slice.count)
                for idx in slice {
                    texts.append(cues[idx].primaryText)
                    groups.append([idx])
                }
                batches.append(WorkBatch(texts: texts, cueIndexGroups: groups, cueCount: slice.count))
                cursor = end
            }
            return batches
        }

        // Preserve first-occurrence ordering while coalescing identical cue strings.
        var uniqueTexts: [String] = []
        var cueGroups: [[Int]] = []
        var indexByText: [String: Int] = [:]
        uniqueTexts.reserveCapacity(translatableIndices.count)
        cueGroups.reserveCapacity(translatableIndices.count)
        indexByText.reserveCapacity(translatableIndices.count)

        for cueIdx in translatableIndices {
            let text = cues[cueIdx].primaryText
            if let existing = indexByText[text] {
                cueGroups[existing].append(cueIdx)
            } else {
                indexByText[text] = uniqueTexts.count
                uniqueTexts.append(text)
                cueGroups.append([cueIdx])
            }
        }

        let uniqueCount = uniqueTexts.count
        batches.reserveCapacity((uniqueCount + batchSize - 1) / batchSize)
        var cursor = 0
        while cursor < uniqueCount {
            let end = min(cursor + batchSize, uniqueCount)
            let texts = Array(uniqueTexts[cursor..<end])
            let groups = Array(cueGroups[cursor..<end])
            var cueCount = 0
            for group in groups {
                cueCount += group.count
            }
            batches.append(WorkBatch(texts: texts, cueIndexGroups: groups, cueCount: cueCount))
            cursor = end
        }
        return batches
    }

    /// Detects the dominant BCP-47 language code across a list of subtitle cues.
    public static func detectSourceLanguage(for cues: [SubtitleCue]) -> String? {
        let nonEmpty = cues.indices.filter { !isWhitespaceOnly(cues[$0].primaryText) }
        return detectSourceLanguage(for: cues, nonEmptyIndices: nonEmpty)
    }

    private static func detectSourceLanguage(
        for cues: [SubtitleCue],
        nonEmptyIndices: [Int]
    ) -> String? {
        guard !nonEmptyIndices.isEmpty else { return nil }
        let recognizer = NLLanguageRecognizer()
        // Stream cues into NLLanguageRecognizer without allocating intermediate trimmed arrays.
        // For huge subtitle tracks, sample up to 8,192 UTF-8 bytes evenly across the timeline.
        let maxSampleBytes = 8_192
        var combined = ""
        combined.reserveCapacity(min(maxSampleBytes, nonEmptyIndices.count * 48))
        let strideStep = max(1, nonEmptyIndices.count / 128)
        var i = 0
        while i < nonEmptyIndices.count && combined.utf8.count < maxSampleBytes {
            let trimmed = cues[nonEmptyIndices[i]].primaryText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if !combined.isEmpty { combined.append("\n") }
                combined.append(trimmed)
            }
            i += strideStep
        }
        guard !combined.isEmpty else { return nil }
        recognizer.processString(combined)
        guard let dominant = recognizer.dominantLanguage else { return nil }
        return canonicalBCP47(from: dominant.rawValue)
    }

    @inline(__always)
    private static func isWhitespaceOnly(_ text: String) -> Bool {
        for b in text.utf8 {
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                continue
            }
            if b < 0x80 {
                return false
            }
            return text.unicodeScalars.allSatisfy { $0.properties.isWhitespace }
        }
        return true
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
