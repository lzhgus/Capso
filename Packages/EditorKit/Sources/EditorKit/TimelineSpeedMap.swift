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

    /// Prefix sums of `Piece.effectiveDuration`: `cumulativeEffectiveTimes[i]` is the total
    /// effective duration of `pieces[0..<i]`, enabling `O(log N)` `effectiveTime(forSourceTime:)`
    /// and `O(1)` `effectiveDuration`.
    private let cumulativeEffectiveTimes: [TimeInterval]

    public static func == (lhs: TimelineSpeedMap, rhs: TimelineSpeedMap) -> Bool {
        lhs.pieces == rhs.pieces
    }

    /// Where speed segments overlap, the one that starts last applies.
    public init(keptRanges: [TrimRegion.TimeRange], speedSegments: [RecordingEffectSegment]) {
        struct NormalizedSpeed {
            let start: TimeInterval
            let end: TimeInterval
            let rate: Double
            let muteAudio: Bool
        }

        // Extract and sort speed segments ascending by (startTime, endTime).
        var speeds: [NormalizedSpeed] = []
        speeds.reserveCapacity(speedSegments.count)
        for segment in speedSegments {
            guard segment.endTime > segment.startTime,
                  case .speed(let speed) = segment.payload else { continue }
            let clamped = speed.clampedRate
            let rate = abs(clamped - 1) < 0.001 ? 1 : clamped
            speeds.append(NormalizedSpeed(
                start: segment.startTime,
                end: segment.endTime,
                rate: rate,
                muteAudio: speed.muteAudio
            ))
        }
        speeds.sort { ($0.start, $0.end) < ($1.start, $1.end) }

        var pieces: [Piece] = []
        pieces.reserveCapacity(keptRanges.count + speeds.count * 2)

        if speeds.isEmpty {
            for range in keptRanges where range.end > range.start {
                pieces.append(Piece(sourceStart: range.start, sourceEnd: range.end, rate: 1, muteAudio: false))
            }
        } else {
            // Check whether keptRanges are non-decreasing so we can sweep speeds in O(K + S).
            var rangesAreSorted = true
            if keptRanges.count > 1 {
                for i in 1..<keptRanges.count where keptRanges[i].start < keptRanges[i - 1].start {
                    rangesAreSorted = false
                    break
                }
            }

            var nextSpeedIndex = 0
            var activeForRanges: [Int] = [] // indices into `speeds` (ascending -> later index wins)
            var bounds: [TimeInterval] = []
            var activeInRange: [Int] = []

            for range in keptRanges where range.end > range.start {
                let rStart = range.start
                let rEnd = range.end

                // Gather indices of speeds overlapping [rStart, rEnd] in ascending order.
                var overlappingSpeedIndices: [Int]
                if rangesAreSorted {
                    // Drop speeds that ended at or before rStart.
                    var writeIdx = 0
                    for readIdx in 0..<activeForRanges.count {
                        let sIdx = activeForRanges[readIdx]
                        if speeds[sIdx].end > rStart {
                            activeForRanges[writeIdx] = sIdx
                            writeIdx += 1
                        }
                    }
                    if writeIdx < activeForRanges.count {
                        activeForRanges.removeSubrange(writeIdx..<activeForRanges.count)
                    }
                    while nextSpeedIndex < speeds.count && speeds[nextSpeedIndex].start < rEnd {
                        if speeds[nextSpeedIndex].end > rStart {
                            activeForRanges.append(nextSpeedIndex)
                        }
                        nextSpeedIndex += 1
                    }
                    overlappingSpeedIndices = activeForRanges
                } else {
                    overlappingSpeedIndices = []
                    for sIdx in speeds.indices {
                        if speeds[sIdx].start >= rEnd { break }
                        if speeds[sIdx].end > rStart {
                            overlappingSpeedIndices.append(sIdx)
                        }
                    }
                }

                if overlappingSpeedIndices.isEmpty {
                    pieces.append(Piece(sourceStart: rStart, sourceEnd: rEnd, rate: 1, muteAudio: false))
                    continue
                }

                // Collect and deduplicate split bounds inside [rStart, rEnd].
                bounds.removeAll(keepingCapacity: true)
                bounds.append(rStart)
                bounds.append(rEnd)
                for sIdx in overlappingSpeedIndices {
                    let s = speeds[sIdx]
                    if s.start > rStart && s.start < rEnd { bounds.append(s.start) }
                    if s.end > rStart && s.end < rEnd { bounds.append(s.end) }
                }
                bounds.sort()

                // Deduplicate in-place.
                var uniqueCount = 1
                for i in 1..<bounds.count {
                    if bounds[i] != bounds[uniqueCount - 1] {
                        bounds[uniqueCount] = bounds[i]
                        uniqueCount += 1
                    }
                }

                // Sweep active speeds across the sorted intervals.
                activeInRange.removeAll(keepingCapacity: true)
                var overlapCursor = 0
                var isContinuation = false

                for i in 0..<(uniqueCount - 1) {
                    let start = bounds[i]
                    let end = bounds[i + 1]

                    // Prune speeds that no longer cover `end`.
                    var w = 0
                    for r in 0..<activeInRange.count {
                        let sIdx = activeInRange[r]
                        if speeds[sIdx].end >= end {
                            activeInRange[w] = sIdx
                            w += 1
                        }
                    }
                    if w < activeInRange.count {
                        activeInRange.removeSubrange(w..<activeInRange.count)
                    }

                    // Add speeds whose start <= start.
                    while overlapCursor < overlappingSpeedIndices.count {
                        let sIdx = overlappingSpeedIndices[overlapCursor]
                        if speeds[sIdx].start <= start {
                            if speeds[sIdx].end >= end {
                                activeInRange.append(sIdx)
                            }
                            overlapCursor += 1
                        } else {
                            break
                        }
                    }

                    var rate = 1.0
                    var muteAudio = false
                    // `activeInRange` preserves ascending order in `speeds`, so `.last` is the
                    // latest-starting speed covering [start, end] (matching `speeds.last(where:)`).
                    if let winnerIdx = activeInRange.last {
                        let winner = speeds[winnerIdx]
                        rate = winner.rate
                        muteAudio = winner.muteAudio
                    }

                    if isContinuation, let last = pieces.last, last.rate == rate, last.muteAudio == muteAudio {
                        pieces[pieces.count - 1] = Piece(
                            sourceStart: last.sourceStart,
                            sourceEnd: end,
                            rate: rate,
                            muteAudio: muteAudio
                        )
                    } else {
                        pieces.append(Piece(sourceStart: start, sourceEnd: end, rate: rate, muteAudio: muteAudio))
                    }
                    isContinuation = true
                }
            }
        }

        self.pieces = pieces
        var cumulative: [TimeInterval] = []
        cumulative.reserveCapacity(pieces.count + 1)
        cumulative.append(0)
        var running: TimeInterval = 0
        for piece in pieces {
            running += piece.effectiveDuration
            cumulative.append(running)
        }
        self.cumulativeEffectiveTimes = cumulative
    }

    public var effectiveDuration: TimeInterval {
        cumulativeEffectiveTimes.last ?? 0
    }

    /// Playback time elapsed at `sourceTime`. Holds still inside removed parts.
    public func effectiveTime(forSourceTime sourceTime: TimeInterval) -> TimeInterval {
        guard !pieces.isEmpty, sourceTime > pieces[0].sourceStart else { return 0 }

        // Binary search for the largest index `lo` with `pieces[lo].sourceStart < sourceTime`.
        var lo = 0
        var hi = pieces.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if pieces[mid].sourceStart < sourceTime {
                lo = mid
            } else {
                hi = mid - 1
            }
        }

        let piece = pieces[lo]
        return cumulativeEffectiveTimes[lo] + (min(sourceTime, piece.sourceEnd) - piece.sourceStart) / piece.rate
    }

    /// A time exactly between two pieces belongs to the later one, and removed parts
    /// continue at the speed before them.
    public func speed(atSourceTime sourceTime: TimeInterval) -> (rate: Double, muteAudio: Bool) {
        guard !pieces.isEmpty else { return (1, false) }
        if sourceTime < pieces[0].sourceStart {
            let first = pieces[0]
            return (first.rate, first.muteAudio)
        }

        // Binary search for the largest index `lo` with `pieces[lo].sourceStart <= sourceTime`.
        var lo = 0
        var hi = pieces.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if pieces[mid].sourceStart <= sourceTime {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        let piece = pieces[lo]
        return (piece.rate, piece.muteAudio)
    }
}
