// Packages/ExportKit/Sources/ExportKit/BoundedVideoWriterFeeder.swift
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import SharedKit

struct SendablePixelBufferFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let pts: CMTime
}

/// Event-driven bounded queue feeding composited `CVPixelBuffer` frames to an
/// `AVAssetWriterInputPixelBufferAdaptor` via `requestMediaDataWhenReady(on:)` + `NSCondition`
/// + KVO on `writer.status`.
///
/// Supports both async producers (`enqueue(_:)`) and synchronous worker-thread producers
/// (`enqueueBlocking(pixelBuffer:pts:cancellationFlag:)`), eliminating sleep-polling backpressure
/// and overlapping decode/GPU compositing with VideoToolbox encoding.
final class BoundedVideoWriterFeeder: @unchecked Sendable {
    private let queue: DispatchQueue
    private let condition = NSCondition()
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let maxBufferedFrames: Int
    private let failureContext: String

    private var pendingFrames: [SendablePixelBufferFrame] = []
    private var producerFinished = false
    private var finished = false
    private var inputMarkedFinished = false
    private var terminatedError: Error?
    private var spaceWaiter: CheckedContinuation<Void, Error>?
    private var completionWaiter: CheckedContinuation<Void, Error>?
    private var lastAppendedPTSStorage: CMTime = .invalid
    // Owned strictly by `queue`.
    private var statusObservation: NSKeyValueObservation?

    var lastAppendedPTS: CMTime {
        condition.lock()
        defer { condition.unlock() }
        return lastAppendedPTSStorage
    }

    init(
        writer: AVAssetWriter,
        input: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        maxBufferedFrames: Int = 2,
        queueLabel: String = "com.capso.exportkit.video.feeder",
        qos: DispatchQoS = .default,
        failureContext: String = "Writer failed during video export."
    ) {
        self.queue = DispatchQueue(label: queueLabel, qos: qos)
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.maxBufferedFrames = max(1, maxBufferedFrames)
        self.failureContext = failureContext
    }

    deinit {
        statusObservation?.invalidate()
    }

    func throwIfFailed() throws {
        condition.lock()
        let err = terminatedError
        condition.unlock()
        if let err { throw err }
    }

    func start() {
        queue.async { [self] in
            condition.lock()
            let active = !finished && terminatedError == nil
            condition.unlock()
            guard active else { return }

            statusObservation = writer.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                guard let self else { return }
                guard self.writer.status != .writing else { return }
                let err: Error = self.writer.status == .cancelled
                    ? ExportError.cancelled
                    : ExportError.exportSessionFailed(
                        self.writer.error?.localizedDescription ?? self.failureContext
                    )
                self.condition.lock()
                let shouldNotify = !self.finished && self.terminatedError == nil
                let waiter: CheckedContinuation<Void, Error>?
                if shouldNotify {
                    self.terminatedError = err
                    self.pendingFrames.removeAll()
                    waiter = self.spaceWaiter
                    self.spaceWaiter = nil
                    self.condition.broadcast()
                } else {
                    waiter = nil
                }
                self.condition.unlock()
                waiter?.resume(throwing: err)
                if shouldNotify {
                    self.queue.async { [self] in
                        self.failOnQueue(err)
                    }
                }
            }

            if writer.status != .writing {
                handleWriterNotWritingOnQueue()
                return
            }

            input.requestMediaDataWhenReady(on: queue) { [self] in
                self.drainOnQueue()
            }
        }
    }

    /// Asynchronously enqueues a frame, suspending when the bounded queue is full.
    func enqueue(_ frame: SendablePixelBufferFrame) async throws {
        while true {
            try Task.checkCancellation()
            enum Action {
                case enqueued
                case failed(Error)
                case wait
            }
            let action: Action = {
                condition.lock()
                defer { condition.unlock() }
                if let err = terminatedError {
                    return .failed(err)
                }
                if finished {
                    return .failed(terminatedError ?? ExportError.cancelled)
                }
                if pendingFrames.count < maxBufferedFrames {
                    pendingFrames.append(frame)
                    return .enqueued
                }
                return .wait
            }()
            switch action {
            case .enqueued:
                queue.async { [self] in self.drainOnQueue() }
                return
            case .failed(let err):
                throw err
            case .wait:
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        let immediate: Result<Void, Error>? = {
                            condition.lock()
                            defer { condition.unlock() }
                            if let err = terminatedError {
                                return .failure(err)
                            }
                            if finished {
                                return .failure(terminatedError ?? ExportError.cancelled)
                            }
                            if Task.isCancelled {
                                return .failure(ExportError.cancelled)
                            }
                            if pendingFrames.count < maxBufferedFrames {
                                return .success(())
                            }
                            spaceWaiter = cont
                            return nil
                        }()
                        if let immediate {
                            cont.resume(with: immediate)
                        } else {
                            queue.async { [self] in self.drainOnQueue() }
                        }
                    }
                } onCancel: {
                    self.cancel()
                }
            }
        }
    }

    /// Enqueues an output `CVPixelBuffer` from a blocking worker thread, sleeping on
    /// `NSCondition` only when the bounded ring is full, and dispatching `drainOnQueue()`
    /// on empty -> non-empty transitions so the writer's serial queue never blocks.
    func enqueueBlocking(
        pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        cancellationFlag: BlockingCancellationFlag
    ) throws {
        condition.lock()
        while pendingFrames.count >= maxBufferedFrames && terminatedError == nil && !finished {
            if cancellationFlag.isCancelled {
                condition.unlock()
                cancel()
                throw ExportError.cancelled
            }
            condition.wait(until: Date(timeIntervalSinceNow: 0.02))
        }
        if let err = terminatedError {
            condition.unlock()
            throw err
        }
        if finished {
            condition.unlock()
            return
        }
        if cancellationFlag.isCancelled {
            condition.unlock()
            cancel()
            throw ExportError.cancelled
        }
        let wasEmpty = pendingFrames.isEmpty
        pendingFrames.append(SendablePixelBufferFrame(pixelBuffer: pixelBuffer, pts: pts))
        condition.unlock()

        if wasEmpty {
            queue.async { [self] in self.drainOnQueue() }
        }
    }

    func finish() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                condition.lock()
                let immediate: Result<Void, Error>?
                if let err = terminatedError {
                    immediate = .failure(err)
                } else if Task.isCancelled {
                    immediate = .failure(ExportError.cancelled)
                } else if finished {
                    immediate = .success(())
                } else {
                    producerFinished = true
                    completionWaiter = cont
                    condition.broadcast()
                    immediate = nil
                }
                condition.unlock()

                if let immediate {
                    cont.resume(with: immediate)
                } else {
                    queue.async { [self] in self.drainOnQueue() }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        condition.lock()
        if terminatedError == nil && !finished {
            terminatedError = ExportError.cancelled
        }
        let effectiveError = terminatedError ?? ExportError.cancelled
        pendingFrames.removeAll()
        let s = spaceWaiter
        spaceWaiter = nil
        let c = completionWaiter
        completionWaiter = nil
        condition.broadcast()
        condition.unlock()

        s?.resume(throwing: effectiveError)
        c?.resume(throwing: effectiveError)
        queue.async { [self] in
            self.finalizeCancellationOnQueue()
        }
    }

    /// Terminates feeder state, performs conditional `input.markAsFinished()` on `queue`
    /// (only when `writer.status == .writing`), and waits until `queue` is completely drained
    /// so callers can safely invoke `writer.cancelWriting()` with zero AVFoundation races.
    func cancelAndDrain() async {
        cancel()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                self.finalizeCancellationOnQueue()
                cont.resume()
            }
        }
    }

    private func finalizeCancellationOnQueue() {
        statusObservation?.invalidate()
        statusObservation = nil
        condition.lock()
        if terminatedError == nil && !finished {
            terminatedError = ExportError.cancelled
        }
        let effectiveError = terminatedError ?? ExportError.cancelled
        finished = true
        pendingFrames.removeAll()
        let shouldMark = !inputMarkedFinished
        inputMarkedFinished = true
        let s = spaceWaiter
        spaceWaiter = nil
        let c = completionWaiter
        completionWaiter = nil
        condition.broadcast()
        condition.unlock()

        if shouldMark, writer.status == .writing {
            input.markAsFinished()
        }
        s?.resume(throwing: effectiveError)
        c?.resume(throwing: effectiveError)
    }

    private func handleWriterNotWritingOnQueue() {
        if writer.status == .cancelled {
            failOnQueue(ExportError.cancelled)
        } else {
            failOnQueue(ExportError.exportSessionFailed(
                writer.error?.localizedDescription ?? failureContext
            ))
        }
    }

    private func drainOnQueue() {
        condition.lock()
        if finished {
            condition.unlock()
            return
        }
        if let err = terminatedError {
            condition.unlock()
            failOnQueue(err)
            return
        }
        condition.unlock()

        guard writer.status == .writing else {
            handleWriterNotWritingOnQueue()
            return
        }

        while input.isReadyForMoreMediaData {
            condition.lock()
            if finished {
                condition.unlock()
                return
            }
            if let err = terminatedError {
                condition.unlock()
                failOnQueue(err)
                return
            }
            guard !pendingFrames.isEmpty else {
                condition.unlock()
                break
            }
            let frame = pendingFrames.removeFirst()
            var waiterToResume: CheckedContinuation<Void, Error>?
            if pendingFrames.count < maxBufferedFrames, let w = spaceWaiter {
                spaceWaiter = nil
                waiterToResume = w
            }
            condition.signal()
            condition.unlock()

            waiterToResume?.resume()

            guard writer.status == .writing else {
                handleWriterNotWritingOnQueue()
                return
            }
            let appended: Bool = autoreleasepool {
                adaptor.append(frame.pixelBuffer, withPresentationTime: frame.pts)
            }
            if !appended {
                failOnQueue(ExportError.exportSessionFailed(
                    writer.error?.localizedDescription ?? "Failed to append composited video frame."
                ))
                return
            }
            if frame.pts.isValid {
                condition.lock()
                if !lastAppendedPTSStorage.isValid || CMTimeCompare(frame.pts, lastAppendedPTSStorage) > 0 {
                    lastAppendedPTSStorage = frame.pts
                }
                condition.unlock()
            }
        }

        // Check completion outside `input.isReadyForMoreMediaData` so `finish()` never stalls
        // under backpressure when the producer completes while the input is temporarily not ready.
        condition.lock()
        guard !finished, terminatedError == nil, producerFinished, pendingFrames.isEmpty else {
            condition.unlock()
            return
        }
        finished = true
        let shouldMark = !inputMarkedFinished
        inputMarkedFinished = true
        let c = completionWaiter
        completionWaiter = nil
        condition.broadcast()
        condition.unlock()

        statusObservation?.invalidate()
        statusObservation = nil
        if shouldMark, writer.status == .writing {
            input.markAsFinished()
        }
        c?.resume()
    }

    private func failOnQueue(_ error: Error) {
        statusObservation?.invalidate()
        statusObservation = nil
        condition.lock()
        if finished {
            condition.unlock()
            return
        }
        if terminatedError == nil {
            terminatedError = error
        }
        let effectiveError = terminatedError ?? error
        finished = true
        pendingFrames.removeAll()
        let shouldMark = !inputMarkedFinished
        inputMarkedFinished = true
        let s = spaceWaiter
        spaceWaiter = nil
        let c = completionWaiter
        completionWaiter = nil
        condition.broadcast()
        condition.unlock()

        if shouldMark, writer.status == .writing {
            input.markAsFinished()
        }
        s?.resume(throwing: effectiveError)
        c?.resume(throwing: effectiveError)
    }
}
