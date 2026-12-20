// Packages/EditorKit/Sources/EditorKit/SubtitleTimelineIndex.swift

import Foundation

/// Immutable, thread-safe lookup index for `SubtitleCue` arrays shared by live preview
/// and export pipelines.
///
/// - When cues are sorted by time and non-overlapping (including touching closed intervals
///   where `prev.endTime <= next.startTime`), queries run in `O(log N)` via binary search
///   or `O(1)` amortized via a caller-owned `Cursor` during sequential playback.
/// - When cues overlap or are unsorted, queries preserve exact `cues.first(where: { $0.contains(time) })`
///   array-order priority semantics while using overall `[minStartTime, maxEndTime]` bounds to
///   reject out-of-range timestamps in `O(1)`.
public struct SubtitleTimelineIndex: Sendable, Equatable {
    /// Lightweight per-consumer sequential playback cursor.
    /// Keep one mutable cursor per playback stream; concurrent export threads should call
    /// the stateless `cue(at:)` method directly.
    public struct Cursor: Sendable, Equatable {
        fileprivate var lastIndex: Int = 0

        public init() {}

        public mutating func reset() {
            lastIndex = 0
        }
    }

    public let cues: [SubtitleCue]
    public let isSortedNonOverlapping: Bool

    private let minStartTime: TimeInterval
    private let maxEndTime: TimeInterval

    public init(cues: [SubtitleCue]) {
        self.cues = cues
        guard !cues.isEmpty else {
            self.isSortedNonOverlapping = true
            self.minStartTime = .infinity
            self.maxEndTime = -.infinity
            return
        }

        var sortedNonOverlapping = true
        var minStart = TimeInterval.infinity
        var maxEnd = -TimeInterval.infinity
        var previousEnd = -TimeInterval.infinity

        for (index, cue) in cues.enumerated() {
            let valid = cue.startTime.isFinite && cue.endTime.isFinite && cue.startTime <= cue.endTime
            if valid {
                if cue.startTime < minStart { minStart = cue.startTime }
                if cue.endTime > maxEnd { maxEnd = cue.endTime }
            }

            if sortedNonOverlapping {
                if !valid {
                    sortedNonOverlapping = false
                } else if index > 0 && previousEnd > cue.startTime {
                    sortedNonOverlapping = false
                } else {
                    previousEnd = cue.endTime
                }
            }
        }

        self.isSortedNonOverlapping = sortedNonOverlapping
        self.minStartTime = minStart
        self.maxEndTime = maxEnd
    }

    private init(
        cues: [SubtitleCue],
        isSortedNonOverlapping: Bool,
        minStartTime: TimeInterval,
        maxEndTime: TimeInterval
    ) {
        self.cues = cues
        self.isSortedNonOverlapping = isSortedNonOverlapping
        self.minStartTime = minStartTime
        self.maxEndTime = maxEndTime
    }

    /// Returns an updated index when only cue text content changed (identities, ordering,
    /// and `[startTime, endTime]` bounds are unchanged), reusing cached timing metadata
    /// in `O(1)` without rescanning the cue array.
    public func replacingCuesPreservingTiming(_ updatedCues: [SubtitleCue]) -> SubtitleTimelineIndex {
        SubtitleTimelineIndex(
            cues: updatedCues,
            isSortedNonOverlapping: isSortedNonOverlapping,
            minStartTime: minStartTime,
            maxEndTime: maxEndTime
        )
    }

    /// Stateless lookup returning the first cue in `cues` that contains `time` (closed interval).
    public func cue(at time: TimeInterval) -> SubtitleCue? {
        guard !cues.isEmpty, time.isFinite else { return nil }
        guard time >= minStartTime && time <= maxEndTime else { return nil }

        if isSortedNonOverlapping {
            return binarySearchCue(at: time).map { cues[$0] }
        }
        return cues.first { $0.contains(time) }
    }

    /// Sequential-playback-accelerated lookup using a caller-owned cursor.
    /// Produces the exact same result as `cue(at:)` for any seek or playback direction.
    public func cue(at time: TimeInterval, cursor: inout Cursor) -> SubtitleCue? {
        guard !cues.isEmpty, time.isFinite else { return nil }
        guard time >= minStartTime && time <= maxEndTime else { return nil }

        guard isSortedNonOverlapping else {
            return cues.first { $0.contains(time) }
        }

        let count = cues.count
        let idx = cursor.lastIndex
        if idx >= 0 && idx < count {
            let current = cues[idx]
            if current.contains(time) {
                // Touching closed-interval tie-break: if `time == current.startTime` and
                // the previous cue ends at `time`, the earlier cue must win to match `first(where:)`.
                if idx > 0 && cues[idx - 1].contains(time) {
                    if let firstMatch = binarySearchCue(at: time) {
                        cursor.lastIndex = firstMatch
                        return cues[firstMatch]
                    }
                }
                return current
            }

            // Fast forward-playback step: check immediate next cue or gap before it.
            if time > current.endTime {
                let nextIdx = idx + 1
                if nextIdx < count {
                    let next = cues[nextIdx]
                    if time < next.startTime {
                        return nil
                    }
                    if next.contains(time) {
                        cursor.lastIndex = nextIdx
                        return next
                    }
                } else {
                    return nil
                }
            }
        }

        if let found = binarySearchCue(at: time) {
            cursor.lastIndex = found
            return cues[found]
        }
        return nil
    }

    /// Finds the smallest index `lo` where `cues[lo].endTime >= time`, then verifies `cues[lo].startTime <= time`.
    /// Because `cues` is sorted with `cues[i-1].endTime <= cues[i].startTime`, `endTime` is non-decreasing
    /// and the earliest cue containing `time` (including touching closed endpoints and zero-length cues)
    /// is guaranteed to be `lo`.
    private func binarySearchCue(at time: TimeInterval) -> Int? {
        var lo = 0
        var hi = cues.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if cues[mid].endTime < time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        guard lo < cues.count, cues[lo].startTime <= time else {
            return nil
        }
        return lo
    }
}
