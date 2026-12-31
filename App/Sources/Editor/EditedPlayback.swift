import AVFoundation
import EditorKit
import ExportKit

/// A preview item is inseparable from its actual inserted times. Speed remains
/// a player property, so changing speed never invalidates this edit list.
final class EditedPlayback: AVPlayerItem, @unchecked Sendable {
    typealias Range = TrimRegion.TimeRange

    let kept: [Range]
    let timeline: CompositionTimeline
    let audio: [(track: AVMutableCompositionTrack, sourceIndex: Int)]
    let seams: [Range]

    init(source: CompositionTimeline.SourceTracks, kept: [Range]) throws {
        let built = try CompositionTimeline.buildComposition(from: source, keptRanges: kept)
        self.kept = kept
        timeline = built.timeline
        audio = built.audioTracks
        seams = built.timeline.segments.dropFirst().map { Range(start: $0.compositionStart, end: $0.compositionStart) }
        super.init(asset: built.composition, automaticallyLoadedAssetKeys: nil)
        audioTimePitchAlgorithm = .spectral
    }

    /// AVAudioMix ramps are approximate. Keep them disjoint even when
    /// consecutive cuts leave less than ten milliseconds of audio.
    func fadeSeams(on parameters: AVMutableAudioMixInputParameters, volume: Float) {
        let segments = timeline.segments
        for (before, after) in zip(segments, segments.dropFirst()) {
            let join = CMTime(seconds: after.compositionStart, preferredTimescale: 60_000)
            func fade(_ duration: Double) -> CMTime {
                CMTime(value: CMTimeValue(min(300, duration * 30_000)), timescale: 60_000)
            }
            let down = fade(before.duration), up = fade(after.duration)
            if down > .zero {
                parameters.setVolumeRamp(fromStartVolume: volume, toEndVolume: 0,
                                         timeRange: CMTimeRange(start: join - down, duration: down))
            }
            if up > .zero {
                parameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: volume,
                                         timeRange: CMTimeRange(start: join, duration: up))
            }
        }
    }

    func itemTime(for source: Double) -> Double {
        guard let segment = timeline.segments.last(where: { $0.sourceStart <= source }) else { return 0 }
        return segment.compositionStart + min(segment.duration, source - segment.sourceStart)
    }

    /// The camera can end in a removed interval, or even before the first
    /// retained frame. In the latter case the source player holds its last frame.
    func cameraTime(for source: Double) -> Double {
        min(itemTime(for: source), max(0, timeline.totalDuration - 1.0 / 600))
    }

    /// Edits strictly behind the playhead can wait until a pause or backward seek.
    static func sameRemainder(_ lhs: [Range], _ rhs: [Range], from time: Double) -> Bool {
        func remaining(_ ranges: [Range]) -> [Range] {
            ranges.compactMap { $0.end > time ? Range(start: max(time, $0.start), end: $0.end) : nil }
        }
        return remaining(lhs) == remaining(rhs)
    }
}

/// A reused item can publish its previous frame before its new seek finishes.
/// Keep the last rendered frame visible until the replacement is positioned.
final class PreviewPlayer: AVPlayer, @unchecked Sendable {
    @MainActor private var pendingSwap: UUID?
    @MainActor var isSwitchingItem: Bool { pendingSwap != nil }

    @MainActor func show(_ item: AVPlayerItem) {
        guard item !== currentItem else { return }
        pendingSwap = UUID()
        MetalPreviewView.replaceItem(on: self, with: item)
    }

    @MainActor func position(at time: CMTime, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard isSwitchingItem || completion != nil else {
            seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            return
        }
        let swap = pendingSwap
        seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                if finished, self?.pendingSwap == swap { self?.pendingSwap = nil }
                completion?(finished)
            }
        }
    }
}
