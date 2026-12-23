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
        codec: VideoCodec = .h264,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        audioMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        precomputedNormalizationPlan: AudioNormalizationPlan? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        try await SinglePassMP4Pipeline.export(
            source: source,
            timeRange: timeRange,
            quality: quality,
            codec: codec,
            audioMix: audioMix,
            normalizeAudio: normalizeAudio,
            precomputedNormalizationPlan: precomputedNormalizationPlan,
            destination: destination,
            progress: progress,
            status: status
        )
    }

    public static func export(
        source: URL,
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        codec: VideoCodec,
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
        let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: "mp4")
        defer { staging.cleanup() }

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: built.composition)
            writer = try AVAssetWriter(outputURL: staging.stagingURL, fileType: .mp4)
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
                let t = built.preferredTransform
                let hasNonIdentityTransform =
                    abs(t.a - 1) > 1e-3 || abs(t.b) > 1e-3 || abs(t.c) > 1e-3 || abs(t.d - 1) > 1e-3
                let needsResize =
                    abs(targetSize.width - oriented.width) > 1.5 || abs(targetSize.height - oriented.height) > 1.5

                let nonEmptySegments = compVideo.segments.filter { !$0.isEmpty }
                let hasMultiSegmentSplice = nonEmptySegments.count > 1
                let hasTimeScaledSegments = nonEmptySegments.contains { segment in
                    let srcDur = segment.timeMapping.source.duration.seconds
                    let dstDur = segment.timeMapping.target.duration.seconds
                    guard srcDur.isFinite, dstDur.isFinite, srcDur > 0, dstDur > 0 else { return true }
                    return abs(srcDur - dstDur) > 1e-3
                }

                if (hasNonIdentityTransform && needsResize) || hasMultiSegmentSplice || hasTimeScaledSegments {
                    // Build an explicit orientation + scale video composition so rotated/flipped
                    // clips are uniformly scaled into `targetSize` instead of cropped, and so
                    // multi-segment spliced / time-scaled (`scaleTimeRange`) tracks avoid
                    // MediaToolbox `AVAssetReaderTrackOutput` `videomediaconverter` stalls under load.
                    let scaledComp = makeScaledTransformVideoComposition(
                        composition: built.composition,
                        videoTrack: compVideo,
                        naturalSize: built.naturalSize,
                        preferredTransform: built.preferredTransform,
                        targetSize: targetSize,
                        nominalFrameRate: built.nominalFrameRate,
                        outputDuration: built.outputDuration
                    )
                    let compOutput = AVAssetReaderVideoCompositionOutput(
                        videoTracks: [compVideo],
                        videoSettings: [
                            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                        ]
                    )
                    compOutput.videoComposition = scaledComp
                    compOutput.alwaysCopiesSampleData = false
                    videoOutput = compOutput
                    outputSize = targetSize
                    applyTransformToWriter = false
                } else {
                    var readSettings: [String: Any] = [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    ]
                    if !hasNonIdentityTransform {
                        readSettings[kCVPixelBufferWidthKey as String] = Int(targetSize.width)
                        readSettings[kCVPixelBufferHeightKey as String] = Int(targetSize.height)
                    }
                    let trackOutput = AVAssetReaderTrackOutput(track: compVideo, outputSettings: readSettings)
                    trackOutput.alwaysCopiesSampleData = false
                    videoOutput = trackOutput
                    outputSize = hasNonIdentityTransform ? built.naturalSize : targetSize
                    applyTransformToWriter = hasNonIdentityTransform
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
            audioOutput.alwaysCopiesSampleData = built.applyNormalizationLimiter || abs(built.postMixAudioGain - 1.0) > 1e-4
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

        do {
            try await AssetReaderWriterDrainer.drain(
                reader: reader,
                writer: writer,
                videoPair: videoPair,
                audioPair: audioPair,
                postMixAudioGain: built.postMixAudioGain,
                applyAudioSoftLimiter: built.applyNormalizationLimiter,
                startSeconds: 0.0,
                totalDuration: max(0.001, built.outputDuration),
                stage: stage,
                tracker: tracker,
                queueLabel: "com.capso.mp4exporter.drain"
            )
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }

        if Task.isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            throw ExportError.cancelled
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed.")
        }

        tracker.report(stage: .finalizing, fraction: 0.97)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer did not complete.")
        }

        try staging.commit()
        tracker.finish()
        return destination
    }

    /// Builds an `AVMutableVideoComposition` that applies `preferredTransform`, shifts the
    /// oriented bounding box to `(0, 0)`, and scales uniformly into `targetSize`.
    static func makeScaledTransformVideoComposition(
        composition: AVComposition,
        videoTrack: AVAssetTrack,
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        targetSize: CGSize,
        nominalFrameRate: Float,
        outputDuration: TimeInterval
    ) -> AVMutableVideoComposition {
        let displayRect = CGRect(origin: .zero, size: naturalSize)
            .applying(preferredTransform)
            .standardized
        let displayWidth = max(1.0, displayRect.width)
        let displayHeight = max(1.0, displayRect.height)

        let translateToOrigin = CGAffineTransform(
            translationX: -displayRect.origin.x,
            y: -displayRect.origin.y
        )
        let scaleTransform = CGAffineTransform(
            scaleX: targetSize.width / displayWidth,
            y: targetSize.height / displayHeight
        )
        let finalTransform = preferredTransform
            .concatenating(translateToOrigin)
            .concatenating(scaleTransform)

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        layerInstruction.setTransform(finalTransform, at: .zero)

        let compDuration = composition.duration > .zero
            ? composition.duration
            : CMTime(seconds: max(0.001, outputDuration), preferredTimescale: 600)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: compDuration)
        instruction.layerInstructions = [layerInstruction]

        let fps = max(1, Int32(nominalFrameRate.rounded()))
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = targetSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        videoComposition.instructions = [instruction]
        return videoComposition
    }

    /// Merge multiple source audio tracks into a single stereo AAC track while
    /// passing compressed video through unchanged (caller guarantees video codec & size
    /// already match and no `timeRange` trim is active).
    private static func exportWithMergedAudio(
        asset: AVURLAsset,
        audioTracks: [AVAssetTrack],
        quality: ExportQuality,
        destination: URL,
        audioMix: AudioMixSettings,
        duckingRamps: [AudioVolumeRamp],
        loudnessGainDB: Double?,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        let totalAssetDuration = try await asset.load(.duration).seconds
        let effectiveDuration = max(0.001, totalAssetDuration)
        let trackRoles = await AudioMixHelper.resolveTrackRoles(for: audioTracks)

        let effectiveDuckingRamps: [AudioVolumeRamp]
        do {
            effectiveDuckingRamps = try await AudioMixHelper.resolveDuckingRampsThrowing(
                asset: asset,
                audioTracks: audioTracks,
                trackRoles: trackRoles,
                settings: audioMix,
                providedRamps: duckingRamps
            )
        } catch is CancellationError {
            throw ExportError.cancelled
        }

        let resolvedLoudnessDB: Double?
        if let loudnessGainDB {
            resolvedLoudnessDB = loudnessGainDB
        } else if audioMix.normalizeLoudness {
            let prelim = AudioMixHelper.buildAudioMix(
                for: audioTracks,
                trackRoles: trackRoles,
                settings: audioMix,
                duckingRamps: effectiveDuckingRamps,
                totalDuration: totalAssetDuration
            )
            do {
                resolvedLoudnessDB = try await AudioMixHelper.measureLoudnessGainDBThrowing(
                    asset: asset,
                    audioTracks: audioTracks,
                    audioMix: prelim.audioMix,
                    targetDBFS: audioMix.targetLoudnessDBFS,
                    preGain: prelim.postMixGain
                )
            } catch is CancellationError {
                throw ExportError.cancelled
            }
        } else {
            resolvedLoudnessDB = nil
        }

        let builtAudio = AudioMixHelper.buildAudioMix(
            for: audioTracks,
            trackRoles: trackRoles,
            settings: audioMix,
            duckingRamps: effectiveDuckingRamps,
            loudnessGainDB: resolvedLoudnessDB,
            totalDuration: totalAssetDuration
        )

        let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: "mp4")
        defer { staging.cleanup() }

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: staging.stagingURL, fileType: .mp4)
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        var videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        if let sourceVideo = try await asset.loadTracks(withMediaType: .video).first {
            let preferredTransform = try await sourceVideo.load(.preferredTransform)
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
        }

        let audioOutput = AVAssetReaderAudioMixOutput(
            audioTracks: audioTracks,
            audioSettings: AudioMixHelper.pcmMixSettings
        )
        audioOutput.audioMix = builtAudio.audioMix
        audioOutput.alwaysCopiesSampleData = abs(builtAudio.postMixGain - 1.0) > 1e-4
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
        writer.startSession(atSourceTime: .zero)
        tracker.report(stage: .encoding, fraction: 0.08, forceEmit: true)

        do {
            try await AssetReaderWriterDrainer.drain(
                reader: reader,
                writer: writer,
                videoPair: videoPair,
                audioPair: (audioOutput, audioInput),
                postMixAudioGain: builtAudio.postMixGain,
                startSeconds: 0.0,
                totalDuration: effectiveDuration,
                stage: .encoding,
                tracker: tracker,
                queueLabel: "com.capso.mp4exporter.drain"
            )
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }

        if Task.isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            throw ExportError.cancelled
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed.")
        }

        tracker.report(stage: .finalizing, fraction: 0.97)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer did not complete.")
        }

        try staging.commit()
        tracker.finish()
        return destination
    }

    public static func export(
        source: URL,
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        audioMix: AudioMixSettings,
        duckingRamps: [AudioVolumeRamp] = [],
        loudnessGainDB: Double? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        try await export(
            source: source,
            quality: quality,
            destination: destination,
            timeRange: timeRange,
            codec: .h264,
            audioMix: audioMix,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB,
            progress: progress,
            status: status
        )
    }
}
