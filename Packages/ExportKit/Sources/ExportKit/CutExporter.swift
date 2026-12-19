import EditorKit
import Foundation
import SharedKit

/// Exports cuts and speed changes without any visual effects.
public enum CutExporter {
    public static func exportMP4(
        source: URL,
        trimRegions: [TrimRegion],
        speedSegments: [RecordingEffectSegment] = [],
        quality: ExportQuality,
        codec: VideoCodec = .h264,
        audioMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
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
            destination: destination,
            progress: progress,
            status: status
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
