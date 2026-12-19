// Packages/EditorKit/Tests/EditorKitTests/CursorSmootherTests.swift

import Foundation
import Testing
@testable import EditorKit
import EffectsKit

@Suite("CursorSmoother")
struct CursorSmootherTests {

    // MARK: - Helper

    private func makeTelemetry() -> CursorTelemetryData {
        CursorTelemetryData(
            recordingAreaWidth: 1280,
            recordingAreaHeight: 720,
            events: [
                CursorEvent(timestamp: 0.0, x: 0.1, y: 0.1, type: .move),
                CursorEvent(timestamp: 0.5, x: 0.5, y: 0.5, type: .move),
                CursorEvent(timestamp: 1.0, x: 0.5, y: 0.5, type: .leftClick),
                CursorEvent(timestamp: 1.5, x: 0.9, y: 0.9, type: .move),
                CursorEvent(timestamp: 2.0, x: 0.9, y: 0.1, type: .move),
            ]
        )
    }

    // MARK: - Raw position tests

    @Test("Raw position interpolates linearly between events")
    func rawPositionInterpolatesLinearly() {
        let telemetry = CursorTelemetryData(
            recordingAreaWidth: 1280,
            recordingAreaHeight: 720,
            events: [
                CursorEvent(timestamp: 0.0, x: 0.1, y: 0.1, type: .move),
                CursorEvent(timestamp: 0.1, x: 0.5, y: 0.5, type: .move),
            ]
        )
        let smoother = CursorSmoother(
            telemetry: telemetry,
            config: .smooth
        )
        // At t=0.05: midpoint between (0.1,0.1) at t=0.0 and (0.5,0.5) at t=0.1
        // fraction = (0.05 - 0.0) / (0.1 - 0.0) = 0.5
        // x = 0.1 + 0.5*(0.5-0.1) = 0.3, y = 0.1 + 0.5*(0.5-0.1) = 0.3
        let pos = smoother.rawPosition(at: 0.05)
        #expect(abs(pos.x - 0.3) < 1e-10)
        #expect(abs(pos.y - 0.3) < 1e-10)
    }

    @Test("Raw position holds steady across long telemetry gaps")
    func rawPositionHoldsAcrossLongGap() {
        let telemetry = CursorTelemetryData(
            recordingAreaWidth: 1280,
            recordingAreaHeight: 720,
            events: [
                CursorEvent(timestamp: 0.0, x: 0.2, y: 0.2, type: .move),
                CursorEvent(timestamp: 2.0, x: 0.8, y: 0.8, type: .move),
            ]
        )

        let smoother = CursorSmoother(
            telemetry: telemetry,
            config: .smooth
        )

        let pos = smoother.rawPosition(at: 1.0)
        #expect(abs(pos.x - 0.2) < 1e-10)
        #expect(abs(pos.y - 0.2) < 1e-10)
    }

    @Test("Raw position clamps before first event")
    func rawPositionClampsBeforeFirst() {
        let smoother = CursorSmoother(
            telemetry: makeTelemetry(),
            config: .smooth
        )
        let pos = smoother.rawPosition(at: -1.0)
        #expect(abs(pos.x - 0.1) < 1e-10)
        #expect(abs(pos.y - 0.1) < 1e-10)
    }

    @Test("Raw position clamps after last event")
    func rawPositionClampsAfterLast() {
        let smoother = CursorSmoother(
            telemetry: makeTelemetry(),
            config: .smooth
        )
        let pos = smoother.rawPosition(at: 99.0)
        #expect(abs(pos.x - 0.9) < 1e-10)
        #expect(abs(pos.y - 0.1) < 1e-10)
    }

    // MARK: - Smoothed timeline tests

    @Test("Smoothing rounds off a sharp turn")
    func smoothingRoundsOffSharpTurn() {
        let smoother = CursorSmoother(
            telemetry: makeTelemetry(),
            config: .smooth        // enabled = true
        )
        let timeline = smoother.buildSmoothedTimeline(fps: 60, duration: 2.0)
        let raw = smoother.rawPosition(at: 0.5)
        let smoothed = timeline.position(at: 0.5)
        // The path turns sharply at t=0.5; the smoothed path cuts the corner.
        let distanceX = abs(smoothed.x - raw.x)
        let distanceY = abs(smoothed.y - raw.y)
        #expect(distanceX > 1e-4 || distanceY > 1e-4)
    }

    @Test("Smoothed timeline has expected sample count")
    func smoothedTimelineHasExpectedSampleCount() {
        let smoother = CursorSmoother(
            telemetry: makeTelemetry(),
            config: .smooth
        )
        // 2.0 seconds at 60 fps: samples at t = 0, 1/60, 2/60, ..., 120/60
        // count = floor(2.0 / (1/60)) + 1 = floor(120.0) + 1 = 121
        let timeline = smoother.buildSmoothedTimeline(fps: 60, duration: 2.0)
        #expect(timeline.sampleCount == 121)
    }

    @Test("Click events are preserved")
    func clickEventsArePreserved() {
        let smoother = CursorSmoother(
            telemetry: makeTelemetry(),
            config: .smooth
        )
        let clicks = smoother.clickEvents()
        // Only one leftClick at t=1.0 in the test telemetry
        #expect(clicks.count == 1)
        #expect(clicks[0].type == .leftClick)
        #expect(abs(clicks[0].timestamp - 1.0) < 1e-10)
    }

    @Test("Disabled smoothing returns raw positions")
    func disabledSmoothingReturnsRawPositions() {
        var disabledConfig = CursorSmoothingConfig.smooth
        disabledConfig.enabled = false

        let smoother = CursorSmoother(
            telemetry: makeTelemetry(),
            config: disabledConfig
        )
        let timeline = smoother.buildSmoothedTimeline(fps: 60, duration: 2.0)

        // Every sample in the timeline must exactly match rawPosition at that time.
        let dt = 1.0 / 60.0
        for i in 0..<timeline.sampleCount {
            let t = Double(i) * dt
            let raw      = smoother.rawPosition(at: t)
            let smoothed = timeline.position(at: t)
            #expect(abs(smoothed.x - raw.x) < 1e-10,
                    "x mismatch at sample \(i) (t=\(t)): smoothed=\(smoothed.x) raw=\(raw.x)")
            #expect(abs(smoothed.y - raw.y) < 1e-10,
                    "y mismatch at sample \(i) (t=\(t)): smoothed=\(smoothed.y) raw=\(raw.y)")
        }
    }

    @Test("Smoothing doesn't trail a cursor moving at a steady speed", arguments: [
        CursorSmoothingConfig.snappy, .smooth, .floaty,
    ])
    func noLagOnSteadyMotion(config: CursorSmoothingConfig) {
        let events = (0...240).map { i in
            let t = Double(i) / 60
            return CursorEvent(timestamp: t, x: 0.1 + 0.2 * t, y: 0.8 - 0.15 * t, type: .move)
        }
        let smoother = CursorSmoother(
            telemetry: CursorTelemetryData(recordingAreaWidth: 1280, recordingAreaHeight: 720, events: events),
            config: config
        )
        let timeline = smoother.buildSmoothedTimeline(fps: 60, duration: 4.0)
        for t in stride(from: 1.5, through: 2.5, by: 0.25) {
            let raw = smoother.rawPosition(at: t)
            let smoothed = timeline.position(at: t)
            #expect(abs(smoothed.x - raw.x) < 0.001 && abs(smoothed.y - raw.y) < 0.001, "lag at \(t)")
        }
    }

    @Test("SortedCursorTelemetry sorts out-of-order events once and matches CursorSmoother output")
    func presortedTelemetryMatchesStandardSmoother() {
        let unsortedEvents: [CursorEvent] = [
            CursorEvent(timestamp: 1.5, x: 0.9, y: 0.9, type: .move),
            CursorEvent(timestamp: 0.0, x: 0.1, y: 0.1, type: .move),
            CursorEvent(timestamp: 2.0, x: 0.9, y: 0.1, type: .move),
            CursorEvent(timestamp: 1.0, x: 0.5, y: 0.5, type: .leftClick),
            CursorEvent(timestamp: 0.5, x: 0.5, y: 0.5, type: .move),
        ]
        #expect(!SortedCursorTelemetry.isSortedByTimestamp(unsortedEvents))

        let unsortedData = CursorTelemetryData(
            recordingAreaWidth: 1280,
            recordingAreaHeight: 720,
            events: unsortedEvents
        )
        let sortedSnapshot = SortedCursorTelemetry(telemetry: unsortedData)
        #expect(SortedCursorTelemetry.isSortedByTimestamp(sortedSnapshot.events))

        let baselineTimeline = CursorSmoother(telemetry: makeTelemetry(), config: .smooth)
            .buildSmoothedTimeline(fps: 60, duration: 2.0)
        let fromSortedTelemetry = CursorSmoother(sortedTelemetry: sortedSnapshot, config: .smooth)
            .buildSmoothedTimeline(fps: 60, duration: 2.0)
        let fromUnsortedTelemetry = CursorSmoother(telemetry: unsortedData, config: .smooth)
            .buildSmoothedTimeline(fps: 60, duration: 2.0)

        #expect(fromSortedTelemetry.sampleCount == baselineTimeline.sampleCount)
        for i in 0..<baselineTimeline.sampleCount {
            let t = Double(i) / 60.0
            let a = baselineTimeline.position(at: t)
            let b = fromSortedTelemetry.position(at: t)
            let c = fromUnsortedTelemetry.position(at: t)
            #expect(abs(a.x - b.x) < 1e-12 && abs(a.y - b.y) < 1e-12)
            #expect(abs(a.x - c.x) < 1e-12 && abs(a.y - c.y) < 1e-12)
        }
    }

    // MARK: - Cross-cut smoothing tests

    @Test("TimelineMap cross-cut smoothing bridges pre-cut and post-cut cursor over 180ms without teleporting")
    func crossCutTimelineMapBridgesSmoothly() {
        // Source 0..2s: cursor steady at (0.1, 0.1)
        // Source 2..5s (CUT): wild excursion to (0.98, 0.02) that must never leak out
        // Source 5..7s: cursor steady at (0.9, 0.9)
        var events: [CursorEvent] = []
        for i in 0...120 {
            let t = Double(i) / 60.0
            events.append(CursorEvent(timestamp: t, x: 0.1, y: 0.1, type: .move))
        }
        events.append(CursorEvent(timestamp: 3.5, x: 0.98, y: 0.02, type: .move))
        for i in 300...420 {
            let t = Double(i) / 60.0
            events.append(CursorEvent(timestamp: t, x: 0.9, y: 0.9, type: .move))
        }

        let telemetry = CursorTelemetryData(recordingAreaWidth: 1280, recordingAreaHeight: 720, events: events)
        let smoother = CursorSmoother(telemetry: telemetry, config: .smooth)
        let map = TimelineMap(
            sourceDuration: 7.0,
            trimRegions: [TrimRegion(startTime: 2.0, endTime: 5.0)]
        )
        #expect(abs(map.outputDuration - 4.0) < 1e-9)
        #expect(map.cutBoundariesInOutputTime == [2.0])

        let bridged = smoother.buildSmoothedTimeline(fps: 60, timelineMap: map)
        let unbridged = smoother.buildSmoothedTimeline(fps: 60, timelineMap: map, cutTransitionDuration: 0)

        // Unbridged has a huge single-frame jump across t=2.0 (~0.8 per axis).
        let unbridgedBefore = unbridged.position(at: 2.0 - 1.0 / 60.0)
        let unbridgedAt = unbridged.position(at: 2.0)
        #expect(abs(unbridgedAt.x - unbridgedBefore.x) > 0.7)

        // Bridged smoothly passes near midpoint (0.5, 0.5) at the cut seam t=2.0.
        let atCut = bridged.position(at: 2.0)
        #expect(abs(atCut.x - 0.5) < 0.03)
        #expect(abs(atCut.y - 0.5) < 0.03)

        // Outside the 180ms window ([1.91, 2.09]), positions settle cleanly to pre-cut and post-cut values
        // and the discarded (0.98, 0.02) telemetry never leaks in.
        let wellBefore = bridged.position(at: 1.5)
        let wellAfter = bridged.position(at: 2.5)
        #expect(abs(wellBefore.x - 0.1) < 1e-4 && abs(wellBefore.y - 0.1) < 1e-4)
        #expect(abs(wellAfter.x - 0.9) < 1e-4 && abs(wellAfter.y - 0.9) < 1e-4)

        // Every adjacent 60fps frame step across the entire output timeline is smoothly bounded.
        var maxStep = 0.0
        for i in 1..<bridged.sampleCount {
            let pPrev = bridged.position(at: Double(i - 1) / 60.0)
            let pCurr = bridged.position(at: Double(i) / 60.0)
            let step = hypot(pCurr.x - pPrev.x, pCurr.y - pPrev.y)
            maxStep = max(maxStep, step)
        }
        #expect(maxStep < 0.20, "Unexpected cursor teleport across cut: maxStep=\(maxStep)")
    }

    @Test("TimelineMap cursor smoothing honors speed segments and holds position steady during freeze frames")
    func crossCutHonorsSpeedAndFreezeFrames() {
        // Linear motion x(t) = 0.1 + 0.1 * t for t in [0, 6]
        let events = (0...360).map { i -> CursorEvent in
            let t = Double(i) / 60.0
            return CursorEvent(timestamp: t, x: 0.1 + 0.1 * t, y: 0.5, type: .move)
        }
        let telemetry = CursorTelemetryData(recordingAreaWidth: 1280, recordingAreaHeight: 720, events: events)
        let smoother = CursorSmoother(telemetry: telemetry, config: .snappy)

        // Freeze at source 2.0 for 1.5s, speed 2x over [3.0, 6.0].
        let map = TimelineMap(
            sourceDuration: 6.0,
            speedSegments: [SpeedSegment(startTime: 3.0, endTime: 6.0, rate: 2.0)],
            freezeFrames: [FreezeFrameSegment(sourceTime: 2.0, duration: 1.5)]
        )
        // Video [0,2] -> out [0,2]; Freeze 2.0 -> out [2,3.5]; Video [2,3]@1x -> out [3.5,4.5]; Video [3,6]@2x -> out [4.5,6.0]
        let timeline = smoother.buildSmoothedTimeline(fps: 60, timelineMap: map)
        #expect(abs(timeline.duration - 6.0) < 1e-9)

        // During the middle of the freeze frame (out 2.4 .. 3.1), cursor holds near x(2.0) = 0.3
        let freezeEarly = timeline.position(at: 2.5)
        let freezeLate = timeline.position(at: 3.0)
        #expect(abs(freezeEarly.x - 0.3) < 0.01)
        #expect(abs(freezeLate.x - 0.3) < 0.01)
        #expect(abs(freezeLate.x - freezeEarly.x) < 0.005)

        // Inside 2x speed region: out 5.25 -> source 4.5 -> x = 0.55
        let fastMid = timeline.position(at: 5.25)
        #expect(abs(fastMid.x - 0.55) < 0.02)
    }

    @Test("Source-time keptRanges smoothing matches position across cut seam so AVPlayer jumps stay seamless")
    func keptRangesSourceTimeContinuity() {
        var events: [CursorEvent] = []
        for i in 0...120 {
            events.append(CursorEvent(timestamp: Double(i) / 60.0, x: 0.15, y: 0.25, type: .move))
        }
        for i in 300...420 {
            events.append(CursorEvent(timestamp: Double(i) / 60.0, x: 0.85, y: 0.75, type: .move))
        }

        let telemetry = CursorTelemetryData(recordingAreaWidth: 1280, recordingAreaHeight: 720, events: events)
        let smoother = CursorSmoother(telemetry: telemetry, config: .smooth)
        let kept = TrimRegion.keptRanges(duration: 7.0, removing: [TrimRegion(startTime: 2.0, endTime: 5.0)])

        let timeline = smoother.buildSmoothedTimeline(fps: 60, duration: 7.0, keptRanges: kept)

        // Position at the end of kept[0] (t = 2.0) must match start of kept[1] (t = 5.0)
        let preSeam = timeline.position(at: 2.0)
        let postSeam = timeline.position(at: 5.0)
        #expect(abs(preSeam.x - postSeam.x) < 1e-3)
        #expect(abs(preSeam.y - postSeam.y) < 1e-3)
        #expect(abs(preSeam.x - 0.5) < 0.03)
        #expect(abs(preSeam.y - 0.5) < 0.03)

        // Far from cut, cursor stays at pre-cut and post-cut locations
        #expect(abs(timeline.position(at: 1.0).x - 0.15) < 1e-4)
        #expect(abs(timeline.position(at: 6.0).x - 0.85) < 1e-4)
    }
}
