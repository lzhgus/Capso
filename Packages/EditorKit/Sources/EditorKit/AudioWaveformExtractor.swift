import Accelerate
import AVFoundation
import Foundation

/// Peaks of each audio track over time. Kept apart so that volume changes don't need the
/// recording to be read again.
public struct AudioWaveformData: Sendable, Equatable {
    public let bucketCount: Int
    public let duration: TimeInterval
    /// For each of the source's audio tracks, the loudest sample (0–1) in each of `bucketCount`
    /// equal parts of `duration`.
    public let trackPeaks: [[Float]]

    public static let empty = AudioWaveformData(bucketCount: 0, duration: 0, trackPeaks: [])

    public var isEmpty: Bool { bucketCount == 0 || trackPeaks.isEmpty }

    /// The level (0–1) of each bucket with the tracks mixed by `audioTracks`. Tracks missing from
    /// it are heard at full volume.
    public func mixedAmplitudes(
        audioTracks: [AudioTrackMix], gain: Float = 1.0, applyLimiter: Bool = false
    ) -> [Float] {
        guard bucketCount > 0 else { return [] }
        var sums = [Float](repeating: 0, count: bucketCount)
        for (index, peaks) in trackPeaks.enumerated() {
            var volume = audioTracks.first { $0.id == index }?.effectiveVolume ?? 1
            guard volume > 0 else { continue }
            let count = min(bucketCount, peaks.count)
            guard count > 0 else { continue }
            peaks.withUnsafeBufferPointer { pBuf in
                sums.withUnsafeMutableBufferPointer { sBuf in
                    guard let pBase = pBuf.baseAddress, let sBase = sBuf.baseAddress else { return }
                    vDSP_vsma(pBase, 1, &volume, sBase, 1, sBase, 1, vDSP_Length(count))
                }
            }
        }
        if applyLimiter {
            sums.withUnsafeMutableBufferPointer { buf in
                AudioGainLimiter.processBuffer(buf, gain: gain)
            }
            return sums
        }
        var g = gain
        var high: Float = 1.0
        var low: Float = -Float.greatestFiniteMagnitude
        sums.withUnsafeMutableBufferPointer { sBuf in
            guard let sBase = sBuf.baseAddress else { return }
            vDSP_vsmul(sBase, 1, &g, sBase, 1, vDSP_Length(bucketCount))
            vDSP_vclip(sBase, 1, &low, &high, sBase, 1, vDSP_Length(bucketCount))
        }
        return sums
    }

    /// How high (0–1) to draw an amplitude, so that quiet speech stays readable.
    public static func displayHeight(forAmplitude amplitude: Float) -> Double {
        guard amplitude > 0.001 else { return 0 }
        return pow(Double(min(1, amplitude)), 0.6)
    }
}

public enum AudioWaveformExtractor {
    /// - Returns: `.empty` if the recording has no audio.
    public static func extract(from assetURL: URL, bucketCount: Int = 240) async throws -> AudioWaveformData {
        let options = UnifiedAudioAnalysisOptions(
            waveformBucketCount: bucketCount,
            includeWaveform: true,
            includeNormalization: false,
            includeSilence: false,
            includeRMSEnvelope: false
        )
        return try await UnifiedAudioAnalyzer.analyze(url: assetURL, options: options).waveform
    }
}
