import AVFoundation
import EditorKit
import Foundation
import Testing

@testable import ExportKit

@Suite("CompositionTimeline")
struct CompositionTimelineTests {
    private func timeline(duration: Double = 10, cuts: [(Double, Double)]) -> CompositionTimeline {
        CompositionTimeline(keptRanges: TrimRegion.keptRanges(
            duration: duration,
            removing: cuts.map { TrimRegion(startTime: $0.0, endTime: $0.1) }
        ))
    }

    @Test("Head trim shifts source time")
    func headTrim() {
        let t = timeline(cuts: [(0, 2)])
        #expect(t.totalDuration == 8)
        #expect(t.sourceTime(forCompositionTime: 0) == 2)
        #expect(t.sourceTime(forCompositionTime: 3) == 5)
        #expect(t.sourceTime(forCompositionTime: 8) == 10)
    }

    @Test("Tail trim keeps source time")
    func tailTrim() {
        let t = timeline(cuts: [(7, 10)])
        #expect(t.totalDuration == 7)
        #expect(t.sourceTime(forCompositionTime: 3) == 3)
        #expect(t.sourceTime(forCompositionTime: 7) == 7)
    }

    @Test("A cut boundary belongs to the segment after the cut")
    func middleCutBoundary() {
        let t = timeline(cuts: [(4, 6)])
        #expect(t.totalDuration == 8)
        #expect(t.sourceTime(forCompositionTime: 4 - 1e-6) < 4)
        #expect(t.sourceTime(forCompositionTime: 4) == 6)
        #expect(t.sourceTime(forCompositionTime: 5) == 7)
    }

    @Test("Several cuts accumulate")
    func multipleCuts() {
        let t = timeline(cuts: [(6, 7), (1, 2), (3, 5)])
        #expect(t.segments.map(\.sourceStart) == [0, 2, 5, 7])
        #expect(t.segments.map(\.compositionStart) == [0, 1, 2, 3])
        #expect(t.totalDuration == 6)
        #expect(t.sourceTime(forCompositionTime: 1) == 2)
        #expect(t.sourceTime(forCompositionTime: 2) == 5)
        #expect(t.sourceTime(forCompositionTime: 3.5) == 7.5)
    }

    @Test("Overlapping cuts are removed once")
    func overlappingCuts() {
        let t = timeline(cuts: [(2, 5), (4, 6)])
        #expect(t.segments.count == 2)
        #expect(t.totalDuration == 6)
        #expect(t.sourceTime(forCompositionTime: 2) == 6)
    }

    @Test("Out-of-range times clamp, and an empty timeline returns zero")
    func clamping() {
        let t = timeline(cuts: [(0, 1), (9, 10)])
        #expect(t.sourceTime(forCompositionTime: -5) == 1)
        #expect(t.sourceTime(forCompositionTime: 100) == 9)

        let empty = CompositionTimeline(keptRanges: [])
        #expect(empty.totalDuration == 0)
        #expect(empty.sourceTime(forCompositionTime: 1) == 0)
        #expect(!empty.isFullUnmodified(sourceDuration: 10))
    }

    @Test("The previous frame's source time never reaches across a cut")
    func previousSourceTime() {
        let t = timeline(cuts: [(0, 1), (4, 6)])
        let frame = 0.25
        func previous(_ time: Double) -> Double {
            t.previousSourceTime(forCompositionTime: time, frameDuration: frame)
        }
        #expect(previous(2) == 2.75)
        #expect(previous(0) == 1)
        // The cut sits at 3 s: its first frame has no predecessor, the next one does.
        #expect(previous(3) == 6)
        #expect(previous(3.125) == 6)
        #expect(previous(3.5) == 6.25)
        #expect(t.previousSourceTime(forCompositionTime: 2, frameDuration: -1) == 3)
        #expect(CompositionTimeline(keptRanges: []).previousSourceTime(forCompositionTime: 1, frameDuration: frame) == 0)
    }

    @Test("isFullUnmodified only accepts an untouched source")
    func fullUnmodified() {
        #expect(timeline(cuts: []).isFullUnmodified(sourceDuration: 10))
        #expect(!timeline(cuts: [(0, 1)]).isFullUnmodified(sourceDuration: 10))
        #expect(!timeline(cuts: [(9, 10)]).isFullUnmodified(sourceDuration: 10))
        #expect(!timeline(cuts: [(4, 5)]).isFullUnmodified(sourceDuration: 10))
    }

    @Test("Built composition matches its timeline, and an overlong range is clamped")
    func buildComposition() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 1)
        defer { try? FileManager.default.removeItem(at: source) }

        let built = try await CompositionTimeline.buildComposition(
            from: AVURLAsset(url: source),
            keptRanges: [.init(start: 0, end: 0.3), .init(start: 0.6, end: 1.5)]
        )
        #expect(abs(built.timeline.totalDuration - 0.7) < 0.005)
        #expect(built.duration.seconds == built.timeline.totalDuration)
        #expect(built.composition.tracks(withMediaType: .audio).count == 2)
        #expect(abs(built.composition.duration.seconds - built.timeline.totalDuration) < 0.005)
    }

    @Test("Preloaded preview and export tracks produce identical placements")
    func preloadedTracks() async throws {
        let url = try await DualAudioFixture.make(durationSeconds: 3, audioRange: 0.5...2.5)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let source = try await CompositionTimeline.SourceTracks(asset: asset)
        let ranges: [TrimRegion.TimeRange] = [.init(start: 0.013, end: 1.234), .init(start: 1.9, end: 4)]
        let preview = try CompositionTimeline.buildComposition(from: source, keptRanges: ranges)
        let exported = try await CompositionTimeline.buildComposition(from: asset, keptRanges: ranges)
        #expect(preview.timeline == exported.timeline)
        #expect(preview.duration == exported.duration)
        #expect(preview.audioTracks.map(\.sourceIndex) == exported.audioTracks.map(\.sourceIndex))
        for (lhs, rhs) in zip(preview.audioTracks, exported.audioTracks) {
            #expect(lhs.track.segments.map { $0.timeMapping.target } == rhs.track.segments.map { $0.timeMapping.target })
        }
    }

    @Test("Audio that covers only part of the recording stays in sync across cuts")
    func partialAudioStaysInSync() async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 3, audioRange: 0.5...2.5)
        defer { try? FileManager.default.removeItem(at: source) }

        let built = try await CompositionTimeline.buildComposition(
            from: AVURLAsset(url: source),
            keptRanges: [.init(start: 0, end: 1), .init(start: 2, end: 3)]
        )
        let track = try #require(built.composition.tracks(withMediaType: .audio).first)
        for segment in track.segments where !segment.isEmpty {
            let mapping = segment.timeMapping
            let mapped = built.timeline.sourceTime(forCompositionTime: mapping.target.start.seconds)
            #expect(abs(mapped - mapping.source.start.seconds) < 0.005)
        }
        #expect(track.segments.filter { !$0.isEmpty }.count == 2)
    }
}
