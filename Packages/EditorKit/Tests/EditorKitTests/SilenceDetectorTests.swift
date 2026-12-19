import AVFoundation
import Foundation
import Testing
@testable import EditorKit

@Suite("SilenceDetector")
struct SilenceDetectorTests {

    // MARK: - Finding silences

    /// Loudness of 25 ms windows, loud except during `silences`.
    private func windows(_ duration: Double, silences: [ClosedRange<Double>], level: Double = -60) -> [Double] {
        (0..<Int((duration / 0.025).rounded(.up))).map { index in
            let middle = (Double(index) + 0.5) * 0.025
            return silences.contains { $0.contains(middle) } ? level : -20
        }
    }

    private func expectRegions(
        _ regions: [TrimRegion], _ expected: [(Double, Double)], tolerance: Double = 1e-6,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(regions.count == expected.count, sourceLocation: sourceLocation)
        for (region, range) in zip(regions, expected) {
            #expect(abs(region.startTime - range.0) <= tolerance, "\(region)", sourceLocation: sourceLocation)
            #expect(abs(region.endTime - range.1) <= tolerance, "\(region)", sourceLocation: sourceLocation)
        }
    }

    @Test("Every long silence is cut, keeping padding next to sound")
    func severalSilences() {
        let regions = SilenceDetector.detectSilences(
            windowDecibels: windows(10, silences: [2...4, 5...5.5, 6...7]), totalDuration: 10
        )
        expectRegions(regions, [(2.15, 3.85), (6.15, 6.85)])
    }

    @Test("Silence at either end is cut up to the edge of the recording")
    func silenceAtTheEdges() {
        let regions = SilenceDetector.detectSilences(
            windowDecibels: windows(10, silences: [0...2, 8...10]), totalDuration: 10
        )
        expectRegions(regions, [(0, 1.85), (8.15, 10)])
    }

    @Test("The last window may reach past the end")
    func partialLastWindow() {
        let regions = SilenceDetector.detectSilences(
            windowDecibels: windows(5.01, silences: [3...6]), totalDuration: 5.01
        )
        expectRegions(regions, [(3.15, 5.01)])
    }

    @Test("Silence counts from the minimum duration on")
    func minimumDuration() {
        #expect(SilenceDetector.detectSilences(
            windowDecibels: windows(5, silences: [1...1.975]), totalDuration: 5
        ).isEmpty)
        #expect(SilenceDetector.detectSilences(
            windowDecibels: windows(5, silences: [1...2]), totalDuration: 5
        ).count == 1)
    }

    @Test("Only levels below the threshold are silent")
    func threshold() {
        let atThreshold = windows(5, silences: [1...3], level: -40)
        #expect(SilenceDetector.detectSilences(windowDecibels: atThreshold, totalDuration: 5).isEmpty)
        var config = SilenceDetectionConfig()
        config.thresholdDecibels = -39
        #expect(SilenceDetector.detectSilences(windowDecibels: atThreshold, totalDuration: 5, config: config).count == 1)
    }

    @Test("Padding that leaves almost nothing to cut cancels the cut")
    func paddingUsesUpTheSilence() {
        var config = SilenceDetectionConfig()
        config.minimumSilenceDuration = 0.3
        let levels = windows(5, silences: [1...1.375])
        #expect(SilenceDetector.detectSilences(windowDecibels: levels, totalDuration: 5, config: config).isEmpty)
    }

    @Test("A recording is never cut away entirely", arguments: [0, 0.1])
    func silentThroughout(soundDuration: Double) {
        let levels = windows(5, silences: [soundDuration...5])
        var config = SilenceDetectionConfig()
        config.padding = 0
        #expect(SilenceDetector.detectSilences(windowDecibels: levels, totalDuration: 5, config: config).isEmpty)
    }

    @Test("Nothing to analyse")
    func emptyInput() {
        #expect(SilenceDetector.detectSilences(windowDecibels: [], totalDuration: 5).isEmpty)
        #expect(SilenceDetector.detectSilences(windowDecibels: [-160], totalDuration: 0).isEmpty)
    }

    // MARK: - Reading audio

    @Test("Silence between two tones is found in a movie")
    func silenceInMovie() async throws {
        let movie = try await ToneMovie(tracks: [[0...2, 4...6]], duration: 6)
        let regions = try await SilenceDetector.detectSilences(in: movie.url)
        expectRegions(regions, [(2.15, 3.85)], tolerance: 0.05)
    }

    @Test("Muted tracks are ignored, and others can fill the silence")
    func tracksAreMixed() async throws {
        let movie = try await ToneMovie(tracks: [[0...2, 4...6], [0...6]], duration: 6)
        func detect(_ first: (volume: Double, muted: Bool), _ second: (volume: Double, muted: Bool)) async throws -> [TrimRegion] {
            try await SilenceDetector.detectSilences(in: movie.url, audioTracks: [
                AudioTrackMix(id: 0, label: "A", volume: first.volume, isMuted: first.muted),
                AudioTrackMix(id: 1, label: "B", volume: second.volume, isMuted: second.muted),
            ])
        }
        #expect(try await detect((1, false), (1, false)).isEmpty)
        expectRegions(try await detect((1, false), (1, true)), [(2.15, 3.85)], tolerance: 0.05)
        expectRegions(try await detect((1, false), (0, false)), [(2.15, 3.85)], tolerance: 0.05)
        #expect(try await detect((1, true), (0, false)).isEmpty)
    }

    @Test("A movie without any sound is left alone")
    func silentMovie() async throws {
        let movie = try await ToneMovie(tracks: [[]], duration: 3)
        #expect(try await SilenceDetector.detectSilences(in: movie.url).isEmpty)
    }

    @Test("An unreadable file throws")
    func unreadableFile() async {
        await #expect(throws: (any Error).self) {
            try await SilenceDetector.detectSilences(in: URL(fileURLWithPath: "/nonexistent.mov"))
        }
    }
}

/// A `.mov` whose audio tracks play 440 Hz during the given ranges. Deleted with the instance.
private final class ToneMovie: Sendable {
    let url: URL
    private let directory: URL

    init(tracks: [[ClosedRange<Double>]], duration: Double) async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("tone-\(UUID().uuidString)")
        url = directory.appendingPathComponent("tone.mov")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let composition = AVMutableComposition()
        for (index, tones) in tracks.enumerated() {
            let wav = directory.appendingPathComponent("\(index).wav")
            try Self.writeTones(tones, duration: duration, to: wav)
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

    private static func writeTones(_ tones: [ClosedRange<Double>], duration: Double, to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let frames = AVAudioFrameCount(duration * 48_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try #require(buffer.floatChannelData)[0]
        for index in 0..<Int(frames) {
            let time = Double(index) / 48_000
            samples[index] = tones.contains { $0.contains(time) } ? Float(0.3 * sin(2 * .pi * 440 * time)) : 0
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }
}
