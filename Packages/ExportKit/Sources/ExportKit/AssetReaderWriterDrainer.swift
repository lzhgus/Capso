// Packages/ExportKit/Sources/ExportKit/AssetReaderWriterDrainer.swift
import AVFoundation
import CoreMedia
import Foundation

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
        let startSeconds: Double
        let totalDuration: Double
        let stage: ExportStage
        let tracker: ExportProgressTracker
        let continuation: CheckedContinuation<Void, Error>
        var videoDone: Bool
        var audioDone: Bool
        var completed = false

        init(
            queueLabel: String,
            reader: AVAssetReader,
            writer: AVAssetWriter,
            videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
            audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
            postMixAudioGain: Float,
            startSeconds: Double,
            totalDuration: Double,
            stage: ExportStage,
            tracker: ExportProgressTracker,
            continuation: CheckedContinuation<Void, Error>
        ) {
            self.queue = DispatchQueue(label: queueLabel)
            self.reader = reader
            self.writer = writer
            self.videoPair = videoPair
            self.audioPair = audioPair
            self.postMixAudioGain = postMixAudioGain
            self.startSeconds = startSeconds
            self.totalDuration = totalDuration
            self.stage = stage
            self.tracker = tracker
            self.continuation = continuation
            self.videoDone = videoPair == nil
            self.audioDone = audioPair == nil
        }

        func start() {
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

        func cancel() {
            queue.async { [self] in
                guard !completed else { return }
                completed = true
                if !videoDone {
                    videoPair?.input.markAsFinished()
                    videoDone = true
                }
                if !audioDone {
                    audioPair?.input.markAsFinished()
                    audioDone = true
                }
                reader.cancelReading()
                writer.cancelWriting()
                continuation.resume(throwing: ExportError.cancelled)
            }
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
                guard writer.status == .writing else {
                    fail(writer.error?.localizedDescription ?? failureMessage)
                    return
                }
                let keepGoing: Bool = autoreleasepool {
                    if let rawBuffer = output.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(rawBuffer).seconds
                        let buffer = isAudio
                            ? AudioMixHelper.applyPostMixGain(postMixAudioGain, to: rawBuffer)
                            : rawBuffer
                        if !input.append(buffer) {
                            fail(writer.error?.localizedDescription ?? failureMessage)
                            return false
                        }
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
            if !videoDone {
                videoPair?.input.markAsFinished()
                videoDone = true
            }
            if !audioDone {
                audioPair?.input.markAsFinished()
                audioDone = true
            }
            continuation.resume(throwing: ExportError.exportSessionFailed(message))
        }

        private func checkFinished() {
            guard !completed, videoDone, audioDone else { return }
            completed = true
            continuation.resume()
        }
    }

    static func drain(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)? = nil,
        audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)? = nil,
        postMixAudioGain: Float = 1.0,
        startSeconds: Double = 0.0,
        totalDuration: Double,
        stage: ExportStage = .encoding,
        tracker: ExportProgressTracker,
        queueLabel: String = "com.capso.exportkit.drain"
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
                    startSeconds: startSeconds,
                    totalDuration: totalDuration,
                    stage: stage,
                    tracker: tracker,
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
