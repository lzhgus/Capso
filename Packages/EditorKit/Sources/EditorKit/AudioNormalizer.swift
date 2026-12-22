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
        for index in samples.indices {
            samples[index] = processSample(samples[index], gain: gain)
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
    private static let framesPerWindow = 400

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
            let available = firstFrame..<(firstFrame + samples.count / channels)
            for kept in keptFrames where kept.overlaps(available) {
                let part = kept.clamped(to: available)
                for index in (part.lowerBound - firstFrame) * channels..<(part.upperBound - firstFrame) * channels {
                    let sample = samples[index]
                    let window = (firstFrame + index / channels) / framesPerWindow
                    guard sample.isFinite, window < windowCount else { continue }
                    state.energies[window] += Double(sample) * Double(sample)
                    state.counts[window] += 1
                    state.peak = max(state.peak, abs(sample))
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
