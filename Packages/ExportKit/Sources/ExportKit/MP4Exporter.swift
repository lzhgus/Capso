// Packages/ExportKit/Sources/ExportKit/MP4Exporter.swift
import AVFoundation
import CoreMedia
import EditorKit
import Foundation
import SharedKit

public enum MP4Exporter {
    public static func export(
        source: URL,
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        codec: VideoCodec = .h264,
        audioMix: AudioMixSettings = .default,
        duckingRamps: [AudioVolumeRamp] = [],
        loudnessGainDB: Double? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        let tracker = ExportProgressTracker(progress: progress, status: status)
        tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

        let asset = AVURLAsset(url: source)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        let effectiveCodec = VideoCodecSettings.resolvedCodec(for: codec)

        let needsVideoReencode: Bool
        if let sourceVideo = videoTracks.first {
            let naturalSize = try await sourceVideo.load(.naturalSize)
            let preferredTransform = try await sourceVideo.load(.preferredTransform)
            let oriented = VideoCodecSettings.orientedSize(naturalSize: naturalSize, preferredTransform: preferredTransform)
            let targetSize = VideoCodecSettings.targetSize(for: oriented, quality: quality)
            let needsResize = abs(targetSize.width - oriented.width) > 1.5 || abs(targetSize.height - oriented.height) > 1.5
            let codecMatches = await VideoCodecSettings.sourceTrack(sourceVideo, matches: effectiveCodec)
            needsVideoReencode = needsResize || !codecMatches
        } else {
            needsVideoReencode = false
        }

        let needsAudioMix = audioTracks.count > 1
            || AudioMixHelper.requiresAudioProcessing(settings: audioMix, duckingRamps: duckingRamps)
            || loudnessGainDB != nil

        // Fast passthrough when single/no audio track, no audio processing, and video codec & size already match.
        if !needsAudioMix && !needsVideoReencode {
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                throw ExportError.exportSessionFailed("Could not create passthrough export session.")
            }
            session.shouldOptimizeForNetworkUse = true
            if let timeRange {
                session.timeRange = timeRange
                tracker.report(stage: .trimming, fraction: 0.08)
            }

            try await ExportSessionRunner.export(
                session: session,
                to: destination,
                as: .mp4,
                stage: .encoding,
                startFraction: 0.1,
                endFraction: 0.98,
                tracker: tracker
            )
            tracker.finish()
            return destination
        }

        // Compressed video passthrough + unified audio merge when video needs no re-encode and no timeRange slice.
        if !needsVideoReencode && timeRange == nil && !audioTracks.isEmpty {
            return try await exportWithMergedAudio(
                asset: asset,
                audioTracks: audioTracks,
                quality: quality,
                destination: destination,
                timeRange: nil,
                codec: effectiveCodec,
                audioMix: audioMix,
                duckingRamps: duckingRamps,
                loudnessGainDB: loudnessGainDB,
                tracker: tracker
            )
        }

        // Unified single-pass composition + reader/writer pipeline (honors timeRange, quality, codec, audio mix).
        if timeRange != nil {
            tracker.report(stage: .trimming, fraction: 0.05)
        }
        let built = try await ExportCompositionBuilder.build(
            asset: asset,
            timeRange: timeRange,
            audioMixSettings: audioMix,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB
        )

        return try await export(
            builtComposition: built,
            videoComposition: nil,
            quality: quality,
            codec: effectiveCodec,
            destination: destination,
            tracker: tracker
        )
    }

    /// Exports a pre-built single-pass `BuiltExportComposition` (with optional `AVVideoComposition`
    /// and unified `AVAudioMix`) to `.mp4` with the requested quality and codec (H.264 / HEVC).
    static func export(
        builtComposition built: BuiltExportComposition,
        videoComposition: AVVideoComposition?,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL,
        stage: ExportStage = .encoding,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        try? FileManager.default.removeItem(at: destination)

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: built.composition)
            writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        var videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        if let compVideo = built.videoTrack {
            let videoOutput: AVAssetReaderOutput
            let outputSize: CGSize
            let applyTransformToWriter: Bool

            if let videoComposition {
                let compOutput = AVAssetReaderVideoCompositionOutput(
                    videoTracks: [compVideo],
                    videoSettings: [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    ]
                )
                compOutput.videoComposition = videoComposition
                compOutput.alwaysCopiesSampleData = false
                videoOutput = compOutput
                outputSize = videoComposition.renderSize
                applyTransformToWriter = false
            } else {
                let oriented = built.orientedSize
                let targetSize = VideoCodecSettings.targetSize(for: oriented, quality: quality)
                let isRotated = abs(built.preferredTransform.b) > 0.01 || abs(built.preferredTransform.c) > 0.01

                if isRotated && (abs(targetSize.width - oriented.width) > 1.5 || abs(targetSize.height - oriented.height) > 1.5) {
                    // Use an orientation-aware video composition when both rotating and resizing.
                    let autoComp = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: built.composition)
                    autoComp.renderSize = targetSize
                    let compOutput = AVAssetReaderVideoCompositionOutput(
                        videoTracks: [compVideo],
                        videoSettings: [
                            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                        ]
                    )
                    compOutput.videoComposition = autoComp
                    compOutput.alwaysCopiesSampleData = false
                    videoOutput = compOutput
                    outputSize = targetSize
                    applyTransformToWriter = false
                } else {
                    var readSettings: [String: Any] = [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    ]
                    if !isRotated {
                        readSettings[kCVPixelBufferWidthKey as String] = Int(targetSize.width)
                        readSettings[kCVPixelBufferHeightKey as String] = Int(targetSize.height)
                    }
                    let trackOutput = AVAssetReaderTrackOutput(track: compVideo, outputSettings: readSettings)
                    trackOutput.alwaysCopiesSampleData = false
                    videoOutput = trackOutput
                    outputSize = isRotated ? built.naturalSize : targetSize
                    applyTransformToWriter = isRotated
                }
            }

            guard reader.canAdd(videoOutput) else {
                throw ExportError.exportSessionFailed("Could not add video reader output.")
            }
            reader.add(videoOutput)

            let (videoInput, _) = try VideoCodecSettings.makeVideoWriterInput(
                for: writer,
                size: outputSize,
                fps: Double(built.nominalFrameRate),
                quality: quality,
                requestedCodec: codec
            )
            if applyTransformToWriter {
                videoInput.transform = built.preferredTransform
            }
            guard writer.canAdd(videoInput) else {
                throw ExportError.exportSessionFailed("Could not add video writer input.")
            }
            writer.add(videoInput)
            videoPair = (videoOutput, videoInput)
        }

        var audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        if !built.audioTracks.isEmpty {
            let audioOutput = AVAssetReaderAudioMixOutput(
                audioTracks: built.audioTracks,
                audioSettings: AudioMixHelper.pcmMixSettings
            )
            audioOutput.audioMix = built.audioMix
            audioOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(audioOutput) else {
                throw ExportError.exportSessionFailed("Could not add audio mix output.")
            }
            reader.add(audioOutput)

            let audioInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: AudioMixHelper.aacOutputSettings(for: quality)
            )
            audioInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(audioInput) else {
                throw ExportError.exportSessionFailed("Could not add audio writer input.")
            }
            writer.add(audioInput)
            audioPair = (audioOutput, audioInput)
        }

        guard videoPair != nil || audioPair != nil else {
            throw ExportError.exportSessionFailed("Composition contains neither video nor audio tracks.")
        }

        guard reader.startReading() else {
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed to start.")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer failed to start.")
        }
        writer.startSession(atSourceTime: .zero)
        tracker.report(stage: stage, fraction: 0.08, forceEmit: true)

        try await runDrain(
            reader: reader,
            writer: writer,
            videoPair: videoPair,
            audioPair: audioPair,
            postMixAudioGain: built.postMixAudioGain,
            startSeconds: 0.0,
            totalDuration: max(0.001, built.outputDuration),
            stage: stage,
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
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed.")
        }

        tracker.report(stage: .finalizing, fraction: 0.97)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer did not complete.")
        }

        tracker.finish()
        return destination
    }

    /// Merge multiple source audio tracks into a single stereo AAC track while
    /// passing compressed video through unchanged (when video codec & size already match).
    private static func exportWithMergedAudio(
        asset: AVURLAsset,
        audioTracks: [AVAssetTrack],
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange?,
        codec: VideoCodec,
        audioMix: AudioMixSettings,
        duckingRamps: [AudioVolumeRamp],
        loudnessGainDB: Double?,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        try? FileManager.default.removeItem(at: destination)

        let totalAssetDuration = try await asset.load(.duration).seconds
        let effectiveStart = timeRange?.start.seconds ?? 0.0
        let effectiveDuration = max(0.001, timeRange?.duration.seconds ?? totalAssetDuration)

        let effectiveDuckingRamps = await AudioMixHelper.resolveDuckingRamps(
            asset: asset,
            audioTracks: audioTracks,
            settings: audioMix,
            providedRamps: duckingRamps
        )

        let resolvedLoudnessDB: Double?
        if let loudnessGainDB {
            resolvedLoudnessDB = loudnessGainDB
        } else if audioMix.normalizeLoudness {
            let prelim = AudioMixHelper.buildAudioMix(
                for: audioTracks,
                settings: audioMix,
                duckingRamps: effectiveDuckingRamps,
                totalDuration: totalAssetDuration
            )
            resolvedLoudnessDB = await AudioMixHelper.measureLoudnessGainDB(
                asset: asset,
                audioTracks: audioTracks,
                audioMix: prelim.audioMix,
                targetDBFS: audioMix.targetLoudnessDBFS
            )
        } else {
            resolvedLoudnessDB = nil
        }

        let builtAudio = AudioMixHelper.buildAudioMix(
            for: audioTracks,
            settings: audioMix,
            duckingRamps: effectiveDuckingRamps,
            loudnessGainDB: resolvedLoudnessDB,
            totalDuration: totalAssetDuration
        )

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true
        if let timeRange {
            reader.timeRange = timeRange
        }

        var videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        if let sourceVideo = try await asset.loadTracks(withMediaType: .video).first {
            let naturalSize = try await sourceVideo.load(.naturalSize)
            let preferredTransform = try await sourceVideo.load(.preferredTransform)
            let oriented = VideoCodecSettings.orientedSize(naturalSize: naturalSize, preferredTransform: preferredTransform)
            let targetSize = VideoCodecSettings.targetSize(for: oriented, quality: quality)
            let needsResize = abs(targetSize.width - oriented.width) > 1.5 || abs(targetSize.height - oriented.height) > 1.5
            let codecMatches = await VideoCodecSettings.sourceTrack(sourceVideo, matches: codec)

            if !needsResize && codecMatches && timeRange == nil {
                // Zero-reencode video passthrough
                let output = AVAssetReaderTrackOutput(track: sourceVideo, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw ExportError.exportSessionFailed("Could not add video reader output.")
                }
                reader.add(output)

                let formatDescriptions = try await sourceVideo.load(.formatDescriptions)
                let input = AVAssetWriterInput(
                    mediaType: .video,
                    outputSettings: nil,
                    sourceFormatHint: formatDescriptions.first
                )
                input.expectsMediaDataInRealTime = false
                input.transform = preferredTransform
                guard writer.canAdd(input) else {
                    throw ExportError.exportSessionFailed("Could not add video writer input.")
                }
                writer.add(input)
                videoPair = (output, input)
            } else {
                let nominalFPS = try await sourceVideo.load(.nominalFrameRate)
                let output = AVAssetReaderTrackOutput(
                    track: sourceVideo,
                    outputSettings: [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                        kCVPixelBufferWidthKey as String: Int(targetSize.width),
                        kCVPixelBufferHeightKey as String: Int(targetSize.height),
                    ]
                )
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw ExportError.exportSessionFailed("Could not add decoded video reader output.")
                }
                reader.add(output)

                let (input, _) = try VideoCodecSettings.makeVideoWriterInput(
                    for: writer,
                    size: targetSize,
                    fps: Double(nominalFPS > 0 ? nominalFPS : 30),
                    quality: quality,
                    requestedCodec: codec
                )
                guard writer.canAdd(input) else {
                    throw ExportError.exportSessionFailed("Could not add encoded video writer input.")
                }
                writer.add(input)
                videoPair = (output, input)
            }
        }

        let audioOutput = AVAssetReaderAudioMixOutput(
            audioTracks: audioTracks,
            audioSettings: AudioMixHelper.pcmMixSettings
        )
        audioOutput.audioMix = builtAudio.audioMix
        audioOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(audioOutput) else {
            throw ExportError.exportSessionFailed("Could not add audio mix output.")
        }
        reader.add(audioOutput)

        let audioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: AudioMixHelper.aacOutputSettings(for: quality)
        )
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else {
            throw ExportError.exportSessionFailed("Could not add audio writer input.")
        }
        writer.add(audioInput)

        guard reader.startReading() else {
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed to start.")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer failed to start.")
        }
        writer.startSession(atSourceTime: timeRange?.start ?? .zero)
        tracker.report(stage: .encoding, fraction: 0.08, forceEmit: true)

        try await runDrain(
            reader: reader,
            writer: writer,
            videoPair: videoPair,
            audioPair: (audioOutput, audioInput),
            postMixAudioGain: builtAudio.postMixGain,
            startSeconds: effectiveStart,
            totalDuration: effectiveDuration,
            stage: .encoding,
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
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed.")
        }

        tracker.report(stage: .finalizing, fraction: 0.97)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer did not complete.")
        }

        tracker.finish()
        return destination
    }

    // MARK: - Event-Driven Drain

    private final class DrainState: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.capso.mp4exporter.drain")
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

    private static func runDrain(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
        audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
        postMixAudioGain: Float,
        startSeconds: Double,
        totalDuration: Double,
        stage: ExportStage,
        tracker: ExportProgressTracker
    ) async throws {
        let slot = LockedSlot<DrainState>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let state = DrainState(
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
