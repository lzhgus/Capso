import CoreMedia
import Foundation
import os

/// The pauses of a recording on the host clock. Video, audio and cursor data are
/// all retimed against it so that they stay in sync after a pause.
public final class PauseTimeline: @unchecked Sendable {
    /// A run of samples to keep from an audio buffer, and where it starts in the recording.
    public struct AudioSegment: Sendable, Equatable {
        public let sampleRange: Range<Int>
        public let presentationTime: CMTime
    }

    private struct Span: Sendable {
        var start: CMTime
        var end: CMTime?
        var cumulativePaused: CMTime
        var startSeconds: TimeInterval
        var endSeconds: TimeInterval?
        var cumulativePausedSeconds: TimeInterval
    }

    private struct State: Sendable {
        var spans: [Span] = []
        var isMonotonic = true
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let now: @Sendable () -> CMTime

    public init(now: @escaping @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) }) {
        self.now = now
    }

    /// Opens a pause. Does nothing while already paused.
    public func pause(at time: CMTime? = nil) {
        let resolved = time ?? now()
        lock.withLock { state in
            if let last = state.spans.last {
                if last.end == nil { return }
                if let lastEnd = last.end, CMTimeCompare(resolved, lastEnd) < 0 {
                    state.isMonotonic = false
                }
                state.spans.append(Span(
                    start: resolved,
                    end: nil,
                    cumulativePaused: last.cumulativePaused,
                    startSeconds: resolved.seconds,
                    endSeconds: nil,
                    cumulativePausedSeconds: last.cumulativePausedSeconds
                ))
            } else {
                state.spans.append(Span(
                    start: resolved,
                    end: nil,
                    cumulativePaused: .zero,
                    startSeconds: resolved.seconds,
                    endSeconds: nil,
                    cumulativePausedSeconds: 0
                ))
            }
        }
    }

    /// Closes the open pause, if there is one.
    public func resume(at time: CMTime? = nil) {
        let resolved = time ?? now()
        lock.withLock { state in
            let count = state.spans.count
            guard count > 0, state.spans[count - 1].end == nil else { return }
            let start = state.spans[count - 1].start
            let end = CMTimeCompare(resolved, start) >= 0 ? resolved : start
            let delta = CMTimeSubtract(end, start)
            let prevCumulative = count >= 2 ? state.spans[count - 2].cumulativePaused : .zero
            let prevCumulativeSec = count >= 2 ? state.spans[count - 2].cumulativePausedSeconds : 0
            let endSec = end.seconds
            state.spans[count - 1].end = end
            state.spans[count - 1].endSeconds = endSec
            state.spans[count - 1].cumulativePaused = CMTimeAdd(prevCumulative, delta)
            state.spans[count - 1].cumulativePausedSeconds = prevCumulativeSec + max(0, endSec - state.spans[count - 1].startSeconds)
        }
    }

    /// Largest index `i` with `spans[i].start <= pts`, or `-1` if none.
    @inline(__always)
    private static func lastSpanIndexStartingAtOrBefore(_ pts: CMTime, in spans: [Span]) -> Int {
        var lo = 0
        var hi = spans.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if CMTimeCompare(spans[mid].start, pts) <= 0 {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo - 1
    }

    /// Largest index `i` with `spans[i].startSeconds <= hostSeconds`, or `-1` if none.
    @inline(__always)
    private static func lastSpanIndexStartingAtOrBefore(_ hostSeconds: TimeInterval, in spans: [Span]) -> Int {
        var lo = 0
        var hi = spans.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if spans[mid].startSeconds <= hostSeconds {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo - 1
    }

    /// `pts` with every earlier pause removed, or `nil` if it falls inside a pause.
    public func adjustedTime(for pts: CMTime) -> CMTime? {
        lock.withLock { state in
            let count = state.spans.count
            if count == 0 { return pts }
            if state.isMonotonic {
                let last = state.spans[count - 1]
                // O(1) hot path: active recording past all pauses or inside current open pause.
                if CMTimeCompare(pts, last.start) >= 0 {
                    guard let end = last.end, CMTimeCompare(end, pts) <= 0 else { return nil }
                    return CMTimeSubtract(pts, last.cumulativePaused)
                }
                // O(log P) binary search for historical / out-of-order PTS.
                let idx = Self.lastSpanIndexStartingAtOrBefore(pts, in: state.spans)
                if idx < 0 { return pts }
                let span = state.spans[idx]
                guard let end = span.end, CMTimeCompare(end, pts) <= 0 else { return nil }
                return CMTimeSubtract(pts, span.cumulativePaused)
            }
            var adjusted = pts
            for span in state.spans where CMTimeCompare(span.start, pts) <= 0 {
                guard let end = span.end, CMTimeCompare(end, pts) <= 0 else { return nil }
                adjusted = CMTimeSubtract(adjusted, CMTimeSubtract(end, span.start))
            }
            return adjusted
        }
    }

    /// Zero-allocation audio segment visitor used on the real-time audio writer path.
    /// Executes `body` outside the timeline lock.
    internal func forEachAudioSegment(
        pts: CMTime,
        duration: CMTime,
        sampleCount: Int,
        _ body: (AudioSegment) -> Void
    ) {
        guard sampleCount > 0, pts.isNumeric, duration.isNumeric, CMTimeCompare(duration, .zero) > 0 else { return }

        enum FastResult {
            case empty
            case single(AudioSegment)
            case multiple([AudioSegment])
        }

        let result: FastResult = lock.withLock { state in
            let count = state.spans.count
            if count == 0 {
                return .single(AudioSegment(sampleRange: 0..<sampleCount, presentationTime: pts))
            }
            if state.isMonotonic {
                let last = state.spans[count - 1]
                // O(1) hot path: buffer starts at or after the latest closed pause end -> untouched single segment.
                if let lastEnd = last.end, CMTimeCompare(pts, lastEnd) >= 0 {
                    return .single(AudioSegment(
                        sampleRange: 0..<sampleCount,
                        presentationTime: CMTimeSubtract(pts, last.cumulativePaused)
                    ))
                }
                // O(1) hot path: buffer starts inside an open pause -> completely dropped.
                if last.end == nil, CMTimeCompare(pts, last.start) >= 0 {
                    return .empty
                }
            }
            let segs = Self.computeAudioSegmentsLocked(
                spans: state.spans,
                isMonotonic: state.isMonotonic,
                pts: pts,
                duration: duration,
                sampleCount: sampleCount
            )
            if segs.isEmpty { return .empty }
            if segs.count == 1 { return .single(segs[0]) }
            return .multiple(segs)
        }

        switch result {
        case .empty:
            return
        case .single(let seg):
            body(seg)
        case .multiple(let segs):
            for seg in segs {
                body(seg)
            }
        }
    }

    /// Splits an audio buffer at the pause boundaries it crosses, dropping the paused samples.
    public func audioSegments(pts: CMTime, duration: CMTime, sampleCount: Int) -> [AudioSegment] {
        guard sampleCount > 0, pts.isNumeric, duration.isNumeric, CMTimeCompare(duration, .zero) > 0 else { return [] }
        return lock.withLock { state in
            let count = state.spans.count
            if count == 0 {
                return [AudioSegment(sampleRange: 0..<sampleCount, presentationTime: pts)]
            }
            if state.isMonotonic {
                let last = state.spans[count - 1]
                if let lastEnd = last.end, CMTimeCompare(pts, lastEnd) >= 0 {
                    return [AudioSegment(
                        sampleRange: 0..<sampleCount,
                        presentationTime: CMTimeSubtract(pts, last.cumulativePaused)
                    )]
                }
                if last.end == nil, CMTimeCompare(pts, last.start) >= 0 {
                    return []
                }
            }
            return Self.computeAudioSegmentsLocked(
                spans: state.spans,
                isMonotonic: state.isMonotonic,
                pts: pts,
                duration: duration,
                sampleCount: sampleCount
            )
        }
    }

    private static func computeAudioSegmentsLocked(
        spans: [Span],
        isMonotonic: Bool,
        pts: CMTime,
        duration: CMTime,
        sampleCount: Int
    ) -> [AudioSegment] {
        let bufferEnd = CMTimeAdd(pts, duration)
        let durationSeconds = duration.seconds

        @inline(__always)
        func sampleIndex(at boundary: CMTime) -> Int {
            if CMTimeCompare(boundary, pts) <= 0 { return 0 }
            if CMTimeCompare(boundary, bufferEnd) >= 0 { return sampleCount }
            let position = CMTimeSubtract(boundary, pts).seconds / durationSeconds * Double(sampleCount)
            // Keeps rounding noise from moving a boundary that sits exactly on a sample.
            return min(Int((position + 1e-6).rounded(.down)), sampleCount)
        }

        @inline(__always)
        func makeSegment(_ range: Range<Int>, removing paused: CMTime) -> AudioSegment {
            let offset = range.lowerBound == 0
                ? CMTime.zero
                : CMTimeMultiplyByRatio(duration, multiplier: Int32(range.lowerBound), divisor: Int32(sampleCount))
            return AudioSegment(
                sampleRange: range,
                presentationTime: CMTimeSubtract(CMTimeAdd(pts, offset), paused)
            )
        }

        var segments: [AudioSegment] = []
        var nextSample = 0
        var paused = CMTime.zero
        var startIdx = 0

        if isMonotonic, !spans.isEmpty {
            // Skip directly to the first span that could intersect `[pts, bufferEnd)` in O(log P).
            let beforeIdx = lastSpanIndexStartingAtOrBefore(pts, in: spans)
            if beforeIdx >= 0 {
                let candidate = spans[beforeIdx]
                if let end = candidate.end, CMTimeCompare(end, pts) <= 0 {
                    paused = candidate.cumulativePaused
                    startIdx = beforeIdx + 1
                } else {
                    paused = beforeIdx > 0 ? spans[beforeIdx - 1].cumulativePaused : .zero
                    startIdx = beforeIdx
                }
            }
        }

        for i in startIdx..<spans.count {
            let span = spans[i]
            if CMTimeCompare(span.start, bufferEnd) >= 0 {
                if isMonotonic { break }
                continue
            }
            if let end = span.end, CMTimeCompare(end, span.start) == 0 {
                continue
            }
            let pauseIndex = sampleIndex(at: span.start)
            if pauseIndex > nextSample {
                segments.append(makeSegment(nextSample..<pauseIndex, removing: paused))
            }
            nextSample = max(nextSample, span.end.map(sampleIndex(at:)) ?? sampleCount)
            if let end = span.end {
                paused = CMTimeAdd(paused, CMTimeSubtract(end, span.start))
            }
        }
        if nextSample < sampleCount {
            segments.append(makeSegment(nextSample..<sampleCount, removing: paused))
        }
        return segments
    }

    /// Seconds spent paused before `hostSeconds`, including a pause still in progress.
    public func totalPausedDuration(upTo hostSeconds: TimeInterval) -> TimeInterval {
        lock.withLock { state in
            let count = state.spans.count
            if count == 0 { return 0 }
            if state.isMonotonic {
                let idx = Self.lastSpanIndexStartingAtOrBefore(hostSeconds, in: state.spans)
                if idx < 0 { return 0 }
                let span = state.spans[idx]
                if let endSec = span.endSeconds, endSec <= hostSeconds {
                    return span.cumulativePausedSeconds
                }
                let prev = idx > 0 ? state.spans[idx - 1].cumulativePausedSeconds : 0
                return prev + max(0, hostSeconds - span.startSeconds)
            }
            return state.spans.reduce(0) { total, span in
                let end = min(span.endSeconds ?? hostSeconds, hostSeconds)
                return total + max(0, end - span.startSeconds)
            }
        }
    }

    public func isPaused(at hostSeconds: TimeInterval) -> Bool {
        lock.withLock { state in
            let count = state.spans.count
            if count == 0 { return false }
            if state.isMonotonic {
                let last = state.spans[count - 1]
                if hostSeconds >= last.startSeconds {
                    return last.endSeconds.map { hostSeconds < $0 } ?? true
                }
                let idx = Self.lastSpanIndexStartingAtOrBefore(hostSeconds, in: state.spans)
                guard idx >= 0 else { return false }
                let span = state.spans[idx]
                return span.endSeconds.map { hostSeconds < $0 } ?? true
            }
            return state.spans.contains { $0.startSeconds <= hostSeconds && hostSeconds < ($0.endSeconds ?? .infinity) }
        }
    }
}
