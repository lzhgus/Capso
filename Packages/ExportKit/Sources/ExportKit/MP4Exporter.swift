// Packages/ExportKit/Sources/ExportKit/MP4Exporter.swift
import AVFoundation
import CoreMedia
import EditorKit
import Foundation
import SharedKit

public enum MP4Exporter {
    typealias MixTrack = (track: AVAssetTrack, volume: Float)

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
        try await export(
            source: source,
            quality: quality,
            codec: codec,
            destination: destination,
            timeRange: timeRange,
            audioMix: audioMix,
            normalizeAudio: normalizeAudio,
            precomputedNormalizationPlan: precomputedNormalizationPlan,
            hevcEncoderAvailable: VideoCodecSettings.isHEVCEncoderAvailable,
            progress: progress,
            status: status
        )
    }

    static func export(
        source: URL,
        quality: ExportQuality,
        codec: VideoCodec = .h264,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        audioMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        precomputedNormalizationPlan: AudioNormalizationPlan? = nil,
        hevcEncoderAvailable: () -> Bool,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        let tracker = ExportProgressTracker(progress: progress, status: status)
        tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration)
        let video = try await SourceVideo.load(from: asset)
        let audioTracks = try await loadMixTracks(from: asset, audioMix: audioMix)

        let fullRange = CMTimeRange(start: .zero, duration: duration)
        let playRange = timeRange.map { fullRange.intersection($0) } ?? fullRange
        guard playRange.duration > .zero else {
            throw ExportError.exportSessionFailed("Nothing to export in the selected time range")
        }
        let isFullRange = playRange == fullRange

        // Evaluate passthrough against the *requested* codec BEFORE encoder fallback so an
        // unchanged HEVC source requested as HEVC stays compressed-passthrough even on machines
        // without an HEVC encoder.
        let targetSize = ExportEncodingProfile.targetDimensions(sourceSize: video.displaySize, quality: quality)
        let maxSize = ExportEncodingProfile.targetDimensions(sourceSize: video.displaySize, quality: .maximum)
        let codecMatchesRequested = await VideoCodecSettings.sourceTrack(video.track, matches: codec)
        let canPassThroughVideo = codecMatchesRequested && targetSize == maxSize

        if canPassThroughVideo {
            // Zero-reencode passthrough when single/no audio track, unity volume, and no normalization.
            if audioTracks.count <= 1, !hasCustomVolume(audioTracks), !normalizeAudio {
                guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                    throw ExportError.exportSessionFailed("Could not create passthrough export session.")
                }
                session.shouldOptimizeForNetworkUse = true
                if !isFullRange {
                    session.timeRange = playRange
                    tracker.report(stage: .trimming, fraction: 0.06)
                }

                try await ExportSessionRunner.export(
                    session: session,
                    to: destination,
                    as: .mp4,
                    stage: .encoding,
                    startFraction: 0.08,
                    endFraction: 0.98,
                    tracker: tracker
                )
                tracker.finish()
                return destination
            }

            // Compressed video passthrough + merged/mixed/normalized/muted audio (honors timeRange).
            let videoOutput = AVAssetReaderTrackOutput(track: video.track, outputSettings: nil)
            videoOutput.alwaysCopiesSampleData = false
            let videoInput = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: nil,
                sourceFormatHint: video.formatDescription
            )
            videoInput.transform = video.preferredTransform
            videoInput.expectsMediaDataInRealTime = false

            return try await exportTrackMixEncoded(
                asset: asset,
                readRange: isFullRange ? nil : playRange,
                sessionRange: playRange,
                videoPair: (videoOutput, videoInput),
                audioTracks: audioTracks,
                normalizeAudio: normalizeAudio,
                precomputedNormalizationPlan: precomputedNormalizationPlan,
                quality: quality,
                destination: destination,
                stage: .encoding,
                tracker: tracker
            )
        }

        // Video re-encode needed (downscale or codec change).
        let effectiveCodec = VideoCodecSettings.resolvedCodec(
            for: codec,
            hevcEncoderAvailable: hevcEncoderAvailable
        )
        var workingAsset: AVAsset = asset
        var videoTrack = video.track
        var workingAudio = audioTracks
        var sessionDuration = duration

        if !isFullRange {
            tracker.report(stage: .trimming, fraction: 0.04)
            let keptRange = TrimRegion.TimeRange(start: playRange.start.seconds, end: playRange.end.seconds)
            let built = try await CompositionTimeline.buildComposition(from: asset, keptRanges: [keptRange])
            guard let track = try await built.composition.loadTracks(withMediaType: .video).first else {
                throw ExportError.frameExtractionFailed
            }
            workingAsset = built.composition
            videoTrack = track
            workingAudio = built.audioTracks.map { ($0.track, audioTracks[$0.sourceIndex].volume) }
            sessionDuration = built.duration
        }

        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ]
        )
        videoOutput.alwaysCopiesSampleData = false
        let (encodedSize, transform) = video.encodingGeometry(forDisplaySize: targetSize)
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: trackMixVideoOutputSettings(
                size: encodedSize,
                fps: video.fps,
                quality: quality,
                codec: effectiveCodec
            )
        )
        videoInput.transform = transform
        videoInput.expectsMediaDataInRealTime = false

        return try await exportTrackMixEncoded(
            asset: workingAsset,
            sessionRange: CMTimeRange(start: .zero, duration: sessionDuration),
            videoPair: (videoOutput, videoInput),
            audioTracks: workingAudio,
            normalizeAudio: normalizeAudio,
            precomputedNormalizationPlan: precomputedNormalizationPlan,
            quality: quality,
            destination: destination,
            stage: .encoding,
            tracker: tracker
        )
    }

    // MARK: - Shared [AudioTrackMix] Helpers (MP4Exporter, CutExporter, CompositorExporter)

    static func loadMixTracks(from asset: AVAsset, audioMix: [AudioTrackMix]) async throws -> [MixTrack] {
        try await asset.loadTracks(withMediaType: .audio)
            .enumerated()
            .map { index, track in
                (track, audioMix.first { $0.id == index }?.effectiveVolume ?? 1)
            }
    }

    static func hasCustomVolume(_ tracks: [MixTrack]) -> Bool {
        tracks.contains { abs($0.volume - 1) >= 0.001 }
    }

    static func resolveNormalizationGain(
        for asset: AVAsset,
        audioTracks: [MixTrack],
        timeRange: CMTimeRange?,
        precomputedPlan: AudioNormalizationPlan? = nil
    ) async throws -> Float? {
        guard audioTracks.contains(where: { $0.volume > 0 }) else { return nil }
        if let precomputedPlan {
            return precomputedPlan.isIdentity ? nil : precomputedPlan.linearGain
        }
        let mix = audioTracks.enumerated().map { index, entry in
            AudioTrackMix(id: index, label: "", volume: Double(entry.volume))
        }
        do {
            let plan = try await AudioNormalizer.analyze(asset: asset, audioTracks: mix, timeRange: timeRange)
            return plan.isIdentity ? nil : plan.linearGain
        } catch {
            if Task.isCancelled || error is CancellationError { throw ExportError.cancelled }
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
    }

    static func makeTrackMixAudioMix(for tracks: [MixTrack]) -> AVAudioMix? {
        guard hasCustomVolume(tracks) else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.map { track, volume in
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.setVolume(volume, at: .zero)
            return parameters
        }
        return mix
    }

    static func makeTrackMixAudioLaneConfig(
        tracks: [MixTrack],
        quality: ExportQuality,
        normalizationGain: Float?
    ) -> DirectMetalCompositedExporter.AudioLaneConfig? {
        guard tracks.contains(where: { $0.volume > 0 }) else { return nil }
        return DirectMetalCompositedExporter.AudioLaneConfig(
            tracks: tracks.map(\.track),
            audioMix: makeTrackMixAudioMix(for: tracks),
            audioTimePitchAlgorithm: .spectral,
            pcmSettings: AudioMixHelper.pcmMixSettings,
            aacSettings: AudioMixHelper.aacOutputSettings(for: quality),
            postMixGain: normalizationGain ?? 1.0,
            applySoftLimiter: normalizationGain != nil
        )
    }

    static func trackMixVideoOutputSettings(
        size: CGSize,
        fps: Double,
        quality: ExportQuality,
        codec: VideoCodec,
        colorProperties: [String: Any]? = nil
    ) -> [String: Any] {
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: ExportEncodingProfile.videoBitrate(
                outputSize: size,
                fps: fps,
                quality: quality,
                codec: codec
            ),
            AVVideoExpectedSourceFrameRateKey: max(1, Int(fps.rounded())),
        ]
        if codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        var settings: [String: Any] = [
            AVVideoCodecKey: codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: compression,
        ]
        if let colorProperties {
            settings[AVVideoColorPropertiesKey] = colorProperties
        }
        return settings
    }

    /// Unified single-pass reader/writer MP4 encoder for `[AudioTrackMix]` / `normalizeAudio` pipelines.
    static func exportTrackMixEncoded(
        asset: AVAsset,
        readRange: CMTimeRange? = nil,
        sessionRange: CMTimeRange,
        videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput),
        audioTracks: [MixTrack],
        normalizeAudio: Bool,
        precomputedNormalizationPlan: AudioNormalizationPlan?,
        quality: ExportQuality,
        destination: URL,
        stage: ExportStage,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        if Task.isCancelled { throw ExportError.cancelled }

        let normGain: Float? = normalizeAudio
            ? try await resolveNormalizationGain(
                for: asset,
                audioTracks: audioTracks,
                timeRange: readRange,
                precomputedPlan: precomputedNormalizationPlan
            ) : nil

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
        if let readRange {
            reader.timeRange = readRange
        }
        writer.shouldOptimizeForNetworkUse = true

        videoPair.input.expectsMediaDataInRealTime = false
        guard reader.canAdd(videoPair.output), writer.canAdd(videoPair.input) else {
            throw ExportError.exportSessionFailed("Unsupported media configuration.")
        }
        reader.add(videoPair.output)
        writer.add(videoPair.input)

        var audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        if audioTracks.contains(where: { $0.volume > 0 }) {
            let audioOutput = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks.map(\.track),
                audioSettings: AudioMixHelper.pcmMixSettings
            )
            // Keeps voices at their natural pitch across speed segments.
            audioOutput.audioTimePitchAlgorithm = .spectral
            audioOutput.audioMix = makeTrackMixAudioMix(for: audioTracks)
            audioOutput.alwaysCopiesSampleData = normGain != nil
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

        return try await runReaderWriter(
            reader: reader,
            writer: writer,
            videoPair: videoPair,
            audioPair: audioPair,
            postMixAudioGain: normGain ?? 1.0,
            applyAudioSoftLimiter: normGain != nil,
            sessionRange: sessionRange,
            endSessionAtRangeEnd: true,
            stage: stage,
            staging: staging,
            destination: destination,
            tracker: tracker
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
        try await export(
            source: source,
            quality: quality,
            destination: destination,
            timeRange: timeRange,
            codec: codec,
            audioMix: audioMix,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB,
            hevcEncoderAvailable: VideoCodecSettings.isHEVCEncoderAvailable,
            progress: progress,
            status: status
        )
    }

    static func export(
        source: URL,
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        codec: VideoCodec,
        audioMix: AudioMixSettings = .default,
        duckingRamps: [AudioVolumeRamp] = [],
        loudnessGainDB: Double? = nil,
        hevcEncoderAvailable: () -> Bool,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        let tracker = ExportProgressTracker(progress: progress, status: status)
        tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

        let asset = AVURLAsset(url: source)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        let needsVideoReencode: Bool
        if let sourceVideo = videoTracks.first {
            let naturalSize = try await sourceVideo.load(.naturalSize)
            let preferredTransform = try await sourceVideo.load(.preferredTransform)
            let oriented = VideoCodecSettings.orientedSize(naturalSize: naturalSize, preferredTransform: preferredTransform)
            let targetSize = VideoCodecSettings.targetSize(for: oriented, quality: quality)
            let needsResize = abs(targetSize.width - oriented.width) > 1.5 || abs(targetSize.height - oriented.height) > 1.5
            let codecMatchesRequested = await VideoCodecSettings.sourceTrack(sourceVideo, matches: codec)
            needsVideoReencode = needsResize || !codecMatchesRequested
        } else {
            needsVideoReencode = false
        }

        let effectiveCodec = VideoCodecSettings.resolvedCodec(
            for: codec,
            hevcEncoderAvailable: hevcEncoderAvailable
        )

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

        return try await runReaderWriter(
            reader: reader,
            writer: writer,
            videoPair: videoPair,
            audioPair: audioPair,
            postMixAudioGain: built.postMixAudioGain,
            applyAudioSoftLimiter: built.applyNormalizationLimiter,
            sessionRange: CMTimeRange(
                start: .zero,
                duration: CMTime(seconds: max(0.001, built.outputDuration), preferredTimescale: 600)
            ),
            endSessionAtRangeEnd: false,
            stage: stage,
            staging: staging,
            destination: destination,
            tracker: tracker
        )
    }

    private static func runReaderWriter(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
        audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
        postMixAudioGain: Float = 1.0,
        applyAudioSoftLimiter: Bool = false,
        sessionRange: CMTimeRange,
        endSessionAtRangeEnd: Bool,
        stage: ExportStage,
        staging: ExportStagingFile,
        destination: URL,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        if Task.isCancelled { throw ExportError.cancelled }

        guard reader.startReading() else {
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed to start.")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer failed to start.")
        }
        writer.startSession(atSourceTime: sessionRange.start)
        tracker.report(stage: stage, fraction: 0.08, forceEmit: true)

        let startSeconds = sessionRange.start.seconds.isFinite ? sessionRange.start.seconds : 0.0
        let totalDuration = max(0.001, sessionRange.duration.seconds.isFinite ? sessionRange.duration.seconds : 0.001)

        do {
            try await AssetReaderWriterDrainer.drain(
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
                queueLabel: "com.capso.mp4exporter.drain"
            )
        } catch is CancellationError {
            reader.cancelReading()
            writer.cancelWriting()
            throw ExportError.cancelled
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

        if endSessionAtRangeEnd, sessionRange.end.isValid, !sessionRange.end.isIndefinite {
            writer.endSession(atSourceTime: sessionRange.end)
        }

        tracker.report(stage: .finalizing, fraction: 0.97)
        await writer.finishWriting()
        if Task.isCancelled {
            throw ExportError.cancelled
        }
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

        return try await runReaderWriter(
            reader: reader,
            writer: writer,
            videoPair: videoPair,
            audioPair: (audioOutput, audioInput),
            postMixAudioGain: builtAudio.postMixGain,
            applyAudioSoftLimiter: false,
            sessionRange: CMTimeRange(
                start: .zero,
                duration: CMTime(seconds: effectiveDuration, preferredTimescale: 600)
            ),
            endSessionAtRangeEnd: false,
            stage: .encoding,
            staging: staging,
            destination: destination,
            tracker: tracker
        )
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
