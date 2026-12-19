import EditorKit
import Foundation

/// Pure edge-snapping calculator for timeline scrubbing, trimming, and segment dragging.
enum TimelineSnapEngine {
    static let defaultThresholdPoints: Double = 6.0

    struct SnapResult: Equatable, Sendable {
        let time: TimeInterval
        let snappedTo: TimeInterval?

        var didSnap: Bool { snappedTo != nil }
    }

    /// Collects all snap target timestamps from the project (playhead, markers, cuts, speed/freeze, effects, subtitles).
    static func collectTargets(
        project: RecordingProject,
        playheadTime: TimeInterval,
        excludingID: UUID? = nil
    ) -> [TimeInterval] {
        var targets: [TimeInterval] = [0, project.videoDuration, playheadTime]

        for marker in project.markers where marker.id != excludingID {
            targets.append(marker.time)
        }
        for trim in project.trimRegions where trim.id != excludingID {
            targets.append(trim.startTime)
            targets.append(trim.endTime)
        }
        for speed in project.speedSegments where speed.id != excludingID {
            targets.append(speed.startTime)
            targets.append(speed.endTime)
        }
        for freeze in project.freezeFrameSegments where freeze.id != excludingID {
            targets.append(freeze.sourceTime)
        }
        for effect in project.effectSegments where effect.id != excludingID {
            targets.append(effect.startTime)
            targets.append(effect.endTime)
        }
        for cue in project.subtitleCues where cue.id != excludingID {
            targets.append(cue.startTime)
            targets.append(cue.endTime)
        }

        return targets
    }

    /// Snaps `candidateTime` to the nearest target within `thresholdPoints` pixels on a track of width `trackWidth`.
    static func snap(
        time candidateTime: TimeInterval,
        targets: [TimeInterval],
        duration: TimeInterval,
        trackWidth: Double,
        thresholdPoints: Double = defaultThresholdPoints
    ) -> SnapResult {
        guard duration > 0, trackWidth > 0, thresholdPoints > 0 else {
            return SnapResult(time: candidateTime, snappedTo: nil)
        }

        let timeThreshold = (thresholdPoints / trackWidth) * duration
        var bestTarget: TimeInterval?
        var bestDistance = timeThreshold

        for target in targets {
            let distance = abs(candidateTime - target)
            if distance <= bestDistance {
                bestDistance = distance
                bestTarget = target
            }
        }

        if let bestTarget {
            return SnapResult(time: bestTarget, snappedTo: bestTarget)
        }
        return SnapResult(time: candidateTime, snappedTo: nil)
    }

    /// Snaps a moving segment's start or end edge to the closest snap target, preserving segment duration.
    static func snapMovingSegment(
        proposedStart: TimeInterval,
        segmentDuration: TimeInterval,
        targets: [TimeInterval],
        timelineDuration: TimeInterval,
        trackWidth: Double,
        thresholdPoints: Double = defaultThresholdPoints
    ) -> SnapResult {
        let clampedStart = max(0, min(timelineDuration - segmentDuration, proposedStart))
        let startSnap = snap(
            time: clampedStart,
            targets: targets,
            duration: timelineDuration,
            trackWidth: trackWidth,
            thresholdPoints: thresholdPoints
        )
        let endSnap = snap(
            time: clampedStart + segmentDuration,
            targets: targets,
            duration: timelineDuration,
            trackWidth: trackWidth,
            thresholdPoints: thresholdPoints
        )

        switch (startSnap.snappedTo, endSnap.snappedTo) {
        case (let s?, let e?):
            let startDelta = abs(clampedStart - s)
            let endDelta = abs((clampedStart + segmentDuration) - e)
            if startDelta <= endDelta {
                let finalStart = max(0, min(timelineDuration - segmentDuration, s))
                return SnapResult(time: finalStart, snappedTo: s)
            } else {
                let finalStart = max(0, min(timelineDuration - segmentDuration, e - segmentDuration))
                return SnapResult(time: finalStart, snappedTo: e)
            }
        case (let s?, nil):
            let finalStart = max(0, min(timelineDuration - segmentDuration, s))
            return SnapResult(time: finalStart, snappedTo: s)
        case (nil, let e?):
            let finalStart = max(0, min(timelineDuration - segmentDuration, e - segmentDuration))
            return SnapResult(time: finalStart, snappedTo: e)
        case (nil, nil):
            return SnapResult(time: clampedStart, snappedTo: nil)
        }
    }
}

/// Lightweight local timeline mapper for live playback speed, freeze frames, and effective output duration.
/// Mirrors W4 `TimelineMap` semantics so live playback preview works before W4/W9 integration.
struct EditorTimelineMapper: Sendable {
    let duration: TimeInterval
    let trimRegions: [TrimRegion]
    let speedSegments: [SpeedSegment]
    let freezeFrameSegments: [FreezeFrameSegment]

    init(project: RecordingProject) {
        self.duration = project.videoDuration
        self.trimRegions = project.trimRegions
        self.speedSegments = project.speedSegments
        self.freezeFrameSegments = project.freezeFrameSegments
    }

    /// Playback speed multiplier active at a given source timestamp.
    func playbackRate(at sourceTime: TimeInterval) -> Double {
        for segment in speedSegments {
            if sourceTime >= segment.startTime && sourceTime < segment.endTime {
                return max(SpeedSegment.minRate, min(SpeedSegment.maxRate, segment.rate))
            }
        }
        return 1.0
    }

    /// Returns the first freeze frame segment whose `sourceTime` falls in `(previousTime, currentTime]`.
    func crossedFreezeSegment(from previousTime: TimeInterval, to currentTime: TimeInterval) -> FreezeFrameSegment? {
        guard currentTime >= previousTime else { return nil }
        return freezeFrameSegments
            .sorted { $0.sourceTime < $1.sourceTime }
            .first { seg in
                seg.duration > 0 && seg.sourceTime > previousTime && seg.sourceTime <= currentTime
            }
    }

    /// Computes estimated output duration accounting for trims, speed segments, and freeze frames.
    var effectiveOutputDuration: TimeInterval {
        guard duration > 0 else { return 0 }

        // Merge sorted trim regions
        let sortedTrims = trimRegions
            .map { (max(0, $0.startTime), min(duration, $0.endTime)) }
            .filter { $0.1 > $0.0 }
            .sorted { $0.0 < $1.0 }

        var mergedTrims: [(TimeInterval, TimeInterval)] = []
        for interval in sortedTrims {
            if let last = mergedTrims.last, interval.0 <= last.1 {
                mergedTrims[mergedTrims.count - 1].1 = max(last.1, interval.1)
            } else {
                mergedTrims.append(interval)
            }
        }

        // Compute kept source intervals
        var kept: [(TimeInterval, TimeInterval)] = []
        var cursor: TimeInterval = 0
        for trim in mergedTrims {
            if trim.0 > cursor {
                kept.append((cursor, trim.0))
            }
            cursor = max(cursor, trim.1)
        }
        if cursor < duration {
            kept.append((cursor, duration))
        }

        // Apply speed scaling across kept intervals
        let sortedSpeeds = speedSegments.sorted { $0.startTime < $1.startTime }
        var totalOutput: TimeInterval = 0

        for interval in kept {
            var pos = interval.0
            let end = interval.1
            for speed in sortedSpeeds {
                let sStart = max(pos, speed.startTime)
                let sEnd = min(end, speed.endTime)
                guard sEnd > sStart else { continue }
                if sStart > pos {
                    totalOutput += (sStart - pos)
                }
                let rate = max(SpeedSegment.minRate, min(SpeedSegment.maxRate, speed.rate))
                totalOutput += (sEnd - sStart) / rate
                pos = sEnd
            }
            if pos < end {
                totalOutput += (end - pos)
            }
        }

        // Add freeze frame durations that sit outside trimmed intervals
        for freeze in freezeFrameSegments where freeze.duration > 0 {
            let isTrimmed = mergedTrims.contains { freeze.sourceTime >= $0.0 && freeze.sourceTime < $0.1 }
            if !isTrimmed {
                totalOutput += freeze.duration
            }
        }

        return max(0, totalOutput)
    }
}
