// Packages/EditorKit/Sources/EditorKit/TrimRegion.swift

import Foundation

/// Represents a region of the video timeline that has been trimmed (removed).
public struct TrimRegion: Codable, Sendable, Identifiable, Equatable {
    public struct TimeRange: Sendable, Equatable {
        public var start: TimeInterval
        public var end: TimeInterval

        public init(start: TimeInterval, end: TimeInterval) {
            self.start = start
            self.end = end
        }

        public var duration: TimeInterval {
            end - start
        }
    }

    public var id: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval

    public init(id: UUID = UUID(), startTime: TimeInterval, endTime: TimeInterval) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
    }

    /// Duration of the trimmed region in seconds.
    public var duration: TimeInterval { endTime - startTime }

    /// The player can still report a removed time while an exact seek is in flight.
    public static func playbackTime(_ time: TimeInterval, skipping sortedCuts: [TrimRegion]) -> TimeInterval {
        var result = time
        for cut in sortedCuts {
            if result < cut.startTime { break }
            result = max(result, cut.endTime)
        }
        return result
    }

    /// Joins regions that overlap or touch. A joined region keeps the id of an existing one.
    public static func merging(
        _ existing: [TrimRegion], with added: [TrimRegion], duration: TimeInterval, tolerance: TimeInterval = 0
    ) -> [TrimRegion] {
        let existingIDs = added.isEmpty ? [] : Set(existing.map(\.id))
        var merged: [TrimRegion] = []
        for var region in (existing + added).sorted(by: { $0.startTime < $1.startTime }) {
            region.startTime = max(0, region.startTime)
            region.endTime = min(region.endTime, duration)
            guard region.endTime > region.startTime else { continue }
            guard let last = merged.last, region.startTime <= last.endTime + tolerance else {
                merged.append(region)
                continue
            }
            merged[merged.count - 1] = TrimRegion(
                id: existingIDs.contains(last.id) ? last.id : region.id,
                startTime: last.startTime,
                endTime: max(last.endTime, region.endTime)
            )
        }
        return merged
    }

    /// Both arrays are disjoint and ordered. Only a split needs a new id.
    static func subtracting(_ removed: [TrimRegion], from regions: [TrimRegion]) -> [TrimRegion] {
        var result: [TrimRegion] = []
        var first = 0
        for var region in regions {
            while first < removed.count && removed[first].endTime <= region.startTime { first += 1 }
            for cut in removed[first...] {
                if cut.startTime >= region.endTime { break }
                if region.startTime < cut.startTime {
                    result.append(TrimRegion(id: region.id, startTime: region.startTime, endTime: cut.startTime))
                    region.id = UUID()
                }
                region.startTime = max(region.startTime, cut.endTime)
            }
            if region.duration > 0 { result.append(region) }
        }
        return result
    }

    var range: TimeRange { TimeRange(start: startTime, end: endTime) }

    public static func keptRanges(
        duration: TimeInterval,
        removing regions: [TrimRegion]
    ) -> [TimeRange] {
        guard duration > 0 else { return [] }
        let merged = merging(regions, with: [], duration: duration)

        var kept: [TimeRange] = []
        var cursor: TimeInterval = 0
        for cut in merged {
            if cut.startTime > cursor {
                kept.append(TimeRange(start: cursor, end: cut.startTime))
            }
            cursor = max(cursor, cut.endTime)
        }

        if cursor < duration {
            kept.append(TimeRange(start: cursor, end: duration))
        }

        return kept
    }
}
