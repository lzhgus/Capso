// Packages/EditorKit/Tests/EditorKitTests/TimelineSnapEngineTests.swift

import CoreGraphics
import Foundation
import Testing
@testable import EditorKit

@Suite("TimelineSnapEngine")
struct TimelineSnapEngineTests {

    @Test("Snaps within 6pt threshold and ignores targets beyond threshold")
    func snapWithinThresholdAndBeyond() {
        let duration: TimeInterval = 100.0
        let trackWidth: Double = 500.0 // 5pt per second -> 6pt = 1.2s threshold
        let targets: [TimeInterval] = [0, 25.0, 50.0, 100.0]

        // 25.9s is 0.9s = 4.5pt away from 25.0s -> must snap to 25.0s
        let snapped = TimelineSnapEngine.snap(
            time: 25.9,
            targets: targets,
            duration: duration,
            trackWidth: trackWidth,
            thresholdPoints: 6.0
        )
        #expect(snapped.didSnap)
        #expect(abs(snapped.time - 25.0) < 1e-6)
        #expect(snapped.snappedTo == 25.0)

        // 27.0s is 2.0s = 10pt away -> must NOT snap
        let unsnapped = TimelineSnapEngine.snap(
            time: 27.0,
            targets: targets,
            duration: duration,
            trackWidth: trackWidth,
            thresholdPoints: 6.0
        )
        #expect(!unsnapped.didSnap)
        #expect(abs(unsnapped.time - 27.0) < 1e-6)
        #expect(unsnapped.snappedTo == nil)

        // Moving segment end edge snaps cleanly to 50.0s
        let moved = TimelineSnapEngine.snapMovingSegment(
            proposedStart: 39.2,
            segmentDuration: 10.0, // end at 49.2 -> 0.8s = 4pt from 50.0
            targets: targets,
            timelineDuration: duration,
            trackWidth: trackWidth,
            thresholdPoints: 6.0
        )
        #expect(abs(moved.time - 40.0) < 1e-6)
        #expect(moved.snappedTo == 50.0)
    }

    @Test("collectTargets gathers project timestamps and respects excludingID")
    func collectTargetsExcludesSelf() {
        let marker = RecordingMarker(time: 4.0, label: "A")
        let speed = SpeedSegment(startTime: 6.0, endTime: 9.0, rate: 2.0)
        let project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/snap.mov"),
            videoDuration: 20.0,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 1920, height: 1080),
            markers: [marker],
            speedSegments: [speed]
        )

        let all = TimelineSnapEngine.collectTargets(project: project, playheadTime: 12.0)
        #expect(all.contains(0))
        #expect(all.contains(20.0))
        #expect(all.contains(12.0))
        #expect(all.contains(4.0))
        #expect(all.contains(6.0))
        #expect(all.contains(9.0))

        let excludingSpeed = TimelineSnapEngine.collectTargets(
            project: project,
            playheadTime: 12.0,
            excludingID: speed.id
        )
        #expect(excludingSpeed.contains(4.0))
        #expect(!excludingSpeed.contains(6.0))
        #expect(!excludingSpeed.contains(9.0))
    }
}
