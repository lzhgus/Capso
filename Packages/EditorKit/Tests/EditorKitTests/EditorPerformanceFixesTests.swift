// Packages/EditorKit/Tests/EditorKitTests/EditorPerformanceFixesTests.swift

import CoreGraphics
import CoreImage
import EffectsKit
import Foundation
import Testing
@testable import EditorKit

@Suite("EditorPerformanceFixes")
struct EditorPerformanceFixesTests {

    private func makeTestImage(width: Int, height: Int, color: CIColor = .white) -> CIImage {
        CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    // MARK: - P1-15: BoundedCache Byte Budget & Shrinking

    @Test("BoundedCache enforces maxCost byte budget with LRU eviction and oversized-entry guard")
    func boundedCacheByteBudget() {
        let cache = BoundedCache<String, String>(maxEntries: 10, maxCost: 100)

        #expect(cache.value(for: "a", cost: { _ in 40 }) { "A" } == "A")
        #expect(cache.value(for: "b", cost: { _ in 40 }) { "B" } == "B")
        #expect(cache.totalCostBytes() == 80)
        #expect(cache.stats().count == 2)

        // Touch "a" so "b" becomes LRU.
        #expect(cache.value(for: "a", cost: { _ in 40 }) { "A2" } == "A")

        // Adding "c" (40 bytes) exceeds 100 -> evicts LRU ("b"), keeping "a" + "c" = 80 bytes.
        #expect(cache.value(for: "c", cost: { _ in 40 }) { "C" } == "C")
        #expect(cache.totalCostBytes() == 80)
        #expect(cache.stats().count == 2)

        // Oversized single entry (> maxCost) returns created value without evicting existing items.
        #expect(cache.value(for: "huge", cost: { _ in 150 }) { "HUGE" } == "HUGE")
        #expect(cache.totalCostBytes() == 80)
        #expect(cache.stats().count == 2)

        // Trim to 40 bytes leaves only the most recent entry ("c").
        cache.trim(toCost: 40)
        #expect(cache.totalCostBytes() == 40)
        #expect(cache.stats().count == 1)

        // Trim to 0 clears all entries.
        cache.trim(toCost: 0)
        #expect(cache.totalCostBytes() == 0)
        #expect(cache.stats().count == 0)
    }

    @Test("DeviceFrameRenderer and SubtitleRenderer honor byte budgets and shrinkCache")
    func rendererByteBudgetAndShrink() {
        let deviceRenderer = DeviceFrameRenderer(maxCacheEntries: 16, maxCacheCostBytes: 4 * 1024 * 1024)
        let content = makeTestImage(width: 400, height: 240, color: .blue)
        _ = deviceRenderer.composite(content: content, style: DeviceFrameStyle(kind: .macOSWindow, appearance: .dark), scale: 1.0)
        let costAfterOne = deviceRenderer.cacheCostBytes()
        #expect(costAfterOne > 0)
        #expect(costAfterOne <= 4 * 1024 * 1024)

        deviceRenderer.shrinkCache(toCostBytes: 0)
        #expect(deviceRenderer.cacheCostBytes() == 0)
        #expect(deviceRenderer.cacheStats().count == 0)

        let subtitleRenderer = SubtitleRenderer(maxCacheEntries: 16, maxCacheCostBytes: 4 * 1024 * 1024)
        let cue = SubtitleCue(startTime: 0, endTime: 2, primaryText: "Budget test subtitle")
        _ = subtitleRenderer.render(cue: cue, style: .default, canvasSize: CGSize(width: 1280, height: 720), scale: 1.0)
        #expect(subtitleRenderer.cacheCostBytes() > 0)
        #expect(subtitleRenderer.cacheCostBytes() <= 4 * 1024 * 1024)

        subtitleRenderer.shrinkCache(toCostBytes: 0)
        #expect(subtitleRenderer.cacheCostBytes() == 0)
        #expect(subtitleRenderer.cacheStats().count == 0)
    }

    // MARK: - P1-16: CursorSmoother Linear Backfill & Cancellation

    @Test("CursorSmoother keptRanges monotonic backfill matches leading, interior, and trailing cut semantics")
    func cursorSmootherLinearBackfillSemantics() throws {
        let events: [CursorEvent] = (0...100).map { i in
            let t = Double(i) * 0.1
            return CursorEvent(timestamp: t, x: Double(i) / 100.0, y: 1.0 - Double(i) / 100.0, type: .move)
        }
        let telemetry = CursorTelemetryData(recordingAreaWidth: 1000, recordingAreaHeight: 1000, events: events)
        let keptRanges = [
            TrimRegion.TimeRange(start: 1.0, end: 3.0),
            TrimRegion.TimeRange(start: 5.0, end: 7.0),
            TrimRegion.TimeRange(start: 8.0, end: 9.0),
        ]

        // Smoothing disabled: raw positions held strictly at range boundaries across cuts.
        let unsmoothed = CursorSmoother(telemetry: telemetry, config: CursorSmoothingConfig(enabled: false))
        let rawTimeline = try unsmoothed.buildSmoothedTimelineCancellable(fps: 60, duration: 10.0, keptRanges: keptRanges)
        #expect(rawTimeline.sampleCount == 601)

        // Before first kept range (t = 0.5 < 1.0): holds position at start of first range (t = 1.0 -> x = 0.1).
        let beforeFirst = rawTimeline.position(at: 0.5)
        #expect(abs(beforeFirst.x - 0.1) < 0.02)

        // Inside first kept range (t = 2.0 -> x = 0.2).
        let insideFirst = rawTimeline.position(at: 2.0)
        #expect(abs(insideFirst.x - 0.2) < 0.02)

        // In cut gap between [1, 3] and [5, 7] (t = 4.0): holds end of [1, 3] (t = 3.0 -> x = 0.3).
        let inGap1 = rawTimeline.position(at: 4.0)
        #expect(abs(inGap1.x - 0.3) < 0.02)

        // After last kept range (t = 9.5 > 9.0): holds end of [8, 9] (t = 9.0 -> x = 0.9).
        let afterLast = rawTimeline.position(at: 9.5)
        #expect(abs(afterLast.x - 0.9) < 0.02)

        // Smoothing enabled with many cuts (200 ranges over 120s) runs cleanly and smoothly.
        let manyEvents: [CursorEvent] = (0...1200).map { i in
            let t = Double(i) * 0.1
            return CursorEvent(timestamp: t, x: sin(t) * 0.4 + 0.5, y: cos(t) * 0.4 + 0.5, type: .move)
        }
        let manyRanges: [TrimRegion.TimeRange] = (0..<200).map { i in
            let start = Double(i) * 0.6
            return TrimRegion.TimeRange(start: start, end: start + 0.4)
        }
        let smoothSmoother = CursorSmoother(
            telemetry: CursorTelemetryData(recordingAreaWidth: 1000, recordingAreaHeight: 1000, events: manyEvents),
            config: .smooth
        )
        let smoothTimeline = try smoothSmoother.buildSmoothedTimelineCancellable(fps: 60, duration: 120.0, keptRanges: manyRanges)
        #expect(smoothTimeline.sampleCount == 7201)
        let midPos = smoothTimeline.position(at: 60.0)
        #expect(midPos.x.isFinite && midPos.y.isFinite)
    }

    @Test("CursorSmoother cancellable overloads throw CancellationError promptly")
    func cursorSmootherCancellation() {
        let events: [CursorEvent] = (0...500).map { i in
            CursorEvent(timestamp: Double(i) * 0.1, x: Double(i) / 500.0, y: 0.5, type: .move)
        }
        let smoother = CursorSmoother(
            telemetry: CursorTelemetryData(recordingAreaWidth: 1000, recordingAreaHeight: 1000, events: events),
            config: .smooth
        )

        // Immediate cancellation on basic overload.
        #expect(throws: CancellationError.self) {
            _ = try smoother.buildSmoothedTimelineCancellable(fps: 60, duration: 50.0, isCancelled: { true })
        }

        // Mid-loop cancellation on keptRanges overload.
        var polls = 0
        #expect(throws: CancellationError.self) {
            _ = try smoother.buildSmoothedTimelineCancellable(
                fps: 60,
                duration: 50.0,
                keptRanges: [
                    TrimRegion.TimeRange(start: 0, end: 20),
                    TrimRegion.TimeRange(start: 25, end: 50),
                ],
                isCancelled: {
                    polls += 1
                    return polls > 3
                }
            )
        }
    }

    // MARK: - P1-17: TimelineMap Source-Time Index

    @Test("TimelineMap playbackParameters resolves rate and preservesPitch together via source-time index")
    func timelineMapSourceTimeIndex() {
        let trim = TrimRegion(startTime: 4.0, endTime: 6.0)
        let speed1 = SpeedSegment(startTime: 1.0, endTime: 4.0, rate: 2.0, preservesPitch: false)
        let speed2 = SpeedSegment(startTime: 3.0, endTime: 8.0, rate: 0.5, preservesPitch: true)
        let freeze1 = FreezeFrameSegment(sourceTime: 2.0, duration: 1.0)
        let freeze2 = FreezeFrameSegment(sourceTime: 2.0, duration: 0.5)
        let trimmedFreeze = FreezeFrameSegment(sourceTime: 5.0, duration: 1.0)

        let map = TimelineMap(
            sourceDuration: 10.0,
            trimRegions: [trim],
            speedSegments: [speed1, speed2],
            freezeFrames: [freeze1, freeze2, trimmedFreeze]
        )

        let probes: [TimeInterval] = [0.0, 0.5, 1.0, 2.0, 2.999, 3.0, 3.5, 4.0, 5.0, 6.0, 7.0, 8.0, 9.5, 10.0]
        for t in probes {
            let params = map.playbackParameters(at: t)
            #expect(params.preservesPitch == map.preservesPitch(at: t))
        }

        // Exact expected values:
        #expect(map.playbackParameters(at: 0.5) == .init(rate: 1.0, preservesPitch: true))
        #expect(map.playbackParameters(at: 2.0) == .init(rate: 2.0, preservesPitch: false))
        #expect(map.playbackParameters(at: 3.5) == .init(rate: 0.5, preservesPitch: true))
        #expect(map.playbackParameters(at: 5.0) == .init(rate: 1.0, preservesPitch: true)) // inside trim
        #expect(map.playbackParameters(at: 7.0) == .init(rate: 0.5, preservesPitch: true))
        #expect(map.playbackParameters(at: 9.0) == .init(rate: 1.0, preservesPitch: true))

        // Same-timestamp freezes preserve original order and excludedIDs semantics; trimmed freeze excluded.
        #expect(map.freezeSegment(at: 2.0)?.id == freeze1.id)
        #expect(map.freezeSegment(at: 2.0, excluding: [freeze1.id])?.id == freeze2.id)
        #expect(map.freezeSegment(at: 2.0, excluding: [freeze1.id, freeze2.id]) == nil)
        #expect(map.freezeSegment(at: 5.0) == nil)
        #expect(map.crossedFreezeSegment(from: 1.5, to: 2.0)?.id == freeze1.id)
        #expect(map.crossedFreezeSegment(from: 1.5, to: 2.0, excluding: [freeze1.id])?.id == freeze2.id)
        #expect(map.crossedFreezeSegment(from: 4.5, to: 5.5) == nil)
    }

    // MARK: - P2-Ed-2: SubtitleTimelineIndex

    @Test("SubtitleTimelineIndex matches first-match semantics for sorted, touching, zero-length, overlapping, and unsorted cues")
    func subtitleTimelineIndexSemantics() {
        // 1. Sorted non-overlapping with touching closed endpoints + zero-length cue.
        let c1 = SubtitleCue(startTime: 0.0, endTime: 2.0, primaryText: "First")
        let c2 = SubtitleCue(startTime: 2.0, endTime: 2.0, primaryText: "ZeroLen")
        let c3 = SubtitleCue(startTime: 2.0, endTime: 4.0, primaryText: "Second")
        let c4 = SubtitleCue(startTime: 6.0, endTime: 8.0, primaryText: "Third")
        let sortedCues = [c1, c2, c3, c4]
        let sortedIndex = SubtitleTimelineIndex(cues: sortedCues)
        #expect(sortedIndex.isSortedNonOverlapping)

        // At touching boundary t = 2.0, c1 must win (matching first(where:)).
        #expect(sortedIndex.cue(at: 2.0)?.id == c1.id)
        #expect(sortedIndex.cue(at: 2.0001)?.id == c3.id)
        #expect(sortedIndex.cue(at: 5.0) == nil)
        #expect(sortedIndex.cue(at: -0.1) == nil)
        #expect(sortedIndex.cue(at: 8.1) == nil)
        #expect(sortedIndex.cue(at: .nan) == nil)

        // Verify forward, backward, and random seeks with Cursor match first(where:) identically.
        var cursor = SubtitleTimelineIndex.Cursor()
        let denseTimes = stride(from: -0.5, through: 9.0, by: 0.25).map { $0 }
        for t in denseTimes + denseTimes.reversed() + [2.0, 6.0, 0.0, 8.0, 4.0, 2.0] {
            let expected = sortedCues.first(where: { $0.contains(t) })
            #expect(sortedIndex.cue(at: t)?.id == expected?.id)
            #expect(sortedIndex.cue(at: t, cursor: &cursor)?.id == expected?.id)
        }

        // 2. Overlapping cues preserve exact array first-match priority.
        let o1 = SubtitleCue(startTime: 1.0, endTime: 5.0, primaryText: "Outer")
        let o2 = SubtitleCue(startTime: 2.0, endTime: 4.0, primaryText: "Inner")
        let o3 = SubtitleCue(startTime: 4.0, endTime: 7.0, primaryText: "Tail")
        let overlappingCues = [o1, o2, o3]
        let overlapIndex = SubtitleTimelineIndex(cues: overlappingCues)
        #expect(!overlapIndex.isSortedNonOverlapping)
        var overlapCursor = SubtitleTimelineIndex.Cursor()
        for t in denseTimes {
            let expected = overlappingCues.first(where: { $0.contains(t) })
            #expect(overlapIndex.cue(at: t)?.id == expected?.id)
            #expect(overlapIndex.cue(at: t, cursor: &overlapCursor)?.id == expected?.id)
        }

        // 3. Unsorted cues preserve exact array first-match priority.
        let u1 = SubtitleCue(startTime: 5.0, endTime: 8.0, primaryText: "LaterFirst")
        let u2 = SubtitleCue(startTime: 1.0, endTime: 6.0, primaryText: "EarlierSecond")
        let unsortedCues = [u1, u2]
        let unsortedIndex = SubtitleTimelineIndex(cues: unsortedCues)
        #expect(!unsortedIndex.isSortedNonOverlapping)
        var unsortedCursor = SubtitleTimelineIndex.Cursor()
        for t in denseTimes {
            let expected = unsortedCues.first(where: { $0.contains(t) })
            #expect(unsortedIndex.cue(at: t)?.id == expected?.id)
            #expect(unsortedIndex.cue(at: t, cursor: &unsortedCursor)?.id == expected?.id)
        }
        // At t = 5.5 both u1 and u2 contain it; u1 is earlier in the array so u1 must win.
        #expect(unsortedIndex.cue(at: 5.5)?.id == u1.id)
    }

    @Test("SubtitleTimelineIndex.replacingCuesPreservingTiming updates cue text while keeping timing index and cursor valid")
    func subtitleTimelineIndexReplacingCuesPreservingTiming() {
        let c1 = SubtitleCue(startTime: 0.5, endTime: 2.0, primaryText: "Hello")
        let c2 = SubtitleCue(startTime: 3.0, endTime: 5.0, primaryText: "World")
        let index = SubtitleTimelineIndex(cues: [c1, c2])
        #expect(index.isSortedNonOverlapping)

        var cursor = SubtitleTimelineIndex.Cursor()
        #expect(index.cue(at: 3.5, cursor: &cursor)?.primaryText == "World")

        var updatedC2 = c2
        updatedC2.primaryText = "Updated World"
        updatedC2.secondaryText = "更新后的世界"
        let updatedIndex = index.replacingCuesPreservingTiming([c1, updatedC2])

        #expect(updatedIndex.isSortedNonOverlapping == index.isSortedNonOverlapping)
        #expect(updatedIndex.cue(at: 3.5, cursor: &cursor)?.primaryText == "Updated World")
        #expect(updatedIndex.cue(at: 3.5)?.secondaryText == "更新后的世界")
        #expect(updatedIndex.cue(at: 1.0)?.primaryText == "Hello")
        #expect(updatedIndex.cue(at: 2.5) == nil)
    }

    @Test("FrameCompositor forwards geometry properties directly from Layout")
    func frameCompositorForwardsLayoutProperties() {
        let style = BackgroundStyle(enabled: true, padding: 32, cornerRadius: 16, shadowEnabled: false)
        let crop = NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        let layout = FrameCompositor.Layout(
            sourceSize: CGSize(width: 1920, height: 1080),
            backgroundStyle: style,
            outputScale: 0.5,
            cropRect: crop,
            aspectRatio: .ratio16x9,
            deviceFrame: DeviceFrameStyle(kind: .macOSWindow, appearance: .dark)
        )
        let compositor = FrameCompositor(layout: layout, backgroundStyle: style, aspectRatio: .ratio16x9)
        #expect(compositor.outputSize == layout.outputSize)
        #expect(compositor.logicalOutputSize == layout.logicalOutputSize)
        #expect(compositor.normalizedVideoContentRect == layout.normalizedVideoContentRect)
        #expect(compositor.debugFrameRect == layout.frameRect)
        #expect(compositor.debugCroppedSourceRect == layout.croppedSourceRect)
    }

    @Test("TimelineSnapEngine binary-search sorted snapping matches unsorted scan")
    func timelineSnapEngineSortedBinarySearchParity() {
        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/snap.mov"),
            videoDuration: 30.0,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 1920, height: 1080)
        )
        project.markers = [
            RecordingMarker(time: 4.5),
            RecordingMarker(time: 12.25),
            RecordingMarker(time: 21.0),
        ]
        project.trimRegions = [TrimRegion(startTime: 8.0, endTime: 10.0)]
        project.speedSegments = [SpeedSegment(startTime: 15.0, endTime: 18.0, rate: 2.0)]

        let unsorted = TimelineSnapEngine.collectTargets(project: project, playheadTime: 6.0)
        let sorted = TimelineSnapEngine.collectSortedTargets(project: project, playheadTime: 6.0)
        #expect(sorted == unsorted.sorted())

        func referenceSnap(time candidateTime: TimeInterval) -> TimelineSnapEngine.SnapResult {
            let timeThreshold = (TimelineSnapEngine.defaultThresholdPoints / 600.0) * 30.0
            var bestTarget: TimeInterval?
            var bestDistance = timeThreshold
            for target in unsorted {
                let distance = abs(candidateTime - target)
                if distance <= bestDistance {
                    bestDistance = distance
                    bestTarget = target
                }
            }
            if let bestTarget {
                return TimelineSnapEngine.SnapResult(time: bestTarget, snappedTo: bestTarget)
            }
            return TimelineSnapEngine.SnapResult(time: candidateTime, snappedTo: nil)
        }

        func referenceSnapMoving(proposedStart: TimeInterval, segmentDuration: TimeInterval) -> TimelineSnapEngine.SnapResult {
            let clampedStart = max(0, min(30.0 - segmentDuration, proposedStart))
            let startSnap = referenceSnap(time: clampedStart)
            let endSnap = referenceSnap(time: clampedStart + segmentDuration)
            switch (startSnap.snappedTo, endSnap.snappedTo) {
            case (let s?, let e?):
                if abs(clampedStart - s) <= abs((clampedStart + segmentDuration) - e) {
                    return .init(time: max(0, min(30.0 - segmentDuration, s)), snappedTo: s)
                } else {
                    return .init(time: max(0, min(30.0 - segmentDuration, e - segmentDuration)), snappedTo: e)
                }
            case (let s?, nil):
                return .init(time: max(0, min(30.0 - segmentDuration, s)), snappedTo: s)
            case (nil, let e?):
                return .init(time: max(0, min(30.0 - segmentDuration, e - segmentDuration)), snappedTo: e)
            case (nil, nil):
                return .init(time: clampedStart, snappedTo: nil)
            }
        }

        for probe in stride(from: 0.0, through: 30.0, by: 0.13) {
            let expected = referenceSnap(time: probe)
            let actual = TimelineSnapEngine.snap(time: probe, sortedTargets: sorted, duration: 30.0, trackWidth: 600)
            #expect(actual == expected)

            let expectedMove = referenceSnapMoving(proposedStart: probe, segmentDuration: 2.0)
            let actualMove = TimelineSnapEngine.snapMovingSegment(
                proposedStart: probe,
                segmentDuration: 2.0,
                sortedTargets: sorted,
                timelineDuration: 30.0,
                trackWidth: 600
            )
            #expect(actualMove == expectedMove)
        }
    }
}
