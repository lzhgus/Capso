// Packages/EditorKit/Sources/EditorKit/AutoZoomDetector.swift

import Foundation
import EffectsKit

/// Detects "interesting moments" in cursor telemetry and proposes zoom segments.
///
/// Three candidate streams are built:
///   1. Clicks (left / right) — a lone click produces a candidate at its
///      position; a burst of nearby clicks becomes one longer candidate, zoomed
///      further when the clicks come in quick succession.
///   2. Dwells — either dense sampled runs where the cursor is nearly stationary,
///      or sparse same-position gaps between interactions, produce a candidate.
///   3. Typing — a run of key presses produces a candidate where the cursor is.
///
/// Candidates are ranked by a "significance" strength (in ms-equivalent units),
/// then a greedy spacing filter drops any two candidates whose center times are
/// within `minSpacing`. Segments are built (with click pre-roll / dwell length
/// rules) and any overlapping segments are merged with a weighted focus.
public enum AutoZoomDetector {

    // MARK: - Tuning constants

    /// Minimum stillness required to count as a dwell.
    static let minDwellDuration: TimeInterval = 0.45
    /// Long stillness should qualify, but should not dominate ranking or segment length.
    static let maxDwellInfluenceDuration: TimeInterval = 2.60
    /// Cursor movement below this normalized distance counts as stationary.
    static let dwellMoveThreshold: Double = 0.02
    /// Dense runs only stay contiguous while the event stream itself is dense.
    static let maxDenseDwellGap: TimeInterval = 0.20
    /// Minimum gap between accepted candidates' center times. Must be at
    /// least the maximum segment length (≈3.6s: max(defaultDuration,
    /// maxDwellInfluenceDuration + 2*dwellBuffer) = max(3, 3.6) = 3.6)
    /// PLUS a small buffer — otherwise adjacent accepted candidates produce
    /// overlapping segments that all chain-merge into one giant zoom.
    static let minSpacing: TimeInterval = 4.00
    /// Merge two adjacent segments only when they almost touch. Keeping this
    /// small prevents the chain-merge pathology that turned 8 candidates into
    /// a single 22-second zoom.
    static let mergeGap: TimeInterval = 0.50
    /// Zoom-in starts this far before a click (so it settles on the click).
    static let clickPreRoll: TimeInterval = 1.0
    /// Time spent zoomed after a click (shows the result).
    static let clickPostRoll: TimeInterval = 2.0
    /// Padding each side of a dwell run when computing segment length.
    static let dwellBuffer: TimeInterval = 0.5
    static let defaultZoomLevel: Double = 1.5
    static let defaultDuration: TimeInterval = 3.0
    /// Clicks join a burst when each follows the previous within this time…
    static let clickBurstGap: TimeInterval = 3.0
    /// …and lands within this normalized distance of it.
    static let clickBurstRadius: Double = 0.25
    /// Follow-up clicks this quick count extra towards a burst's density.
    static let quickClickGap: TimeInterval = 0.5
    /// Bursts at least this dense zoom in further.
    static let denseBurstScore: Double = 3.0
    static let denseBurstZoomLevel: Double = 2.0
    static let maxSegmentDuration: TimeInterval = 60
    /// Telemetry can record the same click twice (event tap and event monitor).
    static let duplicateClickWindow: TimeInterval = 0.05
    /// Key presses closer together than this form one typing run…
    static let typingGap: TimeInterval = 0.5
    /// …of at least this many presses.
    static let minTypingKeys = 4
    static let typingPreRoll: TimeInterval = 0.3
    /// A click this soon before typing starts is taken as the click that focused the field.
    static let focusingClickWindow: TimeInterval = 2.0
    static let typingPostRoll: TimeInterval = 0.8
    // MARK: - Candidate model (internal)

    private enum CandidateKind {
        case click
        case clickBurst(first: TimeInterval, last: TimeInterval, zoomLevel: Double)
        case typing(first: TimeInterval, last: TimeInterval, preRoll: TimeInterval)
        case dwell(duration: TimeInterval)
    }

    private struct Candidate {
        let kind: CandidateKind
        let centerTime: TimeInterval
        let focus: (x: Double, y: Double)
        /// Ranking strength in ms-equivalent units. Clicks = 1000 (bursts and
        /// typing rank higher), dwells use a capped duration so long pauses
        /// still qualify without dominating.
        let strength: Double
    }

    // MARK: - Public entry

    public static func detect(
        sortedTelemetry: SortedCursorTelemetry,
        duration: TimeInterval
    ) -> [ZoomSegment] {
        detect(sortedEvents: sortedTelemetry.events, duration: duration)
    }

    public static func detect(
        sortedEvents: [CursorEvent],
        duration: TimeInterval
    ) -> [ZoomSegment] {
        guard duration > 0, !sortedEvents.isEmpty else { return [] }

        // Step A: single-pass fused extraction of click bursts, typing runs, and dense + sparse dwells
        // directly from `sortedEvents` with zero intermediate event-copy arrays.
        let clickBurstRadiusSq = clickBurstRadius * clickBurstRadius
        let dwellMoveThresholdSq = dwellMoveThreshold * dwellMoveThreshold

        var clickCandidates: [Candidate] = []
        var typingCandidates: [Candidate] = []
        var dwellCandidates: [Candidate] = []

        // Click burst streaming state
        var hasClickBurst = false
        var burstFirstTime: TimeInterval = 0
        var burstLastTime: TimeInterval = 0
        var burstLastX: Double = 0
        var burstLastY: Double = 0
        var burstSumX: Double = 0
        var burstSumY: Double = 0
        var burstCount: Int = 0
        var burstScore: Double = 0

        @inline(__always)
        func flushClickBurst() {
            guard hasClickBurst else { return }
            if burstCount == 1 {
                clickCandidates.append(Candidate(
                    kind: .click,
                    centerTime: burstFirstTime,
                    focus: (burstSumX, burstSumY),
                    strength: 1000.0
                ))
            } else {
                let c = Double(burstCount)
                clickCandidates.append(Candidate(
                    kind: .clickBurst(
                        first: burstFirstTime,
                        last: burstLastTime,
                        zoomLevel: burstScore >= denseBurstScore ? denseBurstZoomLevel : defaultZoomLevel
                    ),
                    centerTime: (burstFirstTime + burstLastTime) * 0.5,
                    focus: (burstSumX / c, burstSumY / c),
                    strength: 1000.0 * (1.0 + burstScore)
                ))
            }
            hasClickBurst = false
        }

        // Typing run streaming state
        var hasTypingRun = false
        var typingFirstTime: TimeInterval = 0
        var typingLastTime: TimeInterval = 0
        var typingSumX: Double = 0
        var typingSumY: Double = 0
        var typingCount: Int = 0

        @inline(__always)
        func flushTypingRun() {
            guard hasTypingRun else { return }
            if typingCount >= minTypingKeys {
                let c = Double(typingCount)
                typingCandidates.append(Candidate(
                    kind: .typing(first: typingFirstTime, last: typingLastTime, preRoll: typingPreRoll),
                    centerTime: (typingFirstTime + typingLastTime) * 0.5,
                    focus: (typingSumX / c, typingSumY / c),
                    strength: 1000.0 + 100.0 * c
                ))
            }
            hasTypingRun = false
        }

        // Dense + sparse dwell streaming state (over non-keyDown events)
        var hasPrevNonKey = false
        var prevNonKey = sortedEvents[0]
        var denseStartTime: TimeInterval = 0
        var denseEndTime: TimeInterval = 0
        var denseSumX: Double = 0
        var denseSumY: Double = 0
        var denseCount: Int = 0

        @inline(__always)
        func flushDenseDwell() {
            guard denseCount > 1 else { return }
            let runDuration = denseEndTime - denseStartTime
            guard runDuration >= minDwellDuration else { return }
            let effectiveDuration = min(runDuration, maxDwellInfluenceDuration)
            let c = Double(denseCount)
            dwellCandidates.append(Candidate(
                kind: .dwell(duration: effectiveDuration),
                centerTime: (denseStartTime + denseEndTime) * 0.5,
                focus: (denseSumX / c, denseSumY / c),
                strength: effectiveDuration * 1000.0
            ))
        }

        for event in sortedEvents {
            switch event.type {
            case .keyDown:
                if hasTypingRun && event.timestamp - typingLastTime <= typingGap {
                    typingLastTime = event.timestamp
                    typingSumX += event.x
                    typingSumY += event.y
                    typingCount += 1
                } else {
                    flushTypingRun()
                    hasTypingRun = true
                    typingFirstTime = event.timestamp
                    typingLastTime = event.timestamp
                    typingSumX = event.x
                    typingSumY = event.y
                    typingCount = 1
                }
                continue

            case .leftClick, .rightClick:
                if hasClickBurst {
                    let dt = event.timestamp - burstLastTime
                    if dt >= duplicateClickWindow {
                        let dx = event.x - burstLastX
                        let dy = event.y - burstLastY
                        if dt <= clickBurstGap && (dx * dx + dy * dy) <= clickBurstRadiusSq {
                            burstScore += 1.0 + (dt <= quickClickGap ? 1.5 : 0.0)
                            burstLastTime = event.timestamp
                            burstLastX = event.x
                            burstLastY = event.y
                            burstSumX += event.x
                            burstSumY += event.y
                            burstCount += 1
                        } else {
                            flushClickBurst()
                            hasClickBurst = true
                            burstFirstTime = event.timestamp
                            burstLastTime = event.timestamp
                            burstLastX = event.x
                            burstLastY = event.y
                            burstSumX = event.x
                            burstSumY = event.y
                            burstCount = 1
                            burstScore = 0
                        }
                    }
                } else {
                    hasClickBurst = true
                    burstFirstTime = event.timestamp
                    burstLastTime = event.timestamp
                    burstLastX = event.x
                    burstLastY = event.y
                    burstSumX = event.x
                    burstSumY = event.y
                    burstCount = 1
                    burstScore = 0
                }

            case .move, .mouseUp:
                break
            }

            // Dwell tracking (dense + sparse) on non-keyDown events
            if hasPrevNonKey {
                let gap = event.timestamp - prevNonKey.timestamp
                let dx = event.x - prevNonKey.x
                let dy = event.y - prevNonKey.y
                let stationary = (dx * dx + dy * dy) < dwellMoveThresholdSq

                if stationary && gap <= maxDenseDwellGap {
                    denseEndTime = event.timestamp
                    denseSumX += event.x
                    denseSumY += event.y
                    denseCount += 1
                } else {
                    flushDenseDwell()
                    denseStartTime = event.timestamp
                    denseEndTime = event.timestamp
                    denseSumX = event.x
                    denseSumY = event.y
                    denseCount = 1

                    if stationary && gap >= minDwellDuration && (prevNonKey.type == .move || event.type == .move) {
                        let effectiveDuration = min(gap, maxDwellInfluenceDuration)
                        dwellCandidates.append(Candidate(
                            kind: .dwell(duration: effectiveDuration),
                            centerTime: (prevNonKey.timestamp + event.timestamp) * 0.5,
                            focus: ((prevNonKey.x + event.x) * 0.5, (prevNonKey.y + event.y) * 0.5),
                            strength: effectiveDuration * 1000.0
                        ))
                    }
                }
            } else {
                hasPrevNonKey = true
                denseStartTime = event.timestamp
                denseEndTime = event.timestamp
                denseSumX = event.x
                denseSumY = event.y
                denseCount = 1
            }
            prevNonKey = event
        }

        flushClickBurst()
        flushTypingRun()
        flushDenseDwell()

        let (typing, remainingClicks) = attachFocusingClicks(typing: typingCandidates, clicks: clickCandidates)
        var all: [Candidate] = []
        all.reserveCapacity(remainingClicks.count + dwellCandidates.count + typing.count)
        all.append(contentsOf: remainingClicks)
        all.append(contentsOf: dwellCandidates)
        all.append(contentsOf: typing)

        // Step B: rank and filter by spacing
        let accepted = filterBySpacing(candidates: all, videoDuration: duration)

        // Step C: build segments
        var segments: [ZoomSegment] = []
        segments.reserveCapacity(accepted.count)
        for candidate in accepted {
            if let segment = makeSegment(from: candidate, videoDuration: duration) {
                segments.append(segment)
            }
        }
        segments.sort { $0.startTime < $1.startTime }

        // Step D: merge overlaps
        return mergeOverlapping(segments: segments)
    }

    // MARK: - Step A: focusing clicks

    /// Folds the click that focused a field into the typing run that follows it,
    /// so the zoom starts at the click and looks at the field.
    private static func attachFocusingClicks(
        typing: [Candidate],
        clicks: [Candidate]
    ) -> (typing: [Candidate], clicks: [Candidate]) {
        guard !typing.isEmpty, !clicks.isEmpty else { return (typing, clicks) }
        func lastClickTime(_ candidate: Candidate) -> TimeInterval {
            if case .clickBurst(_, let last, _) = candidate.kind { return last }
            return candidate.centerTime
        }

        var consumed = [Bool](repeating: false, count: clicks.count)
        var upper = 0
        let attached = typing.map { run -> Candidate in
            guard case .typing(let first, let last, _) = run.kind else { return run }
            while upper < clicks.count && lastClickTime(clicks[upper]) <= first {
                upper += 1
            }
            var matchIndex: Int?
            var idx = upper - 1
            while idx >= 0 {
                let t = lastClickTime(clicks[idx])
                if first - t > focusingClickWindow { break }
                if !consumed[idx] {
                    matchIndex = idx
                    break
                }
                idx -= 1
            }
            guard let index = matchIndex else { return run }
            consumed[index] = true
            let click = clicks[index]
            let clickStart: TimeInterval
            if case .clickBurst(let burstFirst, _, _) = click.kind { clickStart = burstFirst } else { clickStart = click.centerTime }
            return Candidate(
                kind: .typing(first: clickStart, last: last, preRoll: clickPreRoll),
                centerTime: (clickStart + last) / 2,
                focus: click.focus,
                strength: max(run.strength, click.strength)
            )
        }

        var remaining: [Candidate] = []
        remaining.reserveCapacity(clicks.count)
        for i in clicks.indices where !consumed[i] {
            remaining.append(clicks[i])
        }
        return (attached, remaining)
    }

    // MARK: - Step B: spacing filter

    private static func filterBySpacing(candidates: [Candidate], videoDuration: TimeInterval) -> [Candidate] {
        guard !candidates.isEmpty else { return [] }

        // Sort by strength descending; ties broken by earlier centerTime.
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.strength != rhs.strength { return lhs.strength > rhs.strength }
            return lhs.centerTime < rhs.centerTime
        }

        // Maintain accepted centers and accepted spans in ascending sorted order so conflict
        // checks run in O(log A) via binary search rather than O(A) linear scan.
        var accepted: [Candidate] = []
        var acceptedCenters: [TimeInterval] = []
        var acceptedSpans: [(start: TimeInterval, end: TimeInterval)] = []

        for candidate in sorted {
            let center = candidate.centerTime

            // 1. O(log A) centerTime minSpacing check against nearest left/right neighbors.
            var cLo = 0
            var cHi = acceptedCenters.count
            while cLo < cHi {
                let mid = cLo + (cHi - cLo) / 2
                if acceptedCenters[mid] < center {
                    cLo = mid + 1
                } else {
                    cHi = mid
                }
            }
            if cLo > 0 && center - acceptedCenters[cLo - 1] < minSpacing { continue }
            if cLo < acceptedCenters.count && acceptedCenters[cLo] - center < minSpacing { continue }

            // 2. O(log A) disjoint-span mergeGap conflict check against nearest left/right neighbors.
            let span = segmentSpan(for: candidate, videoDuration: videoDuration)
                ?? (start: center, end: center)

            var sLo = 0
            var sHi = acceptedSpans.count
            while sLo < sHi {
                let mid = sLo + (sHi - sLo) / 2
                if acceptedSpans[mid].start < span.start {
                    sLo = mid + 1
                } else {
                    sHi = mid
                }
            }
            if sLo > 0 {
                let left = acceptedSpans[sLo - 1]
                if span.start < left.end + mergeGap && left.start < span.end + mergeGap {
                    continue
                }
            }
            if sLo < acceptedSpans.count {
                let right = acceptedSpans[sLo]
                if span.start < right.end + mergeGap && right.start < span.end + mergeGap {
                    continue
                }
            }

            accepted.append(candidate)
            acceptedCenters.insert(center, at: cLo)
            acceptedSpans.insert(span, at: sLo)
        }
        return accepted
    }

    private static func segmentSpan(
        for candidate: Candidate,
        videoDuration: TimeInterval
    ) -> (start: TimeInterval, end: TimeInterval)? {
        let (rawStart, rawEnd): (TimeInterval, TimeInterval)
        switch candidate.kind {
        case .click:
            rawStart = candidate.centerTime - clickPreRoll
            rawEnd = candidate.centerTime + clickPostRoll
        case .clickBurst(let first, let last, _):
            rawStart = first - clickPreRoll
            rawEnd = min(last + clickPostRoll, rawStart + maxSegmentDuration)
        case .typing(let first, let last, let preRoll):
            rawStart = first - preRoll
            rawEnd = min(last + typingPostRoll, rawStart + maxSegmentDuration)
        case .dwell(let dwellDuration):
            let desired = max(defaultDuration, dwellDuration + 2 * dwellBuffer)
            let half = desired / 2.0
            rawStart = candidate.centerTime - half
            rawEnd = candidate.centerTime + half
        }

        // Shift (don't squish) to stay within [0, videoDuration].
        let segDuration = rawEnd - rawStart
        var start = rawStart
        var end = rawEnd
        if start < 0 {
            start = 0
            end = min(videoDuration, segDuration)
        } else if end > videoDuration {
            end = videoDuration
            start = max(0, end - segDuration)
        }
        guard end > start else { return nil }
        return (start, end)
    }

    // MARK: - Step C: segment construction

    private static func makeSegment(
        from candidate: Candidate,
        videoDuration: TimeInterval
    ) -> ZoomSegment? {
        guard let (start, end) = segmentSpan(for: candidate, videoDuration: videoDuration) else {
            return nil
        }

        let zoomLevel: Double
        if case .clickBurst(_, _, let level) = candidate.kind {
            zoomLevel = level
        } else {
            zoomLevel = defaultZoomLevel
        }

        return ZoomSegment(
            startTime: start,
            endTime: end,
            zoomLevel: zoomLevel,
            focusMode: .manual(x: candidate.focus.x, y: candidate.focus.y),
            source: .auto
        )
    }

    // MARK: - Step D: merge overlapping

    /// Merge segments whose gap is within `mergeGap` into a single segment whose
    /// focus is a duration-weighted average. Runs pair-wise in time order, so
    /// a chain A+B+C merges as (A+B) then +C — not a three-way centroid.
    private static func mergeOverlapping(segments: [ZoomSegment]) -> [ZoomSegment] {
        guard !segments.isEmpty else { return [] }
        var merged: [ZoomSegment] = [segments[0]]

        for next in segments.dropFirst() {
            let prev = merged[merged.count - 1]
            if next.startTime <= prev.endTime + mergeGap {
                // Weighted focus by each segment's own duration
                let prevDur = prev.duration
                let nextDur = next.duration
                let total = prevDur + nextDur
                let (px, py) = focusComponents(prev.focusMode)
                let (nx, ny) = focusComponents(next.focusMode)
                let mx = (px * prevDur + nx * nextDur) / total
                let my = (py * prevDur + ny * nextDur) / total

                merged[merged.count - 1] = ZoomSegment(
                    id: prev.id,
                    startTime: prev.startTime,
                    endTime: max(prev.endTime, next.endTime),
                    zoomLevel: max(prev.zoomLevel, next.zoomLevel),
                    focusMode: .manual(x: mx, y: my),
                    source: .auto
                )
            } else {
                merged.append(next)
            }
        }
        return merged
    }

    private static func focusComponents(_ mode: ZoomFocusMode) -> (Double, Double) {
        if case .manual(let x, let y) = mode { return (x, y) }
        // All auto segments are built with .manual focus mode, so this branch
        // is unreachable. Fall back to frame center if somehow encountered.
        return (0.5, 0.5)
    }
}
