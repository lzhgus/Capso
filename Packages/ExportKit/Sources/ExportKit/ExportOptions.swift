// Packages/ExportKit/Sources/ExportKit/ExportOptions.swift
import Foundation
import CoreMedia
import EditorKit
import SharedKit

public enum ExportFormat: String, Sendable {
    case mp4
    case gif
    case m4a
}

public struct ExportOptions: Sendable {
    public let format: ExportFormat
    public let quality: ExportQuality
    /// Video codec for MP4 exports. Ignored for GIF.
    public let codec: VideoCodec
    public let destination: URL
    /// Optional time range to export. When set, only this portion of the source is exported.
    public let timeRange: CMTimeRange?
    /// Per-track volume and mute for MP4 exports. Tracks without an entry play at full volume.
    public let audioMix: [AudioTrackMix]
    /// Evens out the loudness of MP4 exports and keeps their peaks from clipping.
    public let normalizeAudio: Bool
    /// Optional pre-analyzed normalization plan (for example from `AudioAnalysisStore`)
    /// so exports can skip the redundant full-file `AudioNormalizer.analyze` pass.
    public let precomputedNormalizationPlan: AudioNormalizationPlan?

    public init(
        format: ExportFormat,
        quality: ExportQuality,
        codec: VideoCodec = .h264,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        audioMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        precomputedNormalizationPlan: AudioNormalizationPlan? = nil
    ) {
        self.format = format
        self.quality = quality
        self.codec = codec
        self.destination = destination
        self.timeRange = timeRange
        self.audioMix = audioMix
        self.normalizeAudio = normalizeAudio
        self.precomputedNormalizationPlan = precomputedNormalizationPlan
    }

    public init(
        format: ExportFormat,
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        codec: VideoCodec
    ) {
        self.format = format
        self.quality = quality
        self.codec = codec
        self.destination = destination
        self.timeRange = timeRange
        self.audioMix = []
        self.normalizeAudio = false
        self.precomputedNormalizationPlan = nil
    }
}

public enum ExportError: Error, Sendable {
    case sourceFileNotFound
    case exportSessionFailed(String)
    case frameExtractionFailed
    case gifCreationFailed
    case cancelled
}

public enum ExportStage: String, Sendable {
    case preparing
    case trimming
    case compositing
    case encoding
    case finalizing

    public var userDescription: String {
        switch self {
        case .preparing:
            return "Preparing export…"
        case .trimming:
            return "Applying trims…"
        case .compositing:
            return "Rendering edited frames…"
        case .encoding:
            return "Encoding video…"
        case .finalizing:
            return "Finalizing file…"
        }
    }
}

public struct ExportStatus: Sendable {
    public let stage: ExportStage
    public let fractionCompleted: Double

    public init(stage: ExportStage, fractionCompleted: Double) {
        self.stage = stage
        self.fractionCompleted = fractionCompleted
    }
}
