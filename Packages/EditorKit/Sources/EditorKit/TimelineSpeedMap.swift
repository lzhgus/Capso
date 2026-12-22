import Foundation

/// The kept parts of a recording, split wherever the playback speed changes.
public struct TimelineSpeedMap: Sendable, Equatable {
    public struct Piece: Sendable, Equatable {
        public let sourceStart: TimeInterval
        public let sourceEnd: TimeInterval
        public let rate: Double
        public let muteAudio: Bool

        public init(sourceStart: TimeInterval, sourceEnd: TimeInterval, rate: Double = 1, muteAudio: Bool = false) {
            self.sourceStart = sourceStart
            self.sourceEnd = sourceEnd
            self.rate = rate
            self.muteAudio = muteAudio
        }

        public var effectiveDuration: TimeInterval { (sourceEnd - sourceStart) / rate }

        public var isUnmodified: Bool { rate == 1 && !muteAudio }
    }

    /// Non-overlapping, in source order. Rates within 0.001 of normal speed are exactly 1.
    public let pieces: [Piece]

    /// Where speed segments overlap, the one that starts last applies.
    public init(keptRanges: [TrimRegion.TimeRange], speedSegments: [RecordingEffectSegment]) {
        let speeds = speedSegments.speedSegments.filter { $0.endTime > $0.startTime }
        let edges = speeds.flatMap { [$0.startTime, $0.endTime] }
        var pieces: [Piece] = []

        for range in keptRanges where range.end > range.start {
            let inner = Set(edges.filter { $0 > range.start && $0 < range.end }).sorted()
            let bounds = [range.start] + inner + [range.end]
            var isContinuation = false

            for (start, end) in zip(bounds, bounds.dropFirst()) {
                var rate = 1.0
                var muteAudio = false
                if case .speed(let speed)? = speeds.last(where: { $0.startTime <= start && $0.endTime >= end })?.payload {
                    rate = abs(speed.clampedRate - 1) < 0.001 ? 1 : speed.clampedRate
                    muteAudio = speed.muteAudio
                }
                if isContinuation, let last = pieces.last, last.rate == rate, last.muteAudio == muteAudio {
                    pieces.removeLast()
                    pieces.append(Piece(sourceStart: last.sourceStart, sourceEnd: end, rate: rate, muteAudio: muteAudio))
                } else {
                    pieces.append(Piece(sourceStart: start, sourceEnd: end, rate: rate, muteAudio: muteAudio))
                }
                isContinuation = true
            }
        }
        self.pieces = pieces
    }

    public var effectiveDuration: TimeInterval {
        pieces.reduce(0) { $0 + $1.effectiveDuration }
    }

    /// Playback time elapsed at `sourceTime`. Holds still inside removed parts.
    public func effectiveTime(forSourceTime sourceTime: TimeInterval) -> TimeInterval {
        var elapsed: TimeInterval = 0
        for piece in pieces {
            guard sourceTime > piece.sourceStart else { break }
            elapsed += (min(sourceTime, piece.sourceEnd) - piece.sourceStart) / piece.rate
        }
        return elapsed
    }

    /// A time exactly between two pieces belongs to the later one, and removed parts
    /// continue at the speed before them.
    public func speed(atSourceTime sourceTime: TimeInterval) -> (rate: Double, muteAudio: Bool) {
        let piece = pieces.last { $0.sourceStart <= sourceTime } ?? pieces.first
        return (piece?.rate ?? 1, piece?.muteAudio ?? false)
    }
}
