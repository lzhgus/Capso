// Packages/EditorKit/Sources/EditorKit/TimelineSnapEngine.swift

import Foundation

/// Pure edge-snapping calculator for timeline scrubbing, trimming, and segment dragging.
public enum TimelineSnapEngine {
    public static let defaultThresholdPoints: Double = 6.0

    public struct SnapResult: Equatable, Sendable {
        public let time: TimeInterval
        public let snappedTo: TimeInterval?

        public var didSnap: Bool { snappedTo != nil }

        public init(time: TimeInterval, snappedTo: TimeInterval?) {
            self.time = time
            self.snappedTo = snappedTo
        }
    }

    /// Collects all snap target timestamps from the project (playhead, markers, cuts, speed/freeze, effects, subtitles).
    public static func collectTargets(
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
    public static func snap(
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
    public static func snapMovingSegment(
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
