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
        try await SinglePassMP4Pipeline.export(
            source: source,
            trimRegions: trimRegions,
            speedSegments: speedSegments,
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
