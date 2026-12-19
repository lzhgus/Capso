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
    private static let sampleRate = 16_000.0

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
        let audible = try await asset.loadTracks(withMediaType: .audio).enumerated()
            .map { index, track in
                (track: track, volume: audioTracks.first { $0.id == index }?.effectiveVolume ?? 1)
            }
            .filter { $0.volume > 0 }
        let duration = try await asset.load(.duration).seconds
        guard !audible.isEmpty, duration.isFinite, duration > 0, config.windowDuration > 0 else { return [] }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: audible.map(\.track), audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        output.alwaysCopiesSampleData = false
        let mix = AVMutableAudioMix()
        mix.inputParameters = audible.map { track, volume in
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.setVolume(volume, at: .zero)
            return parameters
        }
        output.audioMix = mix
        guard reader.canAdd(output) else { throw CocoaError(.fileReadUnsupportedScheme) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        defer { reader.cancelReading() }

        // Parts without any samples, such as after a track that ends early, stay silent.
        let samplesPerWindow = config.windowDuration * sampleRate
        let windowCount = Int((duration / config.windowDuration).rounded(.up))
        var energies = [Double](repeating: 0, count: windowCount)
        var counts = [Int](repeating: 0, count: windowCount)

        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let data = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let byteCount = CMBlockBufferGetDataLength(data)
            var samples = [Float](repeating: 0, count: byteCount / MemoryLayout<Float>.size)
            let status = samples.withUnsafeMutableBytes { bytes in
                bytes.baseAddress.map {
                    CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes.count, destination: $0)
                } ?? kCMBlockBufferNoErr
            }
            guard status == kCMBlockBufferNoErr else { throw CocoaError(.fileReadCorruptFile) }

            let firstSample = (CMSampleBufferGetPresentationTimeStamp(buffer).seconds * sampleRate).rounded()
            guard firstSample.isFinite else { continue }
            for (offset, sample) in samples.enumerated() {
                let window = Int(((firstSample + Double(offset)) / samplesPerWindow).rounded(.down))
                guard energies.indices.contains(window) else { continue }
                energies[window] += Double(sample) * Double(sample)
                counts[window] += 1
            }
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }

        let decibels = zip(energies, counts).map { energy, count in
            energy > 0 ? max(silentDecibels, 20 * log10((energy / Double(count)).squareRoot())) : silentDecibels
        }
        return detectSilences(windowDecibels: decibels, totalDuration: duration, config: config)
    }
}
