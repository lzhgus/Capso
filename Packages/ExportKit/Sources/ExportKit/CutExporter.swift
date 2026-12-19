// Packages/ExportKit/Sources/ExportKit/CutExporter.swift
import AVFoundation
import EditorKit
import Foundation
import SharedKit

/// Exports trimmed/retimed MP4 files in a single pass through `ExportCompositionBuilder`
/// and `AudioMixHelper`, mixing multi-track audio cleanly into one stereo AAC track and
/// supporting both H.264 and HEVC codecs.
public enum CutExporter {
    public static func exportMP4(
        source: URL,
        trimRegions: [TrimRegion],
        quality: ExportQuality,
        destination: URL,
        codec: VideoCodec = .h264,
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
        let duration = try await asset.load(.duration).seconds
        let slices = ExportCompositionBuilder.computeSlices(
            sourceDuration: duration,
            trimRegions: trimRegions,
            speedSegments: speedSegments,
            freezeFrameSegments: freezeFrameSegments
        )

        guard !slices.isEmpty else {
            throw ExportError.exportSessionFailed("No media remains after applying trim regions.")
        }

        // Delegate directly to MP4Exporter if the timeline is unmodified (identity).
        if slices.count == 1,
           let only = slices.first,
           only.kind == .video,
           abs(only.rate - 1.0) <= 0.001,
           abs(only.sourceStart) < 0.01,
           abs(only.sourceEnd - duration) < 0.01 {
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
            precomputedSlices: slices,
            audioMixSettings: audioMix,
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
}
