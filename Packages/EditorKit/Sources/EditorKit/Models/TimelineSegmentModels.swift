// Packages/EditorKit/Sources/EditorKit/Models/TimelineSegmentModels.swift

import Foundation

/// A source-time interval whose playback speed is scaled (e.g. 0.25x–8.0x).
public struct SpeedSegment: Codable, Sendable, Identifiable, Equatable, Hashable {
    public static let minRate: Double = 0.25
    public static let maxRate: Double = 8.0

    public var id: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var rate: Double
    public var preservesPitch: Bool

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        rate: Double = 2.0,
        preservesPitch: Bool = true
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.rate = rate
        self.preservesPitch = preservesPitch
    }

    public var sourceDuration: TimeInterval {
        max(0, endTime - startTime)
    }

    public var outputDuration: TimeInterval {
        rate > 0 ? sourceDuration / rate : sourceDuration
    }
}

/// Holds a single video frame at `sourceTime` for `duration` seconds in output time.
public struct FreezeFrameSegment: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: UUID
    public var sourceTime: TimeInterval
    public var duration: TimeInterval

    public init(
        id: UUID = UUID(),
        sourceTime: TimeInterval,
        duration: TimeInterval = 2.0
    ) {
        self.id = id
        self.sourceTime = sourceTime
        self.duration = duration
    }
}

/// A compiled contiguous segment produced by timeline remapping (cuts, speed, freeze frames),
/// consumed by both export pipelines and live playback scheduling.
public struct CompositionTimelineSlice: Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable, Equatable, Hashable {
        case video
        case freezeFrame
    }

    public var kind: Kind
    public var sourceStart: TimeInterval
    public var sourceEnd: TimeInterval
    public var outputStart: TimeInterval
    public var outputEnd: TimeInterval
    public var rate: Double
    public var preservesPitch: Bool

    public init(
        kind: Kind = .video,
        sourceStart: TimeInterval,
        sourceEnd: TimeInterval,
        outputStart: TimeInterval,
        outputEnd: TimeInterval,
        rate: Double = 1.0,
        preservesPitch: Bool = true
    ) {
        self.kind = kind
        self.sourceStart = sourceStart
        self.sourceEnd = sourceEnd
        self.outputStart = outputStart
        self.outputEnd = outputEnd
        self.rate = rate
        self.preservesPitch = preservesPitch
    }

    public var sourceDuration: TimeInterval {
        max(0, sourceEnd - sourceStart)
    }

    public var outputDuration: TimeInterval {
        max(0, outputEnd - outputStart)
    }
}
