import AVFoundation
import Foundation
import Testing

/// A `.mov` whose audio tracks play 440 Hz at `amplitude` during the given ranges. Deleted with the instance.
final class ToneMovie: Sendable {
    let url: URL
    private let directory: URL

    init(tracks: [[ClosedRange<Double>]], duration: Double, amplitude: Float = 0.3, channels: AVAudioChannelCount = 1) async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("tone-\(UUID().uuidString)")
        url = directory.appendingPathComponent("tone.mov")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let composition = AVMutableComposition()
        for (index, tones) in tracks.enumerated() {
            let wav = directory.appendingPathComponent("\(index).wav")
            try Self.writeTones(tones, duration: duration, amplitude: amplitude, channels: channels, to: wav)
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

    deinit { try? FileManager.default.removeItem(at: directory) }

    private static func writeTones(
        _ tones: [ClosedRange<Double>], duration: Double, amplitude: Float, channels: AVAudioChannelCount, to url: URL
    ) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels))
        let frames = AVAudioFrameCount(duration * 48_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try #require(buffer.floatChannelData)
        for index in 0..<Int(frames) {
            let time = Double(index) / 48_000
            let value = tones.contains { $0.contains(time) } ? amplitude * Float(sin(2 * .pi * 440 * time)) : 0
            for channel in 0..<Int(channels) { samples[channel][index] = value }
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }
}
