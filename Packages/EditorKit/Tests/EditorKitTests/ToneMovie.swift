import AVFoundation
import CapsoTestSupport
import Foundation
import Testing

/// A `.mov` whose audio tracks play 440 Hz at `amplitude` during the given ranges. Deleted with the instance.
final class ToneMovie: Sendable {
    let url: URL
    private let directory: TemporaryTestDirectory

    init(tracks: [[ClosedRange<Double>]], duration: Double, amplitude: Float = 0.3, channels: AVAudioChannelCount = 1) async throws {
        directory = try TemporaryTestDirectory(prefix: "tone")
        url = directory.url(named: "tone.mov")

        let composition = AVMutableComposition()
        for (index, tones) in tracks.enumerated() {
            let wav = directory.url(named: "\(index).wav")
            try makeWAVFile(
                url: wav,
                sampleRate: 48_000,
                channels: channels,
                segments: Self.segments(for: tones, duration: duration, amplitude: amplitude)
            )
            let asset = AVURLAsset(url: wav)
            let source = try #require(try await asset.loadTracks(withMediaType: .audio).first)
            let track = try #require(composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
            ))
            try track.insertTimeRange(try await source.load(.timeRange), of: source, at: .zero)
        }
        let session = try #require(AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetPassthrough
        ))
        try await session.export(to: url, as: .mov)
    }

    private static func segments(
        for tones: [ClosedRange<Double>],
        duration: Double,
        amplitude: Float
    ) -> [AudioToneSegment] {
        let clamped = tones
            .compactMap { range -> ClosedRange<Double>? in
                let lo = max(0, range.lowerBound)
                let hi = min(duration, range.upperBound)
                return hi > lo ? (lo...hi) : nil
            }
            .sorted { $0.lowerBound < $1.lowerBound }

        var merged: [ClosedRange<Double>] = []
        for range in clamped {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }

        var result: [AudioToneSegment] = []
        var cursor = 0.0
        for range in merged {
            if range.lowerBound > cursor {
                result.append(.silence(duration: range.lowerBound - cursor))
            }
            result.append(.tone(duration: range.upperBound - range.lowerBound, frequency: 440, amplitude: amplitude))
            cursor = range.upperBound
        }
        if cursor < duration {
            result.append(.silence(duration: duration - cursor))
        }
        return result.isEmpty ? [.silence(duration: duration)] : result
    }
}
