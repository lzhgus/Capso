import AVFoundation
import EditorKit
import Foundation

/// Maps time in an edited composition back to time in the source recording.
public struct CompositionTimeline: Sendable, Equatable {
    public struct Segment: Sendable, Equatable {
        public let compositionStart: TimeInterval
        public let sourceStart: TimeInterval
        public let duration: TimeInterval

        public init(compositionStart: TimeInterval, sourceStart: TimeInterval, duration: TimeInterval) {
            self.compositionStart = compositionStart
            self.sourceStart = sourceStart
            self.duration = duration
        }
    }

    /// Non-overlapping segments in playback order.
    public let segments: [Segment]
    public let totalDuration: TimeInterval

    public init(segments: [Segment]) {
        self.segments = segments.sorted { $0.compositionStart < $1.compositionStart }
        self.totalDuration = self.segments.last.map { $0.compositionStart + $0.duration } ?? 0
    }

    public init(keptRanges: [TrimRegion.TimeRange]) {
        var cursor: TimeInterval = 0
        var segments: [Segment] = []
        for range in keptRanges where range.duration > 0 {
            segments.append(Segment(compositionStart: cursor, sourceStart: range.start, duration: range.duration))
            cursor += range.duration
        }
        self.init(segments: segments)
    }

    /// A time exactly on a cut belongs to the segment after the cut, so the first
    /// frame following it samples effects from its own source moment.
    public func sourceTime(forCompositionTime t: TimeInterval) -> TimeInterval {
        guard let segment = segment(at: t) else { return 0 }
        return segment.sourceStart + min(max(0, t - segment.compositionStart), segment.duration)
    }

    /// Source time one frame before `t`, held at the start of `t`'s segment so that
    /// movement is never measured across a cut.
    public func previousSourceTime(forCompositionTime t: TimeInterval, frameDuration: TimeInterval) -> TimeInterval {
        guard let segment = segment(at: t) else { return 0 }
        return sourceTime(forCompositionTime: max(segment.compositionStart, t - max(0, frameDuration)))
    }

    private func segment(at t: TimeInterval) -> Segment? {
        segments.last { $0.compositionStart <= t } ?? segments.first
    }

    /// Whether the timeline plays the whole source untouched (within 10 ms).
    public func isFullUnmodified(sourceDuration: TimeInterval) -> Bool {
        guard segments.count == 1, let segment = segments.first else { return false }
        return abs(segment.sourceStart) < 0.01 && abs(segment.duration - sourceDuration) < 0.01
    }
}

// MARK: - Composition building

extension CompositionTimeline {
    struct BuiltComposition {
        let composition: AVMutableComposition
        /// `sourceIndex` is the track's position among the source's audio tracks.
        let audioTracks: [(track: AVMutableCompositionTrack, sourceIndex: Int)]
        let timeline: CompositionTimeline
        let duration: CMTime
    }

    /// Builds a composition holding only `keptRanges` of the first video track and
    /// every audio track that overlaps them. The returned timeline is derived from the
    /// `CMTime`s that were actually inserted, so it can't drift from the composition.
    static func buildComposition(
        from asset: AVURLAsset,
        keptRanges: [TrimRegion.TimeRange]
    ) async throws -> BuiltComposition {
        let assetDuration = try await asset.load(.duration)
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.frameExtractionFailed
        }

        var segments: [Segment] = []
        var placements: [(range: CMTimeRange, at: CMTime)] = []
        var cursor = CMTime.zero
        for kept in keptRanges {
            let start = CMTime(seconds: kept.start, preferredTimescale: 600)
            let end = CMTimeMinimum(CMTime(seconds: kept.end, preferredTimescale: 600), assetDuration)
            guard end > start else { continue }
            let range = CMTimeRange(start: start, end: end)
            placements.append((range, cursor))
            segments.append(Segment(
                compositionStart: cursor.seconds,
                sourceStart: start.seconds,
                duration: range.duration.seconds
            ))
            cursor = cursor + range.duration
        }
        guard !placements.isEmpty else {
            throw ExportError.exportSessionFailed("The trims remove the entire recording")
        }

        let composition = AVMutableComposition()
        var audioTracks: [(track: AVMutableCompositionTrack, sourceIndex: Int)] = []
        let sourceAudio = try await asset.loadTracks(withMediaType: .audio)
        for (sourceTrack, audioIndex) in [(sourceVideo, nil)] + sourceAudio.enumerated().map({ ($1, $0 as Int?) }) {
            guard let track = composition.addMutableTrack(
                withMediaType: sourceTrack.mediaType,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                throw ExportError.exportSessionFailed("Could not add a track to the edited timeline")
            }
            if sourceTrack.mediaType == .video {
                track.preferredTransform = try await sourceTrack.load(.preferredTransform)
            }
            // Tracks may start later or end earlier than the asset; keep each one in
            // sync by only inserting the part that exists, at its own offset.
            let available = try await sourceTrack.load(.timeRange)
            var isEmpty = true
            for (range, at) in placements {
                let part = range.intersection(available)
                guard part.duration > .zero else { continue }
                try track.insertTimeRange(part, of: sourceTrack, at: at + (part.start - range.start))
                isEmpty = false
            }
            guard let audioIndex else { continue }
            if isEmpty {
                composition.removeTrack(track)
            } else {
                audioTracks.append((track, audioIndex))
            }
        }

        return BuiltComposition(
            composition: composition,
            audioTracks: audioTracks,
            timeline: CompositionTimeline(segments: segments),
            duration: cursor
        )
    }
}
