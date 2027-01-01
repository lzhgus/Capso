import AVFoundation
import EditorKit
import Foundation
import Testing
@testable import ExportKit

#if compiler(>=6.3)
@Test("A killed writer's original fragmented movie supports editing, seeking and export")
func interruptedMovie() async throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let raw = folder.appendingPathComponent("recording.mov")
    try await #require(processExitsWith: .signal(SIGKILL)) { [raw = raw as URL] in
        _ = try await DualAudioFixture.make(
            durationSeconds: 16, interruptedMovie: raw,
            color: { time in (time / 32, 0, 0) },
            audio: { track, time in Float(0.3 * sin(2 * .pi * (track == 0 ? 440 : 880) * time)) }
        )
    }
    let source = folder.appendingPathComponent("history.mov")
    try fm.copyItem(at: raw, to: source)
    let asset = AVURLAsset(url: source)
    let duration = try await asset.load(.duration).seconds
    let videoTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let videoEnd = try await videoTrack.load(.timeRange).end.seconds
    try #require(duration >= 5 && duration < 17)
    #expect(try await asset.load(.isPlayable))
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    #expect(tracks.count == 2)
    for track in tracks {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        reader.add(output)
        try #require(reader.startReading())
        #expect(output.copyNextSampleBuffer() != nil)
    }

    let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    player.isMuted = true
    for time in [duration - 0.5, 0.5, duration / 2] {
        let target = CMTime(seconds: time, preferredTimescale: 600)
        let finished = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(finished)
        #expect(abs(player.currentTime().seconds - time) < 0.05)
    }
    let generator = AVAssetImageGenerator(asset: asset)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    for time in [videoEnd - 0.5, 0.5, videoEnd / 2] {
        let frame = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
        #expect(abs(frame.actualTime.seconds - time) < 0.05)
    }
    let size = CGSize(width: 160, height: 120)
    let project = RecordingProject(sourceVideoURL: source, showsCursor: false, videoDuration: duration,
                                   videoSize: size, recordingAreaSize: size)
    let exported = try await CompositorExporter.export(
        source: source, project: project, cursorTimeline: nil, zoomInterpolator: nil,
        destination: folder.appendingPathComponent("edited.mp4"), quality: .maximum
    )
    let movie = AVURLAsset(url: exported)
    #expect(try await movie.load(.isPlayable))
    #expect(abs(try await movie.load(.duration).seconds - duration) < 0.2)
    #expect(try await movie.loadTracks(withMediaType: .audio).count == 1)
}
#endif
