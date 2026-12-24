import AVFoundation
import CapsoTestSupport
import Foundation
import SharedKit
import Testing

@testable import ExportKit

/// Regression coverage for https://github.com/lzhgus/Capso/issues/55
///
/// When both system audio and microphone are captured, Capso writes two
/// separate AAC tracks into the raw `.mov`. Most consumer tools (Slack,
/// Linear, macOS Services re-encode) only read the first audio track, so
/// the exported `.mp4` must merge them into a single mixed track.
@Suite(.serialized)
struct MP4ExporterAudioMergeTests {
    @Test(.timeLimit(.minutes(1)))
    func exportMergesDualAudioTracksIntoOne() async throws {
        try await withTemporaryDirectory(prefix: "issue55-dual") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 1.0,
                audioConfig: .dualTrack()
            )
            let dest = dir.url(named: "out.mp4")

            let exported = try await VideoExporter.export(
                source: source,
                options: ExportOptions(format: .mp4, quality: .maximum, destination: dest)
            )

            let info = try await videoTrackInfo(url: exported)
            #expect(info.audioTrackCount == 1, "Exported file must contain a single audio track")
            #expect(info.videoTrackCount == 1, "Exported file must contain a single video track")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func exportPreservesSingleAudioTrack() async throws {
        try await withTemporaryDirectory(prefix: "issue55-single") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                duration: 1.0,
                audioConfig: .stereo()
            )
            let dest = dir.url(named: "out.mp4")

            let exported = try await VideoExporter.export(
                source: source,
                options: ExportOptions(format: .mp4, quality: .maximum, destination: dest)
            )

            let info = try await videoTrackInfo(url: exported)
            #expect(info.audioTrackCount == 1)
        }
    }
}
