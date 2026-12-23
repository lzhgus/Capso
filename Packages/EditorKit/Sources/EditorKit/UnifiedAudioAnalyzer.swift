import Accelerate
import AVFoundation
import Foundation

/// Configuration for `UnifiedAudioAnalyzer`, selecting which audio analyses to compute
/// during a single `AVAssetReader` PCM decode pass.
public struct UnifiedAudioAnalysisOptions: Sendable, Equatable {
    /// Per-track volume/mute configuration used for normalization, silence detection, and RMS envelope.
    /// Waveform peaks remain un-mixed per track so UI volume changes never re-read the asset.
    public var audioTracks: [AudioTrackMix]
    /// Number of equal-duration waveform buckets per track. Set `<= 0` or `includeWaveform = false` to skip.
    public var waveformBucketCount: Int
    /// Optional kept timeline ranges considered by `AudioNormalizationPlan`. When `nil`, the whole duration counts.
    public var keptRanges: [TrimRegion.TimeRange]?
    /// Optional asset time range limiting what `AVAssetReader` decodes.
    public var timeRange: CMTimeRange?
    /// Silence detection thresholds and windowing configuration.
    public var silenceConfig: SilenceDetectionConfig
    /// Frame step in seconds for `rmsEnvelopeDBFS` (default `0.01` = 10 ms).
    public var envelopeFrameDuration: TimeInterval
    /// Whether to extract per-track `AudioWaveformData`.
    public var includeWaveform: Bool
    /// Whether to compute `AudioNormalizationPlan`.
    public var includeNormalization: Bool
    /// Whether to detect silence `[TrimRegion]`s.
    public var includeSilence: Bool
    /// Whether to compute the `vDSP` RMS dBFS envelope (`rmsEnvelopeDBFS`).
    public var includeRMSEnvelope: Bool

    public init(
        audioTracks: [AudioTrackMix] = [],
        waveformBucketCount: Int = 240,
        keptRanges: [TrimRegion.TimeRange]? = nil,
        timeRange: CMTimeRange? = nil,
        silenceConfig: SilenceDetectionConfig = .default,
        envelopeFrameDuration: TimeInterval = 0.01,
        includeWaveform: Bool = true,
        includeNormalization: Bool = true,
        includeSilence: Bool = true,
        includeRMSEnvelope: Bool = true
    ) {
        self.audioTracks = audioTracks
        self.waveformBucketCount = waveformBucketCount
        self.keptRanges = keptRanges
        self.timeRange = timeRange
        self.silenceConfig = silenceConfig
        self.envelopeFrameDuration = max(0.002, envelopeFrameDuration)
        self.includeWaveform = includeWaveform
        self.includeNormalization = includeNormalization
        self.includeSilence = includeSilence
        self.includeRMSEnvelope = includeRMSEnvelope
    }

    public static let `default` = UnifiedAudioAnalysisOptions()
}

/// Combined output of a single-pass `UnifiedAudioAnalyzer` decode.
public struct UnifiedAudioAnalysisResult: Sendable, Equatable {
    public let duration: TimeInterval
    public let waveform: AudioWaveformData
    public let normalizationPlan: AudioNormalizationPlan
    public let silenceRegions: [TrimRegion]
    /// Vectorized `vDSP` RMS dBFS envelope (default 10 ms step), clamped to `[-120, 0]`.
    public let rmsEnvelopeDBFS: [Float]
    public let envelopeFrameDuration: TimeInterval

    /// Convenience view of `silenceRegions` as `TrimRegion.TimeRange` values.
    public var silenceRanges: [TrimRegion.TimeRange] {
        silenceRegions.map { TrimRegion.TimeRange(start: $0.startTime, end: $0.endTime) }
    }

    public static let empty = UnifiedAudioAnalysisResult(
        duration: 0,
        waveform: .empty,
        normalizationPlan: .identity,
        silenceRegions: [],
        rmsEnvelopeDBFS: [],
        envelopeFrameDuration: 0.01
    )

    public init(
        duration: TimeInterval,
        waveform: AudioWaveformData,
        normalizationPlan: AudioNormalizationPlan,
        silenceRegions: [TrimRegion],
        rmsEnvelopeDBFS: [Float],
        envelopeFrameDuration: TimeInterval = 0.01
    ) {
        self.duration = duration
        self.waveform = waveform
        self.normalizationPlan = normalizationPlan
        self.silenceRegions = silenceRegions
        self.rmsEnvelopeDBFS = rmsEnvelopeDBFS
        self.envelopeFrameDuration = envelopeFrameDuration
    }
}

/// Runs ONE `AVAssetReader` 16 kHz stereo Float32 PCM decode pass (zero-copy `CMBlockBufferGetDataPointer`
/// + Accelerate `vDSP`) and simultaneously produces:
/// - Per-track waveform peaks (`AudioWaveformData`)
/// - Loudness normalization plan (`AudioNormalizationPlan`)
/// - Silence cut regions (`[TrimRegion]` / `[TrimRegion.TimeRange]`)
/// - 10 ms `vDSP` RMS dBFS envelope (`[Float]`)
///
/// Eliminates 3–4 redundant asset opens and AAC decodes across editor analysis pipelines.
public enum UnifiedAudioAnalyzer {
    private static let channels = 2
    private static let envelopeSilenceFloorDBFS: Float = -120.0
    /// 8,000 frames @ 16 kHz = 0.5 s = exact multiple of 160 (10 ms) and 400 (25 ms) frames (64 KB stereo Float32).
    private static let multiTrackChunkFrames = 8_000

    private struct SendableAssetContext: @unchecked Sendable {
        let asset: AVAsset
        let tracks: [AVAssetTrack]
    }

    public static func analyze(
        url: URL,
        options: UnifiedAudioAnalysisOptions = .default
    ) async throws -> UnifiedAudioAnalysisResult {
        try await analyze(asset: AVURLAsset(url: url), options: options)
    }

    public static func analyze(
        asset: AVAsset,
        options: UnifiedAudioAnalysisOptions = .default
    ) async throws -> UnifiedAudioAnalysisResult {
        try Task.checkCancellation()
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration).seconds
        try Task.checkCancellation()

        guard duration.isFinite, duration > 0, !tracks.isEmpty else {
            return UnifiedAudioAnalysisResult(
                duration: duration.isFinite ? max(0, duration) : 0,
                waveform: .empty,
                normalizationPlan: .identity,
                silenceRegions: [],
                rmsEnvelopeDBFS: [],
                envelopeFrameDuration: options.envelopeFrameDuration
            )
        }

        let wantWaveform = options.includeWaveform && options.waveformBucketCount > 0
        let wantNorm = options.includeNormalization
        let wantSilence = options.includeSilence && options.silenceConfig.windowDuration > 0
        let wantEnvelope = options.includeRMSEnvelope && options.envelopeFrameDuration > 0

        guard wantWaveform || wantNorm || wantSilence || wantEnvelope else {
            return UnifiedAudioAnalysisResult(
                duration: duration,
                waveform: .empty,
                normalizationPlan: .identity,
                silenceRegions: [],
                rmsEnvelopeDBFS: [],
                envelopeFrameDuration: options.envelopeFrameDuration
            )
        }

        let volumes: [Float] = tracks.indices.map { index in
            options.audioTracks.first { $0.id == index }?.effectiveVolume ?? 1.0
        }
        let anyAudible = volumes.contains { $0 > 0 }

        guard wantWaveform || anyAudible else {
            return UnifiedAudioAnalysisResult(
                duration: duration,
                waveform: .empty,
                normalizationPlan: .identity,
                silenceRegions: [],
                rmsEnvelopeDBFS: [],
                envelopeFrameDuration: options.envelopeFrameDuration
            )
        }

        let context = SendableAssetContext(asset: asset, tracks: tracks)
        return try await PCMReader.runOnQueue { checkCancelled in
            try executeSinglePass(
                context: context,
                duration: duration,
                volumes: volumes,
                options: options,
                wantWaveform: wantWaveform,
                wantNorm: wantNorm && anyAudible,
                wantSilence: wantSilence && anyAudible,
                wantEnvelope: wantEnvelope && anyAudible,
                checkCancelled: checkCancelled
            )
        }
    }

    // MARK: - Single-Pass Execution

    private struct MixedAccumulators {
        let channels: Int
        let wantNorm: Bool
        let wantSilence: Bool
        let wantEnvelope: Bool

        // Active subrange for silence detection & RMS envelope (equals [0, duration] when timeRange == nil)
        let hasExplicitTimeRange: Bool
        let analysisStart: TimeInterval
        let analysisDuration: TimeInterval
        let analysisStartFrame: Int
        let analysisEndFrame: Int

        // Normalization (25 ms stereo windows)
        let normFramesPerWindow: Int
        let normWindowCount: Int
        let keptFrames: [Range<Int>]
        var normEnergies: [Double]
        var normCounts: [Int]
        var normPeak: Float = 0

        // Silence (config.windowDuration mono-downmixed (L + R) * 0.5 windows)
        let silenceFramesPerWindow: Double
        let invSilenceFramesPerWindow: Double
        let silenceWindowCount: Int
        var silenceEnergies: [Double]
        var silenceCounts: [Int]
        var silenceMonoScratch: [Float] = []

        // 10 ms RMS envelope (scoped to [analysisStart, analysisStart + analysisDuration])
        let envFramesPerWindow: Int
        let envWindowCount: Int
        var envEnergies: [Double]
        var envCounts: [Int]
        var maxEnvelopeRelFrame: Int = 0

        init(
            duration: TimeInterval,
            options: UnifiedAudioAnalysisOptions,
            resolvedRange: ResolvedTimeRange?,
            wantNorm: Bool,
            wantSilence: Bool,
            wantEnvelope: Bool
        ) {
            self.channels = UnifiedAudioAnalyzer.channels
            self.wantNorm = wantNorm
            self.wantSilence = wantSilence
            self.wantEnvelope = wantEnvelope

            let sampleRate = PCMReader.sampleRate
            let totalFrames = Int((duration * sampleRate).rounded(.up))
            self.normFramesPerWindow = AudioNormalizer.framesPerWindow

            if let resolved = resolvedRange {
                self.hasExplicitTimeRange = true
                self.analysisStart = resolved.start
                self.analysisDuration = resolved.duration
                self.analysisStartFrame = Int((resolved.start * sampleRate).rounded())
                self.analysisEndFrame = Int((resolved.end * sampleRate).rounded())
            } else {
                self.hasExplicitTimeRange = false
                self.analysisStart = 0
                self.analysisDuration = duration
                self.analysisStartFrame = 0
                self.analysisEndFrame = Int.max
            }

            let effectiveKept: [Range<Int>]
            if wantNorm {
                effectiveKept = (options.keptRanges ?? [TrimRegion.TimeRange(start: 0, end: duration)]).compactMap { range in
                    let start = max(0, Int((max(0, range.start) * sampleRate).rounded()))
                    let end = Int((min(duration, range.end) * sampleRate).rounded())
                    return end > start ? start..<end : nil
                }
            } else {
                effectiveKept = []
            }
            self.keptFrames = effectiveKept

            if wantNorm && !effectiveKept.isEmpty {
                let normCount = totalFrames / AudioNormalizer.framesPerWindow + 1
                self.normWindowCount = normCount
                self.normEnergies = [Double](repeating: 0, count: normCount)
                self.normCounts = [Int](repeating: 0, count: normCount)
            } else {
                self.normWindowCount = 0
                self.normEnergies = []
                self.normCounts = []
            }

            if wantSilence && analysisDuration > 0 {
                let framesPerWin = options.silenceConfig.windowDuration * sampleRate
                let winCount = Int((analysisDuration / options.silenceConfig.windowDuration).rounded(.up))
                self.silenceFramesPerWindow = framesPerWin
                self.invSilenceFramesPerWindow = 1.0 / framesPerWin
                self.silenceWindowCount = winCount
                self.silenceEnergies = [Double](repeating: 0, count: winCount)
                self.silenceCounts = [Int](repeating: 0, count: winCount)
            } else {
                self.silenceFramesPerWindow = 0
                self.invSilenceFramesPerWindow = 0
                self.silenceWindowCount = 0
                self.silenceEnergies = []
                self.silenceCounts = []
            }

            if wantEnvelope && analysisDuration > 0 {
                let envSize = max(1, Int((sampleRate * options.envelopeFrameDuration).rounded()))
                let scopedFrames = Int((analysisDuration * sampleRate).rounded(.up))
                let envCount = scopedFrames / envSize + 2
                self.envFramesPerWindow = envSize
                self.envWindowCount = envCount
                self.envEnergies = [Double](repeating: 0, count: envCount)
                self.envCounts = [Int](repeating: 0, count: envCount)
            } else {
                self.envFramesPerWindow = 160
                self.envWindowCount = 0
                self.envEnergies = []
                self.envCounts = []
            }
        }

        mutating func accumulate(
            firstFrame: Int,
            samples: UnsafeBufferPointer<Float>,
            volume: Float
        ) {
            guard let base = samples.baseAddress else { return }
            let frameCount = samples.count / channels
            guard frameCount > 0 else { return }
            let endFrame = firstFrame + frameCount
            guard endFrame > 0 else { return }

            let volScale = Double(volume) * Double(volume)
            let absVol = abs(volume)

            // 1. Normalization (25 ms stereo windows matching AudioNormalizer)
            if wantNorm, !keptFrames.isEmpty {
                let available = firstFrame..<endFrame
                for kept in keptFrames where kept.overlaps(available) {
                    let part = kept.clamped(to: available)
                    let firstWin = part.lowerBound / normFramesPerWindow
                    let lastWin = min(normWindowCount - 1, (part.upperBound - 1) / normFramesPerWindow)
                    guard firstWin <= lastWin else { continue }

                    for window in firstWin...lastWin {
                        let wStart = max(part.lowerBound, window * normFramesPerWindow)
                        let wEnd = min(part.upperBound, (window + 1) * normFramesPerWindow)
                        let startOffset = (wStart - firstFrame) * channels
                        let floatCount = (wEnd - wStart) * channels
                        guard floatCount > 0 else { continue }

                        let ptr = base.advanced(by: startOffset)
                        var chunkPeak: Float = 0
                        var chunkSumSq: Float = 0
                        vDSP_maxmgv(ptr, 1, &chunkPeak, vDSP_Length(floatCount))
                        vDSP_svesq(ptr, 1, &chunkSumSq, vDSP_Length(floatCount))

                        if chunkPeak.isFinite && chunkSumSq.isFinite {
                            normEnergies[window] += Double(chunkSumSq) * volScale
                            normCounts[window] += floatCount
                            let scaledPeak = chunkPeak * absVol
                            if scaledPeak > normPeak { normPeak = scaledPeak }
                        } else {
                            for offset in 0..<floatCount {
                                let sample = ptr[offset]
                                guard sample.isFinite else { continue }
                                let scaled = sample * volume
                                normEnergies[window] += Double(scaled) * Double(scaled)
                                normCounts[window] += 1
                                normPeak = max(normPeak, abs(scaled))
                            }
                        }
                    }
                }
            }

            // 2. Silence windows: mono downmix (L + R) * 0.5 before squaring, scoped to [analysisStart, analysisEnd)
            if wantSilence, silenceWindowCount > 0 {
                let clampedStart = max(analysisStartFrame, firstFrame)
                let clampedEnd = min(analysisEndFrame, endFrame)
                if clampedEnd > clampedStart {
                    let relStart = clampedStart - analysisStartFrame
                    let relEnd = clampedEnd - analysisStartFrame
                    let firstWin = Int((Double(relStart) * invSilenceFramesPerWindow).rounded(.down))
                    if firstWin < silenceWindowCount {
                        let lastWin = min(
                            silenceWindowCount - 1,
                            Int((Double(relEnd - 1) * invSilenceFramesPerWindow).rounded(.down))
                        )
                        for window in firstWin...lastWin {
                            var wStartRel = max(relStart, Int((Double(window) * silenceFramesPerWindow).rounded(.down)))
                            while wStartRel < relEnd && Int((Double(wStartRel) * invSilenceFramesPerWindow).rounded(.down)) < window {
                                wStartRel &+= 1
                            }
                            var wEndRel = min(relEnd, Int((Double(window + 1) * silenceFramesPerWindow).rounded(.up)))
                            while wEndRel > wStartRel && Int((Double(wEndRel - 1) * invSilenceFramesPerWindow).rounded(.down)) > window {
                                wEndRel &-= 1
                            }
                            let frameSpan = wEndRel - wStartRel
                            guard frameSpan > 0 else { continue }

                            let startOffset = (analysisStartFrame + wStartRel - firstFrame) * channels
                            let ptr = base.advanced(by: startOffset)
                            if silenceMonoScratch.count < frameSpan {
                                silenceMonoScratch = [Float](repeating: 0, count: frameSpan)
                            }
                            var sumSq: Float = 0
                            silenceMonoScratch.withUnsafeMutableBufferPointer { monoBuf in
                                guard let monoBase = monoBuf.baseAddress else { return }
                                // mono[k] = L[k] + R[k]; scaling sumSq by 0.25 equals sum(((L + R) * 0.5)^2).
                                vDSP_vadd(ptr, 2, ptr.advanced(by: 1), 2, monoBase, 1, vDSP_Length(frameSpan))
                                vDSP_svesq(monoBase, 1, &sumSq, vDSP_Length(frameSpan))
                            }
                            if sumSq.isFinite {
                                silenceEnergies[window] += Double(sumSq) * 0.25 * volScale
                                silenceCounts[window] += frameSpan
                            } else {
                                for frame in 0..<frameSpan {
                                    let l = ptr[frame * 2]
                                    let r = ptr[frame * 2 + 1]
                                    guard l.isFinite, r.isFinite else { continue }
                                    let mono = 0.5 * (Double(l) + Double(r)) * Double(volume)
                                    silenceEnergies[window] += mono * mono
                                    silenceCounts[window] += 1
                                }
                            }
                        }
                    }
                }
            }

            // 3. 10 ms vDSP RMS envelope (scoped to [analysisStart, analysisEnd))
            if wantEnvelope, envWindowCount > 0 {
                let clampedStart = max(analysisStartFrame, firstFrame)
                let clampedEnd = min(analysisEndFrame, endFrame)
                if clampedEnd > clampedStart {
                    let relStart = clampedStart - analysisStartFrame
                    let relEnd = clampedEnd - analysisStartFrame
                    if relEnd > maxEnvelopeRelFrame {
                        maxEnvelopeRelFrame = relEnd
                    }
                    let firstWin = relStart / envFramesPerWindow
                    if firstWin < envWindowCount {
                        let lastWin = min(envWindowCount - 1, (relEnd - 1) / envFramesPerWindow)
                        for window in firstWin...lastWin {
                            let wStartRel = max(relStart, window * envFramesPerWindow)
                            let wEndRel = min(relEnd, (window + 1) * envFramesPerWindow)
                            let frameSpan = wEndRel - wStartRel
                            guard frameSpan > 0 else { continue }
                            let startOffset = (analysisStartFrame + wStartRel - firstFrame) * channels
                            let floatCount = frameSpan * channels
                            let ptr = base.advanced(by: startOffset)
                            var sumSq: Float = 0
                            vDSP_svesq(ptr, 1, &sumSq, vDSP_Length(floatCount))
                            if sumSq.isFinite {
                                envEnergies[window] += Double(sumSq) * volScale
                                envCounts[window] += floatCount
                            } else {
                                for offset in 0..<floatCount {
                                    let s = ptr[offset]
                                    guard s.isFinite else { continue }
                                    let scaled = Double(s) * Double(volume)
                                    envEnergies[window] += scaled * scaled
                                    envCounts[window] += 1
                                }
                            }
                        }
                    }
                }
            }
        }

        func finalize(
            duration: TimeInterval,
            options: UnifiedAudioAnalysisOptions
        ) -> (plan: AudioNormalizationPlan, silences: [TrimRegion], envelope: [Float]) {
            // Normalization plan
            let plan: AudioNormalizationPlan
            if wantNorm, !keptFrames.isEmpty {
                var decibels: [Double] = []
                decibels.reserveCapacity(normWindowCount)
                for i in 0..<normWindowCount {
                    let energy = normEnergies[i]
                    let count = normCounts[i]
                    if energy > 0, count > 0 {
                        decibels.append(10 * log10(energy / Double(count)))
                    }
                }
                plan = AudioNormalizer.plan(windowDecibels: decibels, peakLinear: normPeak)
            } else {
                plan = .identity
            }

            // Silence regions (scoped to [analysisStart, analysisStart + analysisDuration])
            let silences: [TrimRegion]
            if wantSilence, analysisDuration > 0, silenceWindowCount > 0 {
                let silentDB = SilenceDetector.silentDecibels
                var decibels = [Double](repeating: silentDB, count: silenceWindowCount)
                for i in 0..<silenceWindowCount {
                    let energy = silenceEnergies[i]
                    let count = silenceCounts[i]
                    if energy > 0, count > 0 {
                        decibels[i] = max(silentDB, 20 * log10((energy / Double(count)).squareRoot()))
                    }
                }
                let localSilences = SilenceDetector.detectSilences(
                    windowDecibels: decibels,
                    totalDuration: analysisDuration,
                    config: options.silenceConfig
                )
                silences = analysisStart > 0
                    ? localSilences.map { TrimRegion(startTime: $0.startTime + analysisStart, endTime: $0.endTime + analysisStart) }
                    : localSilences
            } else {
                silences = []
            }

            // 10 ms RMS envelope (vectorized vDSP_vdbcon + vDSP_vclip, scoped to analysisDuration)
            let envelope: [Float]
            if wantEnvelope, analysisDuration > 0, envWindowCount > 0 {
                let expectedFrames = Int((analysisDuration * PCMReader.sampleRate).rounded())
                let totalFrames = hasExplicitTimeRange
                    ? expectedFrames
                    : max(maxEnvelopeRelFrame, expectedFrames)
                let fullWindows = totalFrames / envFramesPerWindow
                let hasHalfTail = (totalFrames % envFramesPerWindow) >= (envFramesPerWindow / 2)
                let outCount = min(envWindowCount, fullWindows + (hasHalfTail ? 1 : 0))
                if outCount > 0 {
                    var meanSquares = [Float](repeating: 1e-12, count: outCount)
                    for i in 0..<outCount {
                        let c = envCounts[i]
                        if c > 0 {
                            let ms = Float(envEnergies[i] / Double(c))
                            if ms.isFinite && ms > 1e-12 {
                                meanSquares[i] = ms
                            }
                        }
                    }
                    var dbfs = [Float](repeating: envelopeSilenceFloorDBFS, count: outCount)
                    var zeroRef: Float = 1.0
                    var lowClip = envelopeSilenceFloorDBFS
                    var highClip: Float = 0.0
                    let n = vDSP_Length(outCount)
                    meanSquares.withUnsafeBufferPointer { srcBuf in
                        dbfs.withUnsafeMutableBufferPointer { dstBuf in
                            guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                            vDSP_vdbcon(src, 1, &zeroRef, dst, 1, n, 0)
                            vDSP_vclip(dst, 1, &lowClip, &highClip, dst, 1, n)
                        }
                    }
                    envelope = dbfs
                } else {
                    envelope = []
                }
            } else {
                envelope = []
            }

            return (plan, silences, envelope)
        }
    }

    private struct ResolvedTimeRange {
        let cmRange: CMTimeRange
        let start: TimeInterval
        let end: TimeInterval
        var duration: TimeInterval { max(0, end - start) }
    }

    /// Intersects an optional caller-supplied `CMTimeRange` with `[0, duration)` once so
    /// `AVAssetReader.timeRange` and `MixedAccumulators` share the exact same bounds.
    /// Correctly clamps negative starts (`[-2, 2)` -> `[0, 2)`) and resolves open-ended
    /// ranges (`[2, .indefinite)` -> `[2, duration)`).
    private static func resolveTimeRange(
        _ timeRange: CMTimeRange?,
        assetDuration duration: TimeInterval
    ) -> ResolvedTimeRange? {
        guard let tr = timeRange, tr.isValid, !tr.start.isIndefinite else {
            return nil
        }
        let rawStart = tr.start.seconds
        guard rawStart.isFinite else { return nil }

        let safeDuration = max(0, duration)
        // Preserve rational CMTime precision (e.g. CMTime.zero has timescale 1; never quantize
        // fractional durations like 0.25s or 1.60s to integer seconds).
        let timescale: CMTimeScale = max(48_000, max(tr.start.timescale, tr.duration.timescale))
        let zeroTime = CMTime(value: 0, timescale: timescale)
        let assetEnd = CMTime(seconds: safeDuration, preferredTimescale: timescale)
        let assetBounds = CMTimeRange(start: zeroTime, duration: assetEnd)

        let intersectedRange: CMTimeRange
        if tr.duration.isIndefinite || tr.duration.isPositiveInfinity {
            let clampedStartTime = CMTimeMinimum(assetEnd, CMTimeMaximum(zeroTime, tr.start))
            intersectedRange = CMTimeRange(start: clampedStartTime, end: assetEnd)
        } else if tr.duration.isNegativeInfinity {
            let clampedStartTime = CMTimeMinimum(assetEnd, CMTimeMaximum(zeroTime, tr.start))
            intersectedRange = CMTimeRange(start: clampedStartTime, duration: zeroTime)
        } else {
            guard tr.duration.seconds.isFinite else { return nil }
            let nonNegativeDuration = CMTimeMaximum(zeroTime, tr.duration)
            let normalized = CMTimeRange(start: tr.start, duration: nonNegativeDuration)
            let intersection = normalized.intersection(assetBounds)
            if intersection.isValid && !intersection.isEmpty {
                intersectedRange = intersection
            } else {
                let clampedStartTime = CMTimeMinimum(assetEnd, CMTimeMaximum(zeroTime, tr.start))
                intersectedRange = CMTimeRange(start: clampedStartTime, duration: zeroTime)
            }
        }

        let clampedStart = min(safeDuration, max(0, intersectedRange.start.seconds))
        let clampedDuration = max(0, intersectedRange.duration.seconds)
        let clampedEnd = min(safeDuration, max(clampedStart, clampedStart + clampedDuration))
        return ResolvedTimeRange(cmRange: intersectedRange, start: clampedStart, end: clampedEnd)
    }

    private static func executeSinglePass(
        context: SendableAssetContext,
        duration: TimeInterval,
        volumes: [Float],
        options: UnifiedAudioAnalysisOptions,
        wantWaveform: Bool,
        wantNorm: Bool,
        wantSilence: Bool,
        wantEnvelope: Bool,
        checkCancelled: () throws -> Void
    ) throws -> UnifiedAudioAnalysisResult {
        try checkCancelled()

        let trackCount = context.tracks.count
        let bucketCount = wantWaveform ? options.waveformBucketCount : 0
        let framesPerBucket = bucketCount > 0 ? (duration * PCMReader.sampleRate) / Double(bucketCount) : 0
        let bucketsPerFrame = bucketCount > 0 ? Double(bucketCount) / (duration * PCMReader.sampleRate) : 0

        var trackPeaks: [[Float]] = wantWaveform
            ? (0..<trackCount).map { _ in [Float](repeating: 0, count: bucketCount) }
            : []

        let resolvedRange = resolveTimeRange(options.timeRange, assetDuration: duration)
        if let resolvedRange, resolvedRange.duration <= 0 {
            return UnifiedAudioAnalysisResult(
                duration: duration,
                waveform: wantWaveform ? AudioWaveformData(bucketCount: bucketCount, duration: duration, trackPeaks: trackPeaks) : .empty,
                normalizationPlan: .identity,
                silenceRegions: [],
                rmsEnvelopeDBFS: [],
                envelopeFrameDuration: options.envelopeFrameDuration
            )
        }

        let neededIndices: [Int] = context.tracks.indices.filter { idx in
            wantWaveform || (volumes[idx] > 0 && (wantNorm || wantSilence || wantEnvelope))
        }
        guard !neededIndices.isEmpty else {
            return UnifiedAudioAnalysisResult(
                duration: duration,
                waveform: wantWaveform ? AudioWaveformData(bucketCount: bucketCount, duration: duration, trackPeaks: trackPeaks) : .empty,
                normalizationPlan: .identity,
                silenceRegions: [],
                rmsEnvelopeDBFS: [],
                envelopeFrameDuration: options.envelopeFrameDuration
            )
        }

        let reader = try AVAssetReader(asset: context.asset)
        if let resolvedRange {
            reader.timeRange = resolvedRange.cmRange
        }

        let outputSettings = PCMReader.outputSettings(channels: channels)
        var trackOutputs: [(trackIndex: Int, volume: Float, output: AVAssetReaderTrackOutput)] = []
        trackOutputs.reserveCapacity(neededIndices.count)

        for idx in neededIndices {
            let output = AVAssetReaderTrackOutput(track: context.tracks[idx], outputSettings: outputSettings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            reader.add(output)
            trackOutputs.append((trackIndex: idx, volume: volumes[idx], output: output))
        }

        try checkCancelled()
        guard reader.startReading() else {
            throw reader.error ?? CocoaError(.fileReadUnknown)
        }
        defer { reader.cancelReading() }

        var mixed = MixedAccumulators(
            duration: duration,
            options: options,
            resolvedRange: resolvedRange,
            wantNorm: wantNorm,
            wantSilence: wantSilence,
            wantEnvelope: wantEnvelope
        )
        let needMixed = wantNorm || wantSilence || wantEnvelope

        if trackOutputs.count == 1 {
            // Single-track zero-copy fast path: ZERO mix buffer allocation or sample copy!
            let entry = trackOutputs[0]
            var scratch: [Float] = []
            while true {
                try checkCancelled()
                let hasMore: Bool = try autoreleasepool {
                    guard let sampleBuffer = entry.output.copyNextSampleBuffer() else { return false }
                    guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return true }
                    let firstFrameDouble = (CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds * PCMReader.sampleRate).rounded()
                    guard let firstFrame = Int(exactly: firstFrameDouble) else { return true }

                    _ = try PCMReader.withFloatSamples(from: blockBuffer, scratch: &scratch) { samples in
                        if wantWaveform {
                            accumulateWaveformPeaks(
                                peaks: &trackPeaks[entry.trackIndex],
                                firstFrame: firstFrame,
                                samples: samples,
                                channels: channels,
                                bucketCount: bucketCount,
                                framesPerBucket: framesPerBucket,
                                bucketsPerFrame: bucketsPerFrame
                            )
                        }
                        if needMixed && entry.volume > 0 {
                            mixed.accumulate(firstFrame: firstFrame, samples: samples, volume: entry.volume)
                        }
                    }
                    return true
                }
                if !hasMore { break }
            }
        } else {
            // Multi-track single-AVAssetReader path: all tracks demuxed in lockstep on ONE reader.
            try runMultiTrackSingleReader(
                trackOutputs: trackOutputs,
                trackPeaks: &trackPeaks,
                wantWaveform: wantWaveform,
                bucketCount: bucketCount,
                framesPerBucket: framesPerBucket,
                bucketsPerFrame: bucketsPerFrame,
                needMixed: needMixed,
                mixed: &mixed,
                timeRange: resolvedRange?.cmRange,
                checkCancelled: checkCancelled
            )
        }

        try checkCancelled()
        if reader.status == .failed {
            throw reader.error ?? CocoaError(.fileReadUnknown)
        }

        let waveform: AudioWaveformData = wantWaveform
            ? AudioWaveformData(bucketCount: bucketCount, duration: duration, trackPeaks: trackPeaks)
            : .empty
        let (plan, silences, envelope) = mixed.finalize(duration: duration, options: options)

        return UnifiedAudioAnalysisResult(
            duration: duration,
            waveform: waveform,
            normalizationPlan: plan,
            silenceRegions: silences,
            rmsEnvelopeDBFS: envelope,
            envelopeFrameDuration: options.envelopeFrameDuration
        )
    }

    private struct TrackStreamState {
        let trackIndex: Int
        let volume: Float
        let output: AVAssetReaderTrackOutput
        var pending: [Float] = []
        var pendingStartFrame: Int = 0
        var pendingFrameCount: Int = 0
        var pendingReadOffsetFrames: Int = 0
        var isFinished: Bool = false

        var pendingEndFrame: Int {
            pendingStartFrame + pendingFrameCount
        }

        var remainingPendingFrames: Int {
            pendingFrameCount - pendingReadOffsetFrames
        }

        var currentPendingFrame: Int {
            pendingStartFrame + pendingReadOffsetFrames
        }
    }

    private static func runMultiTrackSingleReader(
        trackOutputs: [(trackIndex: Int, volume: Float, output: AVAssetReaderTrackOutput)],
        trackPeaks: inout [[Float]],
        wantWaveform: Bool,
        bucketCount: Int,
        framesPerBucket: Double,
        bucketsPerFrame: Double,
        needMixed: Bool,
        mixed: inout MixedAccumulators,
        timeRange: CMTimeRange?,
        checkCancelled: () throws -> Void
    ) throws {
        var streams = trackOutputs.map {
            TrackStreamState(trackIndex: $0.trackIndex, volume: $0.volume, output: $0.output)
        }
        var scratch: [Float] = []

        if !needMixed {
            // Waveform-only multi-track path: round-robin pull across all outputs on ONE reader.
            while true {
                try checkCancelled()
                var anyActive = false
                for sIdx in streams.indices where !streams[sIdx].isFinished {
                    let hasMore: Bool = try autoreleasepool {
                        guard let sampleBuffer = streams[sIdx].output.copyNextSampleBuffer() else { return false }
                        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return true }
                        let firstFrameDouble = (CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds * PCMReader.sampleRate).rounded()
                        guard let firstFrame = Int(exactly: firstFrameDouble) else { return true }
                        let tIdx = streams[sIdx].trackIndex
                        _ = try PCMReader.withFloatSamples(from: blockBuffer, scratch: &scratch) { samples in
                            accumulateWaveformPeaks(
                                peaks: &trackPeaks[tIdx],
                                firstFrame: firstFrame,
                                samples: samples,
                                channels: channels,
                                bucketCount: bucketCount,
                                framesPerBucket: framesPerBucket,
                                bucketsPerFrame: bucketsPerFrame
                            )
                        }
                        return true
                    }
                    if hasMore {
                        anyActive = true
                    } else {
                        streams[sIdx].isFinished = true
                    }
                }
                if !anyActive { break }
            }
            return
        }

        // Mixed multi-track path: 64 KB cache-resident chunk buffer (8,000 stereo frames = 0.5 s).
        let chunkFrames = multiTrackChunkFrames
        let chunkFloats = chunkFrames * channels
        var mixBuffer = [Float](repeating: 0, count: chunkFloats)

        var chunkStart = 0
        if let timeRange, timeRange.start.seconds.isFinite, timeRange.start.seconds > 0 {
            chunkStart = Int((timeRange.start.seconds * PCMReader.sampleRate).rounded(.down))
        }

        while true {
            try checkCancelled()
            let chunkEnd = chunkStart + chunkFrames
            var anyStreamHasDataOrActive = false
            var chunkMaxAudibleEnd = chunkStart
            var mixHasData = false

            mixBuffer.withUnsafeMutableBufferPointer { mBuf in
                if let mBase = mBuf.baseAddress {
                    vDSP_vclr(mBase, 1, vDSP_Length(chunkFloats))
                }
            }

            for sIdx in streams.indices {
                let tIdx = streams[sIdx].trackIndex
                var vol = streams[sIdx].volume
                let isAudible = vol > 0

                // 1. Drain any pending frames overlapping [chunkStart, chunkEnd).
                if streams[sIdx].remainingPendingFrames > 0 {
                    anyStreamHasDataOrActive = true
                    let pStart = streams[sIdx].currentPendingFrame
                    let pEnd = streams[sIdx].pendingEndFrame

                    if pStart < chunkEnd {
                        let overlapStart = max(chunkStart, pStart)
                        let overlapEnd = min(chunkEnd, pEnd)
                        if isAudible && overlapEnd > overlapStart {
                            let srcFrameOffset = overlapStart - streams[sIdx].pendingStartFrame
                            let dstFrameOffset = overlapStart - chunkStart
                            let copyFloats = (overlapEnd - overlapStart) * channels
                            streams[sIdx].pending.withUnsafeBufferPointer { pBuf in
                                mixBuffer.withUnsafeMutableBufferPointer { mBuf in
                                    guard let pBase = pBuf.baseAddress, let mBase = mBuf.baseAddress else { return }
                                    vDSP_vsma(
                                        pBase.advanced(by: srcFrameOffset * channels), 1,
                                        &vol,
                                        mBase.advanced(by: dstFrameOffset * channels), 1,
                                        mBase.advanced(by: dstFrameOffset * channels), 1,
                                        vDSP_Length(copyFloats)
                                    )
                                }
                            }
                            mixHasData = true
                            if overlapEnd > chunkMaxAudibleEnd {
                                chunkMaxAudibleEnd = overlapEnd
                            }
                        }

                        if pEnd <= chunkEnd {
                            streams[sIdx].pendingFrameCount = 0
                            streams[sIdx].pendingReadOffsetFrames = 0
                        } else {
                            streams[sIdx].pendingReadOffsetFrames = chunkEnd - streams[sIdx].pendingStartFrame
                            continue
                        }
                    } else {
                        // Pending data starts at or after chunkEnd; nothing to pull for this chunk.
                        continue
                    }
                }

                // 2. Pull sample buffers from this track until its frontier reaches chunkEnd or EOF.
                while !streams[sIdx].isFinished {
                    try checkCancelled()
                    var reachedChunkEnd = false
                    let hasMore: Bool = try autoreleasepool {
                        guard let sampleBuffer = streams[sIdx].output.copyNextSampleBuffer() else {
                            return false
                        }
                        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                            return true
                        }
                        let firstFrameDouble = (CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds * PCMReader.sampleRate).rounded()
                        guard let firstFrame = Int(exactly: firstFrameDouble) else { return true }

                        _ = try PCMReader.withFloatSamples(from: blockBuffer, scratch: &scratch) { samples in
                            if wantWaveform {
                                accumulateWaveformPeaks(
                                    peaks: &trackPeaks[tIdx],
                                    firstFrame: firstFrame,
                                    samples: samples,
                                    channels: channels,
                                    bucketCount: bucketCount,
                                    framesPerBucket: framesPerBucket,
                                    bucketsPerFrame: bucketsPerFrame
                                )
                            }

                            let bufFrames = samples.count / channels
                            guard bufFrames > 0 else { return }
                            let bufEnd = firstFrame + bufFrames

                            if isAudible {
                                let overlapStart = max(chunkStart, firstFrame)
                                let overlapEnd = min(chunkEnd, bufEnd)
                                if overlapEnd > overlapStart, let srcBase = samples.baseAddress {
                                    let srcFrameOffset = overlapStart - firstFrame
                                    let dstFrameOffset = overlapStart - chunkStart
                                    let copyFloats = (overlapEnd - overlapStart) * channels
                                    mixBuffer.withUnsafeMutableBufferPointer { mBuf in
                                        guard let mBase = mBuf.baseAddress else { return }
                                        vDSP_vsma(
                                            srcBase.advanced(by: srcFrameOffset * channels), 1,
                                            &vol,
                                            mBase.advanced(by: dstFrameOffset * channels), 1,
                                            mBase.advanced(by: dstFrameOffset * channels), 1,
                                            vDSP_Length(copyFloats)
                                        )
                                    }
                                    mixHasData = true
                                    if overlapEnd > chunkMaxAudibleEnd {
                                        chunkMaxAudibleEnd = overlapEnd
                                    }
                                }
                            }

                            if bufEnd > chunkEnd {
                                if isAudible, let srcBase = samples.baseAddress {
                                    let keepStartFrame = max(chunkEnd, firstFrame)
                                    let keepFrames = bufEnd - keepStartFrame
                                    let keepFloats = keepFrames * channels
                                    if streams[sIdx].pending.count < keepFloats {
                                        streams[sIdx].pending = [Float](repeating: 0, count: keepFloats)
                                    }
                                    let srcOffsetFloats = (keepStartFrame - firstFrame) * channels
                                    streams[sIdx].pending.withUnsafeMutableBufferPointer { pBuf in
                                        pBuf.baseAddress?.update(from: srcBase.advanced(by: srcOffsetFloats), count: keepFloats)
                                    }
                                    streams[sIdx].pendingStartFrame = keepStartFrame
                                    streams[sIdx].pendingFrameCount = keepFrames
                                    streams[sIdx].pendingReadOffsetFrames = 0
                                }
                                reachedChunkEnd = true
                            } else if bufEnd == chunkEnd {
                                reachedChunkEnd = true
                            }
                        }
                        return true
                    }

                    if hasMore {
                        anyStreamHasDataOrActive = true
                        if reachedChunkEnd { break }
                    } else {
                        streams[sIdx].isFinished = true
                    }
                }
            }

            if mixHasData && chunkMaxAudibleEnd > chunkStart {
                let validFloats = (chunkMaxAudibleEnd - chunkStart) * channels
                mixBuffer.withUnsafeBufferPointer { mBuf in
                    mixed.accumulate(
                        firstFrame: chunkStart,
                        samples: UnsafeBufferPointer(start: mBuf.baseAddress, count: validFloats),
                        volume: 1.0
                    )
                }
            }

            let allDone = streams.allSatisfy { $0.isFinished && $0.remainingPendingFrames == 0 }
            if allDone || !anyStreamHasDataOrActive {
                break
            }
            chunkStart = chunkEnd
        }
    }

    @inline(__always)
    static func accumulateWaveformPeaks(
        peaks: inout [Float],
        firstFrame: Int,
        samples: UnsafeBufferPointer<Float>,
        channels: Int,
        bucketCount: Int,
        framesPerBucket: Double,
        bucketsPerFrame: Double
    ) {
        guard let base = samples.baseAddress, bucketCount > 0 else { return }
        let totalFrames = samples.count / channels
        guard totalFrames > 0 else { return }
        let endFrame = firstFrame + totalFrames
        guard endFrame > 0 else { return }

        let clampedStart = max(0, firstFrame)
        let firstBucket = Int(Double(clampedStart) * bucketsPerFrame)
        guard firstBucket < bucketCount else { return }
        let lastBucket = min(bucketCount - 1, Int(Double(endFrame - 1) * bucketsPerFrame))

        for bucket in firstBucket...lastBucket {
            var fStart = max(clampedStart, Int((Double(bucket) * framesPerBucket).rounded(.down)))
            while fStart < endFrame && Int(Double(fStart) * bucketsPerFrame) < bucket {
                fStart &+= 1
            }
            var fEnd = min(endFrame, Int((Double(bucket + 1) * framesPerBucket).rounded(.up)))
            while fEnd > fStart && Int(Double(fEnd - 1) * bucketsPerFrame) > bucket {
                fEnd &-= 1
            }
            guard fEnd > fStart else { continue }

            let startOffset = (fStart - firstFrame) * channels
            let floatCount = min(samples.count - startOffset, (fEnd - fStart) * channels)
            guard floatCount > 0 else { continue }

            var chunkPeak: Float = 0
            vDSP_maxmgv(base.advanced(by: startOffset), 1, &chunkPeak, vDSP_Length(floatCount))
            if chunkPeak.isFinite {
                let clamped = min(1, chunkPeak)
                if clamped > peaks[bucket] {
                    peaks[bucket] = clamped
                }
            } else {
                var safePeak = peaks[bucket]
                for idx in startOffset..<(startOffset + floatCount) {
                    let s = base[idx]
                    if s.isFinite {
                        safePeak = max(safePeak, min(1, abs(s)))
                    }
                }
                peaks[bucket] = safePeak
            }
        }
    }
}
