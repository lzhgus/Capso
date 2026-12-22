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

/// Analyzes audio PCM envelopes (10ms RMS dBFS via Accelerate `vDSP`) together with
/// optional `[TranscriptWord]` timestamps to detect silence pauses, filler words, and repeated takes.
public struct AcousticEditAnalyzer: Sendable {
    private static let analysisSampleRate: Double = 16_000.0
    private static let silenceFloorDBFS: Float = -120.0

    private struct SendableEnvelopeContext: @unchecked Sendable {
        let asset: AVURLAsset
        let selectedTracks: [AVAssetTrack]
        let frameDuration: TimeInterval
        let estimatedFrameCount: Int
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

        // Single-pass token normalization + interning with raw-string memoization so repeated
        // vocabulary tokens skip normalization and set lookups across long transcripts.
        struct CachedToken {
            let normalized: String
            let tokenID: Int32 // -1 if empty
            let isFiller: Bool
        }

        var normalizedTokens: [String] = []
        var tokenIDs: [Int32] = []
        var isFillerFlags: [Bool] = []
        if needsWords {
            let wCount = words.count
            normalizedTokens.reserveCapacity(wCount)
            tokenIDs.reserveCapacity(wCount)
            isFillerFlags.reserveCapacity(wCount)

            var rawCache: [String: CachedToken] = [:]
            rawCache.reserveCapacity(min(wCount, 4096))
            var internTable: [String: Int32] = [:]
            internTable.reserveCapacity(min(wCount, 4096))
            var nextID: Int32 = 0

            for word in words {
                if let cached = rawCache[word.text] {
                    normalizedTokens.append(cached.normalized)
                    tokenIDs.append(cached.tokenID)
                    isFillerFlags.append(cached.isFiller)
                } else {
                    let norm = Self.normalizeToken(word.text)
                    let id: Int32
                    let isFiller: Bool
                    if norm.isEmpty {
                        id = -1
                        isFiller = false
                    } else {
                        if let existing = internTable[norm] {
                            id = existing
                        } else {
                            id = nextID
                            internTable[norm] = id
                            nextID &+= 1
                        }
                        isFiller = normalizedFillerSet.contains(norm)
                    }
                    let entry = CachedToken(normalized: norm, tokenID: id, isFiller: isFiller)
                    rawCache[word.text] = entry
                    normalizedTokens.append(norm)
                    tokenIDs.append(id)
                    isFillerFlags.append(isFiller)
                }
            }
        }

        let fillerCandidates: [AcousticCutCandidate]
        if config.detectFillerWords && !words.isEmpty {
            fillerCandidates = Self.detectFillerWords(
                in: words,
                normalizedTokens: normalizedTokens,
                isFillerFlags: isFillerFlags,
                normalizedFillerSet: normalizedFillerSet
            )
        } else {
            fillerCandidates = []
        }

        let repeatedCandidates: [AcousticCutCandidate]
        if config.detectRepeatedTakes && !words.isEmpty {
            var nonEmptyIndices: [Int] = []
            var compactIDs: [Int32] = []
            var compactFillers: [Bool] = []
            nonEmptyIndices.reserveCapacity(words.count)
            compactIDs.reserveCapacity(words.count)
            compactFillers.reserveCapacity(words.count)
            for index in words.indices {
                let id = tokenIDs[index]
                if id >= 0 {
                    nonEmptyIndices.append(index)
                    compactIDs.append(id)
                    compactFillers.append(isFillerFlags[index])
                }
            }
            repeatedCandidates = Self.detectRepeatedTakes(
                words: words,
                normalizedTokens: normalizedTokens,
                indices: nonEmptyIndices,
                tokenIDs: compactIDs,
                isFillers: compactFillers,
                config: config
            )
        } else {
            repeatedCandidates = []
        }

        let silenceCandidates: [AcousticCutCandidate]
        if config.detectSilencePauses && !envelopeDBFS.isEmpty {
            var nonFillerExclusions: [(TimeInterval, TimeInterval)] = []
            if !words.isEmpty {
                nonFillerExclusions.reserveCapacity(words.count)
                for index in words.indices {
                    if !isFillerFlags[index] {
                        let w = words[index]
                        if w.endTime > w.startTime {
                            nonFillerExclusions.append((w.startTime, w.endTime))
                        }
                    }
                }
            }
            silenceCandidates = Self.detectSilencePauses(
                envelopeDBFS: envelopeDBFS,
                frameDuration: frameDuration,
                totalDuration: effectiveDuration,
                thresholdDBFS: threshold,
                spokenExclusions: nonFillerExclusions,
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

    /// Computes exact 15th-percentile noise floor and 90th-percentile speech peak in O(N) time
    /// using a 0.1 dB histogram + exact bucket quickselect (bit-for-bit identical to sorting the
    /// entire envelope, with zero O(N) array copy).
    static func estimateSilenceThreshold(
        envelopeDBFS: [Float],
        config: AcousticAnalysisConfig
    ) -> (noiseFloor: Float, threshold: Float) {
        let count = envelopeDBFS.count
        guard count > 0 else {
            let fallback = config.fixedSilenceThresholdDBFS ?? config.minAdaptiveThresholdDBFS
            return (silenceFloorDBFS, fallback)
        }

        let noiseIdx = min(count - 1, max(0, Int(Double(count - 1) * 0.15)))
        let speechIdx = min(count - 1, max(0, Int(Double(count - 1) * 0.90)))

        let (noiseFloor, speechPeak) = selectTwoQuantiles(
            in: envelopeDBFS,
            lowRank: noiseIdx,
            highRank: speechIdx
        )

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

    @inline(__always)
    private static func dbfsHistogramBin(_ v: Float) -> Int {
        if v < -120.0 { return 0 }
        if v > 0.0 { return 1201 }
        let idx = Int((v + 120.0) * 10.0) + 1
        return idx > 1200 ? 1200 : idx
    }

    private static func selectTwoQuantiles(
        in values: [Float],
        lowRank: Int,
        highRank: Int
    ) -> (Float, Float) {
        let count = values.count
        if count <= 64 {
            let sorted = values.sorted()
            return (sorted[lowRank], sorted[highRank])
        }

        let binCount = 1202
        var counts = [Int](repeating: 0, count: binCount)
        var hasNaN = false

        // Single branch-light histogram pass (no min/max writes in hot loop).
        values.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            counts.withUnsafeMutableBufferPointer { cBuf in
                let cPtr = cBuf.baseAddress!
                for i in 0..<count {
                    let v = base[i]
                    if v >= -120.0 && v <= 0.0 {
                        let b = Int((v + 120.0) * 10.0) &+ 1
                        cPtr[b > 1200 ? 1200 : b] &+= 1
                    } else if v < -120.0 {
                        cPtr[0] &+= 1
                    } else if v > 0.0 {
                        cPtr[1201] &+= 1
                    } else {
                        hasNaN = true
                        return
                    }
                }
            }
        }

        if hasNaN {
            let sorted = values.sorted()
            return (sorted[lowRank], sorted[highRank])
        }

        var cumulative = 0
        var lowBin = 0
        var lowLocalRank = 0
        var foundLow = false
        var highBin = 0
        var highLocalRank = 0

        for b in 0..<binCount {
            let c = counts[b]
            guard c > 0 else { continue }
            let nextCum = cumulative &+ c
            if !foundLow && lowRank < nextCum {
                lowBin = b
                lowLocalRank = lowRank - cumulative
                foundLow = true
            }
            if highRank < nextCum {
                highBin = b
                highLocalRank = highRank - cumulative
                break
            }
            cumulative = nextCum
        }

        // Exact float range pre-filter for Pass 2 so >99% of elements skip Int conversion!
        @inline(__always)
        func binBounds(_ bin: Int) -> (lo: Float, hi: Float) {
            if bin == 0 { return (-.infinity, -120.0) }
            if bin == 1201 { return (0.0, .infinity) }
            let lo = Float(bin - 1) * 0.1 - 120.0 - 0.001
            let hi = (bin == 1200) ? 0.001 : (Float(bin) * 0.1 - 120.0 + 0.001)
            return (lo, hi)
        }

        let (lowLo, lowHi) = binBounds(lowBin)
        let (highLo, highHi) = binBounds(highBin)

        if lowBin == highBin {
            var bucket: [Float] = []
            bucket.reserveCapacity(counts[lowBin])
            values.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                for i in 0..<count {
                    let v = base[i]
                    if v >= lowLo && v <= lowHi && dbfsHistogramBin(v) == lowBin {
                        bucket.append(v)
                    }
                }
            }
            let lowVal = quickselect(&bucket, left: 0, right: bucket.count - 1, k: lowLocalRank)
            let highVal = quickselect(&bucket, left: lowLocalRank, right: bucket.count - 1, k: highLocalRank)
            return (lowVal, highVal)
        }

        var lowBucket: [Float] = []
        var highBucket: [Float] = []
        lowBucket.reserveCapacity(counts[lowBin])
        highBucket.reserveCapacity(counts[highBin])

        values.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<count {
                let v = base[i]
                if v >= lowLo && v <= lowHi && dbfsHistogramBin(v) == lowBin {
                    lowBucket.append(v)
                } else if v >= highLo && v <= highHi && dbfsHistogramBin(v) == highBin {
                    highBucket.append(v)
                }
            }
        }

        let lowVal = quickselect(&lowBucket, left: 0, right: lowBucket.count - 1, k: lowLocalRank)
        let highVal = quickselect(&highBucket, left: 0, right: highBucket.count - 1, k: highLocalRank)
        return (lowVal, highVal)
    }

    /// In-place 3-way Dutch National Flag quickselect (O(N) expected, handles duplicates in O(N)).
    private static func quickselect(_ array: inout [Float], left: Int, right: Int, k: Int) -> Float {
        var lo = left
        var hi = right
        while lo < hi {
            // Median-of-three pivot
            let mid = lo + ((hi - lo) >> 1)
            let a = array[lo], b = array[mid], c = array[hi]
            let pivot: Float
            if (a <= b && b <= c) || (c <= b && b <= a) { pivot = b }
            else if (b <= a && a <= c) || (c <= a && a <= b) { pivot = a }
            else { pivot = c }

            var lt = lo
            var i = lo
            var gt = hi
            while i <= gt {
                let v = array[i]
                if v < pivot {
                    array.swapAt(lt, i)
                    lt &+= 1
                    i &+= 1
                } else if v > pivot {
                    array.swapAt(i, gt)
                    gt &-= 1
                } else {
                    i &+= 1
                }
            }
            if k < lt {
                hi = lt &- 1
            } else if k > gt {
                lo = gt &+ 1
            } else {
                return pivot
            }
        }
        return array[lo]
    }

    // MARK: - Silence Pause Detection

    private static func detectSilencePauses(
        envelopeDBFS: [Float],
        frameDuration: TimeInterval,
        totalDuration: TimeInterval,
        thresholdDBFS: Float,
        spokenExclusions: [(TimeInterval, TimeInterval)],
        config: AcousticAnalysisConfig
    ) -> [AcousticCutCandidate] {
        let count = envelopeDBFS.count
        guard count > 0 else { return [] }

        // 1. Collect raw contiguous low-energy intervals, pre-filtering any run already
        // shorter than minSilenceDuration (subtracting exclusions can only shrink intervals).
        let minRawDuration = config.minSilenceDuration - 1e-6
        var rawIntervals: [(TimeInterval, TimeInterval)] = []
        var runStartIndex = -1

        envelopeDBFS.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for index in 0..<count {
                if base[index] < thresholdDBFS {
                    if runStartIndex < 0 {
                        runStartIndex = index
                    }
                } else if runStartIndex >= 0 {
                    let startTime = Double(runStartIndex) * frameDuration
                    let endTime = min(totalDuration, Double(index) * frameDuration)
                    if endTime - startTime >= minRawDuration {
                        rawIntervals.append((startTime, endTime))
                    }
                    runStartIndex = -1
                }
            }
        }
        if runStartIndex >= 0 {
            let startTime = Double(runStartIndex) * frameDuration
            let endTime = min(totalDuration, Double(count) * frameDuration)
            if endTime - startTime >= minRawDuration {
                rawIntervals.append((startTime, endTime))
            }
        }

        guard !rawIntervals.isEmpty else { return [] }

        // 2. Subtract active non-filler spoken word spans so quiet consonants are never cut as silence.
        let refinedIntervals = subtractIntervals(rawIntervals, removing: spokenExclusions)

        // 3. Filter by minimum duration and preserve speech padding on speech-adjacent edges.
        var candidates: [AcousticCutCandidate] = []
        candidates.reserveCapacity(refinedIntervals.count)
        let endEpsilon = frameDuration * 1.5

        for (rawStart, rawEnd) in refinedIntervals {
            let rawDuration = rawEnd - rawStart
            guard rawDuration >= config.minSilenceDuration - 1e-6 else { continue }

            let touchesStart = rawStart <= endEpsilon
            let touchesEnd = abs(totalDuration - rawEnd) <= endEpsilon

            let cutStart = touchesStart ? rawStart : (rawStart + config.speechPadding)
            let cutEnd = touchesEnd ? rawEnd : (rawEnd - config.speechPadding)
            guard cutEnd - cutStart >= 0.05 else { continue }

            let formattedSeconds = formatTwoDecimalsSeconds(cutEnd - cutStart)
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

    @inline(__always)
    private static func formatTwoDecimalsSeconds(_ seconds: TimeInterval) -> String {
        let hundredths = Int((seconds * 100.0).rounded())
        let whole = hundredths / 100
        let frac = abs(hundredths % 100)
        let d1 = frac / 10
        let d2 = frac % 10
        return "\(whole).\(d1)\(d2)s"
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

        // Fast check: filter valid exclusions and detect if already sorted in one pass.
        var validExclusions: [(TimeInterval, TimeInterval)] = []
        validExclusions.reserveCapacity(exclusions.count)
        var alreadySorted = true
        var prevStart = -TimeInterval.infinity
        var prevEnd = -TimeInterval.infinity

        for (s, e) in exclusions where e > s {
            if s < prevStart || (s == prevStart && e < prevEnd) {
                alreadySorted = false
            }
            prevStart = s
            prevEnd = e
            validExclusions.append((s, e))
        }
        guard !validExclusions.isEmpty else { return intervals }

        if !alreadySorted {
            validExclusions.sort { lhs, rhs in
                if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
                return lhs.1 < rhs.1
            }
        }

        var mergedExclusions: [(TimeInterval, TimeInterval)] = []
        mergedExclusions.reserveCapacity(validExclusions.count)
        for (start, end) in validExclusions {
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
                exIdx &+= 1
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
                scanIdx &+= 1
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

    private static func detectFillerWords(
        in words: [TranscriptWord],
        normalizedTokens: [String],
        isFillerFlags: [Bool],
        normalizedFillerSet: Set<String>
    ) -> [AcousticCutCandidate] {
        guard !words.isEmpty, !normalizedFillerSet.isEmpty else { return [] }

        // Pre-index 2-word fillers by first word so non-matching tokens allocate zero bigram strings.
        var multiWordByFirst: [String: Set<String>] = [:]
        for filler in normalizedFillerSet {
            if let spaceIdx = filler.firstIndex(of: " ") {
                let first = String(filler[..<spaceIdx])
                let second = String(filler[filler.index(after: spaceIdx)...])
                multiWordByFirst[first, default: []].insert(second)
            }
        }
        let hasMultiWord = !multiWordByFirst.isEmpty

        var candidates: [AcousticCutCandidate] = []
        var index = 0
        let count = words.count
        while index < count {
            if hasMultiWord, index + 1 < count,
               let secondOptions = multiWordByFirst[normalizedTokens[index]],
               secondOptions.contains(normalizedTokens[index + 1]) {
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
                index &+= 2
                continue
            }

            if isFillerFlags[index] {
                let word = words[index]
                if word.endTime > word.startTime {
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
            }
            index &+= 1
        }
        return candidates
    }

    // MARK: - Repeated Take Detection

    private static func detectRepeatedTakes(
        words: [TranscriptWord],
        normalizedTokens: [String],
        indices: [Int],
        tokenIDs: [Int32],
        isFillers: [Bool],
        config: AcousticAnalysisConfig
    ) -> [AcousticCutCandidate] {
        let count = tokenIDs.count
        guard count >= 2 else { return [] }

        var candidates: [AcousticCutCandidate] = []
        let minPhrase = config.minRepeatedPhraseWords
        let maxPhrase = config.maxRepeatedPhraseWords
        let maxGap = config.maxRepeatedTakeGap

        tokenIDs.withUnsafeBufferPointer { idBuf in
            isFillers.withUnsafeBufferPointer { fillerBuf in
                let idPtr = idBuf.baseAddress!
                let fillerPtr = fillerBuf.baseAddress!

                var i = 0
                while i < count {
                    var matched = false
                    let maxLen = min(maxPhrase, (count - i) / 2)

                    if maxLen >= minPhrase {
                        let firstTokenID = idPtr[i]
                        var length = maxLen
                        while length >= minPhrase {
                            if let (secondStart, cutEnd) = matchRepeatedPhraseFast(
                                idPtr: idPtr,
                                fillerPtr: fillerPtr,
                                words: words,
                                indices: indices,
                                count: count,
                                start: i,
                                firstTokenID: firstTokenID,
                                length: length,
                                maxGap: maxGap
                            ) {
                                var phraseWords: [TranscriptWord] = []
                                phraseWords.reserveCapacity(length)
                                var confSum: Float = 0
                                for offset in 0..<length {
                                    let w = words[indices[i &+ offset]]
                                    phraseWords.append(w)
                                    confSum += w.confidence
                                }
                                let snippet = SubtitleCueSegmenter.joinWords(phraseWords)
                                let avgConf = confSum / Float(length)
                                let startTime = words[indices[i]].startTime
                                if cutEnd > startTime {
                                    candidates.append(
                                        AcousticCutCandidate(
                                            kind: .repeatedTake,
                                            startTime: startTime,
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
                            length &-= 1
                        }
                    }

                    // Also detect adjacent repeated multi-character CJK phrase tokens (e.g. ["今天我们", "今天我们"]).
                    if !matched, i + 1 < count, idPtr[i] == idPtr[i &+ 1], !fillerPtr[i] {
                        let curIdx = indices[i]
                        let nextIdx = indices[i &+ 1]
                        let curWord = words[curIdx]
                        let nextWord = words[nextIdx]
                        let gap = nextWord.startTime - curWord.endTime
                        let norm = normalizedTokens[curIdx]
                        if gap <= maxGap,
                           curWord.endTime > curWord.startTime,
                           norm.count >= 2,
                           norm.contains(where: SubtitleCueSegmenter.isCJKCharacter) {
                            candidates.append(
                                AcousticCutCandidate(
                                    kind: .repeatedTake,
                                    startTime: curWord.startTime,
                                    endTime: curWord.endTime,
                                    label: "Repeated: \(curWord.text)",
                                    transcriptExcerpt: curWord.text,
                                    confidence: curWord.confidence,
                                    isSelected: false
                                )
                            )
                            i &+= 1
                            matched = true
                        }
                    }

                    if !matched {
                        i &+= 1
                    }
                }
            }
        }

        return candidates
    }

    @inline(__always)
    private static func matchRepeatedPhraseFast(
        idPtr: UnsafePointer<Int32>,
        fillerPtr: UnsafePointer<Bool>,
        words: [TranscriptWord],
        indices: [Int],
        count: Int,
        start: Int,
        firstTokenID: Int32,
        length: Int,
        maxGap: TimeInterval
    ) -> (secondStart: Int, cutEnd: TimeInterval)? {
        let firstEndIdx = start &+ length &- 1
        // Allow 0 intervening tokens or 1 intervening filler word between takes.
        for skip in 0...1 {
            let secondStart = start &+ length &+ skip
            guard secondStart &+ length <= count else { continue }
            if idPtr[secondStart] != firstTokenID { continue }
            if skip == 1 && !fillerPtr[start &+ length] { continue }

            var identical = true
            var offset = 1
            while offset < length {
                if idPtr[start &+ offset] != idPtr[secondStart &+ offset] {
                    identical = false
                    break
                }
                offset &+= 1
            }
            guard identical else { continue }

            let gap = words[indices[secondStart]].startTime - words[indices[firstEndIdx]].endTime
            guard gap >= -0.05, gap <= maxGap else { continue }

            let cutEnd = skip == 1 ? words[indices[start &+ length]].endTime : words[indices[firstEndIdx]].endTime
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

        let loadedSeconds = (try? await asset.load(.duration).seconds) ?? 0
        let estimatedFrames = (loadedSeconds.isFinite && loadedSeconds > 0)
            ? Int((loadedSeconds / frameDuration).rounded(.up)) + 4
            : 1024

        let context = SendableEnvelopeContext(
            asset: asset,
            selectedTracks: selectedTracks,
            frameDuration: frameDuration,
            estimatedFrameCount: estimatedFrames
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
        return (envelope, loadedSeconds.isFinite ? max(0, loadedSeconds) : 0)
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

        // Use direct single-track output when only one track is selected to bypass CoreAudio mixing.
        let output: AVAssetReaderOutput
        if context.selectedTracks.count == 1 {
            let trackOutput = AVAssetReaderTrackOutput(
                track: context.selectedTracks[0],
                outputSettings: readerSettings
            )
            trackOutput.alwaysCopiesSampleData = false
            output = trackOutput
        } else {
            let mixOutput = AVAssetReaderAudioMixOutput(
                audioTracks: context.selectedTracks,
                audioSettings: readerSettings
            )
            mixOutput.alwaysCopiesSampleData = false
            output = mixOutput
        }

        guard reader.canAdd(output) else {
            throw AcousticAnalysisError.audioReadFailed("Unable to attach AVAssetReader output.")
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
        let vFrameSize = vDSP_Length(frameSize)
        var zeroRef = Float(frameSize)
        var minSumSq = Float(1e-12) * zeroRef
        var lowClip = Self.silenceFloorDBFS
        var highClip: Float = 0.0

        var envelope: [Float] = []
        envelope.reserveCapacity(context.estimatedFrameCount)
        var remainder = [Float](repeating: 0, count: frameSize)
        var remainderCount = 0
        var scratchChunk: [Float] = []
        var batchSumSq: [Float] = []
        batchSumSq.reserveCapacity(256)
        var batchDBFS: [Float] = []
        batchDBFS.reserveCapacity(256)
        var totalSamplesRead = 0

        @inline(__always)
        func flushBatchSumSq(_ count: Int) {
            guard count > 0 else { return }
            if batchDBFS.count < count {
                batchDBFS = [Float](repeating: 0, count: count)
            }
            let n = vDSP_Length(count)
            batchSumSq.withUnsafeMutableBufferPointer { srcBuf in
                batchDBFS.withUnsafeMutableBufferPointer { dstBuf in
                    let src = srcBuf.baseAddress!
                    let dst = dstBuf.baseAddress!
                    // Guard non-finite or <= 1e-12*frameSize values before vectorized log10.
                    for i in 0..<count {
                        let v = src[i]
                        if !v.isFinite || v <= minSumSq {
                            src[i] = minSumSq
                        }
                    }
                    // 10 * log10(sumSq / frameSize) == 20 * log10(sqrt(sumSq / frameSize))
                    vDSP_vdbcon(src, 1, &zeroRef, dst, 1, n, 0)
                    vDSP_vclip(dst, 1, &lowClip, &highClip, dst, 1, n)
                    envelope.append(contentsOf: UnsafeBufferPointer(start: dst, count: count))
                }
            }
        }

        func processContiguousSamples(_ samples: UnsafePointer<Float>, sampleCount: Int) {
            var offset = 0

            // 1. Complete any pending partial boundary frame from the previous buffer.
            if remainderCount > 0 {
                let needed = frameSize - remainderCount
                if sampleCount < needed {
                    remainder.withUnsafeMutableBufferPointer { remBuf in
                        remBuf.baseAddress!.advanced(by: remainderCount).update(from: samples, count: sampleCount)
                    }
                    remainderCount &+= sampleCount
                    return
                }
                remainder.withUnsafeMutableBufferPointer { remBuf in
                    remBuf.baseAddress!.advanced(by: remainderCount).update(from: samples, count: needed)
                    var sumSq: Float = 0
                    vDSP_svesq(remBuf.baseAddress!, 1, &sumSq, vFrameSize)
                    let rms = sqrtf(sumSq / zeroRef)
                    envelope.append(Self.rmsToDBFS(rms))
                }
                remainderCount = 0
                offset = needed
            }

            // 2. Process all full frames directly from `samples` with zero copying, converting
            //    the entire chunk's frame energies to dBFS in one vectorized vDSP_vdbcon pass.
            let remaining = sampleCount - offset
            let fullFrames = remaining / frameSize
            if fullFrames > 0 {
                if batchSumSq.count < fullFrames {
                    batchSumSq = [Float](repeating: 0, count: fullFrames)
                }
                batchSumSq.withUnsafeMutableBufferPointer { sumBuf in
                    let dst = sumBuf.baseAddress!
                    var ptr = samples.advanced(by: offset)
                    for f in 0..<fullFrames {
                        var sumSq: Float = 0
                        vDSP_svesq(ptr, 1, &sumSq, vFrameSize)
                        dst[f] = sumSq
                        ptr = ptr.advanced(by: frameSize)
                    }
                }
                flushBatchSumSq(fullFrames)
                offset &+= fullFrames * frameSize
            }

            // 3. Stash only the tiny (< frameSize) trailing samples into `remainder`.
            let tail = sampleCount - offset
            if tail > 0 {
                remainder.withUnsafeMutableBufferPointer { remBuf in
                    remBuf.baseAddress!.update(from: samples.advanced(by: offset), count: tail)
                }
                remainderCount = tail
            }
        }

        while reader.status == .reading {
            try cancellationFlag.checkCancellation()
            let hasMore: Bool = try autoreleasepool {
                guard let sampleBuffer = output.copyNextSampleBuffer() else { return false }
                onSampleBufferRead?()
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return true }
                let byteLength = CMBlockBufferGetDataLength(blockBuffer)
                let sampleCount = byteLength / MemoryLayout<Float>.size
                guard sampleCount > 0 else { return true }

                totalSamplesRead &+= sampleCount

                // Zero-copy fast path when CMBlockBuffer is contiguous in memory.
                var lengthAtOffset: Int = 0
                var totalLength: Int = 0
                var dataPointer: UnsafeMutablePointer<CChar>?
                let ptrStatus = CMBlockBufferGetDataPointer(
                    blockBuffer,
                    atOffset: 0,
                    lengthAtOffsetOut: &lengthAtOffset,
                    totalLengthOut: &totalLength,
                    dataPointerOut: &dataPointer
                )
                if ptrStatus == kCMBlockBufferNoErr,
                   let dataPointer,
                   lengthAtOffset >= byteLength,
                   Int(bitPattern: dataPointer) & (MemoryLayout<Float>.alignment - 1) == 0 {
                    dataPointer.withMemoryRebound(to: Float.self, capacity: sampleCount) { floatPtr in
                        processContiguousSamples(floatPtr, sampleCount: sampleCount)
                    }
                } else {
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
                    scratchChunk.withUnsafeBufferPointer { buf in
                        if let base = buf.baseAddress {
                            processContiguousSamples(base, sampleCount: sampleCount)
                        }
                    }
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
        if remainderCount >= frameSize / 2 {
            var rms: Float = 0
            remainder.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    vDSP_rmsqv(base, 1, &rms, vDSP_Length(remainderCount))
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

    @inline(__always)
    private static func isASCIIWhitespaceOrPunct(_ b: UInt8) -> Bool {
        // ASCII whitespace (<= 0x20) or ASCII punctuation (excluding symbols $+<=>^`|~ which are Sm/Sk, not P*)
        if b <= 0x20 { return b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C }
        if b >= 0x30 && b <= 0x39 { return false } // 0-9
        if b >= 0x41 && b <= 0x5A { return false } // A-Z
        if b >= 0x61 && b <= 0x7A { return false } // a-z
        // Remaining ASCII punctuation matching Unicode General Category P*:
        // ! " # % & ' ( ) * , - . / : ; ? @ [ \ ] _ { }
        switch b {
        case 0x21, 0x22, 0x23, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2A,
             0x2C, 0x2D, 0x2E, 0x2F, 0x3A, 0x3B, 0x3F, 0x40,
             0x5B, 0x5C, 0x5D, 0x5F, 0x7B, 0x7D:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isScalarWhitespaceOrPunct(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value < 0x80 {
            return isASCIIWhitespaceOrPunct(UInt8(scalar.value))
        }
        if scalar.properties.isWhitespace { return true }
        return SubtitleCueSegmenter.isPunctuationScalar(scalar)
    }

    private static func normalizeToken(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let utf8 = raw.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex

        while start < end {
            let b = utf8[start]
            if b < 0x80 {
                if isASCIIWhitespaceOrPunct(b) {
                    start = utf8.index(after: start)
                } else {
                    break
                }
            } else if isScalarWhitespaceOrPunct(raw.unicodeScalars[start]) {
                start = raw.unicodeScalars.index(after: start)
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b < 0x80 {
                if isASCIIWhitespaceOrPunct(b) {
                    end = prev
                } else {
                    break
                }
            } else {
                let sIdx = raw.unicodeScalars.index(before: end)
                if isScalarWhitespaceOrPunct(raw.unicodeScalars[sIdx]) {
                    end = sIdx
                } else {
                    break
                }
            }
        }
        guard start < end else { return "" }

        // Check if slice needs lowercasing (avoids allocating for already-lowercase ASCII or CJK!).
        var hasUppercaseASCII = false
        var hasNonASCII = false
        var scan = start
        while scan < end {
            let b = utf8[scan]
            if b >= 0x41 && b <= 0x5A {
                hasUppercaseASCII = true
            } else if b >= 0x80 {
                hasNonASCII = true
                break
            }
            scan = utf8.index(after: scan)
        }

        if hasNonASCII {
            // CJK characters have no case; check if any scalar actually has uppercase mapping.
            var needsLower = false
            for scalar in raw[start..<end].unicodeScalars {
                if scalar.properties.isUppercase || scalar.properties.generalCategory == .titlecaseLetter {
                    needsLower = true
                    break
                }
            }
            if !needsLower {
                return (start == raw.startIndex && end == raw.endIndex) ? raw : String(raw[start..<end])
            }
            return raw[start..<end].lowercased()
        }

        if !hasUppercaseASCII {
            return (start == raw.startIndex && end == raw.endIndex) ? raw : String(raw[start..<end])
        }

        // Fast ASCII lowercase directly into UTF-8 buffer.
        let count = utf8.distance(from: start, to: end)
        return String(unsafeUninitializedCapacity: count) { dst in
            var idx = start
            var outPos = 0
            while idx < end {
                let b = utf8[idx]
                dst[outPos] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                outPos &+= 1
                idx = utf8.index(after: idx)
            }
            return outPos
        }
    }
}
