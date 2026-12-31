// Packages/ExportKit/Sources/ExportKit/MP4Exporter.swift
import Foundation
import AVFoundation
import EditorKit
import SharedKit

enum MP4Exporter {
    static func export(
        source: URL,
        quality: ExportQuality,
        codec: VideoCodec = .h264,
        forRecovery: Bool = false,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        audioMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        progress: (@Sendable (Double) -> Void)?,
        status: (@Sendable (ExportStatus) -> Void)?
    ) async throws -> URL {
        try await SinglePassMP4Pipeline.export(
            source: source,
            timeRange: timeRange,
            quality: quality,
            codec: codec,
            forRecovery: forRecovery,
            audioMix: audioMix,
            normalizeAudio: normalizeAudio,
            destination: destination,
            progress: progress,
            status: status
        )
    }
}
