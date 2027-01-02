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
    public var transcript: Transcript?
    public var showTranscriptOnSharePage = false
    public internal(set) var chapters: [TranscriptChapter] = []
    public var annotations: [VideoAnnotation] = []
    public var captions: [CaptionCue] = []
    /// How captions, if there are any, are drawn over the recording.
    public var captionStyle: CaptionStyle = .default
    public var createdAt: Date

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
        motionBlur: MotionBlurLevel = .off,
        cameraOverlay: CameraOverlayStyle = .default,
        audioTracks: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        keystrokeOverlay: KeystrokeOverlayStyle = .newProject,
        transcript: Transcript? = nil,
        captions: [CaptionCue] = [],
        captionStyle: CaptionStyle = .default,
        createdAt: Date = Date()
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
        self.motionBlur = motionBlur
        self.cameraOverlay = cameraOverlay
        self.audioTracks = audioTracks
        self.normalizeAudio = normalizeAudio
        self.keystrokeOverlay = keystrokeOverlay
        self.transcript = transcript
        self.captions = captions
        self.captionStyle = captionStyle
        self.createdAt = createdAt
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

    /// Annotation strokes are stored in screen points, independent of export resolution.
    public var annotationPixelsPerPoint: CGFloat {
        guard recordingAreaSize.width > 0, videoSize.width > 0 else { return 1 }
        let ratio = videoSize.width / recordingAreaSize.width
        return ratio.isFinite && ratio > 0 ? ratio : 1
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
        case showTranscriptOnSharePage
        case trimRegions, zoomSegments, effectSegments, backgroundStyle, cursorSmoothing, hidesIdleCursor, motionBlur, cameraOverlay, audioTracks, normalizeAudio, keystrokeOverlay, transcript, chapters, annotations, captions, captionStyle, createdAt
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
        motionBlur = try c.decodeIfPresent(MotionBlurLevel.self, forKey: .motionBlur) ?? .off
        cameraOverlay = try c.decodeIfPresent(CameraOverlayStyle.self, forKey: .cameraOverlay) ?? .default
        audioTracks = try c.decodeIfPresent([AudioTrackMix].self, forKey: .audioTracks) ?? []
        normalizeAudio = try c.decodeIfPresent(Bool.self, forKey: .normalizeAudio) ?? false
        keystrokeOverlay = try c.decodeIfPresent(KeystrokeOverlayStyle.self, forKey: .keystrokeOverlay) ?? .default
        // Optional recognition data must never prevent recovery of the actual edits.
        transcript = try? c.decode(Transcript.self, forKey: .transcript)
        if var list = try? c.nestedUnkeyedContainer(forKey: .annotations) {
            var seen = Set<UUID>()
            while !list.isAtEnd, let element = try? list.superDecoder() {
                if let mark = try? VideoAnnotation(from: element), mark.isValid, seen.insert(mark.id).inserted {
                    annotations.append(mark)
                }
            }
        }
        captions = try c.decodeIfPresent([CaptionCue].self, forKey: .captions) ?? []
        captionStyle = try c.decodeIfPresent(CaptionStyle.self, forKey: .captionStyle) ?? .default
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        showTranscriptOnSharePage = (try? c.decode(Bool.self, forKey: .showTranscriptOnSharePage)) ?? false
        if var list = try? c.nestedUnkeyedContainer(forKey: .chapters) {
            var seen = Set<Double>()
            while !list.isAtEnd, let element = try? list.superDecoder() {
                if let chapter = try? TranscriptChapter(from: element),
                   chapter.sourceTime >= 0, chapter.sourceTime < videoDuration, seen.insert(chapter.sourceTime).inserted {
                    chapters.append(chapter)
                }
            }
            chapters.sort { $0.sourceTime < $1.sourceTime }
        }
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
        try c.encode(motionBlur, forKey: .motionBlur)
        try c.encode(cameraOverlay, forKey: .cameraOverlay)
        try c.encode(audioTracks, forKey: .audioTracks)
        try c.encode(normalizeAudio, forKey: .normalizeAudio)
        try c.encode(keystrokeOverlay, forKey: .keystrokeOverlay)
        try c.encodeIfPresent(transcript, forKey: .transcript)
        if showTranscriptOnSharePage { try c.encode(true, forKey: .showTranscriptOnSharePage) }
        if !chapters.isEmpty { try c.encode(chapters, forKey: .chapters) }
        if !annotations.isEmpty { try c.encode(annotations, forKey: .annotations) }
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
}

/// Only retained speech, in playback time. No source transcript or deleted text
/// crosses this boundary.
public struct PublishedTranscript: Sendable, Equatable {
    public struct Word: Sendable, Equatable {
        public let text: String
        public let start: TimeInterval
        public let end: TimeInterval
    }

    public let words: [Word]

    fileprivate init(_ words: [Word]) { self.words = words }
}

extension RecordingProject {
    /// Resolve overlapping speed edits first. A later segment can unmute part of an earlier one.
    private func hiddenSpeech(in map: TimelineSpeedMap) -> [TrimRegion] {
        let muted = map.pieces.compactMap { piece in
            piece.muteAudio ? TrimRegion(startTime: piece.sourceStart, endTime: piece.sourceEnd) : nil
        }
        return TrimRegion.merging(trimRegions, with: muted, duration: videoDuration)
    }

    /// A mixed transcript has no per-word attribution to a particular track.
    public var hasMutedTranscriptSource: Bool {
        guard let transcript else { return false }
        return audioTracks.contains { $0.effectiveVolume == 0 && transcript.trackIDs.contains($0.id) }
    }

    public var visibleTranscript: PublishedTranscript? {
        guard transcript != nil else { return nil }
        var words: [PublishedTranscript.Word] = []
        forEachVisibleWord(in: speedMap) { _, word in words.append(word) }
        return PublishedTranscript(words)
    }

    /// Use the source index to find sentence breaks locally. It never leaves the project.
    func forEachVisibleWord(in map: TimelineSpeedMap, _ visit: (Int, PublishedTranscript.Word) -> Void) {
        guard let transcript, !isAllAudioMuted, !hasMutedTranscriptSource else { return }
        let deleted = transcript.deletedWords(in: hiddenSpeech(in: map))
        // Starts are ordered, but the end of an overlapping word can precede
        // the last word's end. Advance only past pieces before the next start.
        var index = 0, elapsed = 0.0
        for i in transcript.texts.indices where !deleted[i] && !transcript.texts[i].isEmpty {
            let start = transcript.start(at: i)
            while index < map.pieces.count && map.pieces[index].sourceEnd <= start {
                elapsed += map.pieces[index].effectiveDuration
                index += 1
            }
            func playbackTime(_ time: Double) -> Double {
                var result = elapsed
                for piece in map.pieces[index...] {
                    guard time > piece.sourceStart else { break }
                    result += (min(time, piece.sourceEnd) - piece.sourceStart) / piece.rate
                }
                return result
            }
            visit(i, .init(text: transcript.texts[i], start: playbackTime(start),
                           end: playbackTime(transcript.end(at: i))))
        }
    }

    public var visibleCaptions: [CaptionCue] { captionVisibility.timeline.cues }

    public var captionVisibility: CaptionVisibility {
        guard !captions.isEmpty else { return CaptionVisibility(cues: []) }
        let cuts = TrimRegion.merging(trimRegions, with: [], duration: videoDuration)
        let hasSpeech = transcript != nil || captions.contains { $0.recognizedText != nil }
        return CaptionVisibility(cues: captions, transcript: transcript, cuts: cuts,
                                 hiddenSpeech: hasSpeech ? hiddenSpeech(in: speedMap) : cuts)
    }
}
