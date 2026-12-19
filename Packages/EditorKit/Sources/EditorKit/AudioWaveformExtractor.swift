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
        var sums = [Float](repeating: 0, count: bucketCount)
        for (index, peaks) in trackPeaks.enumerated() {
            let volume = audioTracks.first { $0.id == index }?.effectiveVolume ?? 1
            guard volume > 0 else { continue }
            for (bucket, peak) in peaks.enumerated() { sums[bucket] += peak * volume }
        }
        return sums.map { sum in
            applyLimiter ? AudioGainLimiter.processSample(sum, gain: gain) : min(1, sum * gain)
        }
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
        let asset = AVURLAsset(url: assetURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration).seconds
        guard !tracks.isEmpty, bucketCount > 0, duration.isFinite, duration > 0 else { return .empty }

        let channels = 2
        let bucketsPerFrame = Double(bucketCount) / (duration * PCMReader.sampleRate)
        var trackPeaks: [[Float]] = []
        for track in tracks {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: PCMReader.outputSettings(channels: channels))
            let peaks = try await PCMReader.read(
                output, of: asset, initialState: [Float](repeating: 0, count: bucketCount)
            ) { peaks, firstFrame, samples in
                for (offset, sample) in samples.enumerated() where sample.isFinite {
                    let position = firstFrame + offset / channels
                    guard position >= 0 else { continue }
                    let bucket = Int(Double(position) * bucketsPerFrame)
                    guard bucket < bucketCount else { break }
                    peaks[bucket] = max(peaks[bucket], min(1, abs(sample)))
                }
            }
            trackPeaks.append(peaks)
        }
        return AudioWaveformData(bucketCount: bucketCount, duration: duration, trackPeaks: trackPeaks)
    }
}
