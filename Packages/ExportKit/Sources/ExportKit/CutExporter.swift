// Packages/ExportKit/Sources/ExportKit/CutExporter.swift
import AVFoundation
import EditorKit
import Foundation
import SharedKit

/// Exports trimmed/retimed MP4 and GIF files in a single pass.
public enum CutExporter {
    public static func exportMP4(
        source: URL,
        trimRegions: [TrimRegion],
        speedSegments: [RecordingEffectSegment] = [],
        quality: ExportQuality,
        codec: VideoCodec = .h264,
        audioMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        precomputedNormalizationPlan: AudioNormalizationPlan? = nil,
        destination: URL,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration)
        let keptRanges = TrimRegion.keptRanges(duration: duration.seconds, removing: trimRegions)
        let timeline = CompositionTimeline(keptRanges: keptRanges, speedSegments: speedSegments)

        if timeline.isFullUnmodified(sourceDuration: duration.seconds) {
            return try await MP4Exporter.export(
                source: source,
                quality: quality,
                codec: codec,
                destination: destination,
                timeRange: nil,
                audioMix: audioMix,
                normalizeAudio: normalizeAudio,
                precomputedNormalizationPlan: precomputedNormalizationPlan,
                progress: progress,
                status: status
            )
        }

        let tracker = ExportProgressTracker(progress: progress, status: status)
        tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

        let video = try await SourceVideo.load(from: asset)
        let sourceAudioTracks = try await MP4Exporter.loadMixTracks(from: asset, audioMix: audioMix)

        tracker.report(stage: .trimming, fraction: 0.04)
        let built = try await CompositionTimeline.buildComposition(
            from: asset,
            keptRanges: keptRanges,
            speedSegments: speedSegments
        )
        guard let videoTrack = try await built.composition.loadTracks(withMediaType: .video).first else {
            throw ExportError.frameExtractionFailed
        }

        let workingAudio = built.audioTracks.map { ($0.track, sourceAudioTracks[$0.sourceIndex].volume) }
        let effectiveCodec = VideoCodecSettings.resolvedCodec(for: codec)
        let targetSize = ExportEncodingProfile.targetDimensions(sourceSize: video.displaySize, quality: quality)
        let fps = built.timeline.hasSpeedChanges ? video.steadyFPS : video.fps

        let videoOutput: AVAssetReaderOutput
        let encodedSize: CGSize
        let transform: CGAffineTransform

        if built.timeline.hasSpeedChanges {
            // Read at a fixed rate: sped-up parts would otherwise pack in every source frame.
            let compOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [videoTrack],
                videoSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                ]
            )
            let videoComp = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: built.composition)
            videoComp.renderSize = video.displaySize
            videoComp.useFixedFrameRate(fps)
            compOutput.videoComposition = videoComp
            compOutput.alwaysCopiesSampleData = false
            videoOutput = compOutput
            encodedSize = targetSize
            transform = .identity
        } else {
            let trackOutput = AVAssetReaderTrackOutput(
                track: videoTrack,
                outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                ]
            )
            trackOutput.alwaysCopiesSampleData = false
            videoOutput = trackOutput
            (encodedSize, transform) = video.encodingGeometry(forDisplaySize: targetSize)
        }

        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: MP4Exporter.trackMixVideoOutputSettings(
                size: encodedSize,
                fps: fps,
                quality: quality,
                codec: effectiveCodec
            )
        )
        videoInput.transform = transform
        videoInput.expectsMediaDataInRealTime = false

        return try await MP4Exporter.exportTrackMixEncoded(
            asset: built.composition,
            sessionRange: CMTimeRange(start: .zero, duration: built.duration),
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

    public static func exportMP4(
        source: URL,
        trimRegions: [TrimRegion],
        quality: ExportQuality,
        destination: URL,
        codec: VideoCodec,
        speedSegments: [SpeedSegment] = [],
        freezeFrameSegments: [FreezeFrameSegment] = [],
        audioMix: AudioMixSettings = .default,
        trackMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        precomputedNormalizationPlan: AudioNormalizationPlan? = nil,
        mutedSourceRanges: [ClosedRange<TimeInterval>] = [],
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
        let duration = try await asset.load(.duration).seconds
        let timelineMap = ExportCompositionBuilder.buildTimelineMap(
            sourceDuration: duration,
            trimRegions: trimRegions,
            speedSegments: speedSegments,
            freezeFrameSegments: freezeFrameSegments
        )

        guard !timelineMap.slices.isEmpty else {
            throw ExportError.exportSessionFailed("No media remains after applying trim regions.")
        }

        let hasPerTrackAudioOverrides = trackMix.contains { $0.isMuted || abs($0.volume - 1.0) > 1e-4 }
            || normalizeAudio
            || !mutedSourceRanges.isEmpty

        // Delegate directly to MP4Exporter if the timeline is unmodified (identity) and
        // no per-track audio overrides require ExportCompositionBuilder.
        if timelineMap.isIdentity && !hasPerTrackAudioOverrides {
            return try await MP4Exporter.export(
                source: source,
                quality: quality,
                destination: destination,
                timeRange: nil,
                codec: codec,
                audioMix: audioMix,
                duckingRamps: duckingRamps,
                loudnessGainDB: loudnessGainDB,
                progress: progress,
                status: status
            )
        }

        tracker.report(stage: .trimming, fraction: 0.05)

        let built = try await ExportCompositionBuilder.build(
            asset: asset,
            precomputedTimelineMap: timelineMap,
            audioMixSettings: audioMix,
            trackMix: trackMix,
            normalizeAudio: normalizeAudio,
            precomputedNormalizationPlan: precomputedNormalizationPlan,
            mutedSourceRanges: mutedSourceRanges,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB
        )

        return try await MP4Exporter.export(
            builtComposition: built,
            videoComposition: nil,
            quality: quality,
            codec: VideoCodecSettings.resolvedCodec(for: codec),
            destination: destination,
            stage: .encoding,
            tracker: tracker
        )
    }

    public static func exportGIF(
        source: URL,
        trimRegions: [TrimRegion],
        speedSegments: [RecordingEffectSegment] = [],
        quality: ExportQuality,
        destination: URL,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        try await GIFExporter.export(
            source: source,
            trimRegions: trimRegions,
            speedSegments: speedSegments,
            quality: quality,
            destination: destination,
            progress: progress,
            status: status
        )
    }
}
