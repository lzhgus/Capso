import AVFoundation
import Foundation

public struct SilenceDetectionConfig: Sendable, Equatable {
    /// Anything quieter counts as silence, in dBFS.
    public var thresholdDecibels: Double = -40.0
    /// Shorter silences are natural pauses and stay.
    public var minimumSilenceDuration: TimeInterval = 1.0
    /// Kept on each side of a cut that touches sound, so words aren't clipped.
    public var padding: TimeInterval = 0.15
    /// Length of audio each loudness value is measured over.
    public var windowDuration: TimeInterval = 0.025

    public init() {}

    public static let `default` = SilenceDetectionConfig()
}

/// Finds long silences in a recording that can be cut out.
public enum SilenceDetector {
    /// The least a recording may be shortened to.
    public static let minimumRemainingDuration: TimeInterval = 0.2

    private static let minimumCutDuration: TimeInterval = 0.1
    private static let silentDecibels = -160.0

    /// - Parameter windowDecibels: Loudness of consecutive windows of `config.windowDuration`,
    ///   starting at 0.
    /// - Returns: The parts to cut, in order. Empty if cutting them would leave next to nothing.
    public static func detectSilences(
        windowDecibels: [Double],
        totalDuration: TimeInterval,
        config: SilenceDetectionConfig = .default
    ) -> [TrimRegion] {
        guard totalDuration > 0, config.windowDuration > 0 else { return [] }
        let tolerance = 1e-6
        var regions: [TrimRegion] = []
        var firstSilent: Int?

        for index in 0...windowDecibels.count {
            if index < windowDecibels.count, windowDecibels[index] < config.thresholdDecibels {
                firstSilent = firstSilent ?? index
                continue
            }
            guard let first = firstSilent else { continue }
            firstSilent = nil

            var start = Double(first) * config.windowDuration
            var end = min(Double(index) * config.windowDuration, totalDuration)
            guard end - start >= config.minimumSilenceDuration - tolerance else { continue }
            if first > 0 { start += config.padding }
            if end < totalDuration - tolerance { end -= config.padding }
            if end > start + minimumCutDuration {
                regions.append(TrimRegion(startTime: start, endTime: end))
            }
        }

        let remaining = totalDuration - regions.reduce(0) { $0 + $1.duration }
        return remaining < minimumRemainingDuration ? [] : regions
    }

    /// Listens to the recording's audio as mixed by `audioTracks`, so muted tracks don't count.
    /// Tracks missing from `audioTracks` are heard at full volume.
    public static func detectSilences(
        in assetURL: URL,
        audioTracks: [AudioTrackMix] = [],
        config: SilenceDetectionConfig = .default
    ) async throws -> [TrimRegion] {
        let asset = AVURLAsset(url: assetURL)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, config.windowDuration > 0 else { return [] }

        // Parts without any samples, such as after a track that ends early, stay silent.
        let samplesPerWindow = config.windowDuration * PCMReader.sampleRate
        let windowCount = Int((duration / config.windowDuration).rounded(.up))
        var energies = [Double](repeating: 0, count: windowCount)
        var counts = [Int](repeating: 0, count: windowCount)

        let hasAudio = try await PCMReader.readMix(
            of: asset, audioTracks: audioTracks, channels: 1
        ) { firstSample, samples in
            for (offset, sample) in samples.enumerated() {
                let window = Int((Double(firstSample + offset) / samplesPerWindow).rounded(.down))
                guard energies.indices.contains(window) else { continue }
                energies[window] += Double(sample) * Double(sample)
                counts[window] += 1
            }
        }
        guard hasAudio else { return [] }

        let decibels = zip(energies, counts).map { energy, count in
            energy > 0 ? max(silentDecibels, 20 * log10((energy / Double(count)).squareRoot())) : silentDecibels
        }
        return detectSilences(windowDecibels: decibels, totalDuration: duration, config: config)
    }
}
