// Packages/ExportKit/Sources/ExportKit/M4AExporter.swift
import AVFoundation
import CoreMedia
import EditorKit
import Foundation
import SharedKit

/// Exports mixed, optionally trimmed/retimed audio from a recording directly to a single-track stereo `.m4a` file.
public enum M4AExporter {
    public static func export(
        source: URL,
        quality: ExportQuality = .maximum,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        trimRegions: [TrimRegion] = [],
        speedSegments: [SpeedSegment] = [],
        freezeFrameSegments: [FreezeFrameSegment] = [],
        audioMix: AudioMixSettings = .default,
        duckingRamps: [AudioVolumeRamp] = [],
        loudnessGainDB: Double? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else {
            throw ExportError.sourceFileNotFound
        }

        let tracker = ExportProgressTracker(progress: progress, status: status)
        tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

        let asset = AVURLAsset(url: source)
        let hasTimelineEdits = timeRange != nil
            || !trimRegions.isEmpty
            || !speedSegments.isEmpty
            || !freezeFrameSegments.isEmpty
        if hasTimelineEdits {
            tracker.report(stage: .trimming, fraction: 0.04)
        }

        let built = try await ExportCompositionBuilder.build(
            asset: asset,
            timeRange: timeRange,
            trimRegions: trimRegions,
            speedSegments: speedSegments,
            freezeFrameSegments: freezeFrameSegments,
            audioMixSettings: audioMix,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB
        )

        return try await export(
            builtComposition: built,
            quality: quality,
            destination: destination,
            tracker: tracker
        )
    }

    static func export(
        builtComposition built: BuiltExportComposition,
        quality: ExportQuality,
        destination: URL,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        guard !built.audioTracks.isEmpty else {
            throw ExportError.exportSessionFailed("Source file contains no audio tracks.")
        }

        try? FileManager.default.removeItem(at: destination)

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: built.composition)
            writer = try AVAssetWriter(outputURL: destination, fileType: .m4a)
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        let audioOutput = AVAssetReaderAudioMixOutput(
            audioTracks: built.audioTracks,
            audioSettings: AudioMixHelper.pcmMixSettings
        )
        audioOutput.audioMix = built.audioMix
        audioOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(audioOutput) else {
            throw ExportError.exportSessionFailed("Could not add audio mix output for M4A export.")
        }
        reader.add(audioOutput)

        let audioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: AudioMixHelper.aacOutputSettings(for: quality)
        )
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else {
            throw ExportError.exportSessionFailed("Could not add AAC audio input for M4A export.")
        }
        writer.add(audioInput)

        guard reader.startReading() else {
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "M4A audio reader failed to start.")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "M4A audio writer failed to start.")
        }
        writer.startSession(atSourceTime: .zero)
        tracker.report(stage: .encoding, fraction: 0.08, forceEmit: true)

        let totalDuration = max(0.001, built.outputDuration)
        let postMixGain = built.postMixAudioGain

        try await drainAudio(
            reader: reader,
            writer: writer,
            audioOutput: audioOutput,
            audioInput: audioInput,
            postMixGain: postMixGain,
            totalDuration: totalDuration,
            tracker: tracker
        )

        if Task.isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw ExportError.cancelled
        }

        if reader.status == .failed {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "M4A audio reader failed.")
        }

        tracker.report(stage: .finalizing, fraction: 0.97)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "M4A writer did not complete.")
        }

        tracker.finish()
        return destination
    }

    // MARK: - Event-Driven Drain

    private final class AudioDrainState: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.capso.m4aexporter.drain")
        let reader: AVAssetReader
        let writer: AVAssetWriter
        let audioOutput: AVAssetReaderOutput
        let audioInput: AVAssetWriterInput
        let postMixGain: Float
        let totalDuration: Double
        let tracker: ExportProgressTracker
        let continuation: CheckedContinuation<Void, Error>
        var completed = false

        init(
            reader: AVAssetReader,
            writer: AVAssetWriter,
            audioOutput: AVAssetReaderOutput,
            audioInput: AVAssetWriterInput,
            postMixGain: Float,
            totalDuration: Double,
            tracker: ExportProgressTracker,
            continuation: CheckedContinuation<Void, Error>
        ) {
            self.reader = reader
            self.writer = writer
            self.audioOutput = audioOutput
            self.audioInput = audioInput
            self.postMixGain = postMixGain
            self.totalDuration = totalDuration
            self.tracker = tracker
            self.continuation = continuation
        }

        func start() {
            audioInput.requestMediaDataWhenReady(on: queue) { [self] in
                guard !completed else { return }
                while audioInput.isReadyForMoreMediaData {
                    guard writer.status == .writing else {
                        fail(writer.error?.localizedDescription ?? "M4A writer stopped unexpectedly.")
                        return
                    }
                    let keepGoing: Bool = autoreleasepool {
                        guard let rawBuffer = audioOutput.copyNextSampleBuffer() else {
                            audioInput.markAsFinished()
                            completed = true
                            continuation.resume()
                            return false
                        }

                        let pts = CMSampleBufferGetPresentationTimeStamp(rawBuffer).seconds
                        let finalBuffer = AudioMixHelper.applyPostMixGain(postMixGain, to: rawBuffer)
                        if !audioInput.append(finalBuffer) {
                            fail(writer.error?.localizedDescription ?? "Failed to append AAC audio sample.")
                            return false
                        }
                        if pts.isFinite {
                            tracker.reportPTS(
                                pts,
                                totalDuration: totalDuration,
                                stage: .encoding,
                                startFraction: 0.08,
                                endFraction: 0.96
                            )
                        }
                        return true
                    }
                    if !keepGoing { return }
                }
            }
        }

        func cancel() {
            queue.async { [self] in
                guard !completed else { return }
                completed = true
                audioInput.markAsFinished()
                reader.cancelReading()
                writer.cancelWriting()
                continuation.resume(throwing: ExportError.cancelled)
            }
        }

        private func fail(_ message: String) {
            guard !completed else { return }
            completed = true
            audioInput.markAsFinished()
            continuation.resume(throwing: ExportError.exportSessionFailed(message))
        }
    }

    private static func drainAudio(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        audioOutput: AVAssetReaderOutput,
        audioInput: AVAssetWriterInput,
        postMixGain: Float,
        totalDuration: Double,
        tracker: ExportProgressTracker
    ) async throws {
        let slot = LockedSlot<AudioDrainState>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let state = AudioDrainState(
                    reader: reader,
                    writer: writer,
                    audioOutput: audioOutput,
                    audioInput: audioInput,
                    postMixGain: postMixGain,
                    totalDuration: totalDuration,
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
