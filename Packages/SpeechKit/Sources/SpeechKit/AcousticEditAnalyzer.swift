// Packages/SpeechKit/Sources/SpeechKit/AcousticEditAnalyzer.swift

import Accelerate
@preconcurrency import AVFoundation
import EditorKit
import Foundation

/// Classification of an acoustic or transcript-derived cut candidate.
public enum AcousticCutKind: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    /// Low-energy pause or silence gap exceeding the configured duration threshold.
    case silencePause
    /// Hesitation filler word (e.g. "嗯", "啊", "呃", "那个", "um", "uh", "like").
    case fillerWord
    /// Adjacent repeated short phrase where the speaker restarted a take.
    case repeatedTake
}

/// A suggested timeline cut produced by ``AcousticEditAnalyzer``.
public struct AcousticCutCandidate: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var kind: AcousticCutKind
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var label: String
    public var transcriptExcerpt: String?
    public var confidence: Float
    /// Default selection state: `.silencePause` defaults to `true`; `.fillerWord` and
    /// `.repeatedTake` default to `false` so users explicitly opt in.
    public var isSelected: Bool

    public init(
        id: UUID = UUID(),
        kind: AcousticCutKind,
        startTime: TimeInterval,
        endTime: TimeInterval,
        label: String,
        transcriptExcerpt: String? = nil,
        confidence: Float = 1.0,
        isSelected: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.startTime = startTime
        self.endTime = endTime
        self.label = label
        self.transcriptExcerpt = transcriptExcerpt
        self.confidence = confidence
        self.isSelected = isSelected ?? (kind == .silencePause)
    }

    public var duration: TimeInterval {
        max(0, endTime - startTime)
    }
}

/// Tunable parameters for acoustic silence detection, filler matching, and repeated-take analysis.
public struct AcousticAnalysisConfig: Sendable, Equatable {
    /// Analysis window step in seconds (default `0.01` = 10ms).
    public var frameDuration: TimeInterval
    /// Minimum contiguous silence duration required before suggesting a cut (default `0.45s`).
    public var minSilenceDuration: TimeInterval
    /// Speech buffer preserved on each speech-adjacent edge so cuts never clip syllables (default `0.08s` = 80ms).
    public var speechPadding: TimeInterval
    /// Optional fixed dBFS silence threshold. When `nil`, adaptive noise-floor estimation is used.
    public var fixedSilenceThresholdDBFS: Float?
    /// dB margin above the estimated noise floor for the adaptive silence cutoff (default `10.0 dB`).
    public var adaptiveNoiseMarginDB: Float
    /// Lower clamp for adaptive silence threshold in dBFS (default `-55.0 dBFS`).
    public var minAdaptiveThresholdDBFS: Float
    /// Upper clamp for adaptive silence threshold in dBFS (default `-28.0 dBFS`).
    public var maxAdaptiveThresholdDBFS: Float
    /// Maximum pause between an abandoned take and its repetition (default `1.5s`).
    public var maxRepeatedTakeGap: TimeInterval
    /// Minimum word count for multi-word repeated phrase detection (default `2`).
    public var minRepeatedPhraseWords: Int
    /// Maximum word count for repeated phrase detection (default `6`).
    public var maxRepeatedPhraseWords: Int
    /// Normalized lowercase filler words (Chinese and English).
    public var fillerWords: Set<String>
    /// Audio track selection when analyzing a multi-track recording.
    public var trackSelection: AudioTrackSelection
    /// Whether to detect silence pauses (disabling skips full-track PCM decoding in `analyze(mediaURL:...)`).
    public var detectSilencePauses: Bool
    /// Whether to detect hesitation filler words from transcript words.
    public var detectFillerWords: Bool
    /// Whether to detect adjacent repeated takes from transcript words.
    public var detectRepeatedTakes: Bool

    public static let defaultFillerWords: Set<String> = [
        // Chinese hesitation fillers
        "嗯", "啊", "呃", "额", "那个", "嗯哼",
        // English hesitation fillers
        "um", "uh", "erm", "uhm", "hmm", "hm", "ah", "like",
    ]

    public init(
        frameDuration: TimeInterval = 0.01,
        minSilenceDuration: TimeInterval = 0.45,
        speechPadding: TimeInterval = 0.08,
        fixedSilenceThresholdDBFS: Float? = nil,
        adaptiveNoiseMarginDB: Float = 10.0,
        minAdaptiveThresholdDBFS: Float = -55.0,
        maxAdaptiveThresholdDBFS: Float = -28.0,
        maxRepeatedTakeGap: TimeInterval = 1.5,
        minRepeatedPhraseWords: Int = 2,
        maxRepeatedPhraseWords: Int = 6,
        fillerWords: Set<String> = AcousticAnalysisConfig.defaultFillerWords,
        trackSelection: AudioTrackSelection = .microphone,
        detectSilencePauses: Bool = true,
        detectFillerWords: Bool = true,
        detectRepeatedTakes: Bool = true
    ) {
        self.frameDuration = max(0.002, frameDuration)
        self.minSilenceDuration = max(0.05, minSilenceDuration)
        self.speechPadding = max(0, speechPadding)
        self.fixedSilenceThresholdDBFS = fixedSilenceThresholdDBFS
        self.adaptiveNoiseMarginDB = adaptiveNoiseMarginDB
        self.minAdaptiveThresholdDBFS = minAdaptiveThresholdDBFS
        self.maxAdaptiveThresholdDBFS = maxAdaptiveThresholdDBFS
        self.maxRepeatedTakeGap = max(0, maxRepeatedTakeGap)
        self.minRepeatedPhraseWords = max(1, minRepeatedPhraseWords)
        self.maxRepeatedPhraseWords = max(self.minRepeatedPhraseWords, maxRepeatedPhraseWords)
        self.fillerWords = fillerWords
        self.trackSelection = trackSelection
        self.detectSilencePauses = detectSilencePauses
        self.detectFillerWords = detectFillerWords
        self.detectRepeatedTakes = detectRepeatedTakes
    }

    public static let `default` = AcousticAnalysisConfig()
}

/// Complete output of an acoustic analysis pass.
public struct AcousticAnalysisResult: Sendable, Equatable {
    public let candidates: [AcousticCutCandidate]
    /// 10ms RMS dBFS envelope computed across the analyzed audio track.
    public let envelopeDBFS: [Float]
    /// Effective dBFS silence threshold chosen by the adaptive estimator (or fixed override).
    public let silenceThresholdDBFS: Float
    /// Estimated background noise floor in dBFS.
    public let estimatedNoiseFloorDBFS: Float
    /// Total duration of the analyzed audio in seconds.
    public let totalDuration: TimeInterval

    public init(
        candidates: [AcousticCutCandidate],
        envelopeDBFS: [Float],
        silenceThresholdDBFS: Float,
        estimatedNoiseFloorDBFS: Float,
        totalDuration: TimeInterval
    ) {
        self.candidates = candidates
        self.envelopeDBFS = envelopeDBFS
        self.silenceThresholdDBFS = silenceThresholdDBFS
        self.estimatedNoiseFloorDBFS = estimatedNoiseFloorDBFS
        self.totalDuration = totalDuration
    }
}

/// Result of converting selected ``AcousticCutCandidate``s into merged `EditorKit.TrimRegion`s.
public struct TrimRegionConversionResult: Sendable, Equatable {
    public let trimRegions: [TrimRegion]
    public let totalTimeSaved: TimeInterval

    public init(trimRegions: [TrimRegion], totalTimeSaved: TimeInterval) {
        self.trimRegions = trimRegions
        self.totalTimeSaved = totalTimeSaved
    }

    public static func == (lhs: TrimRegionConversionResult, rhs: TrimRegionConversionResult) -> Bool {
        guard lhs.trimRegions.count == rhs.trimRegions.count,
              abs(lhs.totalTimeSaved - rhs.totalTimeSaved) < 1e-9 else {
            return false
        }
        return zip(lhs.trimRegions, rhs.trimRegions).allSatisfy { a, b in
            abs(a.startTime - b.startTime) < 1e-9 && abs(a.endTime - b.endTime) < 1e-9
        }
    }
}

/// Errors thrown while decoding audio for acoustic silence analysis.
public enum AcousticAnalysisError: Error, Sendable, Equatable, LocalizedError {
    case noAudioTrack
    case audioReadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noAudioTrack:
            return "No audio track found for acoustic analysis."
        case .audioReadFailed(let detail):
            return "Failed to decode audio samples: \(detail)"
        }
    }
}

/// Analyzes audio PCM envelopes (10ms RMS dBFS via Accelerate `vDSP_rmsqv`) together with
/// optional `[TranscriptWord]` timestamps to detect silence pauses, filler words, and repeated takes.
public struct AcousticEditAnalyzer: Sendable {
    private static let analysisSampleRate: Double = 16_000.0
    private static let silenceFloorDBFS: Float = -120.0
    private static let tokenTrimCharacterSet = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)

    private struct NormalizedWord {
        let word: TranscriptWord
        let normalized: String
    }

    private struct SendableEnvelopeContext: @unchecked Sendable {
        let asset: AVURLAsset
        let selectedTracks: [AVAssetTrack]
        let frameDuration: TimeInterval
    }

    private let pcmExecutor: SpeechPCMExecutor
    private let onSampleBufferRead: (@Sendable () -> Void)?

    public init() {
        self.pcmExecutor = .shared
        self.onSampleBufferRead = nil
    }

    init(
        pcmExecutor: SpeechPCMExecutor = .shared,
        onSampleBufferRead: (@Sendable () -> Void)? = nil
    ) {
        self.pcmExecutor = pcmExecutor
        self.onSampleBufferRead = onSampleBufferRead
    }

    // MARK: - Media Asset Analysis

    /// Decodes PCM samples from `mediaURL` using `AVAssetReader`, computes 10ms RMS dBFS envelopes,
    /// and detects silence pauses, filler words, and repeated takes.
    ///
    /// When `config.detectSilencePauses` is `false`, full-track PCM decoding is skipped entirely.
    public func analyze(
        mediaURL: URL,
        words: [TranscriptWord] = [],
        config: AcousticAnalysisConfig = .default
    ) async throws -> AcousticAnalysisResult {
        try Task.checkCancellation()

        guard config.detectSilencePauses else {
            let maxWordEnd = words.map(\.endTime).max() ?? 0
            let duration: TimeInterval
            if maxWordEnd.isFinite, maxWordEnd > 0 {
                duration = maxWordEnd
            } else {
                let asset = AVURLAsset(url: mediaURL)
                let loaded = (try? await asset.load(.duration).seconds) ?? 0
                duration = loaded.isFinite ? max(0, loaded) : 0
            }
            return analyze(
                envelopeDBFS: [],
                frameDuration: config.frameDuration,
                totalDuration: duration,
                words: words,
                config: config
            )
        }

        let (envelope, duration) = try await extractEnvelopeDBFS(
            from: mediaURL,
            frameDuration: config.frameDuration,
            trackSelection: config.trackSelection
        )

        return analyze(
            envelopeDBFS: envelope,
            frameDuration: config.frameDuration,
            totalDuration: duration,
            words: words,
            config: config
        )
    }

    /// Computes a 10ms (or custom `frameDuration`) RMS dBFS envelope from raw mono Float32 PCM samples
    /// using Accelerate `vDSP_rmsqv`.
    public static func computeEnvelopeDBFS(
        samples: [Float],
        sampleRate: Double,
        frameDuration: TimeInterval = 0.01
    ) -> [Float] {
        guard !samples.isEmpty, sampleRate > 0, frameDuration > 0 else { return [] }
        let frameSize = max(1, Int((sampleRate * frameDuration).rounded()))
        let frameCount = (samples.count + frameSize - 1) / frameSize
        var envelope = [Float]()
        envelope.reserveCapacity(frameCount)

        samples.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var offset = 0
            while offset < samples.count {
                let count = min(frameSize, samples.count - offset)
                var rms: Float = 0
                vDSP_rmsqv(baseAddress.advanced(by: offset), 1, &rms, vDSP_Length(count))
                envelope.append(rmsToDBFS(rms))
                offset += frameSize
            }
        }
        return envelope
    }

    // MARK: - Pure Analysis Pipeline (Unit-Testable)

    /// Runs adaptive noise-floor silence detection, filler-word matching, and repeated-take
    /// detection on a precomputed dBFS envelope and optional transcript words.
    public func analyze(
        envelopeDBFS: [Float],
        frameDuration: TimeInterval = 0.01,
        totalDuration: TimeInterval? = nil,
        words: [TranscriptWord] = [],
        config: AcousticAnalysisConfig = .default
    ) -> AcousticAnalysisResult {
        let effectiveDuration = totalDuration ?? (Double(envelopeDBFS.count) * frameDuration)
        let (noiseFloor, threshold): (Float, Float)
        if config.detectSilencePauses {
            (noiseFloor, threshold) = Self.estimateSilenceThreshold(
                envelopeDBFS: envelopeDBFS,
                config: config
            )
        } else {
            noiseFloor = Self.silenceFloorDBFS
            threshold = config.fixedSilenceThresholdDBFS ?? config.minAdaptiveThresholdDBFS
        }

        let needsWords = !words.isEmpty && (
            config.detectSilencePauses || config.detectFillerWords || config.detectRepeatedTakes
        )
        let normalizedFillerSet = needsWords ? Self.makeNormalizedFillerSet(from: config.fillerWords) : []
        let normalizedTokens = needsWords ? words.map { Self.normalizeToken($0.text) } : []

        let fillerCandidates: [AcousticCutCandidate]
        if config.detectFillerWords && !words.isEmpty {
            fillerCandidates = Self.detectFillerWords(
                in: words,
                normalizedTokens: normalizedTokens,
                normalizedFillerSet: normalizedFillerSet
            )
        } else {
            fillerCandidates = []
        }

        let repeatedCandidates: [AcousticCutCandidate]
        if config.detectRepeatedTakes && !words.isEmpty {
            var normalizedItems: [NormalizedWord] = []
            normalizedItems.reserveCapacity(words.count)
            for index in words.indices {
                let token = normalizedTokens[index]
                if !token.isEmpty {
                    normalizedItems.append(NormalizedWord(word: words[index], normalized: token))
                }
            }
            repeatedCandidates = Self.detectRepeatedTakes(
                in: normalizedItems,
                fillerSet: normalizedFillerSet,
                config: config
            )
        } else {
            repeatedCandidates = []
        }

        let silenceCandidates: [AcousticCutCandidate]
        if config.detectSilencePauses && !envelopeDBFS.isEmpty {
            var nonFillerWords: [TranscriptWord] = []
            if !words.isEmpty {
                nonFillerWords.reserveCapacity(words.count)
                for index in words.indices {
                    let token = normalizedTokens[index]
                    if token.isEmpty || !normalizedFillerSet.contains(token) {
                        nonFillerWords.append(words[index])
                    }
                }
            }
            silenceCandidates = Self.detectSilencePauses(
                envelopeDBFS: envelopeDBFS,
                frameDuration: frameDuration,
                totalDuration: effectiveDuration,
                thresholdDBFS: threshold,
                spokenWords: nonFillerWords,
                config: config
            )
        } else {
            silenceCandidates = []
        }

        let allCandidates = (silenceCandidates + fillerCandidates + repeatedCandidates).sorted { lhs, rhs in
            if lhs.startTime != rhs.startTime {
                return lhs.startTime < rhs.startTime
            }
            return lhs.endTime < rhs.endTime
        }

        return AcousticAnalysisResult(
            candidates: allCandidates,
            envelopeDBFS: envelopeDBFS,
            silenceThresholdDBFS: threshold,
            estimatedNoiseFloorDBFS: noiseFloor,
            totalDuration: effectiveDuration
        )
    }

    // MARK: - TrimRegion Conversion

    /// Converts selected candidates (merged with any existing `TrimRegion`s) into sorted,
    /// non-overlapping `EditorKit.TrimRegion`s along with total time saved.
    public static func makeTrimRegions(
        from candidates: [AcousticCutCandidate],
        existingRegions: [TrimRegion] = [],
        videoDuration: TimeInterval? = nil,
        mergeGap: TimeInterval = 0.02
    ) -> TrimRegionConversionResult {
        let selectedRanges: [(TimeInterval, TimeInterval)] = candidates
            .filter { $0.isSelected && $0.endTime > $0.startTime }
            .map { ($0.startTime, $0.endTime) }

        let existingRanges: [(TimeInterval, TimeInterval)] = existingRegions
            .filter { $0.endTime > $0.startTime }
            .map { ($0.startTime, $0.endTime) }

        let combined = (selectedRanges + existingRanges)
            .map { range -> (TimeInterval, TimeInterval) in
                let start = max(0, range.0)
                let end = videoDuration.map { min($0, range.1) } ?? range.1
                return (start, end)
            }
            .filter { $0.1 > $0.0 }
            .sorted { $0.0 < $1.0 }

        var merged: [TrimRegion] = []
        for (start, end) in combined {
            if var last = merged.last, start <= last.endTime + max(0, mergeGap) {
                last.endTime = max(last.endTime, end)
                merged[merged.count - 1] = last
            } else {
                merged.append(TrimRegion(startTime: start, endTime: end))
            }
        }

        let totalSaved = merged.reduce(0.0) { $0 + $1.duration }
        return TrimRegionConversionResult(trimRegions: merged, totalTimeSaved: totalSaved)
    }

    // MARK: - Adaptive Noise-Floor Estimation

    static func estimateSilenceThreshold(
        envelopeDBFS: [Float],
        config: AcousticAnalysisConfig
    ) -> (noiseFloor: Float, threshold: Float) {
        guard !envelopeDBFS.isEmpty else {
            let fallback = config.fixedSilenceThresholdDBFS ?? config.minAdaptiveThresholdDBFS
            return (silenceFloorDBFS, fallback)
        }

        let sorted = envelopeDBFS.sorted()
        let noiseIdx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * 0.15)))
        let speechIdx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * 0.90)))
        let noiseFloor = sorted[noiseIdx]
        let speechPeak = sorted[speechIdx]

        if let fixed = config.fixedSilenceThresholdDBFS {
            return (noiseFloor, fixed)
        }

        // Handle uniform signals (all-silence or continuous tone with < 6 dB dynamic range).
        if speechPeak - noiseFloor < 6.0 {
            if speechPeak <= config.minAdaptiveThresholdDBFS {
                return (noiseFloor, config.minAdaptiveThresholdDBFS)
            }
            return (noiseFloor, noiseFloor - 6.0)
        }

        let rawThreshold = noiseFloor + config.adaptiveNoiseMarginDB
        let belowSpeechCap = min(rawThreshold, speechPeak - 6.0)
        let clamped = min(config.maxAdaptiveThresholdDBFS, max(config.minAdaptiveThresholdDBFS, belowSpeechCap))
        return (noiseFloor, clamped)
    }

    // MARK: - Silence Pause Detection

    private static func detectSilencePauses(
        envelopeDBFS: [Float],
        frameDuration: TimeInterval,
        totalDuration: TimeInterval,
        thresholdDBFS: Float,
        spokenWords: [TranscriptWord],
        config: AcousticAnalysisConfig
    ) -> [AcousticCutCandidate] {
        guard !envelopeDBFS.isEmpty else { return [] }

        // 1. Collect raw contiguous low-energy intervals, pre-filtering any run already
        // shorter than minSilenceDuration (subtracting exclusions can only shrink intervals).
        let minRawDuration = config.minSilenceDuration - 1e-6
        var rawIntervals: [(TimeInterval, TimeInterval)] = []
        var runStartIndex: Int?

        for index in envelopeDBFS.indices {
            if envelopeDBFS[index] < thresholdDBFS {
                if runStartIndex == nil {
                    runStartIndex = index
                }
            } else if let startIdx = runStartIndex {
                let startTime = Double(startIdx) * frameDuration
                let endTime = min(totalDuration, Double(index) * frameDuration)
                if endTime - startTime >= minRawDuration {
                    rawIntervals.append((startTime, endTime))
                }
                runStartIndex = nil
            }
        }
        if let startIdx = runStartIndex {
            let startTime = Double(startIdx) * frameDuration
            let endTime = min(totalDuration, Double(envelopeDBFS.count) * frameDuration)
            if endTime - startTime >= minRawDuration {
                rawIntervals.append((startTime, endTime))
            }
        }

        guard !rawIntervals.isEmpty else { return [] }

        // 2. Subtract active non-filler spoken word spans so quiet consonants are never cut as silence.
        let refinedIntervals = subtractIntervals(
            rawIntervals,
            removing: spokenWords
                .filter { $0.endTime > $0.startTime }
                .map { ($0.startTime, $0.endTime) }
        )

        // 3. Filter by minimum duration and preserve speech padding on speech-adjacent edges.
        var candidates: [AcousticCutCandidate] = []
        let endEpsilon = frameDuration * 1.5

        for (rawStart, rawEnd) in refinedIntervals {
            let rawDuration = rawEnd - rawStart
            guard rawDuration >= config.minSilenceDuration - 1e-6 else { continue }

            let touchesStart = rawStart <= endEpsilon
            let touchesEnd = abs(totalDuration - rawEnd) <= endEpsilon

            let cutStart = touchesStart ? rawStart : (rawStart + config.speechPadding)
            let cutEnd = touchesEnd ? rawEnd : (rawEnd - config.speechPadding)
            guard cutEnd - cutStart >= 0.05 else { continue }

            let formattedSeconds = String(format: "%.2fs", cutEnd - cutStart)
            candidates.append(
                AcousticCutCandidate(
                    kind: .silencePause,
                    startTime: cutStart,
                    endTime: cutEnd,
                    label: "Silence (\(formattedSeconds))",
                    confidence: 1.0,
                    isSelected: true
                )
            )
        }

        return candidates
    }

    /// Subtracts `exclusions` from `intervals` using a single two-pointer sweep.
    ///
    /// - Precondition: `intervals` MUST be sorted in non-decreasing order of `startTime`
    ///   (monotonically increasing start boundaries). `exclusions` may be unsorted or overlapping.
    static func subtractIntervals(
        _ intervals: [(TimeInterval, TimeInterval)],
        removing exclusions: [(TimeInterval, TimeInterval)]
    ) -> [(TimeInterval, TimeInterval)] {
        assert(
            zip(intervals, intervals.dropFirst()).allSatisfy { $0.0 <= $1.0 },
            "subtractIntervals requires `intervals` to be sorted in ascending order of startTime."
        )
        guard !intervals.isEmpty, !exclusions.isEmpty else { return intervals }

        let validExclusions = exclusions.filter { $0.1 > $0.0 }
        guard !validExclusions.isEmpty else { return intervals }

        let sortedExclusions = validExclusions.sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            return lhs.1 < rhs.1
        }

        var mergedExclusions: [(TimeInterval, TimeInterval)] = []
        mergedExclusions.reserveCapacity(sortedExclusions.count)
        for (start, end) in sortedExclusions {
            if let last = mergedExclusions.last, start <= last.1 {
                if end > last.1 {
                    mergedExclusions[mergedExclusions.count - 1].1 = end
                }
            } else {
                mergedExclusions.append((start, end))
            }
        }

        var output: [(TimeInterval, TimeInterval)] = []
        output.reserveCapacity(intervals.count)
        var exIdx = 0
        let exCount = mergedExclusions.count

        for (intervalStart, intervalEnd) in intervals {
            guard intervalEnd > intervalStart else { continue }

            while exIdx < exCount && mergedExclusions[exIdx].1 <= intervalStart {
                exIdx += 1
            }

            var cursor = intervalStart
            var scanIdx = exIdx

            while scanIdx < exCount {
                let (exStart, exEnd) = mergedExclusions[scanIdx]
                if exStart >= intervalEnd {
                    break
                }
                if exStart > cursor {
                    output.append((cursor, exStart))
                }
                if exEnd > cursor {
                    cursor = exEnd
                }
                if cursor >= intervalEnd {
                    break
                }
                scanIdx += 1
            }

            if cursor < intervalEnd {
                output.append((cursor, intervalEnd))
            }

            // Retain any exclusion spanning past `intervalEnd` so subsequent intervals see it.
            exIdx = scanIdx
        }
        return output
    }

    // MARK: - Filler Word Detection

    static func detectFillerWords(
        in words: [TranscriptWord],
        config: AcousticAnalysisConfig
    ) -> [AcousticCutCandidate] {
        guard !words.isEmpty, !config.fillerWords.isEmpty else { return [] }
        let normalizedSet = makeNormalizedFillerSet(from: config.fillerWords)
        let normalizedTokens = words.map { normalizeToken($0.text) }
        return detectFillerWords(
            in: words,
            normalizedTokens: normalizedTokens,
            normalizedFillerSet: normalizedSet
        )
    }

    private static func detectFillerWords(
        in words: [TranscriptWord],
        normalizedTokens: [String],
        normalizedFillerSet: Set<String>
    ) -> [AcousticCutCandidate] {
        guard !words.isEmpty, !normalizedFillerSet.isEmpty else { return [] }
        let multiWordFillers = normalizedFillerSet.filter { $0.contains(" ") }

        var candidates: [AcousticCutCandidate] = []
        var index = 0
        while index < words.count {
            // Check 2-word filler expressions first (e.g., "you know").
            if !multiWordFillers.isEmpty, index + 1 < words.count {
                let first = normalizedTokens[index]
                let second = normalizedTokens[index + 1]
                let bigram = "\(first) \(second)"
                if multiWordFillers.contains(bigram) {
                    let start = words[index].startTime
                    let end = words[index + 1].endTime
                    if end > start {
                        let snippet = "\(words[index].text) \(words[index + 1].text)"
                        candidates.append(
                            AcousticCutCandidate(
                                kind: .fillerWord,
                                startTime: start,
                                endTime: end,
                                label: "Filler: \(snippet)",
                                transcriptExcerpt: snippet,
                                confidence: min(words[index].confidence, words[index + 1].confidence),
                                isSelected: false
                            )
                        )
                    }
                    index += 2
                    continue
                }
            }

            let word = words[index]
            let token = normalizedTokens[index]
            if !token.isEmpty, normalizedFillerSet.contains(token), word.endTime > word.startTime {
                candidates.append(
                    AcousticCutCandidate(
                        kind: .fillerWord,
                        startTime: word.startTime,
                        endTime: word.endTime,
                        label: "Filler: \(word.text)",
                        transcriptExcerpt: word.text,
                        confidence: word.confidence,
                        isSelected: false
                    )
                )
            }
            index += 1
        }
        return candidates
    }

    // MARK: - Repeated Take Detection

    static func detectRepeatedTakes(
        in words: [TranscriptWord],
        config: AcousticAnalysisConfig
    ) -> [AcousticCutCandidate] {
        let items: [NormalizedWord] = words.compactMap { word in
            let norm = normalizeToken(word.text)
            return norm.isEmpty ? nil : NormalizedWord(word: word, normalized: norm)
        }
        let fillerSet = makeNormalizedFillerSet(from: config.fillerWords)
        return detectRepeatedTakes(in: items, fillerSet: fillerSet, config: config)
    }

    private static func detectRepeatedTakes(
        in items: [NormalizedWord],
        fillerSet: Set<String>,
        config: AcousticAnalysisConfig
    ) -> [AcousticCutCandidate] {
        guard items.count >= 2 else { return [] }

        var candidates: [AcousticCutCandidate] = []
        var i = 0

        while i < items.count {
            var matched = false
            let maxLen = min(config.maxRepeatedPhraseWords, (items.count - i) / 2)

            if maxLen >= config.minRepeatedPhraseWords {
                for length in stride(from: maxLen, through: config.minRepeatedPhraseWords, by: -1) {
                    if let (secondStart, cutEnd) = matchRepeatedPhrase(
                        items: items,
                        start: i,
                        length: length,
                        fillerSet: fillerSet,
                        maxGap: config.maxRepeatedTakeGap
                    ) {
                        let phraseWords = items[i..<(i + length)].map(\.word)
                        let snippet = SubtitleCueSegmenter.joinWords(phraseWords)
                        let avgConf = phraseWords.reduce(Float(0)) { $0 + $1.confidence } / Float(phraseWords.count)
                        if cutEnd > items[i].word.startTime {
                            candidates.append(
                                AcousticCutCandidate(
                                    kind: .repeatedTake,
                                    startTime: items[i].word.startTime,
                                    endTime: cutEnd,
                                    label: "Repeated: \(snippet)",
                                    transcriptExcerpt: snippet,
                                    confidence: avgConf,
                                    isSelected: false
                                )
                            )
                        }
                        i = secondStart
                        matched = true
                        break
                    }
                }
            }

            // Also detect adjacent repeated multi-character CJK phrase tokens (e.g. ["今天我们", "今天我们"]).
            if !matched, i + 1 < items.count {
                let current = items[i]
                let next = items[i + 1]
                let gap = next.word.startTime - current.word.endTime
                if current.normalized == next.normalized,
                   current.normalized.count >= 2,
                   current.normalized.contains(where: SubtitleCueSegmenter.isCJKCharacter),
                   !fillerSet.contains(current.normalized),
                   gap <= config.maxRepeatedTakeGap,
                   current.word.endTime > current.word.startTime {
                    candidates.append(
                        AcousticCutCandidate(
                            kind: .repeatedTake,
                            startTime: current.word.startTime,
                            endTime: current.word.endTime,
                            label: "Repeated: \(current.word.text)",
                            transcriptExcerpt: current.word.text,
                            confidence: current.word.confidence,
                            isSelected: false
                        )
                    )
                    i += 1
                    matched = true
                }
            }

            if !matched {
                i += 1
            }
        }

        return candidates
    }

    private static func matchRepeatedPhrase(
        items: [NormalizedWord],
        start: Int,
        length: Int,
        fillerSet: Set<String>,
        maxGap: TimeInterval
    ) -> (secondStart: Int, cutEnd: TimeInterval)? {
        let firstEndIdx = start + length - 1
        // Allow 0 intervening tokens or 1 intervening filler word between takes.
        for skip in 0...1 {
            let secondStart = start + length + skip
            guard secondStart + length <= items.count else { continue }
            if skip == 1, !fillerSet.contains(items[start + length].normalized) {
                continue
            }

            var identical = true
            for offset in 0..<length {
                if items[start + offset].normalized != items[secondStart + offset].normalized {
                    identical = false
                    break
                }
            }
            guard identical else { continue }

            let gap = items[secondStart].word.startTime - items[firstEndIdx].word.endTime
            guard gap >= -0.05, gap <= maxGap else { continue }

            let cutEnd = skip == 1 ? items[start + length].word.endTime : items[firstEndIdx].word.endTime
            return (secondStart, cutEnd)
        }
        return nil
    }

    // MARK: - AVAssetReader PCM Envelope Extraction

    private func extractEnvelopeDBFS(
        from mediaURL: URL,
        frameDuration: TimeInterval,
        trackSelection: AudioTrackSelection
    ) async throws -> (envelope: [Float], duration: TimeInterval) {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: mediaURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        try Task.checkCancellation()
        let selectedTracks = await AudioTrackSelector.selectTracks(from: audioTracks, selection: trackSelection)
        try Task.checkCancellation()
        guard !selectedTracks.isEmpty else {
            throw AcousticAnalysisError.noAudioTrack
        }

        let context = SendableEnvelopeContext(
            asset: asset,
            selectedTracks: selectedTracks,
            frameDuration: frameDuration
        )
        let onSampleBufferRead = self.onSampleBufferRead
        let (envelope, totalSamplesRead) = try await pcmExecutor.run { flag in
            try Self.extractEnvelopeSynchronously(
                context: context,
                cancellationFlag: flag,
                onSampleBufferRead: onSampleBufferRead
            )
        }

        let sampleDuration = Double(totalSamplesRead) / Self.analysisSampleRate
        if sampleDuration > 0 {
            return (envelope, sampleDuration)
        }
        let loadedDuration = (try? await asset.load(.duration).seconds) ?? 0
        return (envelope, loadedDuration.isFinite ? max(0, loadedDuration) : 0)
    }

    private static func extractEnvelopeSynchronously(
        context: SendableEnvelopeContext,
        cancellationFlag: SpeechCancellationFlag,
        onSampleBufferRead: (@Sendable () -> Void)?
    ) throws -> (envelope: [Float], totalSamplesRead: Int) {
        try cancellationFlag.checkCancellation()

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: context.asset)
        } catch {
            throw AcousticAnalysisError.audioReadFailed(error.localizedDescription)
        }

        let readerSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.analysisSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        let output = AVAssetReaderAudioMixOutput(
            audioTracks: context.selectedTracks,
            audioSettings: readerSettings
        )
        output.alwaysCopiesSampleData = false

        guard reader.canAdd(output) else {
            throw AcousticAnalysisError.audioReadFailed("Unable to attach AVAssetReaderAudioMixOutput.")
        }
        reader.add(output)

        guard reader.startReading() else {
            let reason = reader.error?.localizedDescription ?? "AVAssetReader failed to start."
            throw AcousticAnalysisError.audioReadFailed(reason)
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        let frameSize = max(1, Int((Self.analysisSampleRate * context.frameDuration).rounded()))
        var envelope: [Float] = []
        var remainder: [Float] = []
        remainder.reserveCapacity(frameSize * 2)
        var scratchChunk: [Float] = []
        var totalSamplesRead = 0

        while reader.status == .reading {
            try cancellationFlag.checkCancellation()
            let hasMore: Bool = try autoreleasepool {
                guard let sampleBuffer = output.copyNextSampleBuffer() else { return false }
                onSampleBufferRead?()
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return true }
                let byteLength = CMBlockBufferGetDataLength(blockBuffer)
                let sampleCount = byteLength / MemoryLayout<Float>.size
                guard sampleCount > 0 else { return true }

                if scratchChunk.count < sampleCount {
                    scratchChunk = [Float](repeating: 0, count: sampleCount)
                }
                let status = scratchChunk.withUnsafeMutableBytes { rawBuffer -> OSStatus in
                    guard let dest = rawBuffer.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                    return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: byteLength, destination: dest)
                }
                guard status == kCMBlockBufferNoErr else {
                    throw AcousticAnalysisError.audioReadFailed("CMBlockBufferCopyDataBytes failed (\(status)).")
                }

                totalSamplesRead += sampleCount
                remainder.append(contentsOf: scratchChunk[0..<sampleCount])

                var offset = 0
                remainder.withUnsafeBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return }
                    while offset + frameSize <= buffer.count {
                        var rms: Float = 0
                        vDSP_rmsqv(base.advanced(by: offset), 1, &rms, vDSP_Length(frameSize))
                        envelope.append(Self.rmsToDBFS(rms))
                        offset += frameSize
                    }
                }
                if offset > 0 {
                    remainder.removeFirst(offset)
                }
                return true
            }
            try cancellationFlag.checkCancellation()
            if !hasMore { break }
        }

        if reader.status == .failed {
            let reason = reader.error?.localizedDescription ?? "AVAssetReader encountered an error."
            throw AcousticAnalysisError.audioReadFailed(reason)
        }

        // Flush any trailing partial frame if it contains at least half a window.
        if remainder.count >= frameSize / 2 {
            var rms: Float = 0
            remainder.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    vDSP_rmsqv(base, 1, &rms, vDSP_Length(buffer.count))
                }
            }
            envelope.append(Self.rmsToDBFS(rms))
        }

        return (envelope, totalSamplesRead)
    }

    // MARK: - Utilities

    private static func rmsToDBFS(_ rms: Float) -> Float {
        guard rms.isFinite, rms > 1e-6 else { return silenceFloorDBFS }
        let db = 20.0 * log10f(rms)
        return min(0.0, max(silenceFloorDBFS, db))
    }

    private static func makeNormalizedFillerSet(from fillerWords: Set<String>) -> Set<String> {
        var result = Set<String>()
        result.reserveCapacity(fillerWords.count)
        for word in fillerWords {
            let normalized = normalizeToken(word)
            if !normalized.isEmpty {
                result.insert(normalized)
            }
        }
        return result
    }

    private static func normalizeToken(_ raw: String) -> String {
        raw.trimmingCharacters(in: tokenTrimCharacterSet).lowercased()
    }
}
