// Packages/EditorKit/Sources/EditorKit/RecordingProject.swift

import Foundation

// MARK: - CursorSmoothingConfig

public enum CursorSmoothingPreset: String, Codable, CaseIterable, Sendable {
    case snappy
    case smooth
    case floaty

    public var config: CursorSmoothingConfig {
        switch self {
        case .snappy:
            return CursorSmoothingConfig(stiffness: 1500, damping: 77, mass: 1.0)
        case .smooth:
            return CursorSmoothingConfig()
        case .floaty:
            return CursorSmoothingConfig(stiffness: 50, damping: 10, mass: 2.0)
        }
    }
}

/// Spring physics parameters for smoothing cursor movement during playback/export.
public struct CursorSmoothingConfig: Codable, Sendable, Equatable {
    /// When `false`, raw cursor positions are used without smoothing.
    public var enabled: Bool
    /// Spring stiffness coefficient. Higher = snappier response.
    public var stiffness: Double
    /// Damping coefficient. Controls oscillation decay.
    public var damping: Double
    /// Mass of the simulated cursor point. Higher = more sluggish.
    public var mass: Double

    public init(
        enabled: Bool = true,
        stiffness: Double = 800,
        damping: Double = 56,
        mass: Double = 1.0
    ) {
        self.enabled = enabled
        self.stiffness = stiffness
        self.damping = damping
        self.mass = mass
    }

    public var preset: CursorSmoothingPreset {
        if matchesPreset(.snappy) { return .snappy }
        if matchesPreset(.floaty) { return .floaty }
        return .smooth
    }

    public func matchesPreset(_ preset: CursorSmoothingPreset) -> Bool {
        let presetConfig = preset.config
        return stiffness == presetConfig.stiffness &&
            damping == presetConfig.damping &&
            mass == presetConfig.mass
    }

    // Spring-physics presets. The old defaults used low stiffness (120) which
    // settled in ~570ms — visibly laggy during normal drag-to-select. New
    // defaults target critical-or-near-critical damping so the overlay tracks
    // the real cursor with ≤150 ms lag while still filtering micro-jitter.

    /// Very responsive, minimal smoothing. Imperceptible lag (~100 ms).
    public static let snappy = CursorSmoothingPreset.snappy.config
    /// Balanced smoothing — default. Near-critically damped, ~140 ms settle.
    public static let smooth = CursorSmoothingPreset.smooth.config
    /// Slow, cinematic feel — heavier mass, visible lag for stylistic effect.
    public static let floaty = CursorSmoothingPreset.floaty.config
}

// MARK: - RecordingProject

/// The top-level model representing all editor state for a single recorded video.
///
/// Serialized to JSON and stored alongside the source video file.
///
/// `CGSize` does not conform to `Codable`, so this type provides manual encoding/decoding
/// that stores width and height as separate JSON keys.
public struct RecordingProject: Codable, Sendable, Equatable {
    public var id: UUID
    /// URL of the source `.mov` or `.mp4` file from the recorder.
    public var sourceVideoURL: URL
    /// Optional URL of the cursor telemetry JSON file written by the recorder.
    public var cursorTelemetryURL: URL?
    /// Whether the final preview/export should display a cursor overlay.
    public var showsCursor: Bool
    /// Total duration of the source video in seconds.
    public var videoDuration: TimeInterval
    /// Pixel dimensions of the source video.
    public var videoSize: CGSize
    /// The recording area size in display points (may differ from videoSize on HiDPI).
    public var recordingAreaSize: CGSize
    /// Regions that have been cut from the timeline.
    public var trimRegions: [TrimRegion]
    /// Time-bounded effects overlaid on the video.
    public var effectSegments: [RecordingEffectSegment]
    /// Time-bounded zoom effects overlaid on the video.
    public var zoomSegments: [ZoomSegment] {
        get { effectSegments.zoomSegments }
        set { effectSegments.replaceZoomSegments(with: newValue) }
    }
    /// Background decoration style applied in the final export.
    public var backgroundStyle: BackgroundStyle
    /// Cursor motion smoothing parameters.
    public var cursorSmoothing: CursorSmoothingConfig
    /// Fade the rendered cursor out while the mouse is still (or the user is typing).
    public var hidesIdleCursor: Bool
    /// Editorial markers dropped during recording or in the timeline.
    public var markers: [RecordingMarker]
    /// Source-time intervals with scaled playback speed.
    public var speedSegments: [SpeedSegment]
    /// Still frames held for a fixed output duration.
    public var freezeFrameSegments: [FreezeFrameSegment]
    /// Optional normalized crop rectangle applied to the source video frame.
    public var cropRect: NormalizedRect?
    /// Output canvas aspect ratio.
    public var aspectRatio: CanvasAspectRatio
    /// Decorative device or window frame style.
    public var deviceFrame: DeviceFrameStyle
    /// Cursor pointer and click-ripple styling.
    public var cursorStyle: CursorStyleConfig
    /// Multi-track audio mixing, ducking, and loudness settings.
    public var audioMix: AudioMixSettings
    /// Timed subtitle cues (single or bilingual).
    public var subtitleCues: [SubtitleCue]
    /// Visual styling for rendered subtitles.
    public var subtitleStyle: SubtitleStyle
    public var createdAt: Date
    /// Runtime-only flag (not serialized to JSON): `false` when editing an externally
    /// opened local video so closing the editor never deletes the user's file.
    public var ownsSourceFile: Bool

    public init(
        id: UUID = UUID(),
        sourceVideoURL: URL,
        cursorTelemetryURL: URL? = nil,
        showsCursor: Bool = true,
        videoDuration: TimeInterval,
        videoSize: CGSize,
        recordingAreaSize: CGSize,
        trimRegions: [TrimRegion] = [],
        zoomSegments: [ZoomSegment] = [],
        backgroundStyle: BackgroundStyle = .default,
        cursorSmoothing: CursorSmoothingConfig = .smooth,
        hidesIdleCursor: Bool = true,
        markers: [RecordingMarker] = [],
        speedSegments: [SpeedSegment] = [],
        freezeFrameSegments: [FreezeFrameSegment] = [],
        cropRect: NormalizedRect? = nil,
        aspectRatio: CanvasAspectRatio = .auto,
        deviceFrame: DeviceFrameStyle = .none,
        cursorStyle: CursorStyleConfig = .default,
        audioMix: AudioMixSettings = .default,
        subtitleCues: [SubtitleCue] = [],
        subtitleStyle: SubtitleStyle = .default,
        createdAt: Date = Date(),
        ownsSourceFile: Bool = true
    ) {
        self.id = id
        self.sourceVideoURL = sourceVideoURL
        self.cursorTelemetryURL = cursorTelemetryURL
        self.showsCursor = showsCursor
        self.videoDuration = videoDuration
        self.videoSize = videoSize
        self.recordingAreaSize = recordingAreaSize
        self.trimRegions = trimRegions
        self.effectSegments = zoomSegments.map(RecordingEffectSegment.init(zoom:))
        self.backgroundStyle = backgroundStyle
        self.cursorSmoothing = cursorSmoothing
        self.hidesIdleCursor = hidesIdleCursor
        self.markers = markers
        self.speedSegments = speedSegments
        self.freezeFrameSegments = freezeFrameSegments
        self.cropRect = cropRect
        self.aspectRatio = aspectRatio
        self.deviceFrame = deviceFrame
        self.cursorStyle = cursorStyle
        self.audioMix = audioMix
        self.subtitleCues = subtitleCues
        self.subtitleStyle = subtitleStyle
        self.createdAt = createdAt
        self.ownsSourceFile = ownsSourceFile
    }

    /// The playback/export duration after all trim regions are removed.
    ///
    /// Guaranteed to be non-negative.
    public var effectiveDuration: TimeInterval {
        let trimmed = trimRegions.reduce(0.0) { $0 + $1.duration }
        return max(0, videoDuration - trimmed)
    }

    // MARK: - Codable (manual — CGSize is not Codable)

    private enum CodingKeys: String, CodingKey {
        case id, sourceVideoURL, cursorTelemetryURL, showsCursor, videoDuration
        case videoSizeWidth, videoSizeHeight
        case recordingAreaWidth, recordingAreaHeight
        case trimRegions, zoomSegments, effectSegments, backgroundStyle, cursorSmoothing, hidesIdleCursor
        case markers, speedSegments, freezeFrameSegments, cropRect, aspectRatio
        case deviceFrame, cursorStyle, audioMix, subtitleCues, subtitleStyle
        case createdAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        sourceVideoURL = try c.decode(URL.self, forKey: .sourceVideoURL)
        cursorTelemetryURL = try c.decodeIfPresent(URL.self, forKey: .cursorTelemetryURL)
        showsCursor = try c.decodeIfPresent(Bool.self, forKey: .showsCursor) ?? true
        videoDuration = try c.decode(TimeInterval.self, forKey: .videoDuration)
        let vsW = try c.decode(Double.self, forKey: .videoSizeWidth)
        let vsH = try c.decode(Double.self, forKey: .videoSizeHeight)
        videoSize = CGSize(width: vsW, height: vsH)
        let raW = try c.decode(Double.self, forKey: .recordingAreaWidth)
        let raH = try c.decode(Double.self, forKey: .recordingAreaHeight)
        recordingAreaSize = CGSize(width: raW, height: raH)
        trimRegions = try c.decode([TrimRegion].self, forKey: .trimRegions)
        if let decodedEffects = try c.decodeIfPresent([RecordingEffectSegment].self, forKey: .effectSegments) {
            effectSegments = decodedEffects
        } else {
            let decodedZooms = try c.decode([ZoomSegment].self, forKey: .zoomSegments)
            effectSegments = decodedZooms.map(RecordingEffectSegment.init(zoom:))
        }
        backgroundStyle = try c.decode(BackgroundStyle.self, forKey: .backgroundStyle)
        cursorSmoothing = try c.decode(CursorSmoothingConfig.self, forKey: .cursorSmoothing)
        hidesIdleCursor = try c.decodeIfPresent(Bool.self, forKey: .hidesIdleCursor) ?? true
        markers = try c.decodeIfPresent([RecordingMarker].self, forKey: .markers) ?? []
        speedSegments = try c.decodeIfPresent([SpeedSegment].self, forKey: .speedSegments) ?? []
        freezeFrameSegments = try c.decodeIfPresent([FreezeFrameSegment].self, forKey: .freezeFrameSegments) ?? []
        cropRect = try c.decodeIfPresent(NormalizedRect.self, forKey: .cropRect)
        aspectRatio = try c.decodeIfPresent(CanvasAspectRatio.self, forKey: .aspectRatio) ?? .auto
        deviceFrame = try c.decodeIfPresent(DeviceFrameStyle.self, forKey: .deviceFrame) ?? .none
        cursorStyle = try c.decodeIfPresent(CursorStyleConfig.self, forKey: .cursorStyle) ?? .default
        audioMix = try c.decodeIfPresent(AudioMixSettings.self, forKey: .audioMix) ?? .default
        subtitleCues = try c.decodeIfPresent([SubtitleCue].self, forKey: .subtitleCues) ?? []
        subtitleStyle = try c.decodeIfPresent(SubtitleStyle.self, forKey: .subtitleStyle) ?? .default
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        ownsSourceFile = true
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(sourceVideoURL, forKey: .sourceVideoURL)
        try c.encodeIfPresent(cursorTelemetryURL, forKey: .cursorTelemetryURL)
        try c.encode(showsCursor, forKey: .showsCursor)
        try c.encode(videoDuration, forKey: .videoDuration)
        try c.encode(videoSize.width, forKey: .videoSizeWidth)
        try c.encode(videoSize.height, forKey: .videoSizeHeight)
        try c.encode(recordingAreaSize.width, forKey: .recordingAreaWidth)
        try c.encode(recordingAreaSize.height, forKey: .recordingAreaHeight)
        try c.encode(trimRegions, forKey: .trimRegions)
        try c.encode(zoomSegments, forKey: .zoomSegments)
        try c.encode(effectSegments, forKey: .effectSegments)
        try c.encode(backgroundStyle, forKey: .backgroundStyle)
        try c.encode(cursorSmoothing, forKey: .cursorSmoothing)
        try c.encode(hidesIdleCursor, forKey: .hidesIdleCursor)
        try c.encode(markers, forKey: .markers)
        try c.encode(speedSegments, forKey: .speedSegments)
        try c.encode(freezeFrameSegments, forKey: .freezeFrameSegments)
        try c.encodeIfPresent(cropRect, forKey: .cropRect)
        try c.encode(aspectRatio, forKey: .aspectRatio)
        try c.encode(deviceFrame, forKey: .deviceFrame)
        try c.encode(cursorStyle, forKey: .cursorStyle)
        try c.encode(audioMix, forKey: .audioMix)
        try c.encode(subtitleCues, forKey: .subtitleCues)
        try c.encode(subtitleStyle, forKey: .subtitleStyle)
        try c.encode(createdAt, forKey: .createdAt)
    }

    // MARK: - Persistence

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// Serializes the project to a JSON file at the given URL.
    public func save(to url: URL) throws {
        let data = try Self.encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }

    /// Deserializes a project from a JSON file at the given URL.
    public static func load(from url: URL) throws -> RecordingProject {
        let data = try Data(contentsOf: url)
        return try decoder.decode(RecordingProject.self, from: data)
    }
}
