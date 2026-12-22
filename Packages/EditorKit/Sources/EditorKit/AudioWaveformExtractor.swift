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
        let asset = AVURLAsset(url: assetURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration).seconds
        guard !tracks.isEmpty, bucketCount > 0, duration.isFinite, duration > 0 else { return .empty }

        let channels = 2
        let framesPerBucket = (duration * PCMReader.sampleRate) / Double(bucketCount)
        let bucketsPerFrame = Double(bucketCount) / (duration * PCMReader.sampleRate)
        var trackPeaks: [[Float]] = []
        trackPeaks.reserveCapacity(tracks.count)

        for track in tracks {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: PCMReader.outputSettings(channels: channels))
            let peaks = try await PCMReader.read(
                output, of: asset, initialState: [Float](repeating: 0, count: bucketCount)
            ) { peaks, firstFrame, samples in
                guard let base = samples.baseAddress else { return }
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
                        fStart += 1
                    }
                    var fEnd = min(endFrame, Int((Double(bucket + 1) * framesPerBucket).rounded(.up)))
                    while fEnd > fStart && Int(Double(fEnd - 1) * bucketsPerFrame) > bucket {
                        fEnd -= 1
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
            trackPeaks.append(peaks)
        }
        return AudioWaveformData(bucketCount: bucketCount, duration: duration, trackPeaks: trackPeaks)
    }
}
