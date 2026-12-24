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
    /// Optional URL of the camera video recorded in sync with the source video.
    public var cameraVideoURL: URL?
    /// Whether the final preview/export should display a cursor overlay.
    public var showsCursor: Bool
    /// Size of the rendered cursor, relative to its normal size.
    public var cursorScale: Double = 1.0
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
    /// Blur applied while the view zooms or pans.
    public var motionBlur: MotionBlurLevel
    /// How the camera video, if there is one, is drawn over the recording.
    public var cameraOverlay: CameraOverlayStyle
    /// Per-track volume and mute. Empty until the source's audio tracks have been read.
    public var audioTracks: [AudioTrackMix] = []
    /// Evens out the loudness of the mixed audio and keeps its peaks from clipping.
    public var normalizeAudio: Bool = false
    /// How recorded keystrokes, if there are any, are drawn over the recording.
    public var keystrokeOverlay: KeystrokeOverlayStyle = .default
    /// Timed against the source video, like everything else.
    public var captions: [CaptionCue] = []
    /// How captions, if there are any, are drawn over the recording.
    public var captionStyle: CaptionStyle = .default
    public var createdAt: Date
    /// Runtime-only flag (not serialized to JSON): `false` when editing an externally
    /// opened local video so closing the editor never deletes the user's file.
    public var ownsSourceFile: Bool

    public init(
        id: UUID = UUID(),
        sourceVideoURL: URL,
        cursorTelemetryURL: URL? = nil,
        cameraVideoURL: URL? = nil,
        showsCursor: Bool = true,
        cursorScale: Double = 1.0,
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
        motionBlur: MotionBlurLevel = .off,
        cameraOverlay: CameraOverlayStyle = .default,
        audioTracks: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        keystrokeOverlay: KeystrokeOverlayStyle = .default,
        captions: [CaptionCue] = [],
        captionStyle: CaptionStyle = .default,
        createdAt: Date = Date(),
        ownsSourceFile: Bool = true
    ) {
        self.id = id
        self.sourceVideoURL = sourceVideoURL
        self.cursorTelemetryURL = cursorTelemetryURL
        self.cameraVideoURL = cameraVideoURL
        self.showsCursor = showsCursor
        self.cursorScale = cursorScale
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
        self.motionBlur = motionBlur
        self.cameraOverlay = cameraOverlay
        self.audioTracks = audioTracks
        self.normalizeAudio = normalizeAudio
        self.keystrokeOverlay = keystrokeOverlay
        self.captions = captions
        self.captionStyle = captionStyle
        self.createdAt = createdAt
        self.ownsSourceFile = ownsSourceFile
    }

    /// The parts left after trimming, with their playback speeds.
    public var speedMap: TimelineSpeedMap {
        TimelineSpeedMap(
            keptRanges: TrimRegion.keptRanges(duration: videoDuration, removing: trimRegions),
            speedSegments: effectSegments
        )
    }

    /// Whether any kept part plays at another speed or has its audio muted.
    public var hasSpeedChanges: Bool {
        speedMap.pieces.contains { !$0.isUnmodified }
    }

    /// The playback/export duration after trims and speed changes.
    ///
    /// Guaranteed to be non-negative. Overlapping regions are only counted once.
    public var effectiveDuration: TimeInterval {
        speedMap.effectiveDuration
    }

    public static let cursorScaleRange = 0.5...2.5

    public var clampedCursorScale: Double {
        min(max(Self.cursorScaleRange.lowerBound, cursorScale), Self.cursorScaleRange.upperBound)
    }

    /// Height to draw the cursor at, in source pixels, at a cursor scale of 1.
    public var cursorTargetHeight: CGFloat {
        let displayScale = recordingAreaSize.height > 0 ? max(1, videoSize.height / recordingAreaSize.height) : 1
        return min(max(18 * displayScale, videoSize.height * 0.038), 48)
    }

    public var hasVisibleCameraOverlay: Bool {
        cameraVideoURL != nil && cameraOverlay.enabled
    }

    public var hasCustomAudioMix: Bool {
        audioTracks.contains { !$0.isDefault }
    }

    /// The parts of the source whose audio ends up in the export.
    public var audibleRanges: [TrimRegion.TimeRange] {
        speedMap.pieces.filter { !$0.muteAudio }.map { TrimRegion.TimeRange(start: $0.sourceStart, end: $0.sourceEnd) }
    }

    public var isAllAudioMuted: Bool {
        !audioTracks.isEmpty && audioTracks.allSatisfy { $0.effectiveVolume == 0 }
    }

    // MARK: - Codable (manual — CGSize is not Codable)

    private enum CodingKeys: String, CodingKey {
        case id, sourceVideoURL, cursorTelemetryURL, cameraVideoURL, showsCursor, cursorScale, videoDuration
        case videoSizeWidth, videoSizeHeight
        case recordingAreaWidth, recordingAreaHeight
        case trimRegions, zoomSegments, effectSegments, backgroundStyle, cursorSmoothing, hidesIdleCursor
        case markers, speedSegments, freezeFrameSegments, cropRect, aspectRatio
        case deviceFrame, cursorStyle, audioMix, subtitleCues, subtitleStyle
        case motionBlur, cameraOverlay, audioTracks, normalizeAudio, keystrokeOverlay, captions, captionStyle
        case createdAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        sourceVideoURL = try c.decode(URL.self, forKey: .sourceVideoURL)
        cursorTelemetryURL = try c.decodeIfPresent(URL.self, forKey: .cursorTelemetryURL)
        cameraVideoURL = try c.decodeIfPresent(URL.self, forKey: .cameraVideoURL)
        showsCursor = try c.decodeIfPresent(Bool.self, forKey: .showsCursor) ?? true
        cursorScale = try c.decodeIfPresent(Double.self, forKey: .cursorScale) ?? 1.0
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
        motionBlur = try c.decodeIfPresent(MotionBlurLevel.self, forKey: .motionBlur) ?? .off
        cameraOverlay = try c.decodeIfPresent(CameraOverlayStyle.self, forKey: .cameraOverlay) ?? .default
        audioTracks = try c.decodeIfPresent([AudioTrackMix].self, forKey: .audioTracks) ?? []
        normalizeAudio = try c.decodeIfPresent(Bool.self, forKey: .normalizeAudio) ?? false
        keystrokeOverlay = try c.decodeIfPresent(KeystrokeOverlayStyle.self, forKey: .keystrokeOverlay) ?? .default
        captions = try c.decodeIfPresent([CaptionCue].self, forKey: .captions) ?? []
        captionStyle = try c.decodeIfPresent(CaptionStyle.self, forKey: .captionStyle) ?? .default
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        ownsSourceFile = true
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(sourceVideoURL, forKey: .sourceVideoURL)
        try c.encodeIfPresent(cursorTelemetryURL, forKey: .cursorTelemetryURL)
        try c.encodeIfPresent(cameraVideoURL, forKey: .cameraVideoURL)
        try c.encode(showsCursor, forKey: .showsCursor)
        try c.encode(cursorScale, forKey: .cursorScale)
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
        try c.encode(motionBlur, forKey: .motionBlur)
        try c.encode(cameraOverlay, forKey: .cameraOverlay)
        try c.encode(audioTracks, forKey: .audioTracks)
        try c.encode(normalizeAudio, forKey: .normalizeAudio)
        try c.encode(keystrokeOverlay, forKey: .keystrokeOverlay)
        try c.encode(captions, forKey: .captions)
        try c.encode(captionStyle, forKey: .captionStyle)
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

    // MARK: - Copy-on-Write Storage Identity

    /// Returns `true` when both arrays are empty or share the exact same backing CoW buffer,
    /// enabling O(1) short-circuiting before deep element-by-element diffing or equality checks.
    @inline(__always)
    public static func arraysShareStorage<T>(_ lhs: [T], _ rhs: [T]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        return lhs.withUnsafeBufferPointer { lBuf in
            rhs.withUnsafeBufferPointer { rBuf in
                lBuf.baseAddress == rBuf.baseAddress
            }
        }
    }

    /// Fast O(1)-for-unchanged-arrays structural equality check using CoW array buffer pointers.
    public static func isIdentical(_ lhs: RecordingProject, _ rhs: RecordingProject) -> Bool {
        if lhs.backgroundStyle != rhs.backgroundStyle { return false }
        if lhs.showsCursor != rhs.showsCursor { return false }
        if lhs.cursorScale != rhs.cursorScale { return false }
        if lhs.videoDuration != rhs.videoDuration { return false }
        if lhs.hidesIdleCursor != rhs.hidesIdleCursor { return false }
        if lhs.motionBlur != rhs.motionBlur { return false }
        if lhs.normalizeAudio != rhs.normalizeAudio { return false }
        if lhs.ownsSourceFile != rhs.ownsSourceFile { return false }
        if lhs.aspectRatio != rhs.aspectRatio { return false }
        if lhs.cropRect != rhs.cropRect { return false }
        if lhs.videoSize != rhs.videoSize { return false }
        if lhs.recordingAreaSize != rhs.recordingAreaSize { return false }
        if lhs.cursorSmoothing != rhs.cursorSmoothing { return false }
        if lhs.deviceFrame != rhs.deviceFrame { return false }
        if lhs.cursorStyle != rhs.cursorStyle { return false }
        if lhs.audioMix != rhs.audioMix { return false }
        if lhs.subtitleStyle != rhs.subtitleStyle { return false }
        if lhs.cameraOverlay != rhs.cameraOverlay { return false }
        if lhs.keystrokeOverlay != rhs.keystrokeOverlay { return false }
        if lhs.captionStyle != rhs.captionStyle { return false }
        if lhs.id != rhs.id { return false }
        if lhs.createdAt != rhs.createdAt { return false }
        if lhs.sourceVideoURL != rhs.sourceVideoURL { return false }
        if lhs.cursorTelemetryURL != rhs.cursorTelemetryURL { return false }
        if lhs.cameraVideoURL != rhs.cameraVideoURL { return false }

        if !arraysShareStorage(lhs.trimRegions, rhs.trimRegions) && lhs.trimRegions != rhs.trimRegions { return false }
        if !arraysShareStorage(lhs.effectSegments, rhs.effectSegments) && lhs.effectSegments != rhs.effectSegments { return false }
        if !arraysShareStorage(lhs.markers, rhs.markers) && lhs.markers != rhs.markers { return false }
        if !arraysShareStorage(lhs.speedSegments, rhs.speedSegments) && lhs.speedSegments != rhs.speedSegments { return false }
        if !arraysShareStorage(lhs.freezeFrameSegments, rhs.freezeFrameSegments) && lhs.freezeFrameSegments != rhs.freezeFrameSegments { return false }
        if !arraysShareStorage(lhs.subtitleCues, rhs.subtitleCues) && lhs.subtitleCues != rhs.subtitleCues { return false }
        if !arraysShareStorage(lhs.audioTracks, rhs.audioTracks) && lhs.audioTracks != rhs.audioTracks { return false }
        if !arraysShareStorage(lhs.captions, rhs.captions) && lhs.captions != rhs.captions { return false }

        return true
    }
}
