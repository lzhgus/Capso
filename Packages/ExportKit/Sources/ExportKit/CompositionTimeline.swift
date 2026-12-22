import AVFoundation
import EditorKit
import Foundation

/// Maps time in an edited composition back to time in the source recording.
public struct CompositionTimeline: Sendable, Equatable {
    public struct Segment: Sendable, Equatable {
        public let compositionStart: TimeInterval
        public let sourceStart: TimeInterval
        /// Length in the composition, after the speed change.
        public let duration: TimeInterval
        public let speed: Double
        public let muteAudio: Bool

        public init(
            compositionStart: TimeInterval,
            sourceStart: TimeInterval,
            duration: TimeInterval,
            speed: Double = 1.0,
            muteAudio: Bool = false
        ) {
            self.compositionStart = compositionStart
            self.sourceStart = sourceStart
            self.duration = duration
            self.speed = speed
            self.muteAudio = muteAudio
        }

        public var sourceDuration: TimeInterval { duration * speed }

        var hasNormalSpeed: Bool { abs(speed - 1.0) < 0.001 }
    }

    /// Non-overlapping segments in playback order.
    public let segments: [Segment]
    public let totalDuration: TimeInterval

    public init(segments: [Segment]) {
        self.segments = segments.sorted { $0.compositionStart < $1.compositionStart }
        self.totalDuration = self.segments.last.map { $0.compositionStart + $0.duration } ?? 0
    }

    public init(keptRanges: [TrimRegion.TimeRange], speedSegments: [RecordingEffectSegment] = []) {
        var cursor: TimeInterval = 0
        var segments: [Segment] = []
        for piece in TimelineSpeedMap(keptRanges: keptRanges, speedSegments: speedSegments).pieces {
            segments.append(Segment(
                compositionStart: cursor,
                sourceStart: piece.sourceStart,
                duration: piece.effectiveDuration,
                speed: piece.rate,
                muteAudio: piece.muteAudio
            ))
            cursor += piece.effectiveDuration
        }
        self.init(segments: segments)
    }

    /// A time exactly on a cut belongs to the segment after the cut, so the first
    /// frame following it samples effects from its own source moment.
    public func sourceTime(forCompositionTime t: TimeInterval) -> TimeInterval {
        guard let segment = segment(at: t) else { return 0 }
        return segment.sourceStart + min(max(0, t - segment.compositionStart), segment.duration) * segment.speed
    }

    /// Source time one frame before `t`, held at the start of `t`'s segment so that
    /// movement is never measured across a cut or a speed change.
    public func previousSourceTime(forCompositionTime t: TimeInterval, frameDuration: TimeInterval) -> TimeInterval {
        guard let segment = segment(at: t) else { return 0 }
        let prevCompTime = max(segment.compositionStart, t - max(0, frameDuration))
        return segment.sourceStart + min(max(0, prevCompTime - segment.compositionStart), segment.duration) * segment.speed
    }

    private func segment(at t: TimeInterval) -> Segment? {
        guard !segments.isEmpty else { return nil }
        if t < segments[0].compositionStart {
            return segments[0]
        }
        // Binary search for the rightmost segment with `compositionStart <= t`.
        var lo = 0
        var hi = segments.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if segments[mid].compositionStart <= t {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return segments[lo]
    }

    /// Whether the timeline plays the whole source untouched (within 10 ms).
    public func isFullUnmodified(sourceDuration: TimeInterval) -> Bool {
        guard segments.count == 1, let segment = segments.first else { return false }
        return abs(segment.sourceStart) < 0.01 && abs(segment.duration - sourceDuration) < 0.01
            && segment.hasNormalSpeed && !segment.muteAudio
    }

    var hasSpeedChanges: Bool {
        segments.contains { !$0.hasNormalSpeed }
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
    /// every audio track that overlaps them, played at the speeds of `speedSegments`. The
    /// returned timeline is derived from the `CMTime`s that were actually inserted, so it
    /// can't drift from the composition.
    static func buildComposition(
        from asset: AVURLAsset,
        keptRanges: [TrimRegion.TimeRange],
        speedSegments: [RecordingEffectSegment] = []
    ) async throws -> BuiltComposition {
        let assetDuration = try await asset.load(.duration)
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.frameExtractionFailed
        }

        var segments: [Segment] = []
        var placements: [(range: CMTimeRange, at: CMTime, rate: Double, muteAudio: Bool)] = []
        var cursor = CMTime.zero
        for piece in TimelineSpeedMap(keptRanges: keptRanges, speedSegments: speedSegments).pieces {
            let start = CMTime(seconds: piece.sourceStart, preferredTimescale: 600)
            let end = CMTimeMinimum(CMTime(seconds: piece.sourceEnd, preferredTimescale: 600), assetDuration)
            guard end > start else { continue }
            let range = CMTimeRange(start: start, end: end)
            let duration = scaled(range.duration, rate: piece.rate)
            placements.append((range, cursor, piece.rate, piece.muteAudio))
            segments.append(Segment(
                compositionStart: cursor.seconds,
                sourceStart: start.seconds,
                duration: duration.seconds,
                speed: piece.rate == 1 ? 1 : range.duration.seconds / duration.seconds,
                muteAudio: piece.muteAudio
            ))
            cursor = cursor + duration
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
            for (range, at, rate, muteAudio) in placements {
                if muteAudio, audioIndex != nil { continue }
                let part = range.intersection(available)
                guard part.duration > .zero else { continue }
                let start = at + scaled(part.start - range.start, rate: rate)
                let end = at + scaled(part.end - range.start, rate: rate)
                try track.insertTimeRange(part, of: sourceTrack, at: start)
                if rate != 1, end > start {
                    track.scaleTimeRange(CMTimeRange(start: start, duration: part.duration), toDuration: end - start)
                }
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

    /// Finer than the 600 units per second of cuts, so that short pieces keep their length.
    private static func scaled(_ duration: CMTime, rate: Double) -> CMTime {
        rate == 1 ? duration : CMTime(seconds: duration.seconds / rate, preferredTimescale: 90_000)
    }
}
