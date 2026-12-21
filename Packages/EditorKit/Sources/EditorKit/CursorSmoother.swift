// Packages/EditorKit/Sources/EditorKit/CursorSmoother.swift

import Foundation
import EffectsKit

// MARK: - SmoothedCursorTimeline

/// A precomputed timeline of spring-smoothed cursor positions sampled at regular intervals.
///
/// Positions can be queried at arbitrary times via linear interpolation between adjacent samples.
public struct SmoothedCursorTimeline: Sendable {

    // MARK: - Internal storage

    let xs: [Double]
    let ys: [Double]

    // MARK: - Public properties

    /// The time interval between consecutive samples (1 / fps).
    public let sampleInterval: TimeInterval

    /// Total duration covered by this timeline in seconds.
    public let duration: TimeInterval

    /// Total number of precomputed samples.
    public var sampleCount: Int { xs.count }

    // MARK: - Init

    init(xs: [Double], ys: [Double], sampleInterval: TimeInterval, duration: TimeInterval) {
        self.xs = xs
        self.ys = ys
        self.sampleInterval = sampleInterval
        self.duration = duration
    }

    // MARK: - Interpolated lookup

    /// Returns the smoothed cursor position at an arbitrary time via linear interpolation.
    ///
    /// Time is clamped to `[0, duration]` before lookup.
    public func position(at time: TimeInterval) -> (x: Double, y: Double) {
        guard sampleCount > 0 else { return (0, 0) }
        if sampleCount == 1 { return (xs[0], ys[0]) }

        let clampedTime = min(max(time, 0), duration)
        let exactIndex  = clampedTime / sampleInterval
        let lower       = Int(exactIndex)

        // If exactly on the last sample (or beyond), return it directly.
        guard lower < sampleCount - 1 else {
            return (xs[sampleCount - 1], ys[sampleCount - 1])
        }

        let fraction = exactIndex - Double(lower)
        let x = xs[lower] + fraction * (xs[lower + 1] - xs[lower])
        let y = ys[lower] + fraction * (ys[lower + 1] - ys[lower])
        return (x, y)
    }
}

// MARK: - SortedCursorTelemetry

/// An immutable, timestamp-sorted snapshot of cursor telemetry events.
///
/// Sorting once off the main actor lets `CursorSmoother`, `CursorOverlayProvider`,
/// and `AutoZoomDetector` share the same ordered stream without repeating `O(N log N)` sorts.
public struct SortedCursorTelemetry: Sendable {
    public let recordingAreaWidth: Double
    public let recordingAreaHeight: Double
    public let events: [CursorEvent]

    public init(telemetry: CursorTelemetryData) {
        self.recordingAreaWidth = telemetry.recordingAreaWidth
        self.recordingAreaHeight = telemetry.recordingAreaHeight
        if Self.isSortedByTimestamp(telemetry.events) {
            self.events = telemetry.events
        } else {
            self.events = telemetry.events.sorted { $0.timestamp < $1.timestamp }
        }
    }

    public init(
        recordingAreaWidth: Double,
        recordingAreaHeight: Double,
        sortedEvents: [CursorEvent]
    ) {
        self.recordingAreaWidth = recordingAreaWidth
        self.recordingAreaHeight = recordingAreaHeight
        self.events = sortedEvents
    }

    public var telemetryData: CursorTelemetryData {
        CursorTelemetryData(
            recordingAreaWidth: recordingAreaWidth,
            recordingAreaHeight: recordingAreaHeight,
            events: events
        )
    }

    public static func isSortedByTimestamp(_ events: [CursorEvent]) -> Bool {
        guard events.count > 1 else { return true }
        for index in 1..<events.count {
            if events[index].timestamp < events[index - 1].timestamp {
                return false
            }
        }
        return true
    }
}

// MARK: - CursorSmoother

/// Applies spring-physics smoothing to raw cursor telemetry data.
///
/// Given a `CursorTelemetryData` instance (produced by `CursorTelemetry` during recording),
/// `CursorSmoother` can:
/// - Look up raw (unsmoothed) cursor positions at arbitrary times via binary search + lerp.
/// - Build a `SmoothedCursorTimeline` whose positions lag the raw cursor in a physically
///   plausible way — using `Spring2D` for independent X/Y spring simulation.
public final class CursorSmoother: Sendable {

    // MARK: - Stored properties

    private static let maxInterpolationGap: TimeInterval = 0.12

    /// Default Hermite transition window spanning a cut seam (180 ms total, 90 ms each side).
    public static let defaultCutTransitionDuration: TimeInterval = 0.18

    private let events: [CursorEvent]
    private let config: CursorSmoothingConfig

    // MARK: - Init

    public init(telemetry: CursorTelemetryData, config: CursorSmoothingConfig) {
        self.events = SortedCursorTelemetry.isSortedByTimestamp(telemetry.events)
            ? telemetry.events
            : telemetry.events.sorted { $0.timestamp < $1.timestamp }
        self.config = config
    }

    public init(sortedTelemetry: SortedCursorTelemetry, config: CursorSmoothingConfig) {
        self.events = sortedTelemetry.events
        self.config = config
    }

    public init(sortedEvents: [CursorEvent], config: CursorSmoothingConfig) {
        self.events = sortedEvents
        self.config = config
    }

    // MARK: - Raw position

    /// Returns the raw (unsmoothed) cursor position at `time`.
    ///
    /// - If `time` is before the first event, the first event's position is returned.
    /// - If `time` is after the last event, the last event's position is returned.
    /// - Short gaps are linearly interpolated to keep genuine motion smooth.
    /// - Long gaps are treated as stillness, so the previous position is held until
    ///   the next real event instead of inventing phantom cursor travel.
    public func rawPosition(at time: TimeInterval) -> (x: Double, y: Double) {
        let events = self.events

        guard !events.isEmpty else { return (0, 0) }
        if events.count == 1 { return (events[0].x, events[0].y) }

        // Clamp before first event.
        if time <= events[0].timestamp {
            return (events[0].x, events[0].y)
        }

        // Clamp after last event.
        let last = events[events.count - 1]
        if time >= last.timestamp {
            return (last.x, last.y)
        }

        // Binary search for the last event with timestamp ≤ time.
        var lo = 0
        var hi = events.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if events[mid].timestamp <= time {
                lo = mid
            } else {
                hi = mid
            }
        }

        let before = events[lo]
        let after  = events[hi]
        let span   = after.timestamp - before.timestamp

        // Avoid division by zero (duplicate timestamps).
        guard span > 0 else { return (before.x, before.y) }
        guard span <= Self.maxInterpolationGap else { return (before.x, before.y) }

        let t = (time - before.timestamp) / span
        return (
            before.x + t * (after.x - before.x),
            before.y + t * (after.y - before.y)
        )
    }

    // MARK: - Click events

    /// Returns all click events (`.leftClick` or `.rightClick`) from the telemetry data.
    public func clickEvents() -> [CursorEvent] {
        events.filter { $0.type == .leftClick || $0.type == .rightClick }
    }

    // MARK: - Smoothed timeline

    private static let cancellationCheckStride = 512

    /// Precomputes a `SmoothedCursorTimeline` by stepping through the recording at `1/fps`
    /// intervals and feeding the raw position as the target into a `Spring2D` simulator.
    ///
    /// When `config.enabled == false`, the raw positions are stored directly (no lag).
    ///
    /// - Parameters:
    ///   - fps: Sample rate for the output timeline (e.g. 60).
    ///   - duration: Total duration of the recording in seconds.
    /// - Returns: A `SmoothedCursorTimeline` ready for real-time or export playback.
    public func buildSmoothedTimeline(fps: Double, duration: TimeInterval) -> SmoothedCursorTimeline {
        buildSmoothedTimelineInternal(fps: fps, duration: duration, isCancelled: { false })
            ?? SmoothedCursorTimeline(xs: [], ys: [], sampleInterval: 1.0 / max(1.0, fps), duration: max(0, duration))
    }

    /// Cancellable counterpart to `buildSmoothedTimeline(fps:duration:)` that periodically polls
    /// `isCancelled` (defaults to `Task.isCancelled`) and throws `CancellationError` promptly.
    public func buildSmoothedTimelineCancellable(
        fps: Double,
        duration: TimeInterval,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) throws -> SmoothedCursorTimeline {
        guard let timeline = buildSmoothedTimelineInternal(fps: fps, duration: duration, isCancelled: isCancelled) else {
            throw CancellationError()
        }
        return timeline
    }

    private func buildSmoothedTimelineInternal(
        fps: Double,
        duration: TimeInterval,
        isCancelled: () -> Bool
    ) -> SmoothedCursorTimeline? {
        if isCancelled() { return nil }
        let dt = 1.0 / fps
        // Inclusive endpoint: 0, dt, 2*dt, …, duration  →  floor(duration/dt)+1 samples
        let count = Int((duration / dt).rounded(.down)) + 1

        var xs = [Double](repeating: 0, count: count)
        var ys = [Double](repeating: 0, count: count)

        let events = self.events
        var eventCursor = 0

        @inline(__always)
        func monotonicRawPosition(at time: TimeInterval) -> (x: Double, y: Double) {
            guard !events.isEmpty else { return (0, 0) }
            if events.count == 1 || time <= events[0].timestamp {
                return (events[0].x, events[0].y)
            }
            let lastIndex = events.count - 1
            if time >= events[lastIndex].timestamp {
                return (events[lastIndex].x, events[lastIndex].y)
            }
            while eventCursor + 1 < lastIndex && events[eventCursor + 1].timestamp <= time {
                eventCursor += 1
            }
            let before = events[eventCursor]
            let after = events[eventCursor + 1]
            let span = after.timestamp - before.timestamp
            guard span > 0, span <= Self.maxInterpolationGap else {
                return (before.x, before.y)
            }
            let t = (time - before.timestamp) / span
            return (
                before.x + t * (after.x - before.x),
                before.y + t * (after.y - before.y)
            )
        }

        if config.enabled {
            var spring = Spring2D(
                stiffness: config.stiffness,
                damping:   config.damping,
                mass:      config.mass
            )

            // Seed the spring at the first raw position so we don't start from (0,0).
            let seed = monotonicRawPosition(at: 0)
            spring.reset(x: seed.x, y: seed.y)

            for i in 0..<count {
                if (i & (Self.cancellationCheckStride - 1)) == 0, isCancelled() { return nil }
                let t = Double(i) * dt
                let raw = monotonicRawPosition(at: t)
                let pos = spring.step(towardX: raw.x, y: raw.y, deltaTime: dt)
                xs[i] = pos.x
                ys[i] = pos.y
            }

            // Run the same spring backwards over the result. The two passes'
            // delays cancel, so the smoothed cursor no longer trails the real one.
            spring.reset(x: xs[count - 1], y: ys[count - 1])
            for i in stride(from: count - 1, through: 0, by: -1) {
                if (i & (Self.cancellationCheckStride - 1)) == 0, isCancelled() { return nil }
                let pos = spring.step(towardX: xs[i], y: ys[i], deltaTime: dt)
                xs[i] = pos.x
                ys[i] = pos.y
            }
        } else {
            // Smoothing disabled: copy raw positions verbatim.
            for i in 0..<count {
                if (i & (Self.cancellationCheckStride - 1)) == 0, isCancelled() { return nil }
                let t = Double(i) * dt
                let raw = monotonicRawPosition(at: t)
                xs[i] = raw.x
                ys[i] = raw.y
            }
        }

        if isCancelled() { return nil }

        return SmoothedCursorTimeline(
            xs: xs,
            ys: ys,
            sampleInterval: dt,
            duration: duration
        )
    }

    // MARK: - Cross-cut smoothed timelines

    /// Precomputes an output-time `SmoothedCursorTimeline` aligned to `timelineMap`
    /// (`0 ... timelineMap.outputDuration`), smoothing each continuous kept run independently
    /// and bridging cut seams with a smooth cubic Hermite transition (`cutTransitionDuration`,
    /// default 180 ms) so the cursor never teleports harshly across cuts.
    ///
    /// Speed changes and freeze frames in `timelineMap` are honored directly: during freeze
    /// frames, source time stays pinned so the cursor remains steady.
    public func buildSmoothedTimeline(
        fps: Double,
        timelineMap: TimelineMap,
        cutTransitionDuration: TimeInterval = CursorSmoother.defaultCutTransitionDuration
    ) -> SmoothedCursorTimeline {
        buildSmoothedTimelineInternal(
            fps: fps,
            timelineMap: timelineMap,
            cutTransitionDuration: cutTransitionDuration,
            isCancelled: { false }
        ) ?? SmoothedCursorTimeline(xs: [], ys: [], sampleInterval: 1.0 / max(1.0, fps), duration: 0)
    }

    /// Cancellable counterpart to `buildSmoothedTimeline(fps:timelineMap:cutTransitionDuration:)`.
    public func buildSmoothedTimelineCancellable(
        fps: Double,
        timelineMap: TimelineMap,
        cutTransitionDuration: TimeInterval = CursorSmoother.defaultCutTransitionDuration,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) throws -> SmoothedCursorTimeline {
        guard let timeline = buildSmoothedTimelineInternal(
            fps: fps,
            timelineMap: timelineMap,
            cutTransitionDuration: cutTransitionDuration,
            isCancelled: isCancelled
        ) else {
            throw CancellationError()
        }
        return timeline
    }

    private func buildSmoothedTimelineInternal(
        fps: Double,
        timelineMap: TimelineMap,
        cutTransitionDuration: TimeInterval,
        isCancelled: () -> Bool
    ) -> SmoothedCursorTimeline? {
        if isCancelled() { return nil }
        guard fps > 0 else {
            return SmoothedCursorTimeline(xs: [], ys: [], sampleInterval: 1.0 / 60.0, duration: 0)
        }
        let dt = 1.0 / fps
        let outputDuration = timelineMap.outputDuration
        guard outputDuration > 0, !timelineMap.slices.isEmpty else {
            return SmoothedCursorTimeline(xs: [], ys: [], sampleInterval: dt, duration: 0)
        }

        if timelineMap.isIdentity {
            return buildSmoothedTimelineInternal(fps: fps, duration: outputDuration, isCancelled: isCancelled)
        }

        let runs = Self.contiguousRuns(from: timelineMap.slices)
        guard !runs.isEmpty else {
            return SmoothedCursorTimeline(xs: [], ys: [], sampleInterval: dt, duration: 0)
        }

        let totalCount = Int((outputDuration / dt).rounded(.down)) + 1
        var xs = [Double](repeating: 0, count: totalCount)
        var ys = [Double](repeating: 0, count: totalCount)

        // Smooth each continuous run in output time without leaking across cut boundaries.
        struct SmoothedRun {
            let outputStart: TimeInterval
            let outputEnd: TimeInterval
            let timeline: SmoothedCursorTimeline

            func position(atOutputTime outputTime: TimeInterval) -> (x: Double, y: Double) {
                timeline.position(at: outputTime - outputStart)
            }
        }

        var smoothedRuns: [SmoothedRun] = []
        smoothedRuns.reserveCapacity(runs.count)

        let events = self.events
        var eventCursor = 0

        @inline(__always)
        func monotonicRawPosition(at time: TimeInterval) -> (x: Double, y: Double) {
            guard !events.isEmpty else { return (0, 0) }
            if events.count == 1 || time <= events[0].timestamp {
                return (events[0].x, events[0].y)
            }
            let lastIndex = events.count - 1
            if time >= events[lastIndex].timestamp {
                return (events[lastIndex].x, events[lastIndex].y)
            }
            if events[eventCursor].timestamp > time {
                // Non-monotonic fallback (should not happen across sorted runs, kept defensive).
                return rawPosition(at: time)
            }
            while eventCursor + 1 < lastIndex && events[eventCursor + 1].timestamp <= time {
                eventCursor += 1
            }
            let before = events[eventCursor]
            let after = events[eventCursor + 1]
            let span = after.timestamp - before.timestamp
            guard span > 0, span <= Self.maxInterpolationGap else {
                return (before.x, before.y)
            }
            let t = (time - before.timestamp) / span
            return (
                before.x + t * (after.x - before.x),
                before.y + t * (after.y - before.y)
            )
        }

        for run in runs {
            if isCancelled() { return nil }
            let runDuration = max(0, run.outputEnd - run.outputStart)
            let runCount = max(1, Int((runDuration / dt).rounded(.down)) + 1)
            var runXs = [Double](repeating: 0, count: runCount)
            var runYs = [Double](repeating: 0, count: runCount)
            var sliceCursor = 0

            for i in 0..<runCount {
                if (i & (Self.cancellationCheckStride - 1)) == 0, isCancelled() { return nil }
                let outT = min(run.outputEnd, run.outputStart + Double(i) * dt)
                let srcT = run.sourceTime(forOutputTime: outT, sliceCursor: &sliceCursor)
                let raw = monotonicRawPosition(at: srcT)
                runXs[i] = raw.x
                runYs[i] = raw.y
            }

            if config.enabled {
                guard applyZeroPhaseSpring(xs: &runXs, ys: &runYs, dt: dt, isCancelled: isCancelled) else {
                    return nil
                }
            }

            let runTimeline = SmoothedCursorTimeline(
                xs: runXs,
                ys: runYs,
                sampleInterval: dt,
                duration: runDuration
            )
            smoothedRuns.append(SmoothedRun(
                outputStart: run.outputStart,
                outputEnd: run.outputEnd,
                timeline: runTimeline
            ))
        }

        // Sample the assembled output timeline from the per-run smoothed curves.
        var activeRunIndex = 0
        for i in 0..<totalCount {
            if (i & (Self.cancellationCheckStride - 1)) == 0, isCancelled() { return nil }
            let outT = min(outputDuration, Double(i) * dt)
            while activeRunIndex + 1 < smoothedRuns.count && outT >= smoothedRuns[activeRunIndex].outputEnd - 1e-9 {
                activeRunIndex += 1
            }
            let pos = smoothedRuns[activeRunIndex].position(atOutputTime: outT)
            xs[i] = pos.x
            ys[i] = pos.y
        }

        // Apply cubic Hermite bridges across interior cut seams when smoothing is enabled.
        let transitionWindow = max(0, cutTransitionDuration)
        if config.enabled, transitionWindow > 1e-6, smoothedRuns.count > 1 {
            let halfWindow = transitionWindow * 0.5
            for seamIndex in 0..<(smoothedRuns.count - 1) {
                if isCancelled() { return nil }
                let leftRun = smoothedRuns[seamIndex]
                let rightRun = smoothedRuns[seamIndex + 1]
                let seamTime = leftRun.outputEnd

                let leftLen = max(0, leftRun.outputEnd - leftRun.outputStart)
                let rightLen = max(0, rightRun.outputEnd - rightRun.outputStart)
                let leftMax = seamIndex > 0 ? leftLen * 0.5 : leftLen
                let rightMax = (seamIndex + 1 < smoothedRuns.count - 1) ? rightLen * 0.5 : rightLen

                let leftSpan = min(halfWindow, leftMax)
                let rightSpan = min(halfWindow, rightMax)
                let span = leftSpan + rightSpan
                guard span > 1e-6 else { continue }

                let t0 = seamTime - leftSpan
                let t1 = seamTime + rightSpan

                let p0 = leftRun.position(atOutputTime: t0)
                let p1 = rightRun.position(atOutputTime: t1)

                let v0 = Self.backwardVelocity(
                    at: t0,
                    minTime: leftRun.outputStart,
                    dt: dt,
                    sample: leftRun.position(atOutputTime:)
                )
                let v1 = Self.forwardVelocity(
                    at: t1,
                    maxTime: rightRun.outputEnd,
                    dt: dt,
                    sample: rightRun.position(atOutputTime:)
                )

                let m0x = Self.clampedTangent(velocity: v0.x, span: span, delta: p1.x - p0.x)
                let m0y = Self.clampedTangent(velocity: v0.y, span: span, delta: p1.y - p0.y)
                let m1x = Self.clampedTangent(velocity: v1.x, span: span, delta: p1.x - p0.x)
                let m1y = Self.clampedTangent(velocity: v1.y, span: span, delta: p1.y - p0.y)

                let startIdx = max(0, Int((t0 / dt).rounded(.up)))
                let endIdx = min(totalCount - 1, Int((t1 / dt).rounded(.down)))
                guard startIdx <= endIdx else { continue }

                for idx in startIdx...endIdx {
                    let t = Double(idx) * dt
                    let u = min(max((t - t0) / span, 0), 1)
                    xs[idx] = Self.evaluateHermite(u: u, p0: p0.x, m0: m0x, p1: p1.x, m1: m1x)
                    ys[idx] = Self.evaluateHermite(u: u, p0: p0.y, m0: m0y, p1: p1.y, m1: m1y)
                }
            }
        }

        if isCancelled() { return nil }

        return SmoothedCursorTimeline(
            xs: xs,
            ys: ys,
            sampleInterval: dt,
            duration: outputDuration
        )
    }

    /// Precomputes a source-time `SmoothedCursorTimeline` (`0 ... duration`) aware of
    /// `keptRanges`, smoothing each kept range independently and bridging every cut seam
    /// `(kept[k].end -> kept[k+1].start)` over `cutTransitionDuration` (default 180 ms) so
    /// jumping across a cut during source-time playback preserves position and velocity continuity.
    public func buildSmoothedTimeline(
        fps: Double,
        duration: TimeInterval,
        keptRanges: [TrimRegion.TimeRange],
        cutTransitionDuration: TimeInterval = CursorSmoother.defaultCutTransitionDuration
    ) -> SmoothedCursorTimeline {
        buildSmoothedTimelineInternal(
            fps: fps,
            duration: duration,
            keptRanges: keptRanges,
            cutTransitionDuration: cutTransitionDuration,
            isCancelled: { false }
        ) ?? SmoothedCursorTimeline(
            xs: [],
            ys: [],
            sampleInterval: fps > 0 ? 1.0 / fps : 1.0 / 60.0,
            duration: max(0, duration)
        )
    }

    /// Cancellable counterpart to `buildSmoothedTimeline(fps:duration:keptRanges:cutTransitionDuration:)`.
    public func buildSmoothedTimelineCancellable(
        fps: Double,
        duration: TimeInterval,
        keptRanges: [TrimRegion.TimeRange],
        cutTransitionDuration: TimeInterval = CursorSmoother.defaultCutTransitionDuration,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) throws -> SmoothedCursorTimeline {
        guard let timeline = buildSmoothedTimelineInternal(
            fps: fps,
            duration: duration,
            keptRanges: keptRanges,
            cutTransitionDuration: cutTransitionDuration,
            isCancelled: isCancelled
        ) else {
            throw CancellationError()
        }
        return timeline
    }

    private func buildSmoothedTimelineInternal(
        fps: Double,
        duration: TimeInterval,
        keptRanges: [TrimRegion.TimeRange],
        cutTransitionDuration: TimeInterval,
        isCancelled: () -> Bool
    ) -> SmoothedCursorTimeline? {
        if isCancelled() { return nil }
        guard fps > 0, duration > 0 else {
            return SmoothedCursorTimeline(
                xs: [],
                ys: [],
                sampleInterval: fps > 0 ? 1.0 / fps : 1.0 / 60.0,
                duration: max(0, duration)
            )
        }

        let validRanges = keptRanges
            .map { TrimRegion.TimeRange(start: max(0, min(duration, $0.start)), end: max(0, min(duration, $0.end))) }
            .filter { $0.end > $0.start + 1e-9 }
            .sorted { $0.start < $1.start }

        if validRanges.isEmpty {
            return buildSmoothedTimelineInternal(fps: fps, duration: duration, isCancelled: isCancelled)
        }
        if validRanges.count == 1,
           abs(validRanges[0].start) <= 1e-9,
           abs(validRanges[0].end - duration) <= 1e-9 {
            return buildSmoothedTimelineInternal(fps: fps, duration: duration, isCancelled: isCancelled)
        }

        let dt = 1.0 / fps
        let totalCount = Int((duration / dt).rounded(.down)) + 1
        var xs = [Double](repeating: 0, count: totalCount)
        var ys = [Double](repeating: 0, count: totalCount)

        struct SmoothedRange {
            let range: TrimRegion.TimeRange
            let timeline: SmoothedCursorTimeline

            func position(atSourceTime sourceTime: TimeInterval) -> (x: Double, y: Double) {
                timeline.position(at: sourceTime - range.start)
            }
        }

        var smoothedRanges: [SmoothedRange] = []
        smoothedRanges.reserveCapacity(validRanges.count)

        let events = self.events
        var eventCursor = 0

        @inline(__always)
        func monotonicRawPosition(at time: TimeInterval) -> (x: Double, y: Double) {
            guard !events.isEmpty else { return (0, 0) }
            if events.count == 1 || time <= events[0].timestamp {
                return (events[0].x, events[0].y)
            }
            let lastIndex = events.count - 1
            if time >= events[lastIndex].timestamp {
                return (events[lastIndex].x, events[lastIndex].y)
            }
            if events[eventCursor].timestamp > time {
                // Rewind only if ranges overlap or start earlier than previous cursor.
                eventCursor = 0
            }
            while eventCursor + 1 < lastIndex && events[eventCursor + 1].timestamp <= time {
                eventCursor += 1
            }
            let before = events[eventCursor]
            let after = events[eventCursor + 1]
            let span = after.timestamp - before.timestamp
            guard span > 0, span <= Self.maxInterpolationGap else {
                return (before.x, before.y)
            }
            let t = (time - before.timestamp) / span
            return (
                before.x + t * (after.x - before.x),
                before.y + t * (after.y - before.y)
            )
        }

        for range in validRanges {
            if isCancelled() { return nil }
            let rangeDuration = range.duration
            let rangeCount = max(1, Int((rangeDuration / dt).rounded(.down)) + 1)
            var rXs = [Double](repeating: 0, count: rangeCount)
            var rYs = [Double](repeating: 0, count: rangeCount)

            for i in 0..<rangeCount {
                if (i & (Self.cancellationCheckStride - 1)) == 0, isCancelled() { return nil }
                let srcT = min(range.end, range.start + Double(i) * dt)
                let raw = monotonicRawPosition(at: srcT)
                rXs[i] = raw.x
                rYs[i] = raw.y
            }

            if config.enabled {
                guard applyZeroPhaseSpring(xs: &rXs, ys: &rYs, dt: dt, isCancelled: isCancelled) else {
                    return nil
                }
            }

            smoothedRanges.append(SmoothedRange(
                range: range,
                timeline: SmoothedCursorTimeline(
                    xs: rXs,
                    ys: rYs,
                    sampleInterval: dt,
                    duration: rangeDuration
                )
            ))
        }

        // Fill base samples across [0, duration] in O(N + R) using a monotonic range cursor.
        var rangeIndex = 0
        for i in 0..<totalCount {
            if (i & (Self.cancellationCheckStride - 1)) == 0, isCancelled() { return nil }
            let t = min(duration, Double(i) * dt)
            while rangeIndex + 1 < smoothedRanges.count && t > smoothedRanges[rangeIndex].range.end + 1e-9 {
                rangeIndex += 1
            }
            let current = smoothedRanges[rangeIndex]
            if t >= current.range.start - 1e-9 && t <= current.range.end + 1e-9 {
                let pos = current.position(atSourceTime: t)
                xs[i] = pos.x
                ys[i] = pos.y
            } else if t > current.range.end + 1e-9 {
                let pos = current.position(atSourceTime: current.range.end)
                xs[i] = pos.x
                ys[i] = pos.y
            } else if rangeIndex == 0 {
                let pos = current.position(atSourceTime: current.range.start)
                xs[i] = pos.x
                ys[i] = pos.y
            } else {
                let prev = smoothedRanges[rangeIndex - 1]
                let pos = prev.position(atSourceTime: prev.range.end)
                xs[i] = pos.x
                ys[i] = pos.y
            }
        }

        // Apply cross-cut Hermite bridges across every cut gap so end of range k matches start of range k+1.
        let transitionWindow = max(0, cutTransitionDuration)
        if config.enabled, transitionWindow > 1e-6, smoothedRanges.count > 1 {
            let halfWindow = transitionWindow * 0.5
            for seamIndex in 0..<(smoothedRanges.count - 1) {
                if isCancelled() { return nil }
                let left = smoothedRanges[seamIndex]
                let right = smoothedRanges[seamIndex + 1]

                let leftMax = seamIndex > 0 ? left.range.duration * 0.5 : left.range.duration
                let rightMax = (seamIndex + 1 < smoothedRanges.count - 1)
                    ? right.range.duration * 0.5
                    : right.range.duration

                let leftSpan = min(halfWindow, leftMax)
                let rightSpan = min(halfWindow, rightMax)
                let span = leftSpan + rightSpan
                guard span > 1e-6 else { continue }

                let preAnchorTime = left.range.end - leftSpan
                let postAnchorTime = right.range.start + rightSpan

                let p0 = left.position(atSourceTime: preAnchorTime)
                let p1 = right.position(atSourceTime: postAnchorTime)

                let v0 = Self.backwardVelocity(
                    at: preAnchorTime,
                    minTime: left.range.start,
                    dt: dt,
                    sample: left.position(atSourceTime:)
                )
                let v1 = Self.forwardVelocity(
                    at: postAnchorTime,
                    maxTime: right.range.end,
                    dt: dt,
                    sample: right.position(atSourceTime:)
                )

                let m0x = Self.clampedTangent(velocity: v0.x, span: span, delta: p1.x - p0.x)
                let m0y = Self.clampedTangent(velocity: v0.y, span: span, delta: p1.y - p0.y)
                let m1x = Self.clampedTangent(velocity: v1.x, span: span, delta: p1.x - p0.x)
                let m1y = Self.clampedTangent(velocity: v1.y, span: span, delta: p1.y - p0.y)

                let seamU = leftSpan / span
                let seamX = Self.evaluateHermite(u: seamU, p0: p0.x, m0: m0x, p1: p1.x, m1: m1x)
                let seamY = Self.evaluateHermite(u: seamU, p0: p0.y, m0: m0y, p1: p1.y, m1: m1y)

                // Pre-cut half: [preAnchorTime, left.range.end]
                let preStartIdx = max(0, Int((preAnchorTime / dt).rounded(.up)))
                let preEndIdx = min(totalCount - 1, Int((left.range.end / dt).rounded(.down)))
                if preStartIdx <= preEndIdx {
                    for idx in preStartIdx...preEndIdx {
                        let t = Double(idx) * dt
                        let u = min(max((t - preAnchorTime) / span, 0), seamU)
                        xs[idx] = Self.evaluateHermite(u: u, p0: p0.x, m0: m0x, p1: p1.x, m1: m1x)
                        ys[idx] = Self.evaluateHermite(u: u, p0: p0.y, m0: m0y, p1: p1.y, m1: m1y)
                    }
                }

                // Cut gap interior: hold exact seam position so scrubbing through cut never jumps.
                let gapStartIdx = preEndIdx + 1
                let postStartIdx = max(0, Int((right.range.start / dt).rounded(.up)))
                if gapStartIdx < postStartIdx && gapStartIdx < totalCount {
                    for idx in gapStartIdx..<min(postStartIdx, totalCount) {
                        if (idx & (Self.cancellationCheckStride - 1)) == 0, isCancelled() { return nil }
                        xs[idx] = seamX
                        ys[idx] = seamY
                    }
                }

                // Post-cut half: [right.range.start, postAnchorTime]
                let postEndIdx = min(totalCount - 1, Int((postAnchorTime / dt).rounded(.down)))
                if postStartIdx <= postEndIdx {
                    for idx in postStartIdx...postEndIdx {
                        let t = Double(idx) * dt
                        let u = min(max((leftSpan + (t - right.range.start)) / span, seamU), 1)
                        xs[idx] = Self.evaluateHermite(u: u, p0: p0.x, m0: m0x, p1: p1.x, m1: m1x)
                        ys[idx] = Self.evaluateHermite(u: u, p0: p0.y, m0: m0y, p1: p1.y, m1: m1y)
                    }
                }
            }
        }

        if isCancelled() { return nil }

        return SmoothedCursorTimeline(
            xs: xs,
            ys: ys,
            sampleInterval: dt,
            duration: duration
        )
    }

    // MARK: - Private smoothing helpers

    private struct ContiguousSliceRun {
        let slices: [CompositionTimelineSlice]
        let outputStart: TimeInterval
        let outputEnd: TimeInterval

        func sourceTime(forOutputTime outputTime: TimeInterval, sliceCursor: inout Int) -> TimeInterval {
            let clamped = min(max(outputTime, outputStart), outputEnd)
            guard !slices.isEmpty else { return 0 }
            if clamped >= outputEnd {
                let last = slices[slices.count - 1]
                return last.kind == .freezeFrame ? last.sourceStart : last.sourceEnd
            }
            if sliceCursor >= slices.count || (sliceCursor > 0 && clamped < slices[sliceCursor].outputStart - 1e-9) {
                sliceCursor = 0
            }
            while sliceCursor + 1 < slices.count && clamped > slices[sliceCursor].outputEnd + 1e-9 {
                sliceCursor += 1
            }
            let slice = slices[sliceCursor]
            if clamped <= slice.outputEnd + 1e-9 {
                if slice.kind == .freezeFrame {
                    return slice.sourceStart
                }
                let localOut = max(0, clamped - slice.outputStart)
                return min(slice.sourceEnd, slice.sourceStart + localOut * slice.rate)
            }
            let last = slices[slices.count - 1]
            return last.kind == .freezeFrame ? last.sourceStart : last.sourceEnd
        }
    }

    private static func contiguousRuns(from slices: [CompositionTimelineSlice]) -> [ContiguousSliceRun] {
        guard !slices.isEmpty else { return [] }
        var runs: [ContiguousSliceRun] = []
        var current: [CompositionTimelineSlice] = [slices[0]]

        for slice in slices.dropFirst() {
            let prev = current[current.count - 1]
            if slice.sourceStart - prev.sourceEnd > 1e-9 {
                runs.append(ContiguousSliceRun(
                    slices: current,
                    outputStart: current[0].outputStart,
                    outputEnd: prev.outputEnd
                ))
                current = [slice]
            } else {
                current.append(slice)
            }
        }

        if let first = current.first, let last = current.last {
            runs.append(ContiguousSliceRun(
                slices: current,
                outputStart: first.outputStart,
                outputEnd: last.outputEnd
            ))
        }
        return runs
    }

    private func applyZeroPhaseSpring(
        xs: inout [Double],
        ys: inout [Double],
        dt: TimeInterval,
        isCancelled: () -> Bool = { false }
    ) -> Bool {
        let count = xs.count
        guard count > 1 else { return !isCancelled() }

        var spring = Spring2D(
            stiffness: config.stiffness,
            damping: config.damping,
            mass: config.mass
        )
        spring.reset(x: xs[0], y: ys[0])
        for i in 0..<count {
            if (i & (Self.cancellationCheckStride - 1)) == 0, isCancelled() { return false }
            let pos = spring.step(towardX: xs[i], y: ys[i], deltaTime: dt)
            xs[i] = pos.x
            ys[i] = pos.y
        }

        spring.reset(x: xs[count - 1], y: ys[count - 1])
        for i in stride(from: count - 1, through: 0, by: -1) {
            if (i & (Self.cancellationCheckStride - 1)) == 0, isCancelled() { return false }
            let pos = spring.step(towardX: xs[i], y: ys[i], deltaTime: dt)
            xs[i] = pos.x
            ys[i] = pos.y
        }
        return !isCancelled()
    }

    private static func backwardVelocity(
        at time: TimeInterval,
        minTime: TimeInterval,
        dt: TimeInterval,
        sample: (TimeInterval) -> (x: Double, y: Double)
    ) -> (x: Double, y: Double) {
        let prevTime = max(minTime, time - dt)
        let deltaT = time - prevTime
        guard deltaT > 1e-6 else { return (0, 0) }
        let pNow = sample(time)
        let pPrev = sample(prevTime)
        return ((pNow.x - pPrev.x) / deltaT, (pNow.y - pPrev.y) / deltaT)
    }

    private static func forwardVelocity(
        at time: TimeInterval,
        maxTime: TimeInterval,
        dt: TimeInterval,
        sample: (TimeInterval) -> (x: Double, y: Double)
    ) -> (x: Double, y: Double) {
        let nextTime = min(maxTime, time + dt)
        let deltaT = nextTime - time
        guard deltaT > 1e-6 else { return (0, 0) }
        let pNow = sample(time)
        let pNext = sample(nextTime)
        return ((pNext.x - pNow.x) / deltaT, (pNext.y - pNow.y) / deltaT)
    }

    private static func clampedTangent(velocity: Double, span: TimeInterval, delta: Double) -> Double {
        let raw = velocity * span
        let limit = max(0.05, 1.5 * abs(delta))
        return min(max(raw, -limit), limit)
    }

    private static func evaluateHermite(
        u: Double,
        p0: Double,
        m0: Double,
        p1: Double,
        m1: Double
    ) -> Double {
        let u2 = u * u
        let u3 = u2 * u
        let h00 = 2 * u3 - 3 * u2 + 1
        let h10 = u3 - 2 * u2 + u
        let h01 = -2 * u3 + 3 * u2
        let h11 = u3 - u2
        return h00 * p0 + h10 * m0 + h01 * p1 + h11 * m1
    }
}
