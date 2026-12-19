import EditorKit
import Foundation
import SharedKit

public enum CutExporter {
    public static func exportMP4(
        source: URL,
        trimRegions: [TrimRegion],
        quality: ExportQuality,
        codec: VideoCodec = .h264,
        audioMix: [AudioTrackMix] = [],
        destination: URL,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        try await SinglePassMP4Pipeline.export(
            source: source,
            trimRegions: trimRegions,
            quality: quality,
            codec: codec,
            audioMix: audioMix,
            destination: destination,
            progress: progress,
            status: status
        )
    }

    public static func exportGIF(
        source: URL,
        trimRegions: [TrimRegion],
        quality: ExportQuality,
        destination: URL,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        try await GIFExporter.export(
            source: source,
            trimRegions: trimRegions,
            quality: quality,
            destination: destination,
            progress: progress,
            status: status
        )
    }
}
