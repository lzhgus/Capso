// Packages/EditorKit/Tests/EditorKitTests/TimelineMapTests.swift

import Foundation
import Testing
@testable import EditorKit

@Suite("TimelineMap")
struct TimelineMapTests {

    @Test("Identity timeline maps source and output 1:1 with no cuts")
    func identityTimeline() throws {
        let map = TimelineMap(sourceDuration: 10.0)
        #expect(map.isIdentity)
        #expect(abs(map.outputDuration - 10.0) < 1e-9)
        #expect(map.cutBoundariesInOutputTime.isEmpty)
        #expect(map.compositionSlices().count == 1)

        for t in stride(from: 0.0, through: 10.0, by: 0.5) {
            let mappedSource = try #require(map.sourceTime(forOutputTime: t))
            #expect(abs(mappedSource.sourceTime - t) < 1e-9)
            #expect(!mappedSource.isFrozen)
            #expect(abs(mappedSource.rate - 1.0) < 1e-9)

            let mappedOutput = try #require(map.outputTime(forSourceTime: t))
            #expect(abs(mappedOutput - t) < 1e-9)
        }
    }

    @Test("Trim-only timeline matches TrimRegion.keptRanges and reports cut boundaries")
    func trimOnlyCompatibility() throws {
        let trims = [
            TrimRegion(startTime: 2.0, endTime: 4.0),
            TrimRegion(startTime: 7.0, endTime: 8.5),
            TrimRegion(startTime: 3.5, endTime: 4.5), // overlaps first cut -> merged [2.0, 4.5]
        ]
        let map = TimelineMap(sourceDuration: 10.0, trimRegions: trims)
        let kept = TrimRegion.keptRanges(duration: 10.0, removing: trims)
        let expectedDuration = kept.reduce(0.0) { $0 + $1.duration }

        #expect(!map.isIdentity)
        #expect(map.keptSourceRanges == kept)
        #expect(abs(map.outputDuration - expectedDuration) < 1e-9) // 2.0 + 2.5 + 1.5 = 6.0
        #expect(map.cutBoundariesInOutputTime.count == 2)
        #expect(abs(map.cutBoundariesInOutputTime[0] - 2.0) < 1e-9)
        #expect(abs(map.cutBoundariesInOutputTime[1] - 4.5) < 1e-9)

        // Inside trimmed regions -> outputTime is nil.
        #expect(map.outputTime(forSourceTime: 3.0) == nil)
        #expect(map.outputTime(forSourceTime: 7.75) == nil)

        // Kept points map accurately.
        #expect(abs(try #require(map.outputTime(forSourceTime: 1.5)) - 1.5) < 1e-9)
        #expect(abs(try #require(map.outputTime(forSourceTime: 5.5)) - 3.0) < 1e-9)
        #expect(abs(try #require(map.outputTime(forSourceTime: 9.5)) - 5.5) < 1e-9)

        // Exact cut boundary maps forward to post-cut source start.
        let atFirstCut = try #require(map.sourceTime(forOutputTime: 2.0))
        #expect(abs(atFirstCut.sourceTime - 4.5) < 1e-9)
        #expect(!atFirstCut.isFrozen)
    }

    @Test("Speed segments scale duration, clamp rates, and resolve overlaps deterministically")
    func speedSegmentsAndOverlaps() throws {
        let speeds = [
            SpeedSegment(startTime: 2.0, endTime: 6.0, rate: 2.0, preservesPitch: true),
            // Overlapping segment starting later takes precedence on [4.0, 6.0], rate clamped to 8.0
            SpeedSegment(startTime: 4.0, endTime: 8.0, rate: 12.0, preservesPitch: false),
        ]
        let map = TimelineMap(sourceDuration: 10.0, speedSegments: speeds)

        // [0,2]@1x = 2.0s; [2,4]@2x = 1.0s; [4,8]@8x = 0.5s; [8,10]@1x = 2.0s -> total 5.5s
        #expect(abs(map.outputDuration - 5.5) < 1e-9)
        let slices = map.compositionSlices()
        #expect(slices.count == 4)
        #expect(abs(slices[1].rate - 2.0) < 1e-9 && slices[1].preservesPitch == true)
        #expect(abs(slices[2].rate - 8.0) < 1e-9 && slices[2].preservesPitch == false)

        // Bidirectional check inside 2x region: source 3.0 <-> output 2.5
        let out3 = try #require(map.outputTime(forSourceTime: 3.0))
        #expect(abs(out3 - 2.5) < 1e-9)
        let src25 = try #require(map.sourceTime(forOutputTime: 2.5))
        #expect(abs(src25.sourceTime - 3.0) < 1e-9)
        #expect(abs(src25.rate - 2.0) < 1e-9)

        // Bidirectional check inside 8x region: source 6.0 <-> output 3.25
        let out6 = try #require(map.outputTime(forSourceTime: 6.0))
        #expect(abs(out6 - 3.25) < 1e-9)
        let src325 = try #require(map.sourceTime(forOutputTime: 3.25))
        #expect(abs(src325.sourceTime - 6.0) < 1e-9)
        #expect(abs(src325.rate - 8.0) < 1e-9)
    }

    @Test("Freeze frames hold source time and report isFrozen with zero rate")
    func freezeFrames() throws {
        let freezes = [
            FreezeFrameSegment(sourceTime: 0.0, duration: 1.0),
            FreezeFrameSegment(sourceTime: 5.0, duration: 2.0),
            FreezeFrameSegment(sourceTime: 10.0, duration: 1.5),
        ]
        let map = TimelineMap(sourceDuration: 10.0, freezeFrames: freezes)

        // 10.0 + 1.0 + 2.0 + 1.5 = 14.5
        #expect(abs(map.outputDuration - 14.5) < 1e-9)

        // Start freeze [0, 1]
        let startFreeze = try #require(map.sourceTime(forOutputTime: 0.5))
        #expect(abs(startFreeze.sourceTime - 0.0) < 1e-9)
        #expect(startFreeze.isFrozen)
        #expect(startFreeze.rate == 0.0)

        // Middle freeze: video [0,5] is at output [1,6], freeze holds source 5.0 over output [6,8]
        let midFreeze = try #require(map.sourceTime(forOutputTime: 7.0))
        #expect(abs(midFreeze.sourceTime - 5.0) < 1e-9)
        #expect(midFreeze.isFrozen)
        #expect(midFreeze.rate == 0.0)

        // Video resumes after freeze: output 9.0 -> source 6.0
        let afterFreeze = try #require(map.sourceTime(forOutputTime: 9.0))
        #expect(abs(afterFreeze.sourceTime - 6.0) < 1e-9)
        #expect(!afterFreeze.isFrozen)
        #expect(abs(afterFreeze.rate - 1.0) < 1e-9)

        // End freeze [13.0, 14.5]
        let endFreeze = try #require(map.sourceTime(forOutputTime: 14.5))
        #expect(abs(endFreeze.sourceTime - 10.0) < 1e-9)
        #expect(endFreeze.isFrozen)

        // outputTime(forSourceTime:) at frozen frame returns earliest appearance (start of freeze)
        #expect(abs(try #require(map.outputTime(forSourceTime: 0.0)) - 0.0) < 1e-9)
        #expect(abs(try #require(map.outputTime(forSourceTime: 5.0)) - 6.0) < 1e-9)
        #expect(abs(try #require(map.outputTime(forSourceTime: 6.0)) - 9.0) < 1e-9)
    }

    @Test("Mixed cuts, speed segments, and freeze frames maintain bidirectional consistency")
    func mixedCutSpeedAndFreeze() throws {
        // Source duration = 12s
        // Cut: [3, 5] -> kept [0, 3] and [5, 12]
        // Speed: 2x over [1, 7] (spans across cut! applies to [1, 3] and [5, 7])
        // Freeze:
        //   - at source 2.0 (inside [1, 3]@2x) for 1.5s -> kept
        //   - at source 4.0 (inside cut [3, 5]) for 2.0s -> excluded!
        //   - at source 9.0 (normal 1x region) for 1.0s -> kept
        let map = TimelineMap(
            sourceDuration: 12.0,
            trimRegions: [TrimRegion(startTime: 3.0, endTime: 5.0)],
            speedSegments: [SpeedSegment(startTime: 1.0, endTime: 7.0, rate: 2.0)],
            freezeFrames: [
                FreezeFrameSegment(sourceTime: 2.0, duration: 1.5),
                FreezeFrameSegment(sourceTime: 4.0, duration: 2.0),
                FreezeFrameSegment(sourceTime: 9.0, duration: 1.0),
            ]
        )

        // Expected slices:
        // 1. video [0, 1] @1x   -> out [0.0, 1.0]
        // 2. video [1, 2] @2x   -> out [1.0, 1.5]
        // 3. freeze 2.0 (1.5s)  -> out [1.5, 3.0]
        // 4. video [2, 3] @2x   -> out [3.0, 3.5]
        // --- CUT BOUNDARY at out = 3.5 ---
        // 5. video [5, 7] @2x   -> out [3.5, 4.5]
        // 6. video [7, 9] @1x   -> out [4.5, 6.5]
        // 7. freeze 9.0 (1.0s)  -> out [6.5, 7.5]
        // 8. video [9, 12] @1x  -> out [7.5, 10.5]
        #expect(abs(map.outputDuration - 10.5) < 1e-9)
        #expect(map.compositionSlices().count == 8)
        #expect(map.cutBoundariesInOutputTime.count == 1)
        #expect(abs(map.cutBoundariesInOutputTime[0] - 3.5) < 1e-9)

        // Trimmed source time and trimmed freeze excluded
        #expect(map.outputTime(forSourceTime: 4.0) == nil)

        // Dense round-trip verification across output timeline
        for outT in stride(from: 0.0, through: map.outputDuration, by: 0.05) {
            let mapped = try #require(map.sourceTime(forOutputTime: outT))
            let roundTripOut = try #require(map.outputTime(forSourceTime: mapped.sourceTime))
            if mapped.isFrozen {
                // During a freeze, outputTime(forSourceTime:) points to the start of the freeze.
                let slice = try #require(map.slice(atOutputTime: outT))
                #expect(abs(roundTripOut - slice.outputStart) < 1e-6)
            } else if abs(outT - 3.0) > 1e-6 && abs(outT - 7.5) > 1e-6 && abs(outT - 3.5) > 1e-6 {
                #expect(abs(roundTripOut - outT) < 1e-6, "Mismatch at outT=\(outT): got \(roundTripOut)")
            }
        }
    }

    @Test("Clamping, empty/zero duration, and project convenience init behave deterministically")
    func edgeCasesAndProjectInit() throws {
        let empty = TimelineMap(sourceDuration: 0.0)
        #expect(empty.outputDuration == 0.0)
        #expect(empty.compositionSlices().isEmpty)
        #expect(empty.sourceTime(forOutputTime: 0.0) == nil)
        #expect(empty.outputTime(forSourceTime: 0.0) == nil)

        let fullyTrimmed = TimelineMap(
            sourceDuration: 5.0,
            trimRegions: [TrimRegion(startTime: -2.0, endTime: 10.0)]
        )
        #expect(fullyTrimmed.outputDuration == 0.0)
        #expect(fullyTrimmed.sourceTime(forOutputTime: 0.0) == nil)
        #expect(fullyTrimmed.outputTime(forSourceTime: 2.5) == nil)

        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/test.mov"),
            videoDuration: 8.0,
            videoSize: CGSize(width: 1280, height: 720),
            recordingAreaSize: CGSize(width: 1280, height: 720),
            trimRegions: [TrimRegion(startTime: 2.0, endTime: 4.0)],
            speedSegments: [SpeedSegment(startTime: 4.0, endTime: 8.0, rate: 2.0)],
            freezeFrameSegments: [FreezeFrameSegment(sourceTime: 1.0, duration: 0.5)]
        )
        let projectMap = TimelineMap(project: project)
        // [0,1]@1x=1 + freeze 0.5 + [1,2]@1x=1 + [4,8]@2x=2 = 4.5s
        #expect(abs(projectMap.outputDuration - 4.5) < 1e-9)

        // Clamping out-of-range finite outputTime
        let clampedLow = try #require(projectMap.sourceTime(forOutputTime: -3.0))
        #expect(abs(clampedLow.sourceTime - 0.0) < 1e-9)
        let clampedHigh = try #require(projectMap.sourceTime(forOutputTime: 99.0))
        #expect(abs(clampedHigh.sourceTime - 8.0) < 1e-9)

        // Out-of-range sourceTime returns nil
        #expect(projectMap.outputTime(forSourceTime: -0.5) == nil)
        #expect(projectMap.outputTime(forSourceTime: 8.5) == nil)

        project.trimRegions = []
        #expect(TimelineMap(project: project).cutBoundariesInOutputTime.isEmpty)
    }

    @Test("playbackRate(at:) and crossedFreezeSegment(from:to:) query speed and non-trimmed freezes")
    func playbackRateAndCrossedFreezeSegment() {
        let keptFreeze = FreezeFrameSegment(sourceTime: 5.0, duration: 1.5)
        let trimmedFreeze = FreezeFrameSegment(sourceTime: 2.5, duration: 1.0)
        let map = TimelineMap(
            sourceDuration: 10.0,
            trimRegions: [TrimRegion(startTime: 2.0, endTime: 3.0)],
            speedSegments: [SpeedSegment(startTime: 6.0, endTime: 8.0, rate: 2.5)],
            freezeFrames: [keptFreeze, trimmedFreeze]
        )

        #expect(abs(map.playbackRate(at: 1.0) - 1.0) < 1e-6)
        #expect(abs(map.playbackRate(at: 6.5) - 2.5) < 1e-6)
        #expect(abs(map.playbackRate(at: 8.5) - 1.0) < 1e-6)

        // Trimmed freeze at 2.5s must not trigger
        #expect(map.crossedFreezeSegment(from: 2.0, to: 3.0) == nil)
        // Kept freeze at 5.0s triggers when crossed forward, not backward
        #expect(map.crossedFreezeSegment(from: 4.8, to: 5.1)?.id == keptFreeze.id)
        #expect(map.crossedFreezeSegment(from: 5.0, to: 5.2) == nil)
        #expect(map.crossedFreezeSegment(from: 5.2, to: 4.8) == nil)
    }
}
