import Accelerate
import AVFoundation
import Foundation

/// Applies gain without letting peaks clip. Used by both the preview and the export, so they
/// sound the same.
public enum AudioGainLimiter {
    /// The loudness speech is brought to, in dBFS.
    public static let targetActiveRMSDecibels: Double = -16.0
    /// Quieter windows are pauses, which don't count towards the loudness.
    public static let activeWindowThresholdDecibels: Double = -50.0
    /// Recordings quieter than this hold nothing but noise and are left alone.
    public static let silenceFloorDecibels: Double = -60.0
    /// -12 dB
    public static let minimumGain: Float = 0.25
    /// +12 dB
    public static let maximumGain: Float = 4.0
    /// -1 dBFS. No sample gets louder than this.
    public static let ceilingLinear: Float = 0.8912509
    /// -3 dBFS. Samples up to here are only scaled.
    public static let kneeStartLinear: Float = 0.7079458

    public static func processSample(_ sample: Float, gain: Float) -> Float {
        let x = sample * gain
        guard x.isFinite else { return 0 }
        let magnitude = abs(x)
        guard magnitude > kneeStartLinear else { return x }
        let headroom = ceilingLinear - kneeStartLinear
        let limited = kneeStartLinear + headroom * tanhf((magnitude - kneeStartLinear) / headroom)
        return copysignf(min(limited, ceilingLinear), x)
    }

    public static func processBuffer(_ samples: UnsafeMutableBufferPointer<Float>, gain: Float) {
        guard let base = samples.baseAddress else { return }
        let count = samples.count
        guard count > 0 else { return }

        var multiplier = gain
        let vCount = vDSP_Length(count)
        vDSP_vsmul(base, 1, &multiplier, base, 1, vCount)

        // Pure-vDSP fast path: if max(|x_i|) <= knee AND sum(x_i^2) is finite, then every sample
        // is guaranteed finite and strictly within the linear region [-knee, +knee].
        var maxMag: Float = 0
        var sumSq: Float = 0
        vDSP_maxmgv(base, 1, &maxMag, vCount)
        vDSP_svesq(base, 1, &sumSq, vCount)
        if maxMag <= kneeStartLinear && sumSq.isFinite {
            return
        }

        let knee = kneeStartLinear
        let ceiling = ceilingLinear
        let headroom = ceiling - knee
        let kneeVec = SIMD4<Float>(repeating: knee)

        @inline(__always)
        func limitScaled(_ x: Float) -> Float {
            guard x.isFinite else { return 0 }
            let mag = abs(x)
            guard mag > knee else { return x }
            let limited = knee + headroom * tanhf((mag - knee) / headroom)
            return copysignf(min(limited, ceiling), x)
        }

        var i = 0
        let simdEnd = count & ~3
        while i < simdEnd {
            let v = SIMD4<Float>(base[i], base[i + 1], base[i + 2], base[i + 3])
            // `abs(v) .<= kneeVec` is false for NaN, ±Inf, and |v| > knee.
            if !all(abs(v) .<= kneeVec) {
                base[i] = limitScaled(v[0])
                base[i + 1] = limitScaled(v[1])
                base[i + 2] = limitScaled(v[2])
                base[i + 3] = limitScaled(v[3])
            }
            i &+= 4
        }

        while i < count {
            let x = base[i]
            if !(abs(x) <= knee) {
                base[i] = limitScaled(x)
            }
            i &+= 1
        }
    }
}

public struct AudioNormalizationPlan: Sendable, Equatable {
    /// Loudness without the pauses, or -160 for silence.
    public let activeRMSDecibels: Double
    /// The loudest sample before any gain.
    public let peakLinear: Float
    public let linearGain: Float

    public static let identity = AudioNormalizationPlan(activeRMSDecibels: -160, peakLinear: 0, linearGain: 1.0)

    public var gainDecibels: Double {
        linearGain > 0 ? 20 * log10(Double(linearGain)) : 0
    }

    /// Whether the audio can be left as it is.
    public var isIdentity: Bool {
        abs(linearGain - 1.0) < 0.01 && peakLinear <= AudioGainLimiter.ceilingLinear
    }
}

/// Works out the gain that brings a recording to an even, comfortable loudness.
public enum AudioNormalizer {
    private static let channels = 2
    /// 25 ms
    static let framesPerWindow = 400

    /// - Parameter windowDecibels: Loudness of equally long windows, in dBFS.
    public static func plan(windowDecibels: [Double], peakLinear: Float) -> AudioNormalizationPlan {
        let active = windowDecibels.filter { $0 >= AudioGainLimiter.activeWindowThresholdDecibels }
        guard !active.isEmpty else { return .identity }
        let meanSquare = active.reduce(0) { $0 + pow(10, $1 / 10) } / Double(active.count)
        let activeRMS = 10 * log10(meanSquare)
        guard activeRMS.isFinite, activeRMS >= AudioGainLimiter.silenceFloorDecibels else { return .identity }

        let rawGain = Float(pow(10, (AudioGainLimiter.targetActiveRMSDecibels - activeRMS) / 20))
        return AudioNormalizationPlan(
            activeRMSDecibels: activeRMS,
            peakLinear: peakLinear,
            linearGain: min(max(rawGain, AudioGainLimiter.minimumGain), AudioGainLimiter.maximumGain)
        )
    }

    /// Measures the audio as mixed by `audioTracks`. Tracks missing from it are heard at full volume.
    /// - Parameters:
    ///   - keptRanges: If given, only these parts of the asset count.
    ///   - timeRange: If given, nothing outside of it is read.
    public static func analyze(
        asset: AVAsset,
        audioTracks: [AudioTrackMix] = [],
        keptRanges: [TrimRegion.TimeRange]? = nil,
        timeRange: CMTimeRange? = nil
    ) async throws -> AudioNormalizationPlan {
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { return .identity }
        let frameCount = Int((duration * PCMReader.sampleRate).rounded(.up))
        let keptFrames = (keptRanges ?? [TrimRegion.TimeRange(start: 0, end: duration)]).compactMap { range in
            let start = max(0, Int((max(0, range.start) * PCMReader.sampleRate).rounded()))
            let end = Int((min(duration, range.end) * PCMReader.sampleRate).rounded())
            return end > start ? start..<end : nil
        }
        guard !keptFrames.isEmpty else { return .identity }

        struct Accumulator: Sendable {
            var energies: [Double]
            var counts: [Int]
            var peak: Float = 0
        }

        let windowCount = frameCount / framesPerWindow + 1
        let initial = Accumulator(
            energies: [Double](repeating: 0, count: windowCount),
            counts: [Int](repeating: 0, count: windowCount)
        )
        let channels = Self.channels
        let framesPerWindow = Self.framesPerWindow

        let maybeResult = try await PCMReader.readMix(
            of: asset,
            audioTracks: audioTracks,
            channels: channels,
            timeRange: timeRange,
            initialState: initial
        ) { state, firstFrame, samples in
            guard let base = samples.baseAddress else { return }
            let available = firstFrame..<(firstFrame + samples.count / channels)
            guard !available.isEmpty else { return }

            for kept in keptFrames where kept.overlaps(available) {
                let part = kept.clamped(to: available)
                let firstWin = part.lowerBound / framesPerWindow
                let lastWin = min(windowCount - 1, (part.upperBound - 1) / framesPerWindow)
                guard firstWin <= lastWin else { continue }

                for window in firstWin...lastWin {
                    let wStart = max(part.lowerBound, window * framesPerWindow)
                    let wEnd = min(part.upperBound, (window + 1) * framesPerWindow)
                    let startOffset = (wStart - firstFrame) * channels
                    let floatCount = (wEnd - wStart) * channels
                    guard floatCount > 0 else { continue }

                    let ptr = base.advanced(by: startOffset)
                    var chunkPeak: Float = 0
                    var chunkSumSq: Float = 0
                    vDSP_maxmgv(ptr, 1, &chunkPeak, vDSP_Length(floatCount))
                    vDSP_svesq(ptr, 1, &chunkSumSq, vDSP_Length(floatCount))

                    if chunkPeak.isFinite && chunkSumSq.isFinite {
                        state.energies[window] += Double(chunkSumSq)
                        state.counts[window] += floatCount
                        if chunkPeak > state.peak { state.peak = chunkPeak }
                    } else {
                        for offset in 0..<floatCount {
                            let sample = ptr[offset]
                            guard sample.isFinite else { continue }
                            state.energies[window] += Double(sample) * Double(sample)
                            state.counts[window] += 1
                            state.peak = max(state.peak, abs(sample))
                        }
                    }
                }
            }
        }
        guard let result = maybeResult else { return .identity }

        var decibels: [Double] = []
        for (energy, count) in zip(result.energies, result.counts) where energy > 0 {
            decibels.append(10 * log10(energy / Double(count)))
        }
        return plan(windowDecibels: decibels, peakLinear: result.peak)
    }

    public static func analyze(
        url: URL,
        audioTracks: [AudioTrackMix] = [],
        keptRanges: [TrimRegion.TimeRange]? = nil
    ) async throws -> AudioNormalizationPlan {
        try await analyze(asset: AVURLAsset(url: url), audioTracks: audioTracks, keptRanges: keptRanges)
    }
}
