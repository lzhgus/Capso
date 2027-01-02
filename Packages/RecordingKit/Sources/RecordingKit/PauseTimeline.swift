import CoreMedia
import Foundation

/// The pauses of a recording on the host clock. Video, audio and cursor data are
/// all retimed against it so that they stay in sync after a pause.
public final class PauseTimeline: @unchecked Sendable {
    /// A run of samples to keep from an audio buffer, and where it starts in the recording.
    public struct AudioSegment: Sendable, Equatable {
        public let sampleRange: Range<Int>
        public let presentationTime: CMTime
    }

    private let lock = NSLock()
    private let now: @Sendable () -> CMTime
    private var spans: [(start: CMTime, end: CMTime?)] = []

    public init(now: @escaping @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) }) {
        self.now = now
    }

    /// Opens a pause. Does nothing while already paused.
    public func pause(at time: CMTime? = nil) {
        lock.withLock {
            if let last = spans.last, last.end == nil { return }
            spans.append((time ?? now(), nil))
        }
    }

    /// Closes the open pause, if there is one.
    public func resume(at time: CMTime? = nil) {
        lock.withLock {
            guard let last = spans.last, last.end == nil else { return }
            spans[spans.count - 1].end = max(last.start, time ?? now())
        }
    }

    /// `pts` with every earlier pause removed, or `nil` if it falls inside a pause.
    public func adjustedTime(for pts: CMTime) -> CMTime? {
        lock.withLock { retime(pts) }
    }

    /// A frame can wait in SCK or on the writer lock across a transition. Check
    /// all three clocks in one snapshot, before it can become the static hold.
    func adjustedVideoTime(for pts: CMTime, displayedAt: CMTime?, receivedAt: CMTime) -> CMTime? {
        lock.withLock {
            if let last = spans.last {
                guard let end = last.end else { return nil }
                // Keep even very late frames subject to the display check. Only
                // discard the auxiliary clock for gross skew (60 frames at 30 fps).
                let display = displayedAt.flatMap { time in
                    time.isNumeric && time > .zero && abs(time.seconds - pts.seconds) <= 2 ? time : nil
                }
                guard receivedAt >= end, pts >= end, (display ?? pts) >= end else {
                    #if DEBUG
                    let display = displayedAt.map { ($0 - end).seconds } ?? .nan
                    capsoLog("Dropped frame relative to resume (s): display \(display), PTS \((pts - end).seconds), receipt \((receivedAt - end).seconds)")
                    #endif
                    return nil
                }
            }
            return retime(pts)
        }
    }

    private func retime(_ pts: CMTime) -> CMTime? {
        var adjusted = pts
        for span in spans where span.start <= pts {
            guard let end = span.end, end <= pts else { return nil }
            adjusted = adjusted - (end - span.start)
        }
        return adjusted
    }

    /// Splits an audio buffer at the pause boundaries it crosses, dropping the paused samples.
    public func audioSegments(pts: CMTime, duration: CMTime, sampleCount: Int) -> [AudioSegment] {
        guard sampleCount > 0, pts.isNumeric, duration.isNumeric, duration > .zero else { return [] }
        let bufferEnd = pts + duration

        func sampleIndex(at boundary: CMTime) -> Int {
            if boundary <= pts { return 0 }
            if boundary >= bufferEnd { return sampleCount }
            let position = (boundary - pts).seconds / duration.seconds * Double(sampleCount)
            // Keeps rounding noise from moving a boundary that sits exactly on a sample.
            return min(Int((position + 1e-6).rounded(.down)), sampleCount)
        }
        func segment(_ range: Range<Int>, removing paused: CMTime) -> AudioSegment {
            let offset = CMTimeMultiplyByRatio(
                duration, multiplier: Int32(range.lowerBound), divisor: Int32(sampleCount)
            )
            return AudioSegment(sampleRange: range, presentationTime: pts + offset - paused)
        }

        return lock.withLock {
            var segments: [AudioSegment] = []
            var nextSample = 0
            var paused = CMTime.zero
            for span in spans where span.start < bufferEnd && span.end != span.start {
                let pauseIndex = sampleIndex(at: span.start)
                if pauseIndex > nextSample {
                    segments.append(segment(nextSample..<pauseIndex, removing: paused))
                }
                nextSample = max(nextSample, span.end.map(sampleIndex(at:)) ?? sampleCount)
                if let end = span.end { paused = paused + (end - span.start) }
            }
            if nextSample < sampleCount {
                segments.append(segment(nextSample..<sampleCount, removing: paused))
            }
            return segments
        }
    }

    /// Seconds spent paused before `hostSeconds`, including a pause still in progress.
    public func totalPausedDuration(upTo hostSeconds: TimeInterval) -> TimeInterval {
        lock.withLock {
            spans.reduce(0) { total, span in
                let end = min(span.end?.seconds ?? hostSeconds, hostSeconds)
                return total + max(0, end - span.start.seconds)
            }
        }
    }

    public func isPaused(at hostSeconds: TimeInterval) -> Bool {
        lock.withLock {
            spans.contains { $0.start.seconds <= hostSeconds && hostSeconds < ($0.end?.seconds ?? .infinity) }
        }
    }
}

/// orderOut changes window ordering before WindowServer presents the new scene.
struct ResumeFence {
    private var target: TimeInterval?

    mutating func ready(visible: Bool, lastPresentation: TimeInterval, nextPresentation: TimeInterval) -> Bool {
        guard !visible else {
            target = nil
            return false
        }
        if let target { return lastPresentation >= target }
        target = nextPresentation
        return false
    }
}
