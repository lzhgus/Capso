// Packages/ExportKit/Sources/ExportKit/AssetReaderWriterDrainer.swift
import AVFoundation
import CoreMedia
import Foundation
import SharedKit

/// Shared event-driven `AVAssetReader` -> `AVAssetWriter` sample drainer supporting
/// video-only, audio-only (M4A), and muxed video+audio (MP4) export pipelines.
enum AssetReaderWriterDrainer {
    private final class DrainState: @unchecked Sendable {
        let queue: DispatchQueue
        let reader: AVAssetReader
        let writer: AVAssetWriter
        let videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        let audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        let postMixAudioGain: Float
        let applyAudioSoftLimiter: Bool
        let startSeconds: Double
        let totalDuration: Double
        let stage: ExportStage
        let tracker: ExportProgressTracker
        let onSampleAppended: (@Sendable (Int) -> Void)?
        let continuation: CheckedContinuation<Void, Error>
        let cancellationFlag = BlockingCancellationFlag()
        var videoDone: Bool
        var audioDone: Bool
        var completed = false
        var appendedSampleCount = 0
        var audioScratch: [Float] = []
        var statusObservation: NSKeyValueObservation?

        init(
            queueLabel: String,
            reader: AVAssetReader,
            writer: AVAssetWriter,
            videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
            audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
            postMixAudioGain: Float,
            applyAudioSoftLimiter: Bool = false,
            startSeconds: Double,
            totalDuration: Double,
            stage: ExportStage,
            tracker: ExportProgressTracker,
            onSampleAppended: (@Sendable (Int) -> Void)?,
            continuation: CheckedContinuation<Void, Error>
        ) {
            self.queue = DispatchQueue(label: queueLabel)
            self.reader = reader
            self.writer = writer
            self.videoPair = videoPair
            self.audioPair = audioPair
            self.postMixAudioGain = postMixAudioGain
            self.applyAudioSoftLimiter = applyAudioSoftLimiter
            self.startSeconds = startSeconds
            self.totalDuration = totalDuration
            self.stage = stage
            self.tracker = tracker
            self.onSampleAppended = onSampleAppended
            self.continuation = continuation
            self.videoDone = videoPair == nil
            self.audioDone = audioPair == nil
        }

        deinit {
            statusObservation?.invalidate()
        }

        func start() {
            queue.async { [self] in
                guard !completed else { return }
                if cancellationFlag.isCancelled {
                    cancelOnQueue()
                    return
                }
                statusObservation = writer.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                    guard let self else { return }
                    self.queue.async { [self] in
                        guard !self.completed, self.writer.status != .writing else { return }
                        if self.writer.status == .cancelled || self.cancellationFlag.isCancelled {
                            self.cancelOnQueue()
                        } else {
                            self.fail(self.writer.error?.localizedDescription ?? "Writer failed while draining samples")
                        }
                    }
                }
                if writer.status != .writing {
                    if writer.status == .cancelled || cancellationFlag.isCancelled {
                        cancelOnQueue()
                    } else {
                        fail(writer.error?.localizedDescription ?? "Writer stopped before draining samples")
                    }
                    return
                }
                if let pair = videoPair {
                    pair.input.requestMediaDataWhenReady(on: queue) { [self] in
                        guard !self.videoDone, let pair = self.videoPair else { return }
                        self.drain(
                            output: pair.output,
                            input: pair.input,
                            isAudio: false,
                            failureMessage: "Failed to append video sample"
                        ) {
                            self.videoDone = true
                        }
                    }
                }
                if let pair = audioPair {
                    pair.input.requestMediaDataWhenReady(on: queue) { [self] in
                        guard !self.audioDone, let pair = self.audioPair else { return }
                        self.drain(
                            output: pair.output,
                            input: pair.input,
                            isAudio: true,
                            failureMessage: "Failed to append audio sample"
                        ) {
                            self.audioDone = true
                        }
                    }
                }
            }
        }

        func cancel() {
            cancellationFlag.cancel()
            queue.async { [self] in
                self.cancelOnQueue()
            }
        }

        private func cancelOnQueue() {
            guard !completed else { return }
            completed = true
            statusObservation?.invalidate()
            statusObservation = nil
            if !videoDone {
                if writer.status == .writing {
                    videoPair?.input.markAsFinished()
                }
                videoDone = true
            }
            if !audioDone {
                if writer.status == .writing {
                    audioPair?.input.markAsFinished()
                }
                audioDone = true
            }
            reader.cancelReading()
            writer.cancelWriting()
            continuation.resume(throwing: ExportError.cancelled)
        }

        private func drain(
            output: AVAssetReaderOutput,
            input: AVAssetWriterInput,
            isAudio: Bool,
            failureMessage: String,
            markDone: () -> Void
        ) {
            guard !completed else { return }
            while input.isReadyForMoreMediaData {
                if cancellationFlag.isCancelled {
                    cancelOnQueue()
                    return
                }
                guard writer.status == .writing else {
                    fail(writer.error?.localizedDescription ?? failureMessage)
                    return
                }
                let keepGoing: Bool = autoreleasepool {
                    if let rawBuffer = output.copyNextSampleBuffer() {
                        if cancellationFlag.isCancelled {
                            cancelOnQueue()
                            return false
                        }
                        let pts = CMSampleBufferGetPresentationTimeStamp(rawBuffer).seconds
                        let buffer: CMSampleBuffer = isAudio
                            ? AudioMixHelper.processPostMixSampleBuffer(
                                rawBuffer,
                                output: output,
                                postMixGain: postMixAudioGain,
                                applySoftLimiter: applyAudioSoftLimiter,
                                scratchBuffer: &audioScratch
                            )
                            : rawBuffer
                        if !input.append(buffer) {
                            fail(writer.error?.localizedDescription ?? failureMessage)
                            return false
                        }
                        appendedSampleCount += 1
                        onSampleAppended?(appendedSampleCount)
                        // Prefer video PTS for progress when video is present; fall back to audio PTS.
                        if (!isAudio || videoPair == nil), pts.isFinite {
                            tracker.reportPTS(
                                pts,
                                startSeconds: startSeconds,
                                totalDuration: totalDuration,
                                stage: stage,
                                startFraction: 0.08,
                                endFraction: 0.96
                            )
                        }
                        return true
                    } else {
                        input.markAsFinished()
                        markDone()
                        checkFinished()
                        return false
                    }
                }
                if !keepGoing { return }
            }
        }

        private func fail(_ message: String) {
            guard !completed else { return }
            completed = true
            statusObservation?.invalidate()
            statusObservation = nil
            if !videoDone {
                if writer.status == .writing {
                    videoPair?.input.markAsFinished()
                }
                videoDone = true
            }
            if !audioDone {
                if writer.status == .writing {
                    audioPair?.input.markAsFinished()
                }
                audioDone = true
            }
            continuation.resume(throwing: ExportError.exportSessionFailed(message))
        }

        private func checkFinished() {
            guard !completed, videoDone, audioDone else { return }
            completed = true
            statusObservation?.invalidate()
            statusObservation = nil
            continuation.resume()
        }
    }

    static func drain(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)? = nil,
        audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)? = nil,
        postMixAudioGain: Float = 1.0,
        applyAudioSoftLimiter: Bool = false,
        startSeconds: Double = 0.0,
        totalDuration: Double,
        stage: ExportStage = .encoding,
        tracker: ExportProgressTracker,
        queueLabel: String = "com.capso.exportkit.drain",
        onSampleAppended: (@Sendable (Int) -> Void)? = nil
    ) async throws {
        let slot = LockedSlot<DrainState>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let state = DrainState(
                    queueLabel: queueLabel,
                    reader: reader,
                    writer: writer,
                    videoPair: videoPair,
                    audioPair: audioPair,
                    postMixAudioGain: postMixAudioGain,
                    applyAudioSoftLimiter: applyAudioSoftLimiter,
                    startSeconds: startSeconds,
                    totalDuration: totalDuration,
                    stage: stage,
                    tracker: tracker,
                    onSampleAppended: onSampleAppended,
                    continuation: cont
                )
                if slot.store(state) {
                    state.cancel()
                } else {
                    state.start()
                }
            }
        } onCancel: {
            slot.markCancelledAndTake()?.cancel()
        }
    }

    // MARK: - Decoupled Audio-Lane Drainer (for parallel video feeder pipelines)

    private final class AudioLaneState: @unchecked Sendable {
        let queue: DispatchQueue
        let writer: AVAssetWriter
        let output: AVAssetReaderAudioMixOutput
        let input: AVAssetWriterInput
        let readerLock: NSLock?
        let postMixGain: Float
        let applySoftLimiter: Bool
        let failureContext: String
        let onWaitingForReady: (@Sendable () -> Void)?
        let continuation: CheckedContinuation<Void, Error>
        let cancellationFlag = BlockingCancellationFlag()
        var completed = false
        var audioScratch: [Float] = []
        var statusObservation: NSKeyValueObservation?

        init(
            queueLabel: String,
            qos: DispatchQoS,
            writer: AVAssetWriter,
            output: AVAssetReaderAudioMixOutput,
            input: AVAssetWriterInput,
            readerLock: NSLock?,
            postMixGain: Float,
            applySoftLimiter: Bool,
            failureContext: String,
            onWaitingForReady: (@Sendable () -> Void)?,
            continuation: CheckedContinuation<Void, Error>
        ) {
            self.queue = DispatchQueue(label: queueLabel, qos: qos)
            self.writer = writer
            self.output = output
            self.input = input
            self.readerLock = readerLock
            self.postMixGain = postMixGain
            self.applySoftLimiter = applySoftLimiter
            self.failureContext = failureContext
            self.onWaitingForReady = onWaitingForReady
            self.continuation = continuation
        }

        deinit {
            statusObservation?.invalidate()
        }

        func start() {
            queue.async { [self] in
                guard !completed else { return }
                if cancellationFlag.isCancelled {
                    finish(throwing: ExportError.cancelled)
                    return
                }
                statusObservation = writer.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                    guard let self else { return }
                    self.queue.async { [self] in
                        guard !self.completed, self.writer.status != .writing else { return }
                        self.handleWriterNotWriting()
                    }
                }
                if writer.status != .writing {
                    handleWriterNotWriting()
                    return
                }
                input.requestMediaDataWhenReady(on: queue) { [self] in
                    self.drain()
                }
            }
        }

        func cancel() {
            cancellationFlag.cancel()
            queue.async { [self] in
                self.finish(throwing: ExportError.cancelled)
            }
        }

        private func handleWriterNotWriting() {
            guard !completed else { return }
            if writer.status == .cancelled || cancellationFlag.isCancelled {
                finish(throwing: ExportError.cancelled)
            } else {
                finish(throwing: ExportError.exportSessionFailed(
                    writer.error?.localizedDescription ?? failureContext
                ))
            }
        }

        private func drain() {
            guard !completed else { return }
            if cancellationFlag.isCancelled {
                finish(throwing: ExportError.cancelled)
                return
            }
            if writer.status != .writing {
                handleWriterNotWriting()
                return
            }
            while input.isReadyForMoreMediaData {
                if cancellationFlag.isCancelled {
                    finish(throwing: ExportError.cancelled)
                    return
                }
                guard !completed else { return }
                guard writer.status == .writing else {
                    handleWriterNotWriting()
                    return
                }
                let keepGoing: Bool = autoreleasepool {
                    let rawAudio: CMSampleBuffer? = if let readerLock {
                        readerLock.withLock { output.copyNextSampleBuffer() }
                    } else {
                        output.copyNextSampleBuffer()
                    }
                    guard let rawAudio else {
                        completeSuccessfully()
                        return false
                    }
                    if cancellationFlag.isCancelled {
                        finish(throwing: ExportError.cancelled)
                        return false
                    }
                    let processed = AudioMixHelper.processPostMixSampleBuffer(
                        rawAudio,
                        output: output,
                        postMixGain: postMixGain,
                        applySoftLimiter: applySoftLimiter,
                        scratchBuffer: &audioScratch
                    )
                    guard input.append(processed) else {
                        finish(throwing: ExportError.exportSessionFailed(
                            writer.error?.localizedDescription ?? "Failed to append audio sample."
                        ))
                        return false
                    }
                    return true
                }
                if !keepGoing { return }
            }
            if !completed {
                onWaitingForReady?()
            }
        }

        private func completeSuccessfully() {
            guard !completed else { return }
            completed = true
            statusObservation?.invalidate()
            statusObservation = nil
            if writer.status == .writing {
                input.markAsFinished()
            }
            continuation.resume()
        }

        private func finish(throwing error: Error) {
            guard !completed else { return }
            completed = true
            statusObservation?.invalidate()
            statusObservation = nil
            if writer.status == .writing {
                input.markAsFinished()
            }
            continuation.resume(throwing: error)
        }
    }

    /// Event-driven audio drainer for pipelines where video is fed independently by
    /// `BoundedVideoWriterFeeder` (does not cancel the shared writer on audio-lane cancellation).
    static func drainAudioLane(
        writer: AVAssetWriter,
        output: AVAssetReaderAudioMixOutput,
        input: AVAssetWriterInput,
        readerLock: NSLock? = nil,
        postMixGain: Float,
        applySoftLimiter: Bool = false,
        queueLabel: String = "com.capso.exportkit.audio.drainer",
        qos: DispatchQoS = .default,
        failureContext: String = "Writer failed during audio export.",
        onWaitingForReady: (@Sendable () -> Void)? = nil
    ) async throws {
        let slot = LockedSlot<AudioLaneState>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let state = AudioLaneState(
                    queueLabel: queueLabel,
                    qos: qos,
                    writer: writer,
                    output: output,
                    input: input,
                    readerLock: readerLock,
                    postMixGain: postMixGain,
                    applySoftLimiter: applySoftLimiter,
                    failureContext: failureContext,
                    onWaitingForReady: onWaitingForReady,
                    continuation: cont
                )
                if slot.store(state) {
                    state.cancel()
                } else {
                    state.start()
                }
            }
        } onCancel: {
            slot.markCancelledAndTake()?.cancel()
        }
    }
}
