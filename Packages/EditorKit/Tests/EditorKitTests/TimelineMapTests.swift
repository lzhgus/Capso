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

    @Test("freezeSegment(at:tolerance:) matches start, interior, tolerance bounds, and excludes trimmed freezes")
    func freezeSegmentAtSourceTime() {
        let startFreeze = FreezeFrameSegment(sourceTime: 0.0, duration: 1.0)
        let interiorFreeze = FreezeFrameSegment(sourceTime: 4.0, duration: 1.5)
        let zeroDurationFreeze = FreezeFrameSegment(sourceTime: 6.0, duration: 0.0)
        let cutFreeze = FreezeFrameSegment(sourceTime: 2.5, duration: 1.0)

        let map = TimelineMap(
            sourceDuration: 10.0,
            trimRegions: [TrimRegion(startTime: 2.0, endTime: 3.0)],
            freezeFrames: [interiorFreeze, cutFreeze, startFreeze, zeroDurationFreeze]
        )

        // Exact 0.0s and interior matches
        #expect(map.freezeSegment(at: 0.0)?.id == startFreeze.id)
        #expect(map.freezeSegment(at: 4.0)?.id == interiorFreeze.id)

        // Boundary tolerance (default 1e-4)
        #expect(map.freezeSegment(at: 4.0 + 5e-5)?.id == interiorFreeze.id)
        #expect(map.freezeSegment(at: 4.0 - 9e-5)?.id == interiorFreeze.id)
        #expect(map.freezeSegment(at: 4.0 + 2e-4) == nil)
        #expect(map.freezeSegment(at: 4.0 + 2e-4, tolerance: 5e-4)?.id == interiorFreeze.id)

        // Zero-duration and interior-cut freezes return nil
        #expect(map.freezeSegment(at: 6.0) == nil)
        #expect(map.freezeSegment(at: 2.5) == nil)

        // Head-trimmed freeze returns nil, while freeze at exact effective start (head trim end) is kept
        let headTrimmedFreeze = FreezeFrameSegment(sourceTime: 0.0, duration: 1.0)
        let headBoundaryFreeze = FreezeFrameSegment(sourceTime: 0.5, duration: 1.0)
        let headTrimMap = TimelineMap(
            sourceDuration: 10.0,
            trimRegions: [TrimRegion(startTime: 0.0, endTime: 0.5)],
            freezeFrames: [headTrimmedFreeze, headBoundaryFreeze]
        )
        #expect(headTrimMap.freezeSegment(at: 0.0) == nil)
        #expect(headTrimMap.freezeSegment(at: 0.5)?.id == headBoundaryFreeze.id)
    }

    @Test("freezeSegment(at:excluding:) and crossedFreezeSegment(from:to:excluding:) yield stacked freezes sequentially in input order")
    func stackedFreezesAtSameTimestampExcludingPlayedIDs() {
        let first = FreezeFrameSegment(sourceTime: 3.0, duration: 2.0)
        let second = FreezeFrameSegment(sourceTime: 3.0, duration: 3.0)
        let third = FreezeFrameSegment(sourceTime: 3.0, duration: 1.5)
        let later = FreezeFrameSegment(sourceTime: 6.0, duration: 1.0)

        let map = TimelineMap(
            sourceDuration: 10.0,
            freezeFrames: [first, second, third, later]
        )

        // Stacked freezes at 3.0s emit sequentially in output slices (2.0 + 3.0 + 1.5 = 6.5s).
        let freezeSlices = map.compositionSlices().filter { $0.kind == .freezeFrame && abs($0.sourceStart - 3.0) < 1e-9 }
        #expect(freezeSlices.count == 3)
        #expect(abs(freezeSlices[0].outputDuration - 2.0) < 1e-9)
        #expect(abs(freezeSlices[1].outputDuration - 3.0) < 1e-9)
        #expect(abs(freezeSlices[2].outputDuration - 1.5) < 1e-9)

        // freezeSegment(at:excluding:) yields first -> second -> third -> nil in exact input order.
        var excluded: Set<UUID> = []
        let at1 = map.freezeSegment(at: 3.0, excluding: excluded)
        #expect(at1?.id == first.id)
        excluded.insert(first.id)

        let at2 = map.freezeSegment(at: 3.0, excluding: excluded)
        #expect(at2?.id == second.id)
        excluded.insert(second.id)

        let at3 = map.freezeSegment(at: 3.0, excluding: excluded)
        #expect(at3?.id == third.id)
        excluded.insert(third.id)

        #expect(map.freezeSegment(at: 3.0, excluding: excluded) == nil)

        // crossedFreezeSegment(from:to:excluding:) also yields first -> second -> third -> nil in input order.
        var crossedExcluded: Set<UUID> = []
        let cross1 = map.crossedFreezeSegment(from: 2.8, to: 3.1, excluding: crossedExcluded)
        #expect(cross1?.id == first.id)
        crossedExcluded.insert(first.id)

        let cross2 = map.crossedFreezeSegment(from: 2.8, to: 3.1, excluding: crossedExcluded)
        #expect(cross2?.id == second.id)
        crossedExcluded.insert(second.id)

        let cross3 = map.crossedFreezeSegment(from: 2.8, to: 3.1, excluding: crossedExcluded)
        #expect(cross3?.id == third.id)
        crossedExcluded.insert(third.id)

        #expect(map.crossedFreezeSegment(from: 2.8, to: 3.1, excluding: crossedExcluded) == nil)

        // Later freeze at 6.0s remains unaffected when 3.0s freezes are excluded.
        #expect(map.crossedFreezeSegment(from: 5.5, to: 6.2, excluding: crossedExcluded)?.id == later.id)
    }

    @Test("remapSubtitleCues shifts cues across head cuts, clips overlaps, and drops fully cut cues")
    func remapSubtitleCuesHeadAndTailCuts() {
        // Source 10s, cut head [0, 2] and tail [8, 10] -> kept [2, 8] mapped to output [0, 6].
        let map = TimelineMap(
            sourceDuration: 10.0,
            trimRegions: [
                TrimRegion(startTime: 0.0, endTime: 2.0),
                TrimRegion(startTime: 8.0, endTime: 10.0),
            ]
        )

        let cues = [
            SubtitleCue(startTime: 0.2, endTime: 1.8, primaryText: "Fully head cut"),
            SubtitleCue(startTime: 1.0, endTime: 3.5, primaryText: "Partial head overlap", secondaryText: "部分重叠"),
            SubtitleCue(startTime: 4.0, endTime: 6.0, primaryText: "Kept middle"),
            SubtitleCue(startTime: 7.0, endTime: 9.0, primaryText: "Partial tail overlap"),
            SubtitleCue(startTime: 8.2, endTime: 9.8, primaryText: "Fully tail cut"),
        ]

        let remapped = map.remapSubtitleCues(cues)
        #expect(remapped.count == 3)

        #expect(remapped[0].id == cues[1].id)
        #expect(remapped[0].primaryText == "Partial head overlap")
        #expect(remapped[0].secondaryText == "部分重叠")
        #expect(abs(remapped[0].startTime - 0.0) < 1e-6)
        #expect(abs(remapped[0].endTime - 1.5) < 1e-6)

        #expect(remapped[1].id == cues[2].id)
        #expect(abs(remapped[1].startTime - 2.0) < 1e-6)
        #expect(abs(remapped[1].endTime - 4.0) < 1e-6)

        #expect(remapped[2].id == cues[3].id)
        #expect(abs(remapped[2].startTime - 5.0) < 1e-6)
        #expect(abs(remapped[2].endTime - 6.0) < 1e-6)
    }

    @Test("remapSubtitleCues handles middle cut clipping, spanning, and word remapping")
    func remapSubtitleCuesMiddleCut() {
        // Source 10s, middle cut [3, 5] -> kept [0, 3] -> [0, 3] and [5, 10] -> [3, 8].
        let map = TimelineMap(
            sourceDuration: 10.0,
            trimRegions: [TrimRegion(startTime: 3.0, endTime: 5.0)]
        )

        let spanningCue = SubtitleCue(
            startTime: 2.0,
            endTime: 6.0,
            primaryText: "Before cut After cut",
            words: [
                TranscriptWord(text: "Before", startTime: 2.0, endTime: 2.8),
                TranscriptWord(text: "cut", startTime: 3.5, endTime: 4.5),
                TranscriptWord(text: "After", startTime: 5.2, endTime: 5.9),
            ]
        )
        let fullyCutCue = SubtitleCue(startTime: 3.2, endTime: 4.8, primaryText: "Removed")
        let trailingCue = SubtitleCue(startTime: 6.5, endTime: 8.5, primaryText: "Shifted")

        let remapped = map.remapSubtitleCues([spanningCue, fullyCutCue, trailingCue])
        #expect(remapped.count == 2)

        // Spanning cue: [2, 3] -> [2, 3] + [5, 6] -> [3, 4] => [2, 4]
        #expect(remapped[0].id == spanningCue.id)
        #expect(abs(remapped[0].startTime - 2.0) < 1e-6)
        #expect(abs(remapped[0].endTime - 4.0) < 1e-6)
        #expect(remapped[0].words.map(\.text) == ["Before", "After"])
        #expect(abs(remapped[0].words[0].startTime - 2.0) < 1e-6)
        #expect(abs(remapped[0].words[0].endTime - 2.8) < 1e-6)
        #expect(abs(remapped[0].words[1].startTime - 3.2) < 1e-6)
        #expect(abs(remapped[0].words[1].endTime - 3.9) < 1e-6)

        // Trailing cue shifts left by 2.0s: [6.5, 8.5] -> [4.5, 6.5]
        #expect(remapped[1].id == trailingCue.id)
        #expect(abs(remapped[1].startTime - 4.5) < 1e-6)
        #expect(abs(remapped[1].endTime - 6.5) < 1e-6)
    }

    @Test("remapSubtitleCues compresses cues across 2x speed segments and extends cues across freeze frames")
    func remapSubtitleCuesSpeedAndFreeze() {
        // Source 10s:
        //   [0, 2] @ 1x -> out [0, 2]
        //   [2, 6] @ 2x -> out [2, 4]
        //   [6, 7] @ 1x -> out [4, 5]
        //   freeze at 7.0 for 2.0s -> out [5, 7]
        //   [7, 10] @ 1x -> out [7, 10]
        let map = TimelineMap(
            sourceDuration: 10.0,
            speedSegments: [SpeedSegment(startTime: 2.0, endTime: 6.0, rate: 2.0)],
            freezeFrames: [FreezeFrameSegment(sourceTime: 7.0, duration: 2.0)]
        )

        let cues = [
            SubtitleCue(startTime: 1.0, endTime: 4.0, primaryText: "Enters 2x"),    // [1,2]@1x + [2,4]@2x -> [1, 3]
            SubtitleCue(startTime: 2.0, endTime: 6.0, primaryText: "Full 2x"),      // [2,6]@2x -> [2, 4]
            SubtitleCue(startTime: 6.5, endTime: 8.0, primaryText: "Spans freeze"), // [4.5,5] + freeze[5,7] + [7,8] -> [4.5, 8.0]
            SubtitleCue(startTime: 8.5, endTime: 9.5, primaryText: "After freeze"), // [8.5, 9.5]
        ]

        let remapped = map.remapSubtitleCues(cues)
        #expect(remapped.count == 4)

        #expect(abs(remapped[0].startTime - 1.0) < 1e-6)
        #expect(abs(remapped[0].endTime - 3.0) < 1e-6)

        #expect(abs(remapped[1].startTime - 2.0) < 1e-6)
        #expect(abs(remapped[1].endTime - 4.0) < 1e-6)

        #expect(abs(remapped[2].startTime - 4.5) < 1e-6)
        #expect(abs(remapped[2].endTime - 8.0) < 1e-6)

        #expect(abs(remapped[3].startTime - 8.5) < 1e-6)
        #expect(abs(remapped[3].endTime - 9.5) < 1e-6)

        // Ensure a completely trimmed cue touching a boundary freeze is NOT resurrected.
        let boundaryCutMap = TimelineMap(
            sourceDuration: 10.0,
            trimRegions: [TrimRegion(startTime: 2.0, endTime: 5.0)],
            freezeFrames: [FreezeFrameSegment(sourceTime: 2.0, duration: 1.5)]
        )
        let cutOnly = boundaryCutMap.remapSubtitleCues([
            SubtitleCue(startTime: 2.0, endTime: 4.0, primaryText: "Inside cut touching freeze"),
        ])
        #expect(cutOnly.isEmpty)
    }

    @Test("preservesPitch(at:) resolves per-segment pitch across multiple segments, overlaps, cuts, and bounds")
    func preservesPitchAtSourceTime() {
        let map = TimelineMap(
            sourceDuration: 12.0,
            trimRegions: [
                TrimRegion(startTime: 9.0, endTime: 10.0),
            ],
            speedSegments: [
                // [1, 4): 2x, preservesPitch = false
                SpeedSegment(startTime: 1.0, endTime: 4.0, rate: 2.0, preservesPitch: false),
                // Overlaps [3, 6): later startTime wins -> [3, 6) has preservesPitch = true
                SpeedSegment(startTime: 3.0, endTime: 6.0, rate: 1.5, preservesPitch: true),
                // Same startTime as previous [6, 8) vs [6, 8): later array index wins -> preservesPitch = false
                SpeedSegment(startTime: 6.0, endTime: 8.0, rate: 2.0, preservesPitch: true),
                SpeedSegment(startTime: 6.0, endTime: 8.0, rate: 2.5, preservesPitch: false),
            ],
            freezeFrames: [
                FreezeFrameSegment(sourceTime: 2.0, duration: 1.0),
            ]
        )

        // Outside speed segments -> defaults to true
        #expect(map.preservesPitch(at: 0.0) == true)
        #expect(map.preservesPitch(at: 0.5) == true)
        #expect(map.preservesPitch(at: 8.5) == true)
        #expect(map.preservesPitch(at: 11.0) == true)

        // Inside first non-overlapped speed segment [1, 3) (including around freeze at 2.0) -> false
        #expect(map.preservesPitch(at: 1.0) == false)
        #expect(map.preservesPitch(at: 1.5) == false)
        #expect(map.preservesPitch(at: 2.0) == false)
        #expect(map.preservesPitch(at: 2.99) == false)

        // Overlap winner [3, 6) has preservesPitch = true
        #expect(map.preservesPitch(at: 3.0) == true)
        #expect(map.preservesPitch(at: 4.5) == true)
        #expect(map.preservesPitch(at: 5.99) == true)

        // Tie-breaker winner [6, 8) has preservesPitch = false
        #expect(map.preservesPitch(at: 6.0) == false)
        #expect(map.preservesPitch(at: 7.5) == false)
        #expect(map.preservesPitch(at: 8.0) == true)

        // Inside trimmed region, past end, negative, or empty map -> defaults to true
        #expect(map.preservesPitch(at: 9.5) == true)
        #expect(map.preservesPitch(at: -1.0) == true)
        #expect(map.preservesPitch(at: 12.0) == true)
        #expect(map.preservesPitch(at: 15.0) == true)
        #expect(TimelineMap(sourceDuration: 0).preservesPitch(at: 0.0) == true)
    }
}
