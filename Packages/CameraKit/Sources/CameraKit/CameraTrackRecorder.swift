import AVFoundation
import CoreMedia
import Foundation
import os

/// Maps host clock times to times in the camera video, which starts when the screen
/// recording does and leaves out the same pauses.
struct CameraTimestampMapper: Sendable {
    static let timescale: CMTimeScale = 600

    private struct PauseSpan: Sendable {
        var start: TimeInterval
        var end: TimeInterval?
        /// Cumulative paused seconds after `origin` for all closed spans up to and including this one.
        var cumulativeAfterOrigin: TimeInterval
    }

    private(set) var origin: TimeInterval?
    private var pauses: [PauseSpan] = []
    private var isMonotonic = true
    private var lastPTS: CMTime?

    /// The first origin wins.
    mutating func setOrigin(hostTime: TimeInterval) {
        guard origin == nil else { return }
        origin = hostTime
        recomputeCumulative()
    }

    /// Does nothing while already paused.
    mutating func pause(at hostTime: TimeInterval) {
        if let last = pauses.last {
            if last.end == nil { return }
            if let lastEnd = last.end, hostTime < lastEnd {
                isMonotonic = false
            }
            pauses.append(PauseSpan(
                start: hostTime,
                end: nil,
                cumulativeAfterOrigin: last.cumulativeAfterOrigin
            ))
        } else {
            pauses.append(PauseSpan(start: hostTime, end: nil, cumulativeAfterOrigin: 0))
        }
    }

    mutating func resume(at hostTime: TimeInterval) {
        let count = pauses.count
        guard count > 0, pauses[count - 1].end == nil else { return }
        let start = pauses[count - 1].start
        let end = max(start, hostTime)
        pauses[count - 1].end = end
        let prevCumulative = count >= 2 ? pauses[count - 2].cumulativeAfterOrigin : 0
        if let origin {
            let effective = max(0, end - max(start, origin))
            pauses[count - 1].cumulativeAfterOrigin = prevCumulative + effective
        } else {
            pauses[count - 1].cumulativeAfterOrigin = 0
        }
    }

    private mutating func recomputeCumulative() {
        guard let origin else { return }
        var running: TimeInterval = 0
        for i in 0..<pauses.count {
            if let end = pauses[i].end {
                running += max(0, end - max(pauses[i].start, origin))
            }
            pauses[i].cumulativeAfterOrigin = running
        }
    }

    /// Returns the index of the last span with `span.start <= hostTime`, or `-1` if none.
    @inline(__always)
    private func lastSpanStartingAtOrBefore(_ hostTime: TimeInterval) -> Int {
        var lo = 0
        var hi = pauses.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if pauses[mid].start <= hostTime {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo - 1
    }

    func isPaused(at hostTime: TimeInterval) -> Bool {
        let count = pauses.count
        guard count > 0 else { return false }
        if isMonotonic {
            let last = pauses[count - 1]
            if hostTime >= last.start {
                return last.end.map { hostTime < $0 } ?? true
            }
            let idx = lastSpanStartingAtOrBefore(hostTime)
            guard idx >= 0 else { return false }
            let span = pauses[idx]
            return span.end.map { hostTime < $0 } ?? true
        }
        return pauses.contains { $0.start <= hostTime && hostTime < ($0.end ?? .infinity) }
    }

    /// Records a timestamp written directly (e.g. a synthetic frame at `.zero`)
    /// so later frames cannot reuse the same PTS.
    mutating func markWritten(_ pts: CMTime) {
        if let lastPTS, pts <= lastPTS { return }
        lastPTS = pts
    }

    /// `nil` before the origin, inside a pause, or if it wouldn't come after the last time returned.
    mutating func adjustedPTS(for hostTime: TimeInterval) -> CMTime? {
        guard hostTime.isFinite, let origin, hostTime >= origin else { return nil }
        let paused: TimeInterval
        let count = pauses.count
        if count == 0 {
            paused = 0
        } else if isMonotonic {
            let last = pauses[count - 1]
            if hostTime >= last.start {
                guard let end = last.end, hostTime >= end else { return nil }
                paused = last.cumulativeAfterOrigin
            } else {
                let idx = lastSpanStartingAtOrBefore(hostTime)
                if idx < 0 {
                    paused = 0
                } else {
                    let span = pauses[idx]
                    guard let end = span.end, hostTime >= end else { return nil }
                    paused = span.cumulativeAfterOrigin
                }
            }
        } else {
            guard !isPaused(at: hostTime) else { return nil }
            paused = pauses.reduce(0) { total, pause in
                guard let end = pause.end, end <= hostTime else { return total }
                return total + max(0, end - max(pause.start, origin))
            }
        }
        let pts = CMTime(seconds: hostTime - origin - paused, preferredTimescale: Self.timescale)
        if let lastPTS, pts <= lastPTS { return nil }
        lastPTS = pts
        return pts
    }
}

/// Writes camera frames to their own movie, in sync with a screen recording.
public final class CameraTrackRecorder: @unchecked Sendable {
    private let url: URL
    /// Narrow unfair lock for lightweight timeline/state transitions (`pause`, `resume`, `isClosed`).
    /// Never held across `AVAssetWriter` initialization or `adaptor.append` so `@MainActor`
    /// pause/resume never stalls behind VideoToolbox encoding.
    private let stateLock = OSAllocatedUnfairLock()
    /// Serializes `AVAssetWriter` setup, `adaptor.append`, and `close`.
    /// Lock ordering invariant: always acquire `writerLock` before `stateLock` when holding both.
    private let writerLock = OSAllocatedUnfairLock()

    // Guarded by `stateLock`.
    private var mapper = CameraTimestampMapper()
    private var earlyFrame: CVPixelBuffer?
    private var hasWrittenFrames = false
    private var isClosed = false

    // Guarded by `writerLock`.
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?

    public init(url: URL) {
        self.url = url
    }

    // MARK: - Timeline

    /// Sets the host time, in seconds, at which the camera video starts.
    public func setOrigin(hostTime: TimeInterval) {
        writerLock.withLockUnchecked {
            let pendingEarly: CVPixelBuffer? = stateLock.withLockUnchecked {
                mapper.setOrigin(hostTime: hostTime)
                let frame = (!hasWrittenFrames && !isClosed) ? earlyFrame : nil
                earlyFrame = nil
                return frame
            }
            if let pendingEarly {
                writeLocked(pendingEarly, at: .zero)
            }
        }
    }

    public func pause(at hostTime: TimeInterval) {
        stateLock.withLockUnchecked { mapper.pause(at: hostTime) }
    }

    public func resume(at hostTime: TimeInterval) {
        stateLock.withLockUnchecked { mapper.resume(at: hostTime) }
    }

    // MARK: - Frames

    /// - Parameter clock: The clock the buffer's timestamps are on; `nil` means the host clock.
    func append(_ sampleBuffer: CMSampleBuffer, clock: CMClock?) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let hostClock = CMClockGetHostTimeClock()
        if let clock, clock !== hostClock {
            time = CMSyncConvertTime(time, from: clock, to: hostClock)
        }
        guard time.isNumeric else { return }
        append(pixelBuffer, hostTime: time.seconds)
    }

    func append(_ pixelBuffer: CVPixelBuffer, hostTime: TimeInterval) {
        writerLock.withLockUnchecked {
            let closed = stateLock.withLockUnchecked { isClosed }
            guard !closed else { return }

            // Set up on the first frame, so that the recording's first frame isn't held up by it.
            if writer == nil, !startWriterLocked(matching: pixelBuffer) {
                stateLock.withLockUnchecked { isClosed = true }
                return
            }

            let targetPTS: CMTime? = stateLock.withLockUnchecked {
                guard !isClosed else { return nil }
                guard mapper.origin != nil else {
                    earlyFrame = pixelBuffer
                    return nil
                }
                if hasWrittenFrames {
                    return mapper.adjustedPTS(for: hostTime)
                } else if !mapper.isPaused(at: hostTime) {
                    // Covers the moment before the camera's first frame, which would otherwise have no picture.
                    return .zero
                }
                return nil
            }
            guard let targetPTS else { return }
            writeLocked(pixelBuffer, at: targetPTS)
        }
    }

    private func writeLocked(_ pixelBuffer: CVPixelBuffer, at time: CMTime) {
        guard let input, input.isReadyForMoreMediaData, let adaptor else { return }
        if adaptor.append(pixelBuffer, withPresentationTime: time) {
            stateLock.withLockUnchecked {
                hasWrittenFrames = true
                mapper.markWritten(time)
            }
        } else {
            NSLog("[Capso] Camera track append failed: %@", String(describing: writer?.error))
        }
    }

    private func startWriterLocked(matching pixelBuffer: CVPixelBuffer) -> Bool {
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            // Keeps the file readable if the app quits before the recording is finished.
            writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: max(2, CVPixelBufferGetWidth(pixelBuffer) & ~1),
                AVVideoHeightKey: max(2, CVPixelBufferGetHeight(pixelBuffer) & ~1),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 6_000_000,
                    AVVideoMaxKeyFrameIntervalDurationKey: 1,
                    AVVideoAllowFrameReorderingKey: false,
                ] as [String: Any],
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
            writer.add(input)
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
            guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            writer.startSession(atSourceTime: .zero)
            self.writer = writer
            self.input = input
            self.adaptor = adaptor
            return true
        } catch {
            NSLog("[Capso] Camera track setup failed: %@", String(describing: error))
            return false
        }
    }

    // MARK: - Finishing

    /// Returns the finished movie, or `nil` if there is nothing worth keeping.
    public func finish() async -> URL? {
        guard let writer = close(keepingFrames: true) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        if writer.status == .writing { await writer.finishWriting() }
        if writer.status == .completed { return url }

        NSLog("[Capso] Camera track didn't finish: %@", String(describing: writer.error))
        // What was written before a failure can usually still be played.
        if (try? await AVURLAsset(url: url).load(.isPlayable)) == true { return url }
        try? FileManager.default.removeItem(at: url)
        return nil
    }

    /// Stops recording and deletes the movie.
    public func discard() {
        _ = close(keepingFrames: false)
        try? FileManager.default.removeItem(at: url)
    }

    /// Returns the writer if it still has to be finished.
    private func close(keepingFrames: Bool) -> AVAssetWriter? {
        // Flip `isClosed` immediately under `stateLock` so concurrent callers bail out fast.
        let hadWrittenFrames: Bool = stateLock.withLockUnchecked {
            isClosed = true
            earlyFrame = nil
            return hasWrittenFrames
        }
        return writerLock.withLockUnchecked {
            let finalWritten = hadWrittenFrames || stateLock.withLockUnchecked { hasWrittenFrames }
            defer { writer = nil; input = nil; adaptor = nil }
            guard let writer else { return nil }
            guard keepingFrames, finalWritten else {
                if writer.status == .writing { writer.cancelWriting() }
                return nil
            }
            if writer.status == .writing { input?.markAsFinished() }
            return writer
        }
    }
}
