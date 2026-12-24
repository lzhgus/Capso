import AppKit
@preconcurrency import AVFoundation
import AVKit
import Observation
import EditorKit
import EffectsKit
import ExportKit
import MotionKit
import os
import SharedKit
import SpeechKit
import SwiftUI
import TranslationKit

enum SubtitleImportError: LocalizedError {
    case noCaptions

    var errorDescription: String? { String(localized: "No captions found in this file.") }
}

// MARK: - Granular @Observable Domain Slices

/// Canvas framing, background styling, device chrome, crop, camera, and keystroke presentation state.
///
/// Mutating canvas fields (such as dragging `backgroundStyle.padding` or `cornerRadius`) updates
/// only `EditorCanvasSlice`, leaving timeline, audio, caption, playback, and cursor views untouched.
@MainActor @Observable
final class EditorCanvasSlice {
    var backgroundStyle: EditorKit.BackgroundStyle
    var backgroundEnabled: Bool
    var backgroundShadowEnabled: Bool
    var aspectRatio: CanvasAspectRatio
    var deviceFrame: DeviceFrameStyle
    var cropRect: NormalizedRect?
    var videoSize: CGSize
    var motionBlur: MotionBlurLevel
    var cameraVideoURL: URL?
    var cameraOverlay: CameraOverlayStyle
    var keystrokeOverlay: KeystrokeOverlayStyle
    var isCropModeActive: Bool = false

    init(project: RecordingProject) {
        self.backgroundStyle = project.backgroundStyle
        self.backgroundEnabled = project.backgroundStyle.enabled
        self.backgroundShadowEnabled = project.backgroundStyle.shadowEnabled
        self.aspectRatio = project.aspectRatio
        self.deviceFrame = project.deviceFrame
        self.cropRect = project.cropRect
        self.videoSize = project.videoSize
        self.motionBlur = project.motionBlur
        self.cameraVideoURL = project.cameraVideoURL
        self.cameraOverlay = project.cameraOverlay
        self.keystrokeOverlay = project.keystrokeOverlay
    }
}

/// Timeline cuts, effects, zoom, speed/freeze segments, markers, filmstrip thumbnails, and selection state.
@MainActor @Observable
final class EditorTimelineSlice {
    var trimRegions: [TrimRegion]
    var effectSegments: [RecordingEffectSegment]
    var speedSegments: [SpeedSegment]
    var freezeFrameSegments: [FreezeFrameSegment]
    var markers: [RecordingMarker]
    var timelineCuts: [TrimRegion] = []
    var effectiveStartTime: TimeInterval = 0
    var effectiveEndTime: TimeInterval
    var effectiveOutputDuration: TimeInterval
    var cachedZoomSegments: [ZoomSegment]
    var cachedSpeedMap: TimelineSpeedMap
    var partitionedLaneEffects: EditorCoordinator.PartitionedLaneEffects
    var effectSegmentsRevision: UInt64 = 0
    var zoomSegmentsRevision: UInt64 = 0
    var timelineStructureVersion: UInt64 = 0
    var mergedTrimRangesSnapshot: [(start: TimeInterval, end: TimeInterval)] = []
    var timelineThumbnails: [TimelineThumbnailItem] = []
    var activeSnapGuideTime: TimeInterval?
    var selectedCutRegionID: UUID?
    var selectedEffectSegmentID: UUID?
    var selectedSpeedSegmentID: UUID?
    var selectedFreezeSegmentID: UUID?

    init(project: RecordingProject, timelineMap: TimelineMap) {
        self.trimRegions = project.trimRegions
        self.effectSegments = project.effectSegments
        self.speedSegments = project.speedSegments
        self.freezeFrameSegments = project.freezeFrameSegments
        self.markers = project.markers
        self.effectiveEndTime = project.videoDuration
        self.effectiveOutputDuration = timelineMap.outputDuration
        self.cachedZoomSegments = project.zoomSegments
        self.cachedSpeedMap = project.speedMap
        self.partitionedLaneEffects = EditorCoordinator.PartitionedLaneEffects(segments: project.effectSegments)
    }

    var selectedCutRegion: TrimRegion? {
        guard let id = selectedCutRegionID else { return nil }
        return trimRegions.first { $0.id == id }
    }

    var selectedEffectSegment: RecordingEffectSegment? {
        guard let id = selectedEffectSegmentID else { return nil }
        return effectSegments.first { $0.id == id }
    }

    var selectedZoomSegment: ZoomSegment? {
        guard let id = selectedEffectSegmentID else { return nil }
        return cachedZoomSegments.first { $0.id == id }
    }

    var selectedSpeedSegment: SpeedSegment? {
        guard let id = selectedSpeedSegmentID else { return nil }
        return speedSegments.first { $0.id == id }
    }

    var selectedFreezeSegment: FreezeFrameSegment? {
        guard let id = selectedFreezeSegmentID else { return nil }
        return freezeFrameSegments.first { $0.id == id }
    }
}

/// Audio mix, per-track levels, loudness normalization, silence detection, and waveform state.
@MainActor @Observable
final class EditorAudioSlice {
    var audioMix: AudioMixSettings
    var audioTracks: [AudioTrackMix]
    var normalizeAudio: Bool
    var isAllAudioMuted: Bool
    var audioTrackCount: Int = 0
    var hasAudio: Bool = true
    var showsAudioWaveform: Bool = true
    var waveformData: AudioWaveformData = .empty
    var displayedWaveformAmplitudes: [Float] = []
    var audioWaveformPeaks: [Float] = []
    var isAnalyzingNormalization: Bool = false
    var normalizationPlan: AudioNormalizationPlan = .identity
    var isDetectingSilences: Bool = false

    init(project: RecordingProject) {
        self.audioMix = project.audioMix
        self.audioTracks = project.audioTracks
        self.normalizeAudio = project.normalizeAudio
        self.isAllAudioMuted = project.isAllAudioMuted
    }
}

/// Subtitle cues, bilingual translation, closed captions, and caption styling state.
@MainActor @Observable
final class EditorCaptionSlice {
    var subtitleCues: [SubtitleCue]
    var subtitleStyle: SubtitleStyle
    var subtitleTimingRevision: UInt64 = 0
    var subtitleTextRevision: UInt64 = 0
    var selectedSubtitleCueID: UUID?
    var captions: [CaptionCue]
    var captionStyle: CaptionStyle
    var captionTimeline: CaptionTimeline
    var captionTimelineRevision: UInt64 = 0
    var isTranscribing: Bool = false
    var transcriptionError: String?
    var transcriptionNeedsPermissionSettings: Bool = false
    var isTranslatingSubtitles: Bool = false
    var translationError: String?
    var isGeneratingCaptions: Bool = false
    var captionStatusMessage: String?

    init(project: RecordingProject) {
        self.subtitleCues = project.subtitleCues
        self.subtitleStyle = project.subtitleStyle
        self.captions = project.captions
        self.captionStyle = project.captionStyle
        self.captionTimeline = CaptionTimeline(cues: project.captions)
    }
}

/// High-frequency playback clock, transport status, duration, and seek revision state.
@MainActor @Observable
final class EditorPlaybackSlice {
    var currentTime: TimeInterval = 0
    var isPlaying: Bool = false
    var isHoldingFreezeFrame: Bool = false
    var duration: TimeInterval
    var nominalFrameRate: Double = 30.0
    var seekRevision: Int = 0

    init(duration: TimeInterval) {
        self.duration = duration
    }
}

/// Cursor display, smoothing, pointer styling, and smoothed cursor telemetry timeline state.
@MainActor @Observable
final class EditorCursorSlice {
    var showsCursor: Bool
    var cursorScale: Double
    var cursorSmoothing: CursorSmoothingConfig
    var hidesIdleCursor: Bool
    var cursorStyle: CursorStyleConfig
    var cursorTelemetryURL: URL?
    var cursorTargetHeight: CGFloat
    var cursorTimeline: SmoothedCursorTimeline?
    var cursorTimelineRevision: Int = 0
    var cursorOverlayProvider: CursorOverlayProvider?

    init(project: RecordingProject) {
        self.showsCursor = project.showsCursor
        self.cursorScale = project.cursorScale
        self.cursorSmoothing = project.cursorSmoothing
        self.hidesIdleCursor = project.hidesIdleCursor
        self.cursorStyle = project.cursorStyle
        self.cursorTelemetryURL = project.cursorTelemetryURL
        self.cursorTargetHeight = project.cursorTargetHeight
    }

    var clampedCursorScale: Double {
        min(max(RecordingProject.cursorScaleRange.lowerBound, cursorScale), RecordingProject.cursorScaleRange.upperBound)
    }
}

@MainActor @Observable
final class EditorCoordinator {

    // MARK: - Inspector Tabs & Banners

    enum InspectorTab: String, CaseIterable, Identifiable, Sendable {
        case frameStyle
        case effects
        case audio
        case subtitles
        case motion

        var id: String { rawValue }

        var title: String {
            switch self {
            case .frameStyle: "Frame"
            case .effects: "Effects"
            case .audio: "Audio"
            case .subtitles: "Subtitles"
            case .motion: "Motion"
            }
        }

        var systemImage: String {
            switch self {
            case .frameStyle: "rectangle.inset.filled"
            case .effects: "sparkles"
            case .audio: "speaker.wave.2"
            case .subtitles: "captions.bubble"
            case .motion: "wand.and.rays"
            }
        }
    }

    struct ExportCompletionBanner: Equatable, Identifiable, Sendable {
        let id: UUID
        let url: URL
        let format: EditorOutputFormat
        let copiedToClipboard: Bool
        let completedAt: Date

        init(
            id: UUID = UUID(),
            url: URL,
            format: EditorOutputFormat,
            copiedToClipboard: Bool,
            completedAt: Date = Date()
        ) {
            self.id = id
            self.url = url
            self.format = format
            self.copiedToClipboard = copiedToClipboard
            self.completedAt = completedAt
        }
    }

    // MARK: - Project

    typealias TelemetryLoader = @Sendable (URL) throws -> CursorTelemetryData
    typealias AutoZoomDetectorHandler = @Sendable (SortedCursorTelemetry, TimeInterval) -> [ZoomSegment]

    struct PartitionedLaneEffects: Equatable, Sendable {
        var zoomAnd3D: [RecordingEffectSegment] = []
        var blurAndSpotlight: [RecordingEffectSegment] = []
        var motionAndStickers: [RecordingEffectSegment] = []

        init(segments: [RecordingEffectSegment]) {
            for segment in segments {
                switch segment.kind {
                case .zoom, .motion3d:
                    zoomAnd3D.append(segment)
                case .blur, .spotlight:
                    blurAndSpotlight.append(segment)
                case .htmlOverlay, .sticker:
                    motionAndStickers.append(segment)
                case .speed:
                    break
                }
            }
            zoomAnd3D.sort { $0.startTime < $1.startTime }
            blurAndSpotlight.sort { $0.startTime < $1.startTime }
            motionAndStickers.sort { $0.startTime < $1.startTime }
        }
    }

    // MARK: - Granular Domain Slices

    let canvasSlice: EditorCanvasSlice
    let timelineSlice: EditorTimelineSlice
    let audioSlice: EditorAudioSlice
    let captionSlice: EditorCaptionSlice
    let playbackSlice: EditorPlaybackSlice
    let cursorSlice: EditorCursorSlice
    /// Mirrored from `project.ownsSourceFile` (almost always constant for an editor session) so
    /// localized copy helpers (`recordingText`, `effectMultiplier`, etc.) never register a broad
    /// observation dependency on `project`.
    private(set) var ownsSourceFile: Bool

    private(set) var effectSegmentsRevision: UInt64 {
        get { timelineSlice.effectSegmentsRevision }
        set { timelineSlice.effectSegmentsRevision = newValue }
    }
    private(set) var zoomSegmentsRevision: UInt64 {
        get { timelineSlice.zoomSegmentsRevision }
        set { timelineSlice.zoomSegmentsRevision = newValue }
    }
    private(set) var keystrokeTimelineRevision: UInt64 = 0
    private(set) var captionTimelineRevision: UInt64 {
        get { captionSlice.captionTimelineRevision }
        set { captionSlice.captionTimelineRevision = newValue }
    }
    private(set) var cachedZoomSegments: [ZoomSegment] {
        get { timelineSlice.cachedZoomSegments }
        set { timelineSlice.cachedZoomSegments = newValue }
    }
    private(set) var cachedSpeedMap: TimelineSpeedMap {
        get { timelineSlice.cachedSpeedMap }
        set { timelineSlice.cachedSpeedMap = newValue }
    }
    private(set) var partitionedLaneEffects: PartitionedLaneEffects {
        get { timelineSlice.partitionedLaneEffects }
        set { timelineSlice.partitionedLaneEffects = newValue }
    }

    private static func sameArrayStorage<T>(_ lhs: [T], _ rhs: [T]) -> Bool {
        RecordingProject.arraysShareStorage(lhs, rhs)
    }

    var project: RecordingProject {
        didSet {
            if savedRecording != nil && !isProjectDirtySinceSave {
                isProjectDirtySinceSave = true
            }
            if isSubtitleTextOnlyMutation {
                subtitleCuesRevision &+= 1
                captionSlice.subtitleCues = project.subtitleCues
                captionSlice.subtitleTextRevision &+= 1
                if !suppressAutoSave {
                    scheduleAutoSave()
                }
                return
            }

            if oldValue.ownsSourceFile != project.ownsSourceFile {
                ownsSourceFile = project.ownsSourceFile
            }

            // 1. Sync Canvas Slice (surgical field-level diffs)
            if oldValue.backgroundStyle != project.backgroundStyle {
                canvasSlice.backgroundStyle = project.backgroundStyle
                if canvasSlice.backgroundEnabled != project.backgroundStyle.enabled {
                    canvasSlice.backgroundEnabled = project.backgroundStyle.enabled
                }
                if canvasSlice.backgroundShadowEnabled != project.backgroundStyle.shadowEnabled {
                    canvasSlice.backgroundShadowEnabled = project.backgroundStyle.shadowEnabled
                }
            }
            if oldValue.aspectRatio != project.aspectRatio {
                canvasSlice.aspectRatio = project.aspectRatio
            }
            if oldValue.deviceFrame != project.deviceFrame {
                canvasSlice.deviceFrame = project.deviceFrame
            }
            if oldValue.cropRect != project.cropRect {
                canvasSlice.cropRect = project.cropRect
            }
            let videoSizeChanged = oldValue.videoSize != project.videoSize
            if videoSizeChanged {
                canvasSlice.videoSize = project.videoSize
            }
            if oldValue.motionBlur != project.motionBlur {
                canvasSlice.motionBlur = project.motionBlur
            }
            if oldValue.cameraVideoURL != project.cameraVideoURL {
                canvasSlice.cameraVideoURL = project.cameraVideoURL
            }
            if oldValue.cameraOverlay != project.cameraOverlay {
                canvasSlice.cameraOverlay = project.cameraOverlay
            }
            if oldValue.keystrokeOverlay != project.keystrokeOverlay {
                canvasSlice.keystrokeOverlay = project.keystrokeOverlay
            }

            // 2. Sync Cursor Slice
            if oldValue.showsCursor != project.showsCursor {
                cursorSlice.showsCursor = project.showsCursor
            }
            if oldValue.cursorScale != project.cursorScale {
                cursorSlice.cursorScale = project.cursorScale
            }
            if oldValue.cursorSmoothing != project.cursorSmoothing {
                cursorSlice.cursorSmoothing = project.cursorSmoothing
            }
            if oldValue.hidesIdleCursor != project.hidesIdleCursor {
                cursorSlice.hidesIdleCursor = project.hidesIdleCursor
            }
            if oldValue.cursorStyle != project.cursorStyle {
                cursorSlice.cursorStyle = project.cursorStyle
            }
            if oldValue.cursorTelemetryURL != project.cursorTelemetryURL {
                cursorSlice.cursorTelemetryURL = project.cursorTelemetryURL
            }
            if videoSizeChanged || oldValue.recordingAreaSize != project.recordingAreaSize {
                let nextTargetHeight = project.cursorTargetHeight
                if cursorSlice.cursorTargetHeight != nextTargetHeight {
                    cursorSlice.cursorTargetHeight = nextTargetHeight
                }
            }

            // 3. Sync Caption / Subtitle Slice
            let subtitlesStorageChanged = !Self.sameArrayStorage(oldValue.subtitleCues, project.subtitleCues)
            let subtitlesChanged = subtitlesStorageChanged && oldValue.subtitleCues != project.subtitleCues
            var subtitleIDsChanged = false
            if subtitlesChanged {
                captionSlice.subtitleCues = project.subtitleCues
                subtitleCuesRevision &+= 1
                subtitleTextRevision &+= 1
                subtitleIDsChanged = !Self.idsMatch(oldValue.subtitleCues, project.subtitleCues)
                if subtitleIDsChanged || Self.subtitleTimingsChanged(oldValue.subtitleCues, project.subtitleCues) {
                    subtitleTimingRevision &+= 1
                }
                if subtitleIDsChanged {
                    subtitleCueIndexByID.removeAll(keepingCapacity: true)
                }
            }
            if oldValue.subtitleStyle != project.subtitleStyle {
                captionSlice.subtitleStyle = project.subtitleStyle
            }
            if !Self.sameArrayStorage(oldValue.captions, project.captions),
               oldValue.captions != project.captions {
                captionSlice.captions = project.captions
                captionTimeline = CaptionTimeline(cues: project.captions)
                captionTimelineRevision &+= 1
            }
            if oldValue.captionStyle != project.captionStyle {
                captionSlice.captionStyle = project.captionStyle
            }

            // 4. Sync Timeline Slice
            let trimsStorageChanged = !Self.sameArrayStorage(oldValue.trimRegions, project.trimRegions)
            let trimsChanged = trimsStorageChanged && Self.trimRegionsChanged(oldValue.trimRegions, project.trimRegions)
            if trimsChanged {
                timelineSlice.trimRegions = project.trimRegions
            }

            let durationChanged = oldValue.videoDuration != project.videoDuration
            if durationChanged && playbackSlice.duration != project.videoDuration {
                playbackSlice.duration = project.videoDuration
            }

            let effectsStorageChanged = !Self.sameArrayStorage(oldValue.effectSegments, project.effectSegments)
            let effectsChanged = effectsStorageChanged && oldValue.effectSegments != project.effectSegments
            var effectSpeedsChanged = false
            var zoomsChanged = false
            if effectsChanged {
                timelineSlice.effectSegments = project.effectSegments
                effectSegmentsRevision &+= 1
                let nextZooms = project.zoomSegments
                if nextZooms != cachedZoomSegments {
                    cachedZoomSegments = nextZooms
                    zoomSegmentsRevision &+= 1
                    zoomsChanged = true
                }
                partitionedLaneEffects = PartitionedLaneEffects(segments: project.effectSegments)
            }
            if durationChanged || trimsChanged || effectsChanged {
                let nextSpeedMap = project.speedMap
                if nextSpeedMap != cachedSpeedMap {
                    cachedSpeedMap = nextSpeedMap
                    effectSpeedsChanged = true
                }
            }

            let markersStorageChanged = !Self.sameArrayStorage(oldValue.markers, project.markers)
            if markersStorageChanged && oldValue.markers != project.markers {
                timelineSlice.markers = project.markers
            }

            let speedSegmentsStorageChanged = !Self.sameArrayStorage(oldValue.speedSegments, project.speedSegments)
            let speedSegmentsChanged = speedSegmentsStorageChanged && oldValue.speedSegments != project.speedSegments
            if speedSegmentsChanged {
                timelineSlice.speedSegments = project.speedSegments
            }

            let freezeStorageChanged = !Self.sameArrayStorage(oldValue.freezeFrameSegments, project.freezeFrameSegments)
            let freezeChanged = freezeStorageChanged && oldValue.freezeFrameSegments != project.freezeFrameSegments
            if freezeChanged {
                timelineSlice.freezeFrameSegments = project.freezeFrameSegments
            }

            if (effectsChanged && !Self.idsMatch(oldValue.effectSegments, project.effectSegments))
                || (trimsChanged && !Self.idsMatch(oldValue.trimRegions, project.trimRegions))
                || (speedSegmentsChanged && !Self.idsMatch(oldValue.speedSegments, project.speedSegments))
                || (freezeChanged && !Self.idsMatch(oldValue.freezeFrameSegments, project.freezeFrameSegments))
                || subtitleIDsChanged {
                timelineStructureVersion &+= 1
            }

            handleProjectTelemetrySettingsChange(from: oldValue, to: project)

            // 5. Sync Audio Slice
            if oldValue.audioMix != project.audioMix {
                audioSlice.audioMix = project.audioMix
                scheduleAudioMixUpdate(immediate: !shouldDebounceAudioMix(for: project.audioMix))
            }

            if trimsChanged || durationChanged {
                rebuildTrimCache()
            }
            if trimsChanged {
                scheduleCursorTimelineRebuild(debounced: isInteractiveTrimEdit)
            }

            let speedChanged = speedSegmentsChanged || effectSpeedsChanged
            if durationChanged || trimsChanged || speedChanged || freezeChanged {
                rebuildTimelineMap()
                let mapper = timelineMap
                let params = mapper.playbackParameters(at: currentTime)
                syncLivePlaybackPitch(at: currentTime, mapper: mapper, precomputedParams: params)
                if isPlaying && !isHoldingFreezeFrame && !shouldResumePlaybackAfterSeek {
                    let targetRate = Float(params.rate)
                    if abs(player.rate - targetRate) > 0.01 {
                        player.rate = targetRate
                    }
                }
            }

            if zoomsChanged || oldValue.cursorSmoothing != project.cursorSmoothing {
                cachedZoomInterpolator = nil
            }
            let audioTracksChanged = !Self.sameArrayStorage(oldValue.audioTracks, project.audioTracks)
                && oldValue.audioTracks != project.audioTracks
            if audioTracksChanged {
                audioSlice.audioTracks = project.audioTracks
                let allMuted = project.isAllAudioMuted
                if audioSlice.isAllAudioMuted != allMuted {
                    audioSlice.isAllAudioMuted = allMuted
                }
            }
            let audioMixChanged = oldValue.audioMix != project.audioMix
            let sourceVideoURLChanged = oldValue.sourceVideoURL != project.sourceVideoURL
            if audioTracksChanged || trimsChanged || effectSpeedsChanged || durationChanged
                || audioMixChanged || sourceVideoURLChanged {
                invalidateStaleAudioAnalysisCaches()
            }
            let normalizeAudioChanged = oldValue.normalizeAudio != project.normalizeAudio
            if normalizeAudioChanged {
                audioSlice.normalizeAudio = project.normalizeAudio
            }
            if !isPopulatingInitialAudioTracks,
               (audioTracksChanged || normalizeAudioChanged
                || (project.normalizeAudio && (trimsChanged || effectSpeedsChanged || durationChanged || sourceVideoURLChanged))) {
                refreshAudioNormalization()
                refreshDisplayedWaveformAmplitudes()
            }
            if !suppressAutoSave {
                scheduleAutoSave()
            }
        }
    }

    private static func trimRegionsChanged(_ lhs: [TrimRegion], _ rhs: [TrimRegion]) -> Bool {
        lhs.count != rhs.count || zip(lhs, rhs).contains {
            $0.id != $1.id || $0.startTime != $1.startTime || $0.endTime != $1.endTime
        }
    }

    private static func idsMatch<T: Identifiable>(_ lhs: [T], _ rhs: [T]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices where lhs[index].id != rhs[index].id {
            return false
        }
        return true
    }

    private static func subtitleTimingsChanged(_ lhs: [SubtitleCue], _ rhs: [SubtitleCue]) -> Bool {
        guard lhs.count == rhs.count else { return true }
        for index in lhs.indices {
            if lhs[index].startTime != rhs[index].startTime || lhs[index].endTime != rhs[index].endTime {
                return true
            }
        }
        return false
    }
    var outputFormat: EditorOutputFormat
    var exportCodec: VideoCodec {
        didSet { if exportCodec != oldValue { scheduleAutoSave() } }
    }
    var videoCodec: VideoCodec {
        get { exportCodec }
        set { exportCodec = newValue }
    }
    var exportQuality: ExportQuality = .maximum {
        didSet { if exportQuality != oldValue { scheduleAutoSave() } }
    }
    var selectedInspectorTab: InspectorTab = .frameStyle

    // MARK: - Playback

    let player: AVPlayer
    /// Follows `player`. `nil` without a separately recorded camera.
    let cameraPlayer: AVPlayer?
    private(set) var isPlaying: Bool {
        get { playbackSlice.isPlaying }
        set {
            if playbackSlice.isPlaying != newValue {
                playbackSlice.isPlaying = newValue
            }
        }
    }
    private(set) var isHoldingFreezeFrame: Bool {
        get { playbackSlice.isHoldingFreezeFrame }
        set {
            if playbackSlice.isHoldingFreezeFrame != newValue {
                playbackSlice.isHoldingFreezeFrame = newValue
            }
        }
    }
    private(set) var currentTime: TimeInterval {
        get { playbackSlice.currentTime }
        set {
            if playbackSlice.currentTime != newValue {
                playbackSlice.currentTime = newValue
            }
        }
    }
    private(set) var duration: TimeInterval {
        get { playbackSlice.duration }
        set {
            if playbackSlice.duration != newValue {
                playbackSlice.duration = newValue
            }
        }
    }
    private(set) var nominalFrameRate: Double {
        get { playbackSlice.nominalFrameRate }
        set {
            if playbackSlice.nominalFrameRate != newValue {
                playbackSlice.nominalFrameRate = newValue
            }
        }
    }
    /// Source video track's display orientation transform (e.g., 90°/180°/270° rotated
    /// imported phone videos) applied in `MetalPreviewRenderer` before compositing.
    private(set) var videoPreferredTransform: CGAffineTransform
    @ObservationIgnored private let shouldResolveVideoPreferredTransform: Bool
    /// Incremented when a seek settles so Metal preview wakes on demand
    /// without observing 30Hz `currentTime` updates during playback.
    private(set) var seekRevision: Int {
        get { playbackSlice.seekRevision }
        set { playbackSlice.seekRevision = newValue }
    }

    // MARK: - Undo / Redo

    enum UndoGroupOwner: Hashable, Sendable {
        case slider
        case timelineDrag
        case canvasRegionDrag
        case deviceFrameTitle
        case deviceFrameURL
        case subtitleText(cueID: UUID, isSecondary: Bool)
        case htmlParamText(segmentID: UUID, key: String)
        case htmlParamColor(segmentID: UUID, key: String)
        case backgroundSolidColorPanel
        case editTransaction(EditTransactionSource)
    }

    enum EditTransactionSource: Hashable, Sendable {
        case gesture
        /// Stays open for as long as the colour panel does, so any other edit ends it.
        case colorPanel
        /// Open while the caption with this id is being typed in.
        case captionText(UUID)
    }

    @ObservationIgnored private var undoStack = ProjectUndoStack(capacity: 60)
    /// Observable history availability flags synced only on boolean transitions so playback
    /// controls do not re-evaluate on every edit once `canUndo` is already `true`.
    private(set) var historyCanUndo: Bool = false
    private(set) var historyCanRedo: Bool = false
    @ObservationIgnored private var undoGroupBaseline: RecordingProject?
    @ObservationIgnored private var activeUndoGroupOwner: UndoGroupOwner?
    @ObservationIgnored private var isImplicitOwnedUndoGroup = false
    @ObservationIgnored nonisolated(unsafe) private var undoCoalesceIdleTask: Task<Void, Never>?

    private func syncUndoRedoFlags() {
        let nextCanUndo = undoStack.canUndo
        if historyCanUndo != nextCanUndo {
            historyCanUndo = nextCanUndo
        }
        let nextCanRedo = undoStack.canRedo
        if historyCanRedo != nextCanRedo {
            historyCanRedo = nextCanRedo
        }
    }

    var canUndo: Bool {
        guard !isExporting else { return false }
        return historyCanUndo
    }
    var canRedo: Bool { !isExporting && historyCanRedo }

    func recordUndoSnapshot() {
        if isImplicitOwnedUndoGroup {
            commitUndoGroup()
        }
        undoStack.recordBeforeMutation(project)
        syncUndoRedoFlags()
    }

    func beginUndoGroup(owner: UndoGroupOwner? = nil) {
        if undoStack.isCoalescing {
            if isImplicitOwnedUndoGroup || activeUndoGroupOwner != owner {
                commitUndoGroup()
            } else {
                return
            }
        }
        undoCoalesceIdleTask?.cancel()
        undoCoalesceIdleTask = nil
        undoGroupBaseline = project
        activeUndoGroupOwner = owner
        isImplicitOwnedUndoGroup = false
        invalidateSnapTargetsCache()
        undoStack.beginCoalescedEdit(project)
        syncUndoRedoFlags()
    }

    func commitUndoGroup(owner: UndoGroupOwner? = nil, changed: Bool? = nil) {
        if let owner, activeUndoGroupOwner != owner {
            return
        }
        undoCoalesceIdleTask?.cancel()
        undoCoalesceIdleTask = nil
        undoGroupBaseline = nil
        activeUndoGroupOwner = nil
        isImplicitOwnedUndoGroup = false
        invalidateSnapTargetsCache()
        if let changed {
            if changed {
                _ = undoStack.commitCoalescedEdit(current: project)
            } else {
                undoStack.commitCoalescedEdit(changed: false)
            }
        } else {
            _ = undoStack.commitCoalescedEdit(current: project)
        }
        syncUndoRedoFlags()
        refreshProjectDirtySinceSave()
        flushDeferredCursorTimelineRebuildIfNeeded()
    }

    func beginOrContinueOwnedUndoGroup(
        _ owner: UndoGroupOwner,
        idleCommitAfter: Duration? = nil
    ) {
        undoCoalesceIdleTask?.cancel()
        undoCoalesceIdleTask = nil

        if undoStack.isCoalescing && activeUndoGroupOwner != owner {
            commitUndoGroup()
        }
        if !undoStack.isCoalescing {
            undoGroupBaseline = project
            activeUndoGroupOwner = owner
            isImplicitOwnedUndoGroup = true
            undoStack.beginCoalescedEdit(project)
            syncUndoRedoFlags()
        }

        if let idleCommitAfter {
            undoCoalesceIdleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: idleCommitAfter)
                guard !Task.isCancelled, let self, !self.isShutDown else { return }
                self.commitUndoGroup(owner: owner)
            }
        }
    }

    func undoableBinding<Value: Equatable>(
        _ keyPath: WritableKeyPath<RecordingProject, Value>
    ) -> Binding<Value> {
        undoableBinding(reading: self, (\EditorCoordinator.project).appending(path: keyPath), writing: keyPath)
    }

    /// Slice-backed discrete undo binding whose getter reads from a granular `@Observable` slice
    /// instead of broad `coordinator.project`.
    func undoableBinding<Slice: AnyObject, Value: Equatable>(
        reading slice: Slice,
        _ sliceKeyPath: KeyPath<Slice, Value>,
        writing projectKeyPath: WritableKeyPath<RecordingProject, Value>
    ) -> Binding<Value> {
        Binding(
            get: { slice[keyPath: sliceKeyPath] },
            set: { newValue in
                guard slice[keyPath: sliceKeyPath] != newValue else { return }
                self.recordUndoSnapshot()
                self.project[keyPath: projectKeyPath] = newValue
            }
        )
    }

    func coalescedUndoBinding<Value: Equatable>(
        _ keyPath: WritableKeyPath<RecordingProject, Value>
    ) -> Binding<Value> {
        coalescedUndoBinding(reading: self, (\EditorCoordinator.project).appending(path: keyPath), writing: keyPath)
    }

    /// Slice-backed coalesced undo binding whose getter reads from a granular `@Observable` slice
    /// instead of broad `coordinator.project`.
    func coalescedUndoBinding<Slice: AnyObject, Value: Equatable>(
        reading slice: Slice,
        _ sliceKeyPath: KeyPath<Slice, Value>,
        writing projectKeyPath: WritableKeyPath<RecordingProject, Value>
    ) -> Binding<Value> {
        Binding(
            get: { slice[keyPath: sliceKeyPath] },
            set: { newValue in
                guard slice[keyPath: sliceKeyPath] != newValue else { return }
                if !self.undoStack.isCoalescing || self.isImplicitOwnedUndoGroup {
                    self.recordUndoSnapshot()
                }
                self.project[keyPath: projectKeyPath] = newValue
            }
        )
    }

    func coalescedTextUndoBinding(
        _ keyPath: WritableKeyPath<RecordingProject, String>,
        owner: UndoGroupOwner
    ) -> Binding<String> {
        coalescedTextUndoBinding(
            reading: self,
            (\EditorCoordinator.project).appending(path: keyPath),
            writing: keyPath,
            owner: owner
        )
    }

    /// Slice-backed text undo binding whose getter reads from a granular `@Observable` slice
    /// instead of broad `coordinator.project`.
    func coalescedTextUndoBinding<Slice: AnyObject>(
        reading slice: Slice,
        _ sliceKeyPath: KeyPath<Slice, String>,
        writing projectKeyPath: WritableKeyPath<RecordingProject, String>,
        owner: UndoGroupOwner
    ) -> Binding<String> {
        Binding(
            get: { slice[keyPath: sliceKeyPath] },
            set: { newValue in
                guard slice[keyPath: sliceKeyPath] != newValue else { return }
                self.beginOrContinueOwnedUndoGroup(owner)
                self.project[keyPath: projectKeyPath] = newValue
            }
        )
    }

    func updateBackgroundSolidColorFromPanel(_ newColor: CodableColor) {
        guard project.backgroundStyle.solidColor != newColor else { return }
        beginOrContinueOwnedUndoGroup(.backgroundSolidColorPanel, idleCommitAfter: .milliseconds(600))
        project.backgroundStyle.solidColor = newColor
    }

    func handleUndoableSliderEditingChanged(_ editing: Bool) {
        if editing {
            beginUndoGroup(owner: .slider)
        } else {
            let didChange = undoGroupBaseline.map { !RecordingProject.isIdentical($0, project) } ?? false
            commitUndoGroup(owner: .slider, changed: didChange)
        }
    }

    func handleAudioSliderEditingChanged(_ editing: Bool) {
        isEditingAudioMixSlider = editing
        handleUndoableSliderEditingChanged(editing)
        if !editing {
            if audioMixDebouncePending || lastAppliedAudioMix != project.audioMix {
                scheduleAudioMixUpdate(immediate: true)
            }
        }
    }

    // MARK: - Unified Inspector Controls (Legacy .capso Reconciliation)

    /// Single canonical aspect ratio reconciling `project.aspectRatio` (`CanvasAspectRatio`)
    /// with legacy `project.backgroundStyle.aspectRatio` (`VideoAspectRatio`).
    var unifiedAspectRatio: CanvasAspectRatio {
        if canvasSlice.aspectRatio != .auto {
            return canvasSlice.aspectRatio
        }
        switch canvasSlice.backgroundStyle.aspectRatio {
        case .auto: return .auto
        case .widescreen16x9: return .ratio16x9
        case .vertical9x16: return .ratio9x16
        case .square1x1: return .ratio1x1
        case .portrait4x5: return .custom(width: 4, height: 5)
        case .classic4x3: return .ratio4x3
        }
    }

    func setUnifiedAspectRatio(_ ratio: CanvasAspectRatio) {
        guard unifiedAspectRatio != ratio || project.backgroundStyle.aspectRatio != .auto else { return }
        mutateProject { project in
            project.aspectRatio = ratio
            project.backgroundStyle.aspectRatio = .auto
        }
    }

    /// Single canonical cursor size multiplier reconciling `project.cursorScale` and legacy `project.cursorStyle.scale`.
    var unifiedCursorScale: Double {
        let combined = cursorSlice.clampedCursorScale * cursorSlice.cursorStyle.scale
        return min(
            max(RecordingProject.cursorScaleRange.lowerBound, combined),
            RecordingProject.cursorScaleRange.upperBound
        )
    }

    func setUnifiedCursorScale(_ scale: Double) {
        let clamped = min(
            max(RecordingProject.cursorScaleRange.lowerBound, scale),
            RecordingProject.cursorScaleRange.upperBound
        )
        guard project.cursorScale != clamped || project.cursorStyle.scale != 1.0 else { return }
        if !undoStack.isCoalescing || isImplicitOwnedUndoGroup {
            recordUndoSnapshot()
        }
        var updated = project
        updated.cursorScale = clamped
        updated.cursorStyle.scale = 1.0
        project = updated
    }

    /// Effective volume (`0...2.0`) for a role-bound audio channel, incorporating any legacy
    /// per-track volume override from an older `.capso` project.
    func effectiveAudioChannelVolume(role: AudioTrackRole, trackID: Int?) -> Double {
        let baseVolume = role == .system ? audioSlice.audioMix.systemVolume : audioSlice.audioMix.microphoneVolume
        let legacyTrackMultiplier = trackID.flatMap { id in
            audioSlice.audioTracks.first { $0.id == id }?.volume
        } ?? 1.0
        return min(2.0, max(0.0, baseVolume * legacyTrackMultiplier))
    }

    /// Effective mute state for a role-bound audio channel, incorporating any legacy per-track mute.
    func effectiveAudioChannelMuted(role: AudioTrackRole, trackID: Int?) -> Bool {
        let roleMuted = role == .system ? audioSlice.audioMix.systemMuted : audioSlice.audioMix.microphoneMuted
        let legacyTrackMuted = trackID.flatMap { id in
            audioSlice.audioTracks.first { $0.id == id }?.isMuted
        } ?? false
        return roleMuted || legacyTrackMuted
    }

    func setUnifiedAudioChannelVolume(role: AudioTrackRole, trackID: Int?, volume: Double) {
        let clamped = min(2.0, max(0.0, volume))
        let needsLegacyReset = trackID.flatMap { id in
            project.audioTracks.first { $0.id == id }.map { $0.volume != 1.0 }
        } ?? false
        let currentRoleVolume = role == .system ? project.audioMix.systemVolume : project.audioMix.microphoneVolume
        guard currentRoleVolume != clamped || needsLegacyReset else { return }
        if !undoStack.isCoalescing || isImplicitOwnedUndoGroup {
            recordUndoSnapshot()
        }
        var updated = project
        switch role {
        case .system: updated.audioMix.systemVolume = clamped
        case .microphone: updated.audioMix.microphoneVolume = clamped
        }
        if let trackID, let idx = updated.audioTracks.firstIndex(where: { $0.id == trackID }),
           updated.audioTracks[idx].volume != 1.0 {
            updated.audioTracks[idx].volume = 1.0
        }
        project = updated
    }

    func toggleUnifiedAudioChannelMute(role: AudioTrackRole, trackID: Int?) {
        let nextMuted = !effectiveAudioChannelMuted(role: role, trackID: trackID)
        mutateProject { project in
            switch role {
            case .system: project.audioMix.systemMuted = nextMuted
            case .microphone: project.audioMix.microphoneMuted = nextMuted
            }
            if let trackID, let idx = project.audioTracks.firstIndex(where: { $0.id == trackID }),
               project.audioTracks[idx].isMuted {
                project.audioTracks[idx].isMuted = false
            }
        }
    }

    /// Single canonical loudness normalization toggle reconciling `audioMix.normalizeLoudness`
    /// with legacy `project.normalizeAudio`.
    var unifiedNormalizeLoudness: Bool {
        audioSlice.audioMix.normalizeLoudness || audioSlice.normalizeAudio
    }

    func setUnifiedNormalizeLoudness(_ enabled: Bool) {
        guard project.audioMix.normalizeLoudness != enabled || project.normalizeAudio else { return }
        mutateProject { project in
            project.audioMix.normalizeLoudness = enabled
            project.normalizeAudio = false
        }
    }

    func undo() {
        performUndoRedo(isUndo: true)
    }

    func redo() {
        performUndoRedo(isUndo: false)
    }

    private func performUndoRedo(isUndo: Bool) {
        guard !isExporting else { return }
        if isUndo, undoStack.isCoalescing {
            commitUndoGroup()
        }
        undoCoalesceIdleTask?.cancel()
        undoCoalesceIdleTask = nil
        undoGroupBaseline = nil
        activeUndoGroupOwner = nil
        isImplicitOwnedUndoGroup = false
        let currentAudioTracks = project.audioTracks
        let reconcile: (inout RecordingProject) -> Void = { restored in
            if restored.audioTracks.isEmpty { restored.audioTracks = currentAudioTracks }
        }
        let restored = isUndo
            ? undoStack.undo(current: project, reconciling: reconcile)
            : undoStack.redo(current: project, reconciling: reconcile)
        guard let restored else {
            syncUndoRedoFlags()
            return
        }
        syncUndoRedoFlags()
        invalidateSnapTargetsCache()
        project = restored
        refreshProjectDirtySinceSave()
        reconcileSelectionsAfterProjectRestore()
        if skipTrimRegions(from: currentTime) != currentTime { seek(to: currentTime) }
    }

    private func reconcileSelectionsAfterProjectRestore() {
        if let id = selectedCutRegionID, !project.trimRegions.contains(where: { $0.id == id }) {
            selectedCutRegionID = nil
        }
        if let id = selectedEffectSegmentID, !project.effectSegments.contains(where: { $0.id == id }) {
            selectedEffectSegmentID = nil
        }
        if let id = selectedSpeedSegmentID, !project.speedSegments.contains(where: { $0.id == id }) {
            selectedSpeedSegmentID = nil
        }
        if let id = selectedFreezeSegmentID, !project.freezeFrameSegments.contains(where: { $0.id == id }) {
            selectedFreezeSegmentID = nil
        }
        if let id = selectedSubtitleCueID, !project.subtitleCues.contains(where: { $0.id == id }) {
            selectedSubtitleCueID = nil
        }
        seekRevision &+= 1
    }

    // MARK: - Timeline Media (Thumbnails & Waveform) & Snapping

    private(set) var timelineThumbnails: [TimelineThumbnailItem] {
        get { timelineSlice.timelineThumbnails }
        set { timelineSlice.timelineThumbnails = newValue }
    }
    private(set) var audioWaveformPeaks: [Float] {
        get { audioSlice.audioWaveformPeaks }
        set { audioSlice.audioWaveformPeaks = newValue }
    }
    private(set) var audioTrackCount: Int {
        get { audioSlice.audioTrackCount }
        set { audioSlice.audioTrackCount = newValue }
    }
    var showsAudioWaveform: Bool {
        get { audioSlice.showsAudioWaveform }
        set { audioSlice.showsAudioWaveform = newValue }
    }
    var activeSnapGuideTime: TimeInterval? {
        get { timelineSlice.activeSnapGuideTime }
        set { timelineSlice.activeSnapGuideTime = newValue }
    }
    @ObservationIgnored private var cachedSnapTargets: (excludingID: UUID?, playheadTime: TimeInterval, targets: [TimeInterval])?

    private func invalidateSnapTargetsCache() {
        cachedSnapTargets = nil
    }

    private func sortedSnapTargets(excludingID: UUID?) -> [TimeInterval] {
        if activeUndoGroupOwner == .timelineDrag,
           let cached = cachedSnapTargets,
           cached.excludingID == excludingID,
           abs(cached.playheadTime - currentTime) <= 1e-6 {
            return cached.targets
        }
        let targets = TimelineSnapEngine.collectSortedTargets(
            project: project,
            playheadTime: currentTime,
            excludingID: excludingID
        )
        if activeUndoGroupOwner == .timelineDrag {
            cachedSnapTargets = (excludingID: excludingID, playheadTime: currentTime, targets: targets)
        }
        return targets
    }

    func snapTime(
        _ candidate: TimeInterval,
        trackWidth: Double,
        excludingID: UUID? = nil
    ) -> TimeInterval {
        let targets = sortedSnapTargets(excludingID: excludingID)
        let result = TimelineSnapEngine.snap(
            time: candidate,
            sortedTargets: targets,
            duration: duration,
            trackWidth: trackWidth
        )
        if activeSnapGuideTime != result.snappedTo {
            activeSnapGuideTime = result.snappedTo
        }
        return max(0, min(duration, result.time))
    }

    func snapMovingSegmentStart(
        _ proposedStart: TimeInterval,
        segmentDuration: TimeInterval,
        trackWidth: Double,
        excludingID: UUID? = nil
    ) -> TimeInterval {
        let targets = sortedSnapTargets(excludingID: excludingID)
        let result = TimelineSnapEngine.snapMovingSegment(
            proposedStart: proposedStart,
            segmentDuration: segmentDuration,
            sortedTargets: targets,
            timelineDuration: duration,
            trackWidth: trackWidth
        )
        if activeSnapGuideTime != result.snappedTo {
            activeSnapGuideTime = result.snappedTo
        }
        return result.time
    }

    func clearSnapGuide() {
        invalidateSnapTargetsCache()
        if activeSnapGuideTime != nil {
            activeSnapGuideTime = nil
        }
    }

    /// Monotonic structural version incremented only when timeline segment/cut/subtitle
    /// identity lists change, avoiding per-body `.map(\.id)` array allocations in SwiftUI.
    private(set) var timelineStructureVersion: UInt64 {
        get { timelineSlice.timelineStructureVersion }
        set { timelineSlice.timelineStructureVersion = newValue }
    }

    /// Cached immutable `TimelineMap` snapshot rebuilt only when `videoDuration`,
    /// `trimRegions`, `speedSegments`, or `freezeFrameSegments` change.
    private(set) var timelineMap: TimelineMap
    private(set) var timelineMapBuildCount: Int = 0

    private func rebuildTimelineMap() {
        timelineMap = TimelineMap(project: project)
        timelineMapBuildCount += 1
        if timelineSlice.effectiveOutputDuration != timelineMap.outputDuration {
            timelineSlice.effectiveOutputDuration = timelineMap.outputDuration
        }
    }

    var effectiveOutputDuration: TimeInterval {
        timelineSlice.effectiveOutputDuration
    }

    // MARK: - Export State & Completion Banner

    var isExporting: Bool = false
    var exportProgress: Double = 0
    var exportStatusMessage: String?
    var lastExportBanner: ExportCompletionBanner?
    private(set) var sourceFPS: Double = 30.0
    private(set) var hasAudio: Bool {
        get { audioSlice.hasAudio }
        set { audioSlice.hasAudio = newValue }
    }
    @ObservationIgnored private var exportTask: Task<URL, Error>?
    @ObservationIgnored private var activeExportSessionToken: UUID?

    // MARK: - Persistence state

    enum ProjectPersistenceTarget: Equatable {
        /// `project.json` next to a recording.
        case historyManifest(URL)
        /// A `.capso` package chosen by the user.
        case projectBundle(URL)

        var url: URL {
            switch self {
            case .historyManifest(let url), .projectBundle(let url): url
            }
        }
    }

    /// Where edits are saved automatically. `nil` when there is nowhere to keep them.
    private(set) var persistenceTarget: ProjectPersistenceTarget?
    private(set) var projectSaveStatusText: String?
    /// Called after the project was saved as another package.
    @ObservationIgnored var onProjectBundleChange: (() -> Void)?

    @ObservationIgnored private var hasUnsavedChanges = false
    @ObservationIgnored private var suppressAutoSave = false
    @ObservationIgnored private var autoSaveTask: Task<Void, Never>?
    @ObservationIgnored private var autoSaveGeneration: UInt64 = 0
    @ObservationIgnored private let projectSaveGenerationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    @ObservationIgnored private let projectSaveIOQueue = DispatchQueue(
        label: "com.capso.editor.project-save-io",
        qos: .utility
    )
    @ObservationIgnored private var saveStatusTask: Task<Void, Never>?
    /// Original media URLs passed to `init`, preserved as fallback if a saved bundle is
    /// later deleted externally while the editor is still open.
    @ObservationIgnored private let originalMedia: (videoURL: URL, cursorURL: URL?, cameraURL: URL?)
    /// The current package's own media, plus any bundled custom sticker image paths keyed by segment ID.
    @ObservationIgnored private var bundleMedia: (videoURL: URL, cursorURL: URL?, cameraURL: URL?)?
    @ObservationIgnored private var bundledStickerPaths: [UUID: String] = [:]

    var projectBundleURL: URL? {
        guard case .projectBundle(let url) = persistenceTarget else { return nil }
        return url
    }

    private struct ExportedFile: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: time_t
        let nanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, FileManager.default.isReadableFile(atPath: url.path) else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    @ObservationIgnored var publishRecording: @Sendable (ExportStagingFile) throws -> Void = { try $0.commit() }
    private var savedRecording: (project: RecordingProject, url: URL, file: ExportedFile)?
    /// Cached dirty flag relative to `savedRecording?.project` so 60–120Hz timeline/slider
    /// drags avoid deep `RecordingProject == RecordingProject` comparisons on every tick.
    private var isProjectDirtySinceSave: Bool = true

    private func refreshProjectDirtySinceSave() {
        guard let savedRecording else {
            if !isProjectDirtySinceSave { isProjectDirtySinceSave = true }
            return
        }
        let dirty = !RecordingProject.isIdentical(savedRecording.project, project)
        if isProjectDirtySinceSave != dirty {
            isProjectDirtySinceSave = dirty
        }
    }

    var hasUnsavedRecording: Bool {
        ownsSourceFile && (savedRecording == nil || isProjectDirtySinceSave)
    }

    var needsRecordingSave: Bool {
        guard ownsSourceFile else { return false }
        guard let savedRecording else { return true }
        if isProjectDirtySinceSave {
            if !RecordingProject.isIdentical(savedRecording.project, project) {
                return true
            }
            isProjectDirtySinceSave = false
        }
        // A second editor can replace a readable file at the same destination.
        return ExportedFile(savedRecording.url) != savedRecording.file
    }

    func dismissExportBanner() {
        lastExportBanner = nil
    }

    func revealLastExportInFinder() {
        guard let url = lastExportBanner?.url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Services, Translation Bridge & HTML Rasterizer

    let translationBridge = AppleTranslationSessionBridge()
    @ObservationIgnored let services: EditorServiceContainer
    var htmlFrameRasterizer: (any HTMLFrameRasterizing)?

    // MARK: - Window lifecycle & Shutdown

    private nonisolated static let activeSessionCounter = OSAllocatedUnfairLock(initialState: 0)

    /// Exposes the count of currently live (non-shut-down) editor sessions for tests.
    static var activeEditorSessionCount: Int {
        activeSessionCounter.withLock { $0 }
    }

    private(set) var isShutDown: Bool = false
    @ObservationIgnored nonisolated(unsafe) private var didDecrementSessionCounter = false

    /// Called when the editor should close itself (e.g. when the user closes the window).
    /// Set by the owner (RecordingCoordinator) to tear down the window.
    var onClose: (() -> Void)?
    /// Brings the editor back to the front. AppKit may hand focus to another window,
    /// such as History, when a save panel closes.
    @ObservationIgnored var onRestoreFocus: (() -> Void)?

    /// Idempotent session teardown invoked on confirmed window close (`windowWillClose`).
    /// Immediately stops playback, cancels pending seeks and all background/UI tasks,
    /// removes observers, invalidates generations, and shrinks shared render caches when
    /// the last live editor session closes.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        autoSaveGeneration &+= 1
        let shutdownGen = autoSaveGeneration
        projectSaveGenerationLock.withLock { latest in
            latest = max(latest, shutdownGen)
        }

        // Stop playback and pending seeks immediately.
        pause()
        seekCoalescer?.cancelPending()
        playerItem.cancelPendingSeeks()

        // Invalidate all async generations so any late completion is discarded.
        invalidateExportCallbackSession()
        playbackGeneration &+= 1
        audioMixGeneration &+= 1
        telemetryLoadGeneration &+= 1
        cursorTimelineGeneration &+= 1
        cursorOverlayGeneration &+= 1
        transcriptionGeneration &+= 1
        translationGeneration &+= 1
        acousticAnalysisGeneration &+= 1

        // Remove AVFoundation / NotificationCenter observers immediately.
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let endObserverToken {
            NotificationCenter.default.removeObserver(endObserverToken)
            self.endObserverToken = nil
        }

        // Cancel and release all background and UI-triggered tasks.
        telemetryLoadTask?.cancel()
        telemetryLoadTask = nil
        cursorTimelineDebounceTask?.cancel()
        cursorTimelineDebounceTask = nil
        cursorTimelineTask?.cancel()
        cursorTimelineTask = nil
        cursorOverlayProviderTask?.cancel()
        cursorOverlayProviderTask = nil
        mediaLoadTask?.cancel()
        mediaLoadTask = nil
        audioMixTask?.cancel()
        audioMixTask = nil
        freezeHoldTask?.cancel()
        freezeHoldTask = nil
        candidatePreviewTask?.cancel()
        candidatePreviewTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        cancelActiveTranscription?()
        cancelActiveTranscription = nil
        translationTask?.cancel()
        translationTask = nil
        cancelActiveTranslation?()
        cancelActiveTranslation = nil
        acousticAnalysisTask?.cancel()
        acousticAnalysisTask = nil
        cancelActiveAcousticAnalysis?()
        cancelActiveAcousticAnalysis = nil
        undoCoalesceIdleTask?.cancel()
        undoCoalesceIdleTask = nil
        sourcePropertiesTask?.cancel()
        sourcePropertiesTask = nil
        unifiedAudioTask?.cancel()
        unifiedAudioTask = nil
        waveformFallbackTask?.cancel()
        waveformFallbackTask = nil
        inFlightUnifiedNormKey = nil
        inFlightUnifiedSilenceKey = nil
        normalizationTask?.cancel()
        normalizationTask = nil
        inFlightNormalizationKey = nil
        cachedNormalizationEntry = nil
        cachedSilenceEntry = nil
        captionGenerationTask?.cancel()
        captionGenerationTask = nil
        autoSaveTask?.cancel()
        autoSaveTask = nil
        saveStatusTask?.cancel()
        saveStatusTask = nil
        flushPendingProjectSave()
        cameraPlayer?.replaceCurrentItem(with: nil)

        isTranscribing = false
        isTranslatingSubtitles = false
        isAnalyzingAcoustics = false
        hasPendingDeferredCursorRebuild = false
        audioMixDebouncePending = false
        activeUndoGroupOwner = nil
        isImplicitOwnedUndoGroup = false
        undoGroupBaseline = nil

        translationBridge.cancelPending()
        ColorPanelBridge.shared.detachIfCurrent(self)

        if let store = services.audioAnalysisStore {
            Task { await store.clear() }
        }
        if let rasterizer = htmlFrameRasterizer as? HTMLMotionRasterizer {
            Task { await rasterizer.shutdown() }
        }

        releaseSessionSlotIfNeeded()
    }

    nonisolated private func releaseSessionSlotIfNeeded() {
        guard !didDecrementSessionCounter else { return }
        didDecrementSessionCounter = true
        let remaining = Self.activeSessionCounter.withLock { count -> Int in
            count = max(0, count - 1)
            return count
        }
        if remaining == 0 {
            EditorRenderCacheManager.shared.trimAllCaches()
            DefaultEditorServices.clearMediaAnalyzerCache()
        }
    }

    func closeEditor() {
        shutdown()
        onClose?()
    }

    // MARK: - Private

    @ObservationIgnored nonisolated(unsafe) private var timeObserver: Any?
    @ObservationIgnored nonisolated(unsafe) private var endObserverToken: NSObjectProtocol?
    @ObservationIgnored private var seekCoalescer: SeekCoalescer?
    @ObservationIgnored private var playbackGeneration: UInt64 = 0
    @ObservationIgnored private var lastObservedPlaybackTime: TimeInterval = 0
    @ObservationIgnored private var shouldResumePlaybackAfterSeek: Bool = false
    @ObservationIgnored nonisolated(unsafe) private var freezeHoldTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var mediaLoadTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var audioMixTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var candidatePreviewTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var transcriptionTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var cancelActiveTranscription: (@Sendable () -> Void)?
    @ObservationIgnored nonisolated(unsafe) private var translationTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var cancelActiveTranslation: (@Sendable () -> Void)?
    @ObservationIgnored nonisolated(unsafe) private var acousticAnalysisTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var cancelActiveAcousticAnalysis: (@Sendable () -> Void)?
    @ObservationIgnored private var audioMixGeneration: UInt64 = 0
    @ObservationIgnored private var isEditingAudioMixSlider: Bool = false
    @ObservationIgnored private var audioMixDebouncePending: Bool = false
    @ObservationIgnored private(set) var lastAppliedAudioMix: AudioMixSettings?
    @ObservationIgnored var audioMixDebounceNanoseconds: UInt64 = 100_000_000
    @ObservationIgnored private var transcriptionGeneration: UInt64 = 0
    @ObservationIgnored private var translationGeneration: UInt64 = 0
    @ObservationIgnored private var acousticAnalysisGeneration: UInt64 = 0
    @ObservationIgnored private var subtitleCuesRevision: UInt64 = 0
    /// Incremented only when subtitle cue identities, ordering, or time bounds change.
    private(set) var subtitleTimingRevision: UInt64 {
        get { captionSlice.subtitleTimingRevision }
        set { captionSlice.subtitleTimingRevision = newValue }
    }
    /// Incremented on every subtitle text or timing mutation.
    private(set) var subtitleTextRevision: UInt64 {
        get { captionSlice.subtitleTextRevision }
        set { captionSlice.subtitleTextRevision = newValue }
    }
    @ObservationIgnored private var isSubtitleTextOnlyMutation = false
    @ObservationIgnored private var subtitleCueIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var appliedLiveAudioTimePitchAlgorithm: AVAudioTimePitchAlgorithm?
    @ObservationIgnored private var triggeredFreezeIDs: Set<UUID> = []
    let playerItem: AVPlayerItem
    private var sourceAudioTracks: [AVAssetTrack] = []
    @ObservationIgnored private var isCameraSeeking = false

    @ObservationIgnored private var mergedTrimRanges: [(start: TimeInterval, end: TimeInterval)] = []
    private(set) var mergedTrimRangesSnapshot: [(start: TimeInterval, end: TimeInterval)] {
        get { timelineSlice.mergedTrimRangesSnapshot }
        set { timelineSlice.mergedTrimRangesSnapshot = newValue }
    }
    @ObservationIgnored private var isInteractiveTrimEdit = false
    @ObservationIgnored private var hasPendingDeferredCursorRebuild = false
    @ObservationIgnored nonisolated(unsafe) private var cursorTimelineDebounceTask: Task<Void, Never>?
    @ObservationIgnored var cursorTimelineDragDebounceNanoseconds: UInt64 = 120_000_000
    private(set) var rebuildTrimCacheCount: Int = 0
    private(set) var effectiveStartTime: TimeInterval {
        get { timelineSlice.effectiveStartTime }
        set { timelineSlice.effectiveStartTime = newValue }
    }
    private(set) var effectiveEndTime: TimeInterval {
        get { timelineSlice.effectiveEndTime }
        set { timelineSlice.effectiveEndTime = newValue }
    }
    private(set) var timelineCuts: [TrimRegion] {
        get { timelineSlice.timelineCuts }
        set { timelineSlice.timelineCuts = newValue }
    }

    // MARK: - Init

    init(
        project: RecordingProject,
        outputFormat: EditorOutputFormat,
        exportCodec: VideoCodec? = nil,
        initialQuality: ExportQuality = .maximum,
        initialCodec: VideoCodec? = nil,
        persistenceTarget: ProjectPersistenceTarget? = nil,
        videoPreferredTransform: CGAffineTransform? = nil,
        telemetryLoader: TelemetryLoader? = nil,
        autoZoomDetector: @escaping AutoZoomDetectorHandler = {
            AutoZoomDetector.detect(sortedTelemetry: $0, duration: $1)
        },
        services: EditorServiceContainer? = nil
    ) {
        let initialTimelineMap = TimelineMap(project: project)
        self.project = project
        self.ownsSourceFile = project.ownsSourceFile
        self.canvasSlice = EditorCanvasSlice(project: project)
        self.timelineSlice = EditorTimelineSlice(project: project, timelineMap: initialTimelineMap)
        self.audioSlice = EditorAudioSlice(project: project)
        self.captionSlice = EditorCaptionSlice(project: project)
        self.playbackSlice = EditorPlaybackSlice(duration: project.videoDuration)
        self.cursorSlice = EditorCursorSlice(project: project)
        self.timelineMap = initialTimelineMap
        self.timelineMapBuildCount = 1
        self.outputFormat = outputFormat
        self.exportCodec = exportCodec ?? initialCodec ?? AppSettings().recordingVideoCodec
        self.exportQuality = initialQuality
        self.persistenceTarget = persistenceTarget
        self.originalMedia = (project.sourceVideoURL, project.cursorTelemetryURL, project.cameraVideoURL)
        if case .projectBundle = persistenceTarget {
            self.bundleMedia = (project.sourceVideoURL, project.cursorTelemetryURL, project.cameraVideoURL)
            self.bundledStickerPaths = Self.extractStickerPaths(from: project)
        }
        self.videoPreferredTransform = videoPreferredTransform ?? .identity
        self.shouldResolveVideoPreferredTransform = (videoPreferredTransform == nil)
        let usesDefaultTelemetryLoader = (telemetryLoader == nil)
        self.telemetryLoader = telemetryLoader ?? { try CursorTelemetry.load(from: $0) }
        self.autoZoomDetector = autoZoomDetector
        let resolvedServices = services ?? EditorServiceContainer.live(translationBridge: translationBridge)
        self.services = resolvedServices
        self.htmlFrameRasterizer = resolvedServices.htmlFrameRasterizer

        let asset = AVURLAsset(url: project.sourceVideoURL)
        self.playerItem = AVPlayerItem(asset: asset)
        playerItem.audioTimePitchAlgorithm = .spectral
        self.player = AVPlayer(playerItem: playerItem)
        self.cameraPlayer = project.cameraVideoURL.map { url in
            let player = AVPlayer(url: url)
            player.isMuted = true
            return player
        }

        var preloadedTelemetry: CursorTelemetryData?
        if let url = project.cursorTelemetryURL, let data = try? CursorTelemetry.load(from: url) {
            self.keystrokeTimeline = KeystrokeTimeline(events: data.keystrokes ?? [])
            self.keystrokeTimelineRevision = 1
            if usesDefaultTelemetryLoader {
                preloadedTelemetry = data
            }
        }

        EditorRenderCacheManager.shared.installIfNeeded()
        Self.activeSessionCounter.withLock { $0 += 1 }

        self.seekCoalescer = SeekCoalescer(
            performSeek: { [weak player = self.player] cmTime, tolerance, completion in
                guard let player else {
                    completion(false)
                    return
                }
                player.seek(
                    to: cmTime,
                    toleranceBefore: tolerance,
                    toleranceAfter: tolerance,
                    completionHandler: completion
                )
            },
            onSeekSettled: { [weak self] request, _ in
                guard let self, !self.isShutDown else { return }
                self.seekRevision &+= 1
                guard self.shouldResumePlaybackAfterSeek,
                      self.isPlaying,
                      self.seekCoalescer?.pendingRequest == nil else {
                    return
                }
                self.shouldResumePlaybackAfterSeek = false
                let targetTime = request.time
                self.currentTime = targetTime
                self.lastObservedPlaybackTime = targetTime
                let mapper = self.timelineMap
                let params = mapper.playbackParameters(at: targetTime)
                self.syncLivePlaybackPitch(at: targetTime, mapper: mapper, precomputedParams: params)
                if targetTime >= self.effectiveEndTime - 0.03 {
                    if self.triggerTerminalFreezeIfNeeded(mapper: mapper) {
                        return
                    }
                    self.pause()
                    self.currentTime = self.effectiveEndTime
                    return
                }
                if let targetFreeze = mapper.freezeSegment(
                    at: targetTime,
                    excluding: self.triggeredFreezeIDs
                ) {
                    self.currentTime = targetFreeze.sourceTime
                    self.lastObservedPlaybackTime = targetFreeze.sourceTime
                    self.triggerFreezeHold(for: targetFreeze)
                } else {
                    let rate = Float(params.rate)
                    self.player.playImmediately(atRate: rate)
                }
            }
        )

        rebuildTrimCache()
        syncLivePlaybackPitch(at: currentTime, mapper: timelineMap)
        setupTimeObserver()
        setupEndObserver()
        startInitialTelemetryPipeline(preloadedTelemetry: preloadedTelemetry)
        startTimelineMediaLoad()
        if project.audioMix != .default {
            scheduleAudioMixUpdate(immediate: true)
        }
        sourcePropertiesTask = Task { [weak self] in await self?.loadSourceProperties(of: asset) }
    }

    private func loadSourceProperties(of asset: AVURLAsset) async {
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let rate = try? await track.load(.nominalFrameRate), rate > 0 {
            sourceFPS = Double(rate)
        }
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard !Task.isCancelled else { return }
            hasAudio = !tracks.isEmpty
            var mixes: [AudioTrackMix] = []
            for (index, track) in tracks.enumerated() {
                let title = await Self.title(of: track)
                mixes.append(AudioTrackMix(
                    id: index,
                    label: title ?? Self.fallbackAudioLabel(index: index, count: tracks.count)
                ))
            }
            guard !Task.isCancelled else { return }
            sourceAudioTracks = tracks
            audioTrackCount = tracks.count
            if project.audioTracks.isEmpty {
                suppressAutoSave = true
                isPopulatingInitialAudioTracks = true
                project.audioTracks = mixes
                isPopulatingInitialAudioTracks = false
                suppressAutoSave = false
                rebaseUndoHistory(includeSavedRecording: true) { target in
                    if target.audioTracks.isEmpty {
                        target.audioTracks = mixes
                    }
                }
            }
            if hasAudio {
                startUnifiedAudioAnalysis()
            } else {
                refreshAudioNormalization()
            }
        } catch {
            guard !Task.isCancelled, !isShutDown else { return }
            NSLog("[Capso] Failed to load audio tracks: %@", String(describing: error))
            let sourceURL = project.sourceVideoURL
            let sourceVersion = SourceFileVersionKey(url: sourceURL)
            startWaveformFallbackLoadIfNeeded(url: sourceURL, sourceFileVersion: sourceVersion)
            if project.normalizeAudio, normalizationTask == nil, unifiedAudioTask == nil {
                isAnalyzingNormalization = false
            }
        }
    }

    private static func title(of track: AVAssetTrack) async -> String? {
        guard let metadata = try? await track.load(.commonMetadata),
              let item = AVMetadataItem.metadataItems(
                  from: metadata, filteredByIdentifier: .commonIdentifierTitle
              ).first,
              let title = try? await item.load(.stringValue), !title.isEmpty else { return nil }
        return title
    }

    static func fallbackAudioLabel(index: Int, count: Int) -> String {
        switch count {
        case 1: "Audio"
        case 2: index == 0 ? "System Audio" : "Microphone"
        default: "Audio Track \(index + 1)"
        }
    }

    deinit {
        telemetryLoadTask?.cancel()
        cursorTimelineDebounceTask?.cancel()
        cursorTimelineTask?.cancel()
        cursorOverlayProviderTask?.cancel()
        mediaLoadTask?.cancel()
        audioMixTask?.cancel()
        freezeHoldTask?.cancel()
        candidatePreviewTask?.cancel()
        transcriptionTask?.cancel()
        cancelActiveTranscription?()
        translationTask?.cancel()
        cancelActiveTranslation?()
        acousticAnalysisTask?.cancel()
        cancelActiveAcousticAnalysis?()
        undoCoalesceIdleTask?.cancel()
        sourcePropertiesTask?.cancel()
        unifiedAudioTask?.cancel()
        waveformFallbackTask?.cancel()
        normalizationTask?.cancel()
        captionGenerationTask?.cancel()
        autoSaveTask?.cancel()
        saveStatusTask?.cancel()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserverToken {
            NotificationCenter.default.removeObserver(endObserverToken)
        }
        cameraPlayer?.replaceCurrentItem(with: nil)
        releaseSessionSlotIfNeeded()
    }

    private func startTimelineMediaLoad() {
        mediaLoadTask?.cancel()
        let url = project.sourceVideoURL
        let videoDuration = duration
        let loader = services.mediaLoader
        let resolveTransform = shouldResolveVideoPreferredTransform

        mediaLoadTask = Task { [weak self] in
            let asset = AVURLAsset(url: url)
            let videoTrack = try? await asset.loadTracks(withMediaType: .video).first
            let fps: Double
            if let videoTrack,
               let nominal = try? await videoTrack.load(.nominalFrameRate),
               nominal > 1 {
                fps = Double(nominal)
            } else {
                fps = 30.0
            }

            if resolveTransform, let videoTrack {
                let loadedTransform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
                let loadedNaturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
                if !Task.isCancelled, let self {
                    self.nominalFrameRate = fps
                    self.videoPreferredTransform = loadedTransform
                    let orientedSize = MetalPreviewRenderer.orientedVideoSize(
                        naturalSize: loadedNaturalSize,
                        preferredTransform: loadedTransform
                    )
                    if orientedSize.width > 0, orientedSize.height > 0,
                       self.project.videoSize == loadedNaturalSize,
                       self.project.videoSize != orientedSize {
                        let applyOrientation: (inout RecordingProject) -> Void = { target in
                            if target.videoSize == loadedNaturalSize {
                                target.videoSize = orientedSize
                            }
                            if target.recordingAreaSize == loadedNaturalSize {
                                target.recordingAreaSize = orientedSize
                            }
                        }
                        self.suppressAutoSave = true
                        applyOrientation(&self.project)
                        self.suppressAutoSave = false
                        self.rebaseUndoHistory(includeSavedRecording: true, applyOrientation)
                    }
                }
            }

            let media = await loader(url, videoDuration)
            guard !Task.isCancelled, let self, !self.isShutDown else { return }
            self.nominalFrameRate = fps
            self.timelineThumbnails = media.thumbnails
            if !media.waveformPeaks.isEmpty {
                self.audioWaveformPeaks = media.waveformPeaks
            }
            if media.audioTrackCount > 0 {
                self.audioTrackCount = media.audioTrackCount
            }
        }
    }

    private func syncLivePlaybackPitch(
        at sourceTime: TimeInterval,
        mapper: TimelineMap? = nil,
        precomputedParams: TimelineMap.SourcePlaybackParameters? = nil,
        forceAudioMixUpdate: Bool = false
    ) {
        let resolvedMapper = mapper ?? timelineMap
        let preservesPitch = precomputedParams?.preservesPitch ?? resolvedMapper.preservesPitch(at: sourceTime)
        let targetAlgorithm: AVAudioTimePitchAlgorithm = preservesPitch ? .spectral : .varispeed

        if playerItem.audioTimePitchAlgorithm != targetAlgorithm {
            playerItem.audioTimePitchAlgorithm = targetAlgorithm
        }

        if appliedLiveAudioTimePitchAlgorithm != targetAlgorithm || forceAudioMixUpdate {
            appliedLiveAudioTimePitchAlgorithm = targetAlgorithm
            if let currentMix = playerItem.audioMix {
                playerItem.audioMix = AudioMixHelper.applyingAudioTimePitchAlgorithm(
                    targetAlgorithm,
                    to: currentMix
                )
            }
        }
    }

    private func shouldDebounceAudioMix(for settings: AudioMixSettings) -> Bool {
        isEditingAudioMixSlider || settings.duckingEnabled || settings.normalizeLoudness
    }

    func scheduleAudioMixUpdate(immediate: Bool = true) {
        guard !isShutDown else { return }
        audioMixTask?.cancel()
        audioMixGeneration &+= 1
        let generation = audioMixGeneration
        let asset = playerItem.asset
        let settings = project.audioMix
        let builder = services.liveAudioMixBuilder
        let debounceNanos = immediate ? 0 : audioMixDebounceNanoseconds
        audioMixDebouncePending = debounceNanos > 0

        audioMixTask = Task { [weak self] in
            if debounceNanos > 0 {
                do {
                    try await Task.sleep(nanoseconds: debounceNanos)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      let self,
                      !self.isShutDown,
                      self.audioMixGeneration == generation else {
                    return
                }
                self.audioMixDebouncePending = false
            }

            let mix: AVAudioMix?
            do {
                mix = try await builder(asset, settings)
            } catch is CancellationError {
                return
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  !self.isShutDown,
                  self.audioMixGeneration == generation else {
                return
            }
            self.lastAppliedAudioMix = settings
            self.lastLegacyAudioMix = settings == .default ? nil : mix
            let targetAlgorithm: AVAudioTimePitchAlgorithm = self.timelineMap
                .preservesPitch(at: self.currentTime) ? .spectral : .varispeed
            if self.playerItem.audioTimePitchAlgorithm != targetAlgorithm {
                self.playerItem.audioTimePitchAlgorithm = targetAlgorithm
            }
            self.appliedLiveAudioTimePitchAlgorithm = targetAlgorithm
            self.applyCombinedPreviewAudioMix(targetAlgorithm: targetAlgorithm)
        }
    }

    /// Awaits any in-flight live audio-mix rebuild task (used by unit tests).
    func waitForAudioMixReady() async {
        while true {
            let gen = audioMixGeneration
            guard let task = audioMixTask else { break }
            await task.value
            if audioMixGeneration == gen { break }
        }
    }

    /// Applies an out-of-band metadata/media update across undo/redo history and any active group
    /// baseline so later undo/redo restores preserve the update. Only updates `savedRecording` when
    /// explicitly requested (e.g. async orientation/audio-track hydration, never Save As bundles).
    private func rebaseUndoHistory(
        includeSavedRecording: Bool = false,
        _ transform: (inout RecordingProject) -> Void
    ) {
        undoStack.rebaseHistory(transform)
        if var baseline = undoGroupBaseline {
            transform(&baseline)
            undoGroupBaseline = baseline
        }
        if includeSavedRecording, var saved = savedRecording {
            transform(&saved.project)
            savedRecording = saved
        }
    }

    // MARK: - Editing (Upstream Transaction API Bridged to UndoStack)

    /// Applies a one-off edit and records it as its own undo step.
    func mutateProject(_ update: (inout RecordingProject) -> Void) {
        endEditTransaction()
        let previous = project
        var next = previous
        update(&next)
        guard !RecordingProject.isIdentical(previous, next) else { return }
        if isImplicitOwnedUndoGroup {
            commitUndoGroup()
        }
        undoStack.recordBeforeMutation(previous)
        syncUndoRedoFlags()
        project = next
    }

    /// Applies one tick of a continuous edit. Inside a gesture's transaction the
    /// whole gesture becomes one undo step; otherwise the tick is its own step.
    func updateProject(_ update: (inout RecordingProject) -> Void) {
        guard undoStack.isCoalescing, activeUndoGroupOwner == .editTransaction(.gesture) else {
            mutateProject(update)
            return
        }
        var next = project
        update(&next)
        guard !RecordingProject.isIdentical(next, project) else { return }
        project = next
    }

    /// Safe to call on every tick: a transaction already open for `source` continues.
    func beginEditTransaction(for source: EditTransactionSource = .gesture) {
        let owner = UndoGroupOwner.editTransaction(source)
        if undoStack.isCoalescing {
            guard activeUndoGroupOwner != owner else { return }
            commitUndoGroup()
        }
        beginUndoGroup(owner: owner)
    }

    func endEditTransaction() {
        guard undoStack.isCoalescing else { return }
        commitUndoGroup()
    }

    /// Live updates from the colour panel, collapsed into one undo step until it
    /// closes or another edit is made.
    func setBackgroundColorFromPanel(_ color: CodableColor) {
        beginEditTransaction(for: .colorPanel)
        guard project.backgroundStyle.solidColor != color else { return }
        project.backgroundStyle.solidColor = color
    }

    // MARK: - Project Persistence

    private static func extractStickerPaths(from project: RecordingProject) -> [UUID: String] {
        var result: [UUID: String] = [:]
        for segment in project.effectSegments {
            if case .sticker(let payload) = segment.payload,
               let path = payload.customImagePath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty {
                result[segment.id] = path
            }
        }
        return result
    }

    private func rebindProjectToLiveMedia(_ target: RecordingProject) -> RecordingProject {
        var rebound = target
        let fm = FileManager.default
        if let bundleMedia {
            if fm.fileExists(atPath: bundleMedia.videoURL.path) {
                rebound.sourceVideoURL = bundleMedia.videoURL
            } else if !fm.fileExists(atPath: rebound.sourceVideoURL.path),
                      fm.fileExists(atPath: originalMedia.videoURL.path) {
                rebound.sourceVideoURL = originalMedia.videoURL
            }
            if let cursor = bundleMedia.cursorURL, fm.fileExists(atPath: cursor.path) {
                rebound.cursorTelemetryURL = cursor
            }
            if let camera = bundleMedia.cameraURL, fm.fileExists(atPath: camera.path) {
                rebound.cameraVideoURL = camera
            }
        }
        if !bundledStickerPaths.isEmpty {
            for index in rebound.effectSegments.indices {
                let id = rebound.effectSegments[index].id
                guard case .sticker(var payload) = rebound.effectSegments[index].payload,
                      let bundledPath = bundledStickerPaths[id],
                      fm.fileExists(atPath: bundledPath) else {
                    continue
                }
                let currentPath = payload.customImagePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if currentPath.isEmpty || !fm.fileExists(atPath: currentPath) || currentPath == bundledPath {
                    payload.customImagePath = bundledPath
                    rebound.effectSegments[index].payload = .sticker(payload)
                }
            }
        }
        return rebound
    }

    func currentManifest() -> CapsoProjectManifest {
        var manifest = CapsoProjectManifest(
            outputFormat: outputFormat.fileExtension,
            exportQualityRawValue: exportQuality.rawValue,
            videoCodecRawValue: exportCodec.rawValue,
            project: project
        )
        if let bundleMedia {
            manifest.mediaFileName = bundleMedia.videoURL.lastPathComponent
            manifest.cursorTelemetryFileName = bundleMedia.cursorURL?.lastPathComponent
            manifest.project.sourceVideoURL = bundleMedia.videoURL
            manifest.project.cursorTelemetryURL = bundleMedia.cursorURL
            manifest.cameraFileName = bundleMedia.cameraURL?.lastPathComponent
            manifest.project.cameraVideoURL = bundleMedia.cameraURL
        }
        return manifest
    }

    private nonisolated static func writeProjectPersistence(
        manifest: CapsoProjectManifest,
        target: ProjectPersistenceTarget
    ) throws {
        switch target {
        case .historyManifest(let url):
            try CapsoProjectBundle.saveManifest(manifest, to: url)
        case .projectBundle(let url):
            try CapsoProjectBundle.saveBundle(manifest, to: url)
        }
    }

    private func scheduleAutoSave() {
        hasUnsavedChanges = true
        guard persistenceTarget != nil else { return }
        autoSaveGeneration &+= 1
        let generation = autoSaveGeneration
        autoSaveTask?.cancel()
        autoSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, !self.isShutDown,
                  self.autoSaveGeneration == generation,
                  self.hasUnsavedChanges,
                  let target = self.persistenceTarget else { return }

            // Freeze an immutable manifest snapshot on @MainActor before writing off-thread.
            let manifest = self.currentManifest()
            let saveLock = self.projectSaveGenerationLock
            let ioQueue = self.projectSaveIOQueue
            let saveError: Error? = await withCheckedContinuation { continuation in
                ioQueue.async {
                    let shouldWrite = saveLock.withLock { latestGen -> Bool in
                        guard generation >= latestGen else { return false }
                        latestGen = generation
                        return true
                    }
                    guard shouldWrite else {
                        continuation.resume(returning: nil)
                        return
                    }
                    do {
                        try Self.writeProjectPersistence(manifest: manifest, target: target)
                        continuation.resume(returning: nil)
                    } catch {
                        continuation.resume(returning: error)
                    }
                }
            }

            guard !Task.isCancelled, !self.isShutDown, self.autoSaveGeneration == generation else { return }
            if let saveError {
                NSLog("[Capso] Failed to save project: %@", String(describing: saveError))
                self.saveStatusTask?.cancel()
                self.saveStatusTask = nil
                self.projectSaveStatusText = String(localized: "Failed to Save Project")
            } else {
                self.hasUnsavedChanges = false
                if self.saveStatusTask == nil { self.projectSaveStatusText = nil }
            }
        }
    }

    /// Writes unsaved edits now. Returns `false` if they couldn't be written.
    @discardableResult
    func flushPendingProjectSave() -> Bool {
        autoSaveGeneration &+= 1
        let flushGeneration = autoSaveGeneration
        autoSaveTask?.cancel()
        autoSaveTask = nil
        projectSaveGenerationLock.withLock { latestGen in
            latestGen = max(latestGen, flushGeneration)
        }
        guard hasUnsavedChanges, let persistenceTarget else {
            return true
        }
        let manifest = currentManifest()
        let saveLock = projectSaveGenerationLock
        let saveResult: Result<Void, Error> = projectSaveIOQueue.sync {
            let shouldWrite = saveLock.withLock { latestGen -> Bool in
                guard flushGeneration >= latestGen else { return false }
                latestGen = flushGeneration
                return true
            }
            guard shouldWrite else { return .success(()) }
            do {
                try Self.writeProjectPersistence(manifest: manifest, target: persistenceTarget)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        switch saveResult {
        case .success:
            hasUnsavedChanges = false
            if saveStatusTask == nil { projectSaveStatusText = nil }
            return true
        case .failure(let error):
            NSLog("[Capso] Failed to save project: %@", String(describing: error))
            saveStatusTask?.cancel()
            saveStatusTask = nil
            projectSaveStatusText = String(localized: "Failed to Save Project")
            return false
        }
    }

    /// Saves as a standalone package, which then receives all further edits.
    func saveProjectBundle(to url: URL) throws {
        endEditTransaction()
        flushPendingProjectSave()

        var manifest = currentManifest()
        if !FileManager.default.fileExists(atPath: manifest.project.sourceVideoURL.path) {
            // The current package was moved or deleted; the original media may still be there.
            manifest.project = project
            if !FileManager.default.fileExists(atPath: manifest.project.sourceVideoURL.path),
               FileManager.default.fileExists(atPath: originalMedia.videoURL.path) {
                manifest.project.sourceVideoURL = originalMedia.videoURL
                manifest.project.cursorTelemetryURL = originalMedia.cursorURL
                manifest.project.cameraVideoURL = originalMedia.cameraURL
            }
        }
        autoSaveGeneration &+= 1
        let bundleGeneration = autoSaveGeneration
        projectSaveGenerationLock.withLock { latestGen in
            latestGen = max(latestGen, bundleGeneration)
        }
        let manifestToSave = manifest
        let saved: CapsoProjectManifest = try projectSaveIOQueue.sync {
            try CapsoProjectBundle.saveBundle(manifestToSave, to: url)
            return try CapsoProjectBundle.loadBundle(at: url)
        }

        let newBundleMedia = (
            videoURL: saved.project.sourceVideoURL,
            cursorURL: saved.project.cursorTelemetryURL,
            cameraURL: saved.project.cameraVideoURL
        )
        let newStickerPaths = Self.extractStickerPaths(from: saved.project)
        bundleMedia = newBundleMedia
        bundledStickerPaths = newStickerPaths

        // Rebind live project URLs and historical undo/redo snapshots to the newly saved
        // package (without altering dirty/undo/savedRecording state) so subsequent exports,
        // undo/redo restores, and sticker rendering keep working even if the original media
        // or previous bundle is removed. Map replaced sticker paths by exact oldPath -> newPath
        // so historical snapshots referencing a distinct prior sticker image remain intact.
        let currentOwnsSourceFile = project.ownsSourceFile
        let currentAudioTracks = project.audioTracks
        struct StickerRebindKey: Hashable {
            let id: UUID
            let path: String
        }
        var replacedStickerPaths: [StickerRebindKey: String] = [:]
        for segment in project.effectSegments {
            guard case .sticker(let payload) = segment.payload,
                  let oldPath = payload.customImagePath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !oldPath.isEmpty,
                  let bundledPath = newStickerPaths[segment.id],
                  oldPath != bundledPath else {
                continue
            }
            replacedStickerPaths[StickerRebindKey(id: segment.id, path: oldPath)] = bundledPath
        }
        let applyBundleRebind: (inout RecordingProject) -> Void = { target in
            target.sourceVideoURL = newBundleMedia.videoURL
            target.ownsSourceFile = currentOwnsSourceFile
            if let cursorURL = newBundleMedia.cursorURL {
                target.cursorTelemetryURL = cursorURL
            }
            if let cameraURL = newBundleMedia.cameraURL {
                target.cameraVideoURL = cameraURL
            }
            if target.audioTracks.isEmpty && !currentAudioTracks.isEmpty {
                target.audioTracks = currentAudioTracks
            }
            for index in target.effectSegments.indices {
                let id = target.effectSegments[index].id
                guard case .sticker(var payload) = target.effectSegments[index].payload,
                      let rawPath = payload.customImagePath?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let bundledPath = replacedStickerPaths[StickerRebindKey(id: id, path: rawPath)] else {
                    continue
                }
                payload.customImagePath = bundledPath
                target.effectSegments[index].payload = .sticker(payload)
            }
        }
        var rebound = project
        applyBundleRebind(&rebound)
        if rebound != project {
            let previousDirtySinceSave = isProjectDirtySinceSave
            suppressAutoSave = true
            project = rebound
            suppressAutoSave = false
            isProjectDirtySinceSave = previousDirtySinceSave
        }
        rebaseUndoHistory(includeSavedRecording: false, applyBundleRebind)

        persistenceTarget = .projectBundle(url)
        hasUnsavedChanges = false
        showSavedStatus()
        onProjectBundleChange?()
    }

    /// Returns `false` when the project still needs a package to be saved to.
    func saveCurrentProjectInPlace() -> Bool {
        guard projectBundleURL != nil else { return false }
        endEditTransaction()
        hasUnsavedChanges = true
        guard flushPendingProjectSave() else { return false }
        showSavedStatus()
        return true
    }

    private func showSavedStatus() {
        projectSaveStatusText = String(localized: "Saved")
        saveStatusTask?.cancel()
        saveStatusTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.projectSaveStatusText = nil
            self?.saveStatusTask = nil
        }
    }

    // MARK: - Audio Tracks & Normalization

    func setAudioTrackMuted(id: Int, isMuted: Bool) {
        mutateProject { project in
            guard let index = project.audioTracks.firstIndex(where: { $0.id == id }) else { return }
            project.audioTracks[index].isMuted = isMuted
        }
    }

    func setAudioTrackVolume(id: Int, volume: Double) {
        updateProject { project in
            guard let index = project.audioTracks.firstIndex(where: { $0.id == id }) else { return }
            project.audioTracks[index].volume = max(0, min(1, volume))
        }
    }

    func setNormalizeAudio(_ enabled: Bool) {
        mutateProject { $0.normalizeAudio = enabled }
    }

    private(set) var waveformData: AudioWaveformData {
        get { audioSlice.waveformData }
        set { audioSlice.waveformData = newValue }
    }
    private(set) var normalizationPlan: AudioNormalizationPlan {
        get { audioSlice.normalizationPlan }
        set { audioSlice.normalizationPlan = newValue }
    }
    private(set) var isAnalyzingNormalization: Bool {
        get { audioSlice.isAnalyzingNormalization }
        set { audioSlice.isAnalyzingNormalization = newValue }
    }
    /// Cached mixed waveform amplitudes, recomputed only when waveform data,
    /// audio track mix, or normalization changes.
    private(set) var displayedWaveformAmplitudes: [Float] {
        get { audioSlice.displayedWaveformAmplitudes }
        set { audioSlice.displayedWaveformAmplitudes = newValue }
    }

    private struct SourceFileVersionKey: Equatable, Sendable {
        let sourceURL: URL
        let modificationDate: TimeInterval?
        let fileSize: Int64?

        init(url: URL) {
            var resolved = url.resolvingSymlinksInPath().standardizedFileURL
            resolved.removeAllCachedResourceValues()
            let values = try? resolved.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modTime = values?.contentModificationDate?.timeIntervalSinceReferenceDate
            self.sourceURL = resolved
            self.modificationDate = (modTime?.isFinite == true) ? modTime : nil
            self.fileSize = values?.fileSize.map(Int64.init)
        }
    }

    private struct AudioTrackMixCacheKey: Equatable, Sendable {
        let id: Int
        let volumeThousandths: Int
        let isMuted: Bool

        init(_ track: AudioTrackMix) {
            self.id = track.id
            self.volumeThousandths = Int((track.volume * 1000.0).rounded())
            self.isMuted = track.isMuted
        }
    }

    private struct TimeRangeCacheKey: Equatable, Sendable {
        let startMillis: Int
        let endMillis: Int

        init(_ range: TrimRegion.TimeRange) {
            self.startMillis = Int((range.start * 1000.0).rounded())
            self.endMillis = Int((range.end * 1000.0).rounded())
        }
    }

    private struct NormalizationCacheKey: Equatable, Sendable {
        let sourceFile: SourceFileVersionKey
        let audioTracks: [AudioTrackMixCacheKey]
        let audibleRanges: [TimeRangeCacheKey]
    }

    private struct SilenceCacheKey: Equatable, Sendable {
        let sourceFile: SourceFileVersionKey
        let audioTracks: [AudioTrackMixCacheKey]
    }

    private struct CachedNormalizationEntry: Sendable {
        let key: NormalizationCacheKey
        let plan: AudioNormalizationPlan
    }

    private struct CachedSilenceEntry: Sendable {
        let key: SilenceCacheKey
        let regions: [TrimRegion]
    }

    @ObservationIgnored private var isPopulatingInitialAudioTracks = false
    @ObservationIgnored nonisolated(unsafe) private var sourcePropertiesTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var unifiedAudioTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var waveformFallbackTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var normalizationTask: Task<Void, Never>?
    @ObservationIgnored private var cachedNormalizationEntry: CachedNormalizationEntry?
    @ObservationIgnored private var cachedSilenceEntry: CachedSilenceEntry?
    @ObservationIgnored private var inFlightUnifiedNormKey: NormalizationCacheKey?
    @ObservationIgnored private var inFlightUnifiedSilenceKey: SilenceCacheKey?
    @ObservationIgnored private var inFlightNormalizationKey: NormalizationCacheKey?
    /// Diagnostic count of `UnifiedAudioAnalyzer` PCM passes executed by this coordinator.
    @ObservationIgnored private(set) var unifiedAudioPassCount: Int = 0

    private static func canonicalAudioTrackKeys(_ tracks: [AudioTrackMix]) -> [AudioTrackMixCacheKey] {
        tracks
            .filter { $0.isMuted || abs($0.volume - 1.0) >= 1e-4 }
            .sorted { $0.id < $1.id }
            .map(AudioTrackMixCacheKey.init)
    }

    private static func makeNormalizationCacheKey(for project: RecordingProject) -> NormalizationCacheKey {
        NormalizationCacheKey(
            sourceFile: SourceFileVersionKey(url: project.sourceVideoURL),
            audioTracks: canonicalAudioTrackKeys(project.audioTracks),
            audibleRanges: project.audibleRanges.map(TimeRangeCacheKey.init)
        )
    }

    private static func makeSilenceCacheKey(for project: RecordingProject) -> SilenceCacheKey {
        SilenceCacheKey(
            sourceFile: SourceFileVersionKey(url: project.sourceVideoURL),
            audioTracks: canonicalAudioTrackKeys(project.audioTracks)
        )
    }

    private func invalidateStaleAudioAnalysisCaches() {
        let currentNormKey = Self.makeNormalizationCacheKey(for: project)
        if let cached = cachedNormalizationEntry, cached.key != currentNormKey {
            cachedNormalizationEntry = nil
        }
        let currentSilenceKey = Self.makeSilenceCacheKey(for: project)
        if let cached = cachedSilenceEntry, cached.key != currentSilenceKey {
            cachedSilenceEntry = nil
        }
    }

    private func cacheNormalizationPlanInStore(
        _ plan: AudioNormalizationPlan,
        for projectSnapshot: RecordingProject
    ) {
        guard let store = services.audioAnalysisStore else { return }
        let url = projectSnapshot.sourceVideoURL
        let tracks = projectSnapshot.audioTracks
        let keptRanges = projectSnapshot.audibleRanges
        Task {
            await store.cacheNormalizationPlan(plan, for: url, audioTracks: tracks, keptRanges: keptRanges)
        }
    }

    private func refreshDisplayedWaveformAmplitudes() {
        guard !waveformData.isEmpty else {
            if !displayedWaveformAmplitudes.isEmpty {
                displayedWaveformAmplitudes = []
            }
            return
        }
        displayedWaveformAmplitudes = waveformData.mixedAmplitudes(
            audioTracks: project.audioTracks,
            gain: project.normalizeAudio ? normalizationPlan.linearGain : 1,
            applyLimiter: project.normalizeAudio
        )
    }

    /// Runs ONE single-pass `UnifiedAudioAnalyzer` PCM decode on project open to produce:
    /// - per-track waveform peaks (`waveformData`),
    /// - cached `AudioNormalizationPlan` (for live normalization & export handoff), and
    /// - cached silence regions (for instant `cutSilences()`).
    private func startUnifiedAudioAnalysis() {
        let snapshot = project
        let normKey = Self.makeNormalizationCacheKey(for: snapshot)
        let silenceKey = Self.makeSilenceCacheKey(for: snapshot)

        // Cancel any pending debounced normalization pass so the unified pass owns it in 1 decode.
        normalizationTask?.cancel()
        normalizationTask = nil
        inFlightNormalizationKey = nil

        if snapshot.normalizeAudio {
            if let cached = cachedNormalizationEntry, cached.key == normKey {
                normalizationPlan = cached.plan
                isAnalyzingNormalization = false
            } else {
                isAnalyzingNormalization = true
            }
        } else {
            normalizationPlan = .identity
            isAnalyzingNormalization = false
        }
        applyAudioMixToPlayer()

        // If waveform + both caches are already populated for this exact snapshot, skip re-reading.
        if !waveformData.isEmpty,
           cachedNormalizationEntry?.key == normKey,
           cachedSilenceEntry?.key == silenceKey {
            refreshDisplayedWaveformAmplitudes()
            return
        }

        unifiedAudioTask?.cancel()
        inFlightUnifiedNormKey = normKey
        inFlightUnifiedSilenceKey = silenceKey
        unifiedAudioPassCount += 1

        let options = UnifiedAudioAnalysisOptions(
            audioTracks: snapshot.audioTracks,
            waveformBucketCount: 240,
            keptRanges: snapshot.audibleRanges,
            silenceConfig: .default,
            includeWaveform: true,
            includeNormalization: true,
            includeSilence: true,
            includeRMSEnvelope: false
        )
        let url = snapshot.sourceVideoURL

        unifiedAudioTask = Task { [weak self] in
            do {
                let result = try await UnifiedAudioAnalyzer.analyze(url: url, options: options)
                guard !Task.isCancelled, let self, !self.isShutDown else { return }
                self.inFlightUnifiedNormKey = nil
                self.inFlightUnifiedSilenceKey = nil
                self.unifiedAudioTask = nil

                let currentSourceVersion = SourceFileVersionKey(url: self.project.sourceVideoURL)
                guard currentSourceVersion == normKey.sourceFile else {
                    if self.normalizationTask == nil {
                        self.isAnalyzingNormalization = false
                    }
                    return
                }
                self.waveformData = result.waveform

                let latestNormKey = Self.makeNormalizationCacheKey(for: self.project)
                if latestNormKey == normKey {
                    self.cachedNormalizationEntry = CachedNormalizationEntry(key: normKey, plan: result.normalizationPlan)
                    self.cacheNormalizationPlanInStore(result.normalizationPlan, for: snapshot)
                    if self.project.normalizeAudio {
                        self.normalizationPlan = result.normalizationPlan
                        self.isAnalyzingNormalization = false
                        self.applyAudioMixToPlayer()
                    }
                } else if self.normalizationTask == nil {
                    self.isAnalyzingNormalization = false
                }
                let latestSilenceKey = Self.makeSilenceCacheKey(for: self.project)
                if latestSilenceKey == silenceKey {
                    self.cachedSilenceEntry = CachedSilenceEntry(key: silenceKey, regions: result.silenceRegions)
                }
                self.refreshDisplayedWaveformAmplitudes()
                if result.waveform.isEmpty, self.hasAudio, self.audioWaveformPeaks.isEmpty {
                    self.startWaveformFallbackLoadIfNeeded(url: url, sourceFileVersion: normKey.sourceFile)
                }
            } catch {
                guard !Task.isCancelled, let self, !self.isShutDown else { return }
                self.inFlightUnifiedNormKey = nil
                self.inFlightUnifiedSilenceKey = nil
                self.unifiedAudioTask = nil
                if self.project.normalizeAudio, self.normalizationTask == nil {
                    self.isAnalyzingNormalization = false
                }
                NSLog("[Capso] Failed to analyze audio: %@", String(describing: error))
                if self.hasAudio, self.waveformData.isEmpty, self.audioWaveformPeaks.isEmpty {
                    self.startWaveformFallbackLoadIfNeeded(url: url, sourceFileVersion: normKey.sourceFile)
                }
            }
        }
    }

    private func startWaveformFallbackLoadIfNeeded(
        url: URL,
        sourceFileVersion: SourceFileVersionKey
    ) {
        guard !isShutDown, hasAudio, waveformData.isEmpty, audioWaveformPeaks.isEmpty,
              let fallbackLoader = services.waveformFallbackLoader else {
            return
        }
        let resolvedURL = sourceFileVersion.sourceURL
        let videoDuration = duration
        waveformFallbackTask?.cancel()
        waveformFallbackTask = Task { [weak self] in
            let media = await fallbackLoader(resolvedURL, videoDuration)
            guard !Task.isCancelled, let self, !self.isShutDown else { return }
            self.waveformFallbackTask = nil
            guard SourceFileVersionKey(url: self.project.sourceVideoURL) == sourceFileVersion else { return }
            if self.waveformData.isEmpty, !media.waveformPeaks.isEmpty {
                self.audioWaveformPeaks = media.waveformPeaks
            }
            if media.audioTrackCount > 0, self.audioTrackCount == 0 {
                self.audioTrackCount = media.audioTrackCount
            }
        }
    }

    /// Updates the player's mix, and measures loudness again if normalization is active and
    /// no valid cached/in-flight single-pass analysis already covers the current audio state.
    /// Until that is done the previous gain stays.
    private func refreshAudioNormalization() {
        normalizationTask?.cancel()
        normalizationTask = nil
        inFlightNormalizationKey = nil

        guard project.normalizeAudio else {
            isAnalyzingNormalization = false
            normalizationPlan = .identity
            applyAudioMixToPlayer()
            return
        }

        let snapshot = project
        let targetKey = Self.makeNormalizationCacheKey(for: snapshot)

        // 1. Instant cache hit (e.g., already computed during project open single-pass decode).
        if let cached = cachedNormalizationEntry, cached.key == targetKey {
            normalizationPlan = cached.plan
            isAnalyzingNormalization = false
            applyAudioMixToPlayer()
            refreshDisplayedWaveformAmplitudes()
            return
        }

        // 2. Coalesce with an already in-flight initial unified pass for the exact same key.
        if unifiedAudioTask != nil, inFlightUnifiedNormKey == targetKey {
            isAnalyzingNormalization = true
            applyAudioMixToPlayer()
            return
        }

        isAnalyzingNormalization = true
        applyAudioMixToPlayer()

        let silenceKey = Self.makeSilenceCacheKey(for: snapshot)
        let includeSilence = cachedSilenceEntry?.key != silenceKey
        let includeWaveform = waveformData.isEmpty
        inFlightNormalizationKey = targetKey

        normalizationTask = Task { [weak self] in
            // Dragging a volume slider or trim handle gets here on every tick.
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self, !self.isShutDown else { return }

            // Re-check cache after debounce in case the unified pass finished in the meantime.
            if let cached = self.cachedNormalizationEntry, cached.key == targetKey {
                self.inFlightNormalizationKey = nil
                self.normalizationPlan = cached.plan
                self.isAnalyzingNormalization = false
                self.refreshDisplayedWaveformAmplitudes()
                self.applyAudioMixToPlayer()
                return
            }

            self.unifiedAudioPassCount += 1
            let options = UnifiedAudioAnalysisOptions(
                audioTracks: snapshot.audioTracks,
                waveformBucketCount: includeWaveform ? 240 : 0,
                keptRanges: snapshot.audibleRanges,
                silenceConfig: .default,
                includeWaveform: includeWaveform,
                includeNormalization: true,
                includeSilence: includeSilence,
                includeRMSEnvelope: false
            )

            var analyzedPlan: AudioNormalizationPlan? = nil
            var resultWaveform: AudioWaveformData?
            var resultSilences: [TrimRegion]?
            do {
                let result = try await UnifiedAudioAnalyzer.analyze(url: snapshot.sourceVideoURL, options: options)
                analyzedPlan = result.normalizationPlan
                if includeWaveform { resultWaveform = result.waveform }
                if includeSilence { resultSilences = result.silenceRegions }
            } catch {
                if !Task.isCancelled { NSLog("[Capso] Failed to measure loudness: %@", String(describing: error)) }
            }
            guard !Task.isCancelled, !self.isShutDown else { return }
            self.inFlightNormalizationKey = nil
            self.normalizationTask = nil

            let currentSourceVersion = SourceFileVersionKey(url: self.project.sourceVideoURL)
            if let wf = resultWaveform, !wf.isEmpty, currentSourceVersion == targetKey.sourceFile {
                self.waveformData = wf
            }
            if Self.makeNormalizationCacheKey(for: self.project) == targetKey {
                if let plan = analyzedPlan {
                    self.cachedNormalizationEntry = CachedNormalizationEntry(key: targetKey, plan: plan)
                    self.cacheNormalizationPlanInStore(plan, for: snapshot)
                    if self.project.normalizeAudio {
                        self.normalizationPlan = plan
                    }
                } else if self.project.normalizeAudio {
                    self.normalizationPlan = .identity
                }
            }
            if let silences = resultSilences, Self.makeSilenceCacheKey(for: self.project) == silenceKey {
                self.cachedSilenceEntry = CachedSilenceEntry(key: silenceKey, regions: silences)
            }
            self.isAnalyzingNormalization = false
            self.refreshDisplayedWaveformAmplitudes()
            self.applyAudioMixToPlayer()
        }
    }

    /// Resolves a precomputed `AudioNormalizationPlan` for export handoff so exporting a
    /// normalized project reuses the editor's single-pass analysis instead of re-decoding audio.
    /// Returns `nil` when normalization is disabled, legacy `AudioMixSettings` or speed changes
    /// alter the export's post-composition mix, or no matching plan is available.
    private func resolvePrecomputedNormalizationPlan(
        for exportedProject: RecordingProject
    ) async -> AudioNormalizationPlan? {
        guard exportedProject.normalizeAudio else { return nil }
        guard exportedProject.audioMix == .default else { return nil }
        guard !exportedProject.hasSpeedChanges && exportedProject.speedSegments.isEmpty else { return nil }

        let targetKey = Self.makeNormalizationCacheKey(for: exportedProject)
        if let cached = cachedNormalizationEntry, cached.key == targetKey {
            return cached.plan
        }
        if let task = unifiedAudioTask, inFlightUnifiedNormKey == targetKey {
            await task.value
            if let cached = cachedNormalizationEntry, cached.key == targetKey {
                return cached.plan
            }
        }
        if let task = normalizationTask, inFlightNormalizationKey == targetKey {
            await task.value
            if let cached = cachedNormalizationEntry, cached.key == targetKey {
                return cached.plan
            }
        }
        if let store = services.audioAnalysisStore,
           let stored = await store.cachedNormalizationPlan(
               for: exportedProject.sourceVideoURL,
               audioTracks: exportedProject.audioTracks,
               keptRanges: exportedProject.audibleRanges
           ) {
            return stored
        }
        return nil
    }

    @ObservationIgnored private var lastLegacyAudioMix: AVAudioMix?

    private func applyAudioMixToPlayer() {
        let targetAlgorithm: AVAudioTimePitchAlgorithm = timelineMap
            .preservesPitch(at: currentTime) ? .spectral : .varispeed
        applyCombinedPreviewAudioMix(targetAlgorithm: targetAlgorithm)
    }

    private func applyCombinedPreviewAudioMix(targetAlgorithm: AVAudioTimePitchAlgorithm) {
        let hasPerTrackOverrides = project.hasCustomAudioMix || project.normalizeAudio

        // When legacy AudioMixSettings is active, preserve its mix (ducking ramps, role volumes,
        // legacy boost tap) and layer any per-track mute/volume/normalization multipliers on top.
        if project.audioMix != .default, let legacyMix = lastLegacyAudioMix {
            let combined: AVAudioMix
            if hasPerTrackOverrides, let mutableCopy = legacyMix.mutableCopy() as? AVMutableAudioMix {
                let normGain: Float = (project.normalizeAudio && !normalizationPlan.isIdentity)
                    ? normalizationPlan.linearGain
                    : 1.0
                let trackIndexByID = Dictionary(
                    uniqueKeysWithValues: sourceAudioTracks.enumerated().map { ($1.trackID, $0) }
                )
                mutableCopy.inputParameters = mutableCopy.inputParameters.enumerated().map { fallbackIdx, params in
                    let idx = trackIndexByID[params.trackID] ?? fallbackIdx
                    let trackVol = project.audioTracks.first { $0.id == idx }?.effectiveVolume ?? 1.0
                    if trackVol <= 0 {
                        // Replace with fresh parameters so any ducking ramps or post-mix gain taps
                        // on the legacy track cannot unmute a muted track.
                        let muted = AVMutableAudioMixInputParameters()
                        muted.trackID = params.trackID
                        muted.audioTimePitchAlgorithm = params.audioTimePitchAlgorithm
                        muted.setVolume(0, at: .zero)
                        return muted
                    }
                    guard let copy = params.mutableCopy() as? AVMutableAudioMixInputParameters else { return params }
                    let multiplier = trackVol * normGain
                    if abs(multiplier - 1.0) > 1e-4 {
                        var startVol: Float = 1.0
                        var endVol: Float = 1.0
                        var range: CMTimeRange = .invalid
                        let hasFlatConstantVolume = copy.getVolumeRamp(
                            for: .zero,
                            startVolume: &startVol,
                            endVolume: &endVol,
                            timeRange: &range
                        ) && !range.duration.isNumeric && abs(startVol - endVol) < 1e-4

                        if copy.audioTapProcessor == nil, hasFlatConstantVolume, multiplier < 1.0 {
                            copy.setVolume(min(1.0, max(0.0, startVol * multiplier)), at: .zero)
                        } else if let existingTap = copy.audioTapProcessor,
                                  let existingGain = AudioMixHelper.postMixGain(of: existingTap),
                                  let combinedTap = AudioGainTap.makeTap(gain: existingGain * multiplier) {
                            copy.audioTapProcessor = combinedTap
                        } else if copy.audioTapProcessor == nil,
                                  let tap = AudioGainTap.makeTap(gain: multiplier) {
                            copy.audioTapProcessor = tap
                        } else {
                            let scaled = min(1.0, max(0.0, (hasFlatConstantVolume ? startVol : 1.0) * multiplier))
                            copy.setVolume(scaled, at: .zero)
                        }
                    }
                    return copy
                }
                combined = mutableCopy
            } else {
                combined = legacyMix
            }
            playerItem.audioMix = AudioMixHelper.applyingAudioTimePitchAlgorithm(
                targetAlgorithm,
                to: combined
            )
            return
        }

        guard hasPerTrackOverrides else {
            playerItem.audioMix = nil
            return
        }

        let mix = AVMutableAudioMix()
        mix.inputParameters = sourceAudioTracks.enumerated().map { index, track in
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.audioTimePitchAlgorithm = targetAlgorithm
            let volume = project.audioTracks.first { $0.id == index }?.effectiveVolume ?? 1
            if !normalizationPlan.isIdentity, volume > 0,
               let tap = AudioGainTap.makeTap(gain: volume * normalizationPlan.linearGain) {
                parameters.setVolume(1, at: .zero)
                parameters.audioTapProcessor = tap
            } else {
                parameters.setVolume(volume, at: .zero)
            }
            return parameters
        }
        playerItem.audioMix = mix
    }

    // MARK: - Playback Controls & Keyboard Navigation

    func togglePlayback() {
        if isPlaying { pause() } else { play() }
    }

    func play(from time: TimeInterval? = nil) {
        shouldResumePlaybackAfterSeek = false
        cancelFreezeHold()
        candidatePreviewTask?.cancel()

        if let time {
            let clamped = max(0, min(duration, time))
            currentTime = skipTrimRegions(from: clamped)
        }

        let start = effectiveStartTime
        let end = effectiveEndTime

        // Determine where to begin playback
        var playFrom = currentTime

        // If at or past effective end, restart from effectiveStartTime
        if playFrom >= end - 0.05 {
            playFrom = start
        }
        // If before effective start (inside head trim), jump to effectiveStartTime
        else if playFrom < start {
            playFrom = start
        }

        seekCoalescer?.cancelPending()
        playbackGeneration &+= 1
        let expectedGeneration = playbackGeneration
        triggeredFreezeIDs.removeAll()

        let cmTime = CMTime(seconds: playFrom, preferredTimescale: 600)
        let capturedTime = playFrom
        seekCamera(to: playFrom)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [capturedTime, expectedGeneration] in
                guard !self.isShutDown, self.playbackGeneration == expectedGeneration else { return }
                self.currentTime = capturedTime
                self.lastObservedPlaybackTime = capturedTime
                let mapper = self.timelineMap
                let params = mapper.playbackParameters(at: capturedTime)
                self.syncLivePlaybackPitch(at: capturedTime, mapper: mapper, precomputedParams: params)
                let effectSpeed = self.cachedSpeedMap.speed(atSourceTime: capturedTime)
                let effectiveRate = Float(abs(params.rate - 1.0) > 1e-6 ? params.rate : effectSpeed.rate)
                self.player.isMuted = effectSpeed.muteAudio
                self.isPlaying = true
                if let initialFreeze = mapper.freezeSegment(
                    at: capturedTime,
                    excluding: self.triggeredFreezeIDs
                ) {
                    self.currentTime = initialFreeze.sourceTime
                    self.lastObservedPlaybackTime = initialFreeze.sourceTime
                    self.triggerFreezeHold(for: initialFreeze)
                } else {
                    self.player.playImmediately(atRate: effectiveRate)
                    self.cameraPlayer?.rate = effectiveRate
                }
            }
        }
    }

    func pause() {
        shouldResumePlaybackAfterSeek = false
        cancelFreezeHold()
        candidatePreviewTask?.cancel()
        playbackGeneration &+= 1
        player.pause()
        cameraPlayer?.pause()
        isPlaying = false
    }

    /// Keeps both players at the speed of the part being played. One that stopped by itself
    /// stays stopped. Muting the player leaves the tracks' own mix alone.
    private func applyPlaybackSpeed(at time: TimeInterval, timelineRate: Double = 1.0) {
        let speed = cachedSpeedMap.speed(atSourceTime: time)
        let rate = Float(abs(timelineRate - 1.0) > 1e-6 ? timelineRate : speed.rate)
        if player.isMuted != speed.muteAudio { player.isMuted = speed.muteAudio }
        if player.rate != 0 && abs(player.rate - rate) > 0.01 {
            player.rate = rate
        }
        if let cameraPlayer, cameraPlayer.rate != 0 && abs(cameraPlayer.rate - rate) > 0.01 {
            cameraPlayer.rate = rate
        }
    }

    func seek(to time: TimeInterval, exact: Bool = true) {
        let wasHoldingFreeze = isHoldingFreezeFrame
        cancelFreezeHold()
        if isPlaying && (wasHoldingFreeze || shouldResumePlaybackAfterSeek) {
            shouldResumePlaybackAfterSeek = true
        }
        let clamped = max(0, min(duration, time))
        let adjusted = skipTrimRegions(from: clamped)
        playbackGeneration &+= 1
        currentTime = adjusted
        lastObservedPlaybackTime = adjusted
        triggeredFreezeIDs.removeAll()
        syncLivePlaybackPitch(at: adjusted)
        seekCamera(to: adjusted)
        seekCoalescer?.requestSeek(to: adjusted, exact: exact)
    }

    /// Coalesced approximate seek for interactive scrubbing/dragging.
    func scrub(to time: TimeInterval) {
        seek(to: time, exact: false)
    }

    /// Past the end of a shorter camera video, its last frame stays.
    private func cameraTime(for time: TimeInterval) -> TimeInterval {
        guard let duration = cameraPlayer?.currentItem?.duration, duration.isNumeric else { return time }
        return min(time, max(0, duration.seconds - 0.05))
    }

    private func seekCamera(to time: TimeInterval) {
        guard let cameraPlayer else { return }
        isCameraSeeking = true
        cameraPlayer.seek(
            to: CMTime(seconds: cameraTime(for: time), preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        ) { [weak self] finished in
            // A newer seek interrupts this one and is still running.
            guard finished else { return }
            Task { @MainActor in self?.isCameraSeeking = false }
        }
    }

    private func correctCameraDrift(at time: TimeInterval) {
        guard let cameraPlayer, !isCameraSeeking else { return }
        let target = cameraTime(for: time)
        let rate = timelineMap.playbackParameters(at: time).rate
        // The same delay in reading the clocks spans more of the video at a higher speed.
        guard abs(cameraPlayer.currentTime().seconds - target) > 0.08 * max(1, rate) else { return }
        seekCamera(to: target)
        // It stops by itself at its end, which may come before the recording's.
        if target == time { cameraPlayer.rate = Float(rate) }
    }

    /// Steps backward or forward by a single video frame (`←` / `→`).
    func stepFrame(forward: Bool) {
        if isPlaying { pause() }
        let frameDuration = 1.0 / max(1.0, nominalFrameRate)
        let delta = forward ? frameDuration : -frameDuration
        let target = max(0, min(duration, currentTime + delta))
        seek(to: target, exact: true)
    }

    /// `currentTime` on the edited timeline, so it never exceeds `project.effectiveDuration`.
    var effectiveCurrentTime: TimeInterval {
        cachedSpeedMap.effectiveTime(forSourceTime: currentTime)
    }

    /// Jumps backward or forward by `delta` seconds (`⇧←` / `⇧→`).
    func jumpSeconds(_ delta: TimeInterval) {
        if isPlaying { pause() }
        let target = max(0, min(duration, currentTime + delta))
        seek(to: target, exact: true)
    }

    /// Issues a final frame-accurate seek at `currentTime` if the most recent
    /// interactive seek used approximate tolerance.
    func commitExactSeekIfNeeded() {
        guard let seekCoalescer, !seekCoalescer.lastRequestedExact else { return }
        seek(to: currentTime, exact: true)
    }

    private func cancelFreezeHold() {
        freezeHoldTask?.cancel()
        freezeHoldTask = nil
        isHoldingFreezeFrame = false
    }

    private func triggerTerminalFreezeIfNeeded(mapper: TimelineMap) -> Bool {
        let pendingFreeze = mapper.crossedFreezeSegment(
            from: lastObservedPlaybackTime,
            to: effectiveEndTime,
            excluding: triggeredFreezeIDs
        ) ?? mapper.freezeSegment(
            at: effectiveEndTime,
            excluding: triggeredFreezeIDs
        )
        guard let pendingFreeze else { return false }
        currentTime = pendingFreeze.sourceTime
        lastObservedPlaybackTime = pendingFreeze.sourceTime
        triggerFreezeHold(for: pendingFreeze)
        return true
    }

    private func triggerFreezeHold(for segment: FreezeFrameSegment) {
        freezeHoldTask?.cancel()
        freezeHoldTask = nil
        seekCoalescer?.cancelPending()
        triggeredFreezeIDs.insert(segment.id)
        isHoldingFreezeFrame = true
        player.pause()
        cameraPlayer?.pause()
        let holdGeneration = playbackGeneration
        let holdDuration = max(0.05, segment.duration)
        let targetCMTime = CMTime(seconds: segment.sourceTime, preferredTimescale: 600)

        freezeHoldTask = Task { [weak self, weak player = self.player] in
            if let player {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    player.seek(
                        to: targetCMTime,
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    ) { _ in
                        continuation.resume()
                    }
                }
            }
            do {
                guard !Task.isCancelled, let self, self.isPlaying, self.playbackGeneration == holdGeneration else {
                    return
                }
                self.currentTime = segment.sourceTime
                self.lastObservedPlaybackTime = segment.sourceTime
                self.seekRevision &+= 1
            }

            try? await Task.sleep(for: .seconds(holdDuration))
            guard !Task.isCancelled, let self, !self.isShutDown, self.isPlaying, self.playbackGeneration == holdGeneration else {
                return
            }
            let mapper = self.timelineMap
            if let nextSameTimeFreeze = mapper.freezeSegment(
                at: segment.sourceTime,
                excluding: self.triggeredFreezeIDs
            ) {
                self.currentTime = nextSameTimeFreeze.sourceTime
                self.lastObservedPlaybackTime = nextSameTimeFreeze.sourceTime
                self.triggerFreezeHold(for: nextSameTimeFreeze)
                return
            }
            let resumeTarget = self.skipTrimRegions(from: segment.sourceTime)
            if resumeTarget >= self.effectiveEndTime - 0.03 {
                if self.triggerTerminalFreezeIfNeeded(mapper: mapper) {
                    return
                }
                self.pause()
                self.currentTime = self.effectiveEndTime
                return
            }
            if resumeTarget - segment.sourceTime > 0.05 {
                if let exitFreeze = mapper.freezeSegment(
                    at: resumeTarget,
                    excluding: self.triggeredFreezeIDs
                ) {
                    self.currentTime = exitFreeze.sourceTime
                    self.lastObservedPlaybackTime = exitFreeze.sourceTime
                    self.triggerFreezeHold(for: exitFreeze)
                    return
                }
                let resumeCMTime = CMTime(seconds: resumeTarget, preferredTimescale: 600)
                if let player {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        player.seek(
                            to: resumeCMTime,
                            toleranceBefore: .zero,
                            toleranceAfter: .zero
                        ) { _ in
                            continuation.resume()
                        }
                    }
                }
                guard !Task.isCancelled, !self.isShutDown, self.isPlaying, self.playbackGeneration == holdGeneration else {
                    return
                }
                self.isHoldingFreezeFrame = false
                self.currentTime = resumeTarget
                self.lastObservedPlaybackTime = resumeTarget
                self.seekRevision &+= 1
                let resumeMapper = self.timelineMap
                let resumeParams = resumeMapper.playbackParameters(at: resumeTarget)
                self.syncLivePlaybackPitch(at: resumeTarget, mapper: resumeMapper, precomputedParams: resumeParams)
                let targetRate = Float(resumeParams.rate)
                self.player.playImmediately(atRate: targetRate)
                self.cameraPlayer?.rate = targetRate
                return
            }
            self.isHoldingFreezeFrame = false
            self.currentTime = segment.sourceTime
            self.lastObservedPlaybackTime = segment.sourceTime
            let params = mapper.playbackParameters(at: segment.sourceTime)
            self.syncLivePlaybackPitch(at: segment.sourceTime, mapper: mapper, precomputedParams: params)
            let rate = Float(params.rate)
            self.player.playImmediately(atRate: rate)
            self.cameraPlayer?.rate = rate
        }
    }

    // MARK: - Silences

    private(set) var isDetectingSilences: Bool {
        get { audioSlice.isDetectingSilences }
        set { audioSlice.isDetectingSilences = newValue }
    }

    /// Cuts out every long silence as one undo step.
    /// Returns how many were cut, not counting those already trimmed.
    @discardableResult
    func cutSilences() async -> Int {
        guard !isDetectingSilences, !isExporting, !isShutDown, !Task.isCancelled else { return 0 }
        isDetectingSilences = true
        defer { isDetectingSilences = false }

        let snapshot = project
        let silenceKey = Self.makeSilenceCacheKey(for: snapshot)
        let normKey = Self.makeNormalizationCacheKey(for: snapshot)

        let silences: [TrimRegion]
        if let cached = cachedSilenceEntry, cached.key == silenceKey {
            silences = cached.regions
        } else if let task = unifiedAudioTask, inFlightUnifiedSilenceKey == silenceKey {
            await task.value
            guard !Task.isCancelled, !isShutDown, !isExporting,
                  Self.makeSilenceCacheKey(for: project) == silenceKey else { return 0 }
            if let cached = cachedSilenceEntry, cached.key == silenceKey {
                silences = cached.regions
            } else {
                do {
                    unifiedAudioPassCount += 1
                    let result = try await UnifiedAudioAnalyzer.analyze(
                        url: snapshot.sourceVideoURL,
                        options: UnifiedAudioAnalysisOptions(
                            audioTracks: snapshot.audioTracks,
                            waveformBucketCount: 0,
                            keptRanges: nil,
                            silenceConfig: .default,
                            includeWaveform: false,
                            includeNormalization: false,
                            includeSilence: true,
                            includeRMSEnvelope: false
                        )
                    )
                    guard !Task.isCancelled, !isShutDown,
                          Self.makeSilenceCacheKey(for: project) == silenceKey else { return 0 }
                    silences = result.silenceRegions
                    cachedSilenceEntry = CachedSilenceEntry(key: silenceKey, regions: silences)
                } catch {
                    if !Task.isCancelled {
                        NSLog("[Capso] Failed to detect silences: %@", String(describing: error))
                    }
                    return 0
                }
            }
        } else {
            do {
                let wantWaveform = waveformData.isEmpty
                let wantNorm = cachedNormalizationEntry?.key != normKey
                unifiedAudioPassCount += 1
                let result = try await UnifiedAudioAnalyzer.analyze(
                    url: snapshot.sourceVideoURL,
                    options: UnifiedAudioAnalysisOptions(
                        audioTracks: snapshot.audioTracks,
                        waveformBucketCount: wantWaveform ? 240 : 0,
                        keptRanges: wantNorm ? snapshot.audibleRanges : nil,
                        silenceConfig: .default,
                        includeWaveform: wantWaveform,
                        includeNormalization: wantNorm,
                        includeSilence: true,
                        includeRMSEnvelope: false
                    )
                )
                guard !Task.isCancelled, !isShutDown else { return 0 }
                silences = result.silenceRegions
                if wantWaveform, !result.waveform.isEmpty, waveformData.isEmpty,
                   SourceFileVersionKey(url: project.sourceVideoURL) == silenceKey.sourceFile {
                    waveformData = result.waveform
                    refreshDisplayedWaveformAmplitudes()
                }
                if wantNorm, Self.makeNormalizationCacheKey(for: project) == normKey {
                    cachedNormalizationEntry = CachedNormalizationEntry(key: normKey, plan: result.normalizationPlan)
                    cacheNormalizationPlanInStore(result.normalizationPlan, for: snapshot)
                    if project.normalizeAudio {
                        normalizationPlan = result.normalizationPlan
                        isAnalyzingNormalization = false
                        applyAudioMixToPlayer()
                        refreshDisplayedWaveformAmplitudes()
                    }
                }
                guard Self.makeSilenceCacheKey(for: project) == silenceKey else { return 0 }
                cachedSilenceEntry = CachedSilenceEntry(key: silenceKey, regions: silences)
            } catch {
                if !Task.isCancelled {
                    NSLog("[Capso] Failed to detect silences: %@", String(describing: error))
                }
                return 0
            }
        }
        // The project may have been edited, shut down, cancelled, or an export started in the meantime.
        guard !Task.isCancelled, !isShutDown, !isExporting,
              Self.makeSilenceCacheKey(for: project) == silenceKey else { return 0 }

        let kept = TrimRegion.keptRanges(duration: duration, removing: project.trimRegions)
        let added = silences.filter { silence in
            kept.contains { min($0.end, silence.endTime) - max($0.start, silence.startTime) > 0.01 }
        }
        guard !added.isEmpty else { return 0 }
        let merged = Self.mergingTrims(project.trimRegions, with: added, duration: duration)
        let remaining = TrimRegion.keptRanges(duration: duration, removing: merged).reduce(0) { $0 + $1.duration }
        guard remaining >= SilenceDetector.minimumRemainingDuration else { return 0 }

        mutateProject { $0.trimRegions = merged }
        if selectedCutRegion == nil { selectedCutRegionID = nil }
        if skipTrimRegions(from: currentTime) != currentTime { seek(to: currentTime) }
        return added.count
    }

    /// Joins regions that overlap or touch. A joined region keeps the id of an existing one.
    private static func mergingTrims(
        _ existing: [TrimRegion], with added: [TrimRegion], duration: TimeInterval
    ) -> [TrimRegion] {
        let existingIDs = Set(existing.map(\.id))
        var merged: [TrimRegion] = []
        for var region in (existing + added).sorted(by: { $0.startTime < $1.startTime }) {
            region.endTime = min(region.endTime, duration)
            guard region.endTime > region.startTime else { continue }
            guard let last = merged.last, region.startTime <= last.endTime + 0.01 else {
                merged.append(region)
                continue
            }
            merged[merged.count - 1] = TrimRegion(
                id: existingIDs.contains(last.id) ? last.id : region.id,
                startTime: last.startTime,
                endTime: max(last.endTime, region.endTime)
            )
        }
        return merged
    }

    // MARK: - Selection Management

    var selectedCutRegionID: UUID? {
        get { timelineSlice.selectedCutRegionID }
        set { timelineSlice.selectedCutRegionID = newValue }
    }
    var selectedEffectSegmentID: UUID? {
        get { timelineSlice.selectedEffectSegmentID }
        set { timelineSlice.selectedEffectSegmentID = newValue }
    }
    var selectedSpeedSegmentID: UUID? {
        get { timelineSlice.selectedSpeedSegmentID }
        set { timelineSlice.selectedSpeedSegmentID = newValue }
    }
    var selectedFreezeSegmentID: UUID? {
        get { timelineSlice.selectedFreezeSegmentID }
        set { timelineSlice.selectedFreezeSegmentID = newValue }
    }
    var selectedSubtitleCueID: UUID? {
        get { captionSlice.selectedSubtitleCueID }
        set { captionSlice.selectedSubtitleCueID = newValue }
    }
    var isCropModeActive: Bool {
        get { canvasSlice.isCropModeActive }
        set { canvasSlice.isCropModeActive = newValue }
    }

    var selectedCutRegion: TrimRegion? {
        timelineSlice.selectedCutRegion
    }

    var selectedEffectSegment: RecordingEffectSegment? {
        timelineSlice.selectedEffectSegment
    }

    var selectedZoomSegment: ZoomSegment? {
        timelineSlice.selectedZoomSegment
    }

    var selectedSpeedSegment: SpeedSegment? {
        timelineSlice.selectedSpeedSegment
    }

    var selectedFreezeSegment: FreezeFrameSegment? {
        timelineSlice.selectedFreezeSegment
    }

    func clearSelection() {
        selectedCutRegionID = nil
        selectedEffectSegmentID = nil
        selectedSpeedSegmentID = nil
        selectedFreezeSegmentID = nil
        selectedSubtitleCueID = nil
    }

    private func selectTimelineItem(_ id: UUID?, tab: InspectorTab, assign: (UUID?) -> Void) {
        clearSelection()
        assign(id)
        if id != nil { selectedInspectorTab = tab }
    }

    func selectCut(_ id: UUID?) {
        selectTimelineItem(id, tab: .effects) { selectedCutRegionID = $0 }
    }

    func selectEffect(_ id: UUID?) {
        clearSelection()
        selectedEffectSegmentID = id
        if let id, let segment = project.effectSegments.first(where: { $0.id == id }) {
            isCropModeActive = false
            selectedInspectorTab = segment.kind == .htmlOverlay ? .motion : .effects
        }
    }

    func selectSpeed(_ id: UUID?) {
        selectTimelineItem(id, tab: .effects) { selectedSpeedSegmentID = $0 }
    }

    func selectFreeze(_ id: UUID?) {
        selectTimelineItem(id, tab: .effects) { selectedFreezeSegmentID = $0 }
    }

    func selectSubtitleCue(_ id: UUID?) {
        selectTimelineItem(id, tab: .subtitles) { selectedSubtitleCueID = $0 }
    }

    // MARK: - Markers

    func addMarker(at time: TimeInterval, label: String = "") {
        recordUndoSnapshot()
        let clamped = max(0, min(duration, time))
        var name = label
        if project.ownsSourceFile, name.isEmpty {
            let names = Set(project.markers.map(\.label))
            var index = names.count + 1
            while names.contains(String(localized: "Marker \(index)")) { index += 1 }
            name = String(localized: "Marker \(index)")
        }
        let marker = RecordingMarker(time: clamped, label: name)
        project.markers.append(marker)
        project.markers.sort { $0.time < $1.time }
    }

    func removeMarker(id: UUID) {
        recordUndoSnapshot()
        project.markers.removeAll { $0.id == id }
    }

    // MARK: - Trim & Cut

    private func rebuildTrimCache() {
        rebuildTrimCacheCount += 1
        let sorted = project.trimRegions.sorted { $0.startTime < $1.startTime }

        // Merge overlapping/adjacent trim intervals for O(log R) `skipTrimRegions` queries.
        var merged: [(start: TimeInterval, end: TimeInterval)] = []
        merged.reserveCapacity(sorted.count)
        for region in sorted where region.endTime > region.startTime {
            if let last = merged.last, region.startTime <= last.end {
                if region.endTime > last.end {
                    merged[merged.count - 1].end = region.endTime
                }
            } else {
                merged.append((start: region.startTime, end: region.endTime))
            }
        }
        mergedTrimRanges = merged
        mergedTrimRangesSnapshot = merged

        var start: TimeInterval = 0
        var end: TimeInterval = duration
        for region in sorted {
            if region.startTime < 0.01 && region.endTime > start {
                start = region.endTime
            }
            if region.endTime >= duration - 0.01 && region.startTime < end {
                end = region.startTime
            }
        }
        if effectiveStartTime != start {
            effectiveStartTime = start
        }
        if effectiveEndTime != end {
            effectiveEndTime = end
        }
        let cuts = sorted.filter { $0.startTime > 0.01 && $0.endTime < duration - 0.01 }
        let cutsChanged = timelineCuts.count != cuts.count || zip(timelineCuts, cuts).contains { lhs, rhs in
            lhs.id != rhs.id || lhs.startTime != rhs.startTime || lhs.endTime != rhs.endTime
        }
        if cutsChanged {
            timelineCuts = cuts
        }
    }

    static func movedSegmentRange(
        start: TimeInterval,
        end: TimeInterval,
        to newStart: TimeInterval,
        bounds: (lower: TimeInterval, upper: TimeInterval)
    ) -> (start: TimeInterval, end: TimeInterval)? {
        let dur = max(0, end - start)
        let maxStart = max(bounds.lower, bounds.upper - dur)
        let clamped = max(bounds.lower, min(maxStart, newStart))
        let clampedEnd = clamped + dur
        guard abs(start - clamped) > 1e-9 || abs(end - clampedEnd) > 1e-9 else { return nil }
        return (clamped, clampedEnd)
    }

    private static func resizedSegmentRange(
        start: TimeInterval,
        end: TimeInterval,
        newStart: TimeInterval?,
        newEnd: TimeInterval?,
        minDuration: TimeInterval,
        bounds: (lower: TimeInterval, upper: TimeInterval)
    ) -> (start: TimeInterval, end: TimeInterval)? {
        var nextStart = start
        var nextEnd = end
        if let newStart {
            nextStart = max(bounds.lower, min(nextEnd - minDuration, newStart))
        }
        if let newEnd {
            nextEnd = min(bounds.upper, max(nextStart + minDuration, newEnd))
        }
        guard abs(start - nextStart) > 1e-9 || abs(end - nextEnd) > 1e-9 else { return nil }
        return (nextStart, nextEnd)
    }

    private func applyTrimRegionsMutation(_ updated: [TrimRegion], exact: Bool) {
        recordUndoSnapshot()
        isInteractiveTrimEdit = !exact
        project.trimRegions = updated
        isInteractiveTrimEdit = false
        if exact {
            flushDeferredCursorTimelineRebuildIfNeeded()
        }
    }

    private func setBoundaryTrim(isHead: Bool, to time: TimeInterval, exact: Bool) {
        let totalDuration = duration
        let clamped = max(0, min(time, totalDuration))
        let matchesBoundary: (TrimRegion) -> Bool = isHead
            ? { $0.startTime < 0.01 }
            : { $0.endTime >= totalDuration - 0.01 }
        let existingIndices = project.trimRegions.indices.filter { matchesBoundary(project.trimRegions[$0]) }
        let targetRange: (start: TimeInterval, end: TimeInterval)? = if isHead {
            time > 0.01 ? (0, clamped) : nil
        } else {
            time < totalDuration - 0.01 ? (clamped, totalDuration) : nil
        }
        let needsSeek = isHead ? (currentTime < time) : (currentTime > time)

        if let target = targetRange {
            if existingIndices.count == 1 {
                let existing = project.trimRegions[existingIndices[0]]
                if abs(existing.startTime - target.start) <= 1e-9 && abs(existing.endTime - target.end) <= 1e-9 {
                    if exact { flushDeferredCursorTimelineRebuildIfNeeded() }
                    if needsSeek { seek(to: time, exact: exact) }
                    return
                }
            }
            let reusedID = existingIndices.first.map { project.trimRegions[$0].id } ?? UUID()
            var updated = project.trimRegions
            let replacement = TrimRegion(id: reusedID, startTime: target.start, endTime: target.end)
            if existingIndices.count == 1 {
                updated[existingIndices[0]] = replacement
            } else {
                updated.removeAll(where: matchesBoundary)
                updated.append(replacement)
            }
            applyTrimRegionsMutation(updated, exact: exact)
        } else if !existingIndices.isEmpty {
            var updated = project.trimRegions
            updated.removeAll(where: matchesBoundary)
            applyTrimRegionsMutation(updated, exact: exact)
        } else if exact {
            flushDeferredCursorTimelineRebuildIfNeeded()
        }

        if needsSeek {
            seek(to: time, exact: exact)
        }
    }

    func setHeadTrim(to time: TimeInterval, exact: Bool = true) {
        setBoundaryTrim(isHead: true, to: time, exact: exact)
    }

    func setTailTrim(to time: TimeInterval, exact: Bool = true) {
        setBoundaryTrim(isHead: false, to: time, exact: exact)
    }

    func removeTrimRegion(id: UUID) {
        guard project.trimRegions.contains(where: { $0.id == id }) else { return }
        recordUndoSnapshot()
        var updated = project.trimRegions
        updated.removeAll { $0.id == id }
        project.trimRegions = updated
        if selectedCutRegionID == id { selectedCutRegionID = nil }
    }

    func addCut(at time: TimeInterval) {
        let dur = min(1.0, duration - time)
        guard dur > 0.2 else { return }
        addTrimRegion(start: time, end: time + dur)
    }

    func addTrimRegion(start: TimeInterval, end: TimeInterval) {
        let clampedStart = max(0, min(duration, start))
        let clampedEnd = max(clampedStart, min(duration, end))
        guard clampedEnd - clampedStart > 0.05 else { return }
        recordUndoSnapshot()
        let region = TrimRegion(startTime: clampedStart, endTime: clampedEnd)
        project.trimRegions.append(region)
        selectCut(region.id)
        if currentTime >= region.startTime && currentTime < region.endTime {
            seek(to: region.endTime)
        }
    }

    func moveCutRegion(id: UUID, to newStart: TimeInterval, exact: Bool = true) {
        guard let index = project.trimRegions.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.trimRegions[index]
        guard let moved = Self.movedSegmentRange(
            start: existing.startTime,
            end: existing.endTime,
            to: newStart,
            bounds: (0, duration)
        ) else {
            if exact { flushDeferredCursorTimelineRebuildIfNeeded() }
            if currentTime >= existing.startTime && currentTime < existing.endTime {
                seek(to: existing.endTime, exact: exact)
            }
            return
        }
        var updated = project.trimRegions
        updated[index].startTime = moved.start
        updated[index].endTime = moved.end
        applyTrimRegionsMutation(updated, exact: exact)
        if currentTime >= moved.start && currentTime < moved.end {
            seek(to: moved.end, exact: exact)
        }
    }

    func resizeCutRegion(
        id: UUID,
        newStart: TimeInterval? = nil,
        newEnd: TimeInterval? = nil,
        exact: Bool = true
    ) {
        guard let index = project.trimRegions.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.trimRegions[index]
        guard let resized = Self.resizedSegmentRange(
            start: existing.startTime,
            end: existing.endTime,
            newStart: newStart,
            newEnd: newEnd,
            minDuration: 0.2,
            bounds: (0, duration)
        ) else {
            if exact { flushDeferredCursorTimelineRebuildIfNeeded() }
            return
        }
        var updated = project.trimRegions
        updated[index].startTime = resized.start
        updated[index].endTime = resized.end
        applyTrimRegionsMutation(updated, exact: exact)
    }

    func skipTrimRegions(from time: TimeInterval) -> TimeInterval {
        guard !mergedTrimRanges.isEmpty else { return min(time, duration) }
        // Binary search for the first merged trim interval with end > time.
        var lo = 0
        var hi = mergedTrimRanges.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if mergedTrimRanges[mid].end <= time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        guard lo < mergedTrimRanges.count else { return min(time, duration) }
        let candidate = mergedTrimRanges[lo]
        if time >= candidate.start && time < candidate.end {
            return min(candidate.end, duration)
        }
        return min(time, duration)
    }

    // MARK: - Speed & Freeze Frame Segments

    func addSpeedSegment(at time: TimeInterval, rate: Double) {
        let clampedStart = max(0, min(duration - 0.3, time))
        let dur = min(3.0, duration - clampedStart)
        guard dur >= 0.3 else { return }
        recordUndoSnapshot()
        let clampedRate = max(SpeedSegment.minRate, min(SpeedSegment.maxRate, rate))
        let segment = SpeedSegment(
            startTime: clampedStart,
            endTime: clampedStart + dur,
            rate: clampedRate,
            preservesPitch: true
        )
        project.speedSegments.append(segment)
        project.speedSegments.sort { $0.startTime < $1.startTime }
        selectSpeed(segment.id)
    }

    func moveSpeedSegment(id: UUID, to newStart: TimeInterval) {
        guard let idx = project.speedSegments.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.speedSegments[idx]
        guard let moved = Self.movedSegmentRange(
            start: existing.startTime,
            end: existing.endTime,
            to: newStart,
            bounds: (0, duration)
        ) else { return }
        recordUndoSnapshot()
        project.speedSegments[idx].startTime = moved.start
        project.speedSegments[idx].endTime = moved.end
    }

    func resizeSpeedSegment(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        guard let idx = project.speedSegments.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.speedSegments[idx]
        guard let resized = Self.resizedSegmentRange(
            start: existing.startTime,
            end: existing.endTime,
            newStart: newStart,
            newEnd: newEnd,
            minDuration: 0.25,
            bounds: (0, duration)
        ) else { return }
        recordUndoSnapshot()
        project.speedSegments[idx].startTime = resized.start
        project.speedSegments[idx].endTime = resized.end
    }

    func setSpeedRate(id: UUID, rate: Double) {
        guard let idx = project.speedSegments.firstIndex(where: { $0.id == id }) else { return }
        let clamped = max(SpeedSegment.minRate, min(SpeedSegment.maxRate, rate))
        guard abs(project.speedSegments[idx].rate - clamped) > 1e-9 else { return }
        recordUndoSnapshot()
        project.speedSegments[idx].rate = clamped
    }

    func setSpeedPreservesPitch(id: UUID, preservesPitch: Bool) {
        guard let idx = project.speedSegments.firstIndex(where: { $0.id == id }) else { return }
        guard project.speedSegments[idx].preservesPitch != preservesPitch else { return }
        recordUndoSnapshot()
        project.speedSegments[idx].preservesPitch = preservesPitch
    }

    func removeSpeedSegment(id: UUID) {
        recordUndoSnapshot()
        project.speedSegments.removeAll { $0.id == id }
        if selectedSpeedSegmentID == id { selectedSpeedSegmentID = nil }
    }

    func addFreezeFrame(at time: TimeInterval, duration holdDuration: TimeInterval = 2.0) {
        guard duration > 0 else { return }
        recordUndoSnapshot()
        let clamped = max(0, min(duration, time))
        let segment = FreezeFrameSegment(sourceTime: clamped, duration: max(0.25, min(10.0, holdDuration)))
        project.freezeFrameSegments.append(segment)
        project.freezeFrameSegments.sort { $0.sourceTime < $1.sourceTime }
        selectFreeze(segment.id)
    }

    func moveFreezeFrame(id: UUID, to newSourceTime: TimeInterval) {
        guard let idx = project.freezeFrameSegments.firstIndex(where: { $0.id == id }) else { return }
        let clamped = max(0, min(duration, newSourceTime))
        guard abs(project.freezeFrameSegments[idx].sourceTime - clamped) > 1e-9 else { return }
        recordUndoSnapshot()
        project.freezeFrameSegments[idx].sourceTime = clamped
    }

    func setFreezeDuration(id: UUID, duration holdDuration: TimeInterval) {
        guard let idx = project.freezeFrameSegments.firstIndex(where: { $0.id == id }) else { return }
        let clamped = max(0.25, min(10.0, holdDuration))
        guard abs(project.freezeFrameSegments[idx].duration - clamped) > 1e-9 else { return }
        recordUndoSnapshot()
        project.freezeFrameSegments[idx].duration = clamped
    }

    func removeFreezeFrame(id: UUID) {
        recordUndoSnapshot()
        project.freezeFrameSegments.removeAll { $0.id == id }
        if selectedFreezeSegmentID == id { selectedFreezeSegmentID = nil }
    }

    // MARK: - Timeline Effects

    private func appendEffectSegment(
        at time: TimeInterval,
        defaultDuration: TimeInterval = 3.0,
        clampStart: Bool = false,
        payload: RecordingEffectPayload
    ) {
        let start = clampStart ? max(0, min(duration - 0.5, time)) : time
        let dur = min(defaultDuration, duration - start)
        guard clampStart ? (dur >= 0.5) : (dur > 0.5) else { return }
        recordUndoSnapshot()
        let segment = RecordingEffectSegment(startTime: start, endTime: start + dur, payload: payload)
        project.effectSegments.append(segment)
        selectEffect(segment.id)
    }

    func addZoomSegment(at time: TimeInterval) {
        appendEffectSegment(at: time, payload: .zoom(ZoomEffectPayload(zoomLevel: 1.5, focusMode: .followCursor)))
    }

    func addBlurEffect(at time: TimeInterval) {
        appendEffectSegment(at: time, payload: .blur(BlurEffectPayload()))
    }

    /// Uses the first free stretch at or after `time`, as speed segments can't overlap.
    func addSpeedSegment(at time: TimeInterval) {
        let others = project.effectSegments.speedSegments
        var start = max(0, time)
        for other in others where other.endTime > start && other.startTime < start + 0.5 {
            start = other.endTime
        }
        let next = others.first { $0.startTime >= start }?.startTime ?? duration
        let end = min(start + 3.0, next, duration)
        guard end - start >= 0.5 else { return }
        let segment = RecordingEffectSegment(startTime: start, endTime: end, payload: .speed(SpeedEffectPayload()))
        mutateProject { $0.effectSegments.append(segment) }
        selectEffect(segment.id)
    }

    func addSpotlightEffect(at time: TimeInterval) {
        appendEffectSegment(at: time, payload: .spotlight(SpotlightEffectPayload()))
    }

    func addMotion3DEffect(at time: TimeInterval) {
        appendEffectSegment(at: time, payload: .motion3d(Motion3DEffectPayload()))
    }

    func addStickerEffect(
        at time: TimeInterval,
        assetIdentifier: String = "badge.star",
        customImagePath: String? = nil
    ) {
        appendEffectSegment(
            at: time,
            payload: .sticker(StickerEffectPayload(assetIdentifier: assetIdentifier, customImagePath: customImagePath))
        )
    }

    func addHTMLOverlay(template: BuiltInMotionTemplate, at time: TimeInterval) {
        appendEffectSegment(
            at: time,
            defaultDuration: template.defaultDuration,
            clampStart: true,
            payload: .htmlOverlay(template.makeDefaultPayload())
        )
    }

    func addCustomHTMLOverlay(
        html: String,
        templateID: String,
        schema: [HTMLParamSchema],
        at time: TimeInterval
    ) {
        let payload = HTMLOverlayPayload(
            templateID: templateID,
            customHTMLContent: html,
            parameters: HTMLMotionContract.defaultParameters(from: schema),
            rect: NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        )
        appendEffectSegment(at: time, defaultDuration: 3.5, clampStart: true, payload: .htmlOverlay(payload))
    }

    @ObservationIgnored private var customParamSchemaCache: [String: [HTMLParamSchema]] = [:]
    @ObservationIgnored private var customParamSchemaOrder: [String] = []

    func paramSchema(for payload: HTMLOverlayPayload) -> [HTMLParamSchema] {
        if let customHTML = payload.nonBlankCustomHTML {
            let parsed: [HTMLParamSchema]
            if let cached = customParamSchemaCache[customHTML] {
                parsed = cached
            } else {
                parsed = (try? HTMLMotionContract.parseSchema(from: customHTML)) ?? []
                customParamSchemaCache[customHTML] = parsed
                customParamSchemaOrder.append(customHTML)
                if customParamSchemaOrder.count > 16 {
                    let evicted = customParamSchemaOrder.removeFirst()
                    customParamSchemaCache.removeValue(forKey: evicted)
                }
            }
            if project.ownsSourceFile || !parsed.isEmpty { return parsed }
        }
        return BuiltInMotionTemplates.schema(forTemplateID: payload.templateID)
    }

    // MARK: - Auto-zoom

    /// True when the project has cursor telemetry available for auto-detection.
    var canAutoZoom: Bool {
        cursorSlice.cursorTelemetryURL != nil
    }

    /// Render a software cursor only when this project is meant to show a
    /// cursor and telemetry exists to drive it.
    var shouldRenderCursorOverlay: Bool {
        if _telemetryLoadCompleted {
            return cursorSlice.showsCursor && _telemetrySnapshot != nil
        }
        return cursorSlice.showsCursor && cursorSlice.cursorTelemetryURL != nil
    }

    /// `nil` without telemetry, and when it has no events because the cursor never
    /// was on the recorded screen: there is no position to draw or follow then.
    @ObservationIgnored private lazy var cursorTelemetry: CursorTelemetryData? = {
        guard let url = project.cursorTelemetryURL,
              let data = try? CursorTelemetry.load(from: url), !data.events.isEmpty else { return nil }
        return data
    }()

    /// Replace all `.auto` zoom segments with a fresh batch from AutoZoomDetector.
    /// `.manual` segments (user-created) are preserved.
    /// Awaits any in-flight background telemetry load so auto-zoom never drops segments
    /// when invoked right after opening the editor, and runs detection off `@MainActor`.
    @discardableResult
    func autoZoom() async -> Int {
        guard let snapshot = await ensureTelemetrySnapshotLoaded() else {
            return 0
        }
        guard !Task.isCancelled else { return 0 }

        let expectedLoadGeneration = telemetryLoadGeneration
        let videoDuration = duration
        let detector = autoZoomDetector
        let work = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return [ZoomSegment]() }
            return detector(snapshot, videoDuration)
        }
        let suggested = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }

        guard !Task.isCancelled, telemetryLoadGeneration == expectedLoadGeneration else {
            return 0
        }

        return applyAutoZoomSegments(suggested)
    }

    private func applyAutoZoomSegments(_ suggested: [ZoomSegment]) -> Int {
        var updated = project.zoomSegments.filter { $0.source != .auto }
        updated.append(contentsOf: suggested)
        updated.sort { $0.startTime < $1.startTime }
        mutateProject { $0.zoomSegments = updated }

        if let selID = selectedEffectSegmentID,
           !project.effectSegments.contains(where: { $0.id == selID }) {
            selectedEffectSegmentID = nil
        }

        return suggested.count
    }

    func removeEffectSegment(id: UUID) {
        mutateProject { $0.effectSegments.removeAll { $0.id == id } }
        if selectedEffectSegmentID == id { selectedEffectSegmentID = nil }
    }

    /// Returns `false` when nothing on the timeline is selected.
    func removeSelectedSegment() -> Bool {
        if let cut = selectedCutRegion {
            removeTrimRegion(id: cut.id)
        } else if let segment = selectedEffectSegment {
            removeEffectSegment(id: segment.id)
        } else if let speed = selectedSpeedSegment {
            removeSpeedSegment(id: speed.id)
        } else if let freeze = selectedFreezeSegment {
            removeFreezeFrame(id: freeze.id)
        } else if let cueID = selectedSubtitleCueID {
            removeSubtitleCue(id: cueID)
        } else {
            return false
        }
        return true
    }

    /// How far a segment may reach. Speed segments stop at their neighbours.
    private func timelineLimits(for segment: RecordingEffectSegment) -> (lower: TimeInterval, upper: TimeInterval) {
        guard segment.kind == .speed else { return (0, duration) }
        let speeds = project.effectSegments.speedSegments
        guard let index = speeds.firstIndex(where: { $0.id == segment.id }) else { return (0, duration) }
        let previousEnd = speeds[..<index].map(\.endTime).max() ?? 0
        let nextStart = index + 1 < speeds.count ? speeds[index + 1].startTime : duration
        // Segments that already overlap are left where they are.
        return (min(previousEnd, segment.startTime), max(nextStart, segment.endTime))
    }

    func moveZoomSegment(id: UUID, to newStart: TimeInterval) {
        moveEffectSegment(id: id, to: newStart)
    }

    func moveEffectSegment(id: UUID, to newStart: TimeInterval) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.effectSegments[index]
        guard let moved = Self.movedSegmentRange(
            start: existing.startTime,
            end: existing.endTime,
            to: newStart,
            bounds: timelineLimits(for: existing)
        ) else { return }
        recordUndoSnapshot()
        project.effectSegments[index].startTime = moved.start
        project.effectSegments[index].endTime = moved.end
    }

    func resizeZoomSegment(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        resizeEffectSegment(id: id, newStart: newStart, newEnd: newEnd)
    }

    func resizeEffectSegment(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.effectSegments[index]
        guard let resized = Self.resizedSegmentRange(
            start: existing.startTime,
            end: existing.endTime,
            newStart: newStart,
            newEnd: newEnd,
            minDuration: 0.5,
            bounds: timelineLimits(for: existing)
        ) else { return }
        recordUndoSnapshot()
        project.effectSegments[index].startTime = resized.start
        project.effectSegments[index].endTime = resized.end
    }

    private func mutateEffectPayload(id: UUID, _ update: (inout RecordingEffectPayload) -> Void) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.effectSegments[index].payload
        var updated = existing
        update(&updated)
        guard updated != existing else { return }
        recordUndoSnapshot()
        project.effectSegments[index].payload = updated
    }

    func setZoomLevel(id: UUID, level: Double) {
        mutateEffectPayload(id: id) { payload in
            guard case .zoom(var zoom) = payload else { return }
            let clamped = max(1.25, min(5.0, level))
            guard abs(zoom.zoomLevel - clamped) > 1e-9 else { return }
            zoom.zoomLevel = clamped
            payload = .zoom(zoom)
        }
    }

    func setZoomFocusMode(id: UUID, mode: ZoomFocusMode) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .zoom(var payload) = project.effectSegments[index].payload else { return }
        guard payload.focusMode != mode else { return }
        recordUndoSnapshot()
        payload.focusMode = mode
        mutateProject { $0.effectSegments[index].payload = .zoom(payload) }
    }

    func setBlurRadius(id: UUID, radius: Double) {
        mutateEffectPayload(id: id) { payload in
            guard case .blur(var blur) = payload else { return }
            let clamped = max(2, min(48, radius))
            guard abs(blur.radius - clamped) > 1e-9 else { return }
            blur.radius = clamped
            payload = .blur(blur)
        }
    }

    /// Unified rect updater serving Blur, Spotlight, Sticker, and HTML Overlay regions.
    func setEffectRect(id: UUID, rect: NormalizedRect) {
        mutateEffectPayload(id: id) { payload in
            guard payload.regionRect != nil else { return }
            payload.regionRect = rect.clamped(minSize: 0.04)
        }
    }

    func setBlurRect(id: UUID, rect: NormalizedRect) {
        setEffectRect(id: id, rect: rect)
    }

    func updateSpeedRate(id: UUID, rate: Double) {
        updateSpeed(id: id) {
            $0.rate = rate
            $0.rate = $0.clampedRate
        }
    }

    func updateSpeedMuteAudio(id: UUID, muteAudio: Bool) {
        updateSpeed(id: id) { $0.muteAudio = muteAudio }
    }

    private func updateSpeed(id: UUID, _ update: (inout SpeedEffectPayload) -> Void) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .speed(var payload) = project.effectSegments[index].payload else { return }
        update(&payload)
        mutateProject { $0.effectSegments[index].payload = .speed(payload) }
    }

    func updateSpotlight(
        id: UUID,
        dimOpacity: Double? = nil,
        cornerRadius: Double? = nil,
        feather: Double? = nil
    ) {
        mutateEffectPayload(id: id) { payload in
            guard case .spotlight(var spotlight) = payload else { return }
            if let dimOpacity { spotlight.dimOpacity = max(0, min(0.95, dimOpacity)) }
            if let cornerRadius { spotlight.cornerRadius = max(0, min(80, cornerRadius)) }
            if let feather { spotlight.feather = max(0, min(60, feather)) }
            payload = .spotlight(spotlight)
        }
    }

    func updateMotion3D(
        id: UUID,
        tiltX: Double? = nil,
        tiltY: Double? = nil,
        pushScale: Double? = nil,
        easeIn: TimeInterval? = nil,
        easeOut: TimeInterval? = nil
    ) {
        mutateEffectPayload(id: id) { payload in
            guard case .motion3d(var motion) = payload else { return }
            if let tiltX { motion.tiltX = max(-25, min(25, tiltX)) }
            if let tiltY { motion.tiltY = max(-25, min(25, tiltY)) }
            if let pushScale { motion.pushScale = max(0.85, min(1.35, pushScale)) }
            if let easeIn { motion.easeIn = max(0.05, min(1.5, easeIn)) }
            if let easeOut { motion.easeOut = max(0.05, min(1.5, easeOut)) }
            payload = .motion3d(motion)
        }
    }

    // MARK: - Zoom

    /// Following the cursor takes a while to work out, so this lasts until the zooms or the
    /// cursor timeline change.
    @ObservationIgnored private var cachedZoomInterpolator: ZoomInterpolator?

    private var zoomInterpolator: ZoomInterpolator? {
        let segments = project.zoomSegments
        guard !segments.isEmpty else { return nil }
        if let cachedZoomInterpolator { return cachedZoomInterpolator }
        let interpolator = ZoomInterpolator(
            segments: segments, frameSize: project.videoSize, cursorTimeline: cursorTimeline
        )
        cachedZoomInterpolator = interpolator
        return interpolator
    }

    /// The zoom of the frame at the playhead.
    var currentZoomTransform: FrameTransform {
        guard let zoomInterpolator else { return .identity }
        let cursor = cursorTimeline?.position(at: currentTime)
        return zoomInterpolator.transform(at: currentTime, cursorPosition: cursor.map { (x: $0.x, y: $0.y) })
    }

    func updateSticker(
        id: UUID,
        assetIdentifier: String? = nil,
        customImagePath: String?? = nil,
        opacity: Double? = nil,
        fadeDuration: TimeInterval? = nil
    ) {
        mutateEffectPayload(id: id) { payload in
            guard case .sticker(var sticker) = payload else { return }
            if let assetIdentifier { sticker.assetIdentifier = assetIdentifier }
            if let customImagePath { sticker.customImagePath = customImagePath }
            if let opacity { sticker.opacity = max(0, min(1, opacity)) }
            if let fadeDuration { sticker.fadeDuration = max(0, min(1.5, fadeDuration)) }
            payload = .sticker(sticker)
        }
    }

    func setHTMLOverlayParameter(
        id: UUID,
        key: String,
        value: HTMLParamValue,
        coalescedOwner: UndoGroupOwner? = nil,
        idleCommitAfter: Duration? = nil
    ) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .htmlOverlay(var payload) = project.effectSegments[index].payload else { return }
        guard payload.parameters[key] != value else { return }
        if let coalescedOwner {
            beginOrContinueOwnedUndoGroup(coalescedOwner, idleCommitAfter: idleCommitAfter)
        } else {
            recordUndoSnapshot()
        }
        payload.parameters[key] = value
        project.effectSegments[index].payload = .htmlOverlay(payload)
    }

    // MARK: - Crop & Scene Presets

    func setCropRect(_ rect: NormalizedRect) {
        recordUndoSnapshot()
        project.cropRect = rect.clamped(minSize: 0.08)
    }

    func resetCrop() {
        recordUndoSnapshot()
        project.cropRect = nil
        isCropModeActive = false
    }

    func toggleCropMode() {
        isCropModeActive.toggle()
        if isCropModeActive {
            if project.cropRect == nil {
                project.cropRect = NormalizedRect(x: 0.08, y: 0.08, width: 0.84, height: 0.84)
            }
            selectedEffectSegmentID = nil
        }
    }

    func applyScenePreset(_ preset: ScenePreset) {
        recordUndoSnapshot()
        preset.apply(to: &project)
    }

    // MARK: - Subtitles, Bilingual Translation, Smart Cut & SRT

    var isTranscribing: Bool {
        get { captionSlice.isTranscribing }
        set { captionSlice.isTranscribing = newValue }
    }
    var transcriptionError: String? {
        get { captionSlice.transcriptionError }
        set { captionSlice.transcriptionError = newValue }
    }
    var transcriptionNeedsPermissionSettings: Bool {
        get { captionSlice.transcriptionNeedsPermissionSettings }
        set { captionSlice.transcriptionNeedsPermissionSettings = newValue }
    }
    var transcriptionLocaleID: String = LocalSpeechTranscriber.normalizedSpeechLocaleID(Locale.current.identifier)
    var transcriptionSource: SpeechTranscriptionSource = .auto
    var transcriptWords: [TranscriptWord] = []

    var isTranslatingSubtitles: Bool {
        get { captionSlice.isTranslatingSubtitles }
        set { captionSlice.isTranslatingSubtitles = newValue }
    }
    var translationError: String? {
        get { captionSlice.translationError }
        set { captionSlice.translationError = newValue }
    }
    var translationTargetLanguage: String = LanguagePreference.defaultTarget()

    var acousticCandidates: [AcousticCutCandidate] = []
    var isAnalyzingAcoustics: Bool = false
    var acousticAnalysisError: String?
    var acousticOptions = AcousticAnalysisOptions()
    var showingAcousticTrimSheet: Bool = false

    func openSpeechRecognitionSettings() {
        NSWorkspace.shared.open(PermissionKind.speechRecognition.settingsURL)
    }

    func startTranscription() {
        guard !isShutDown, !isTranscribing else { return }
        transcriptionTask?.cancel()
        transcriptionTask = Task { @MainActor [weak self] in
            await self?.transcribeAudio()
        }
    }

    func startTranslation() {
        guard !isShutDown, !isTranslatingSubtitles, !project.subtitleCues.isEmpty else { return }
        translationTask?.cancel()
        translationTask = Task { @MainActor [weak self] in
            await self?.translateSubtitles()
        }
    }

    func startAcousticAnalysis() {
        guard !isShutDown, !isAnalyzingAcoustics else { return }
        acousticAnalysisTask?.cancel()
        acousticAnalysisTask = Task { @MainActor [weak self] in
            await self?.analyzeAcousticCuts()
        }
    }

    private func runManagedOperation<T: Sendable>(
        registerCancel: ((@Sendable () -> Void)?) -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async -> Result<T, Error> {
        let work = Task<Result<T, Error>, Never> {
            do {
                return .success(try await operation())
            } catch {
                return .failure(error)
            }
        }
        registerCancel { work.cancel() }
        defer { registerCancel(nil) }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    func transcribeAudio() async {
        guard !isShutDown, !isTranscribing else { return }
        transcriptionGeneration &+= 1
        let generation = transcriptionGeneration
        let initialSubtitleRevision = subtitleCuesRevision
        isTranscribing = true
        transcriptionError = nil
        transcriptionNeedsPermissionSettings = false
        defer {
            if transcriptionGeneration == generation {
                isTranscribing = false
                transcriptionTask = nil
                cancelActiveTranscription = nil
            }
        }

        let permissionRequester = services.speechPermissionRequester
        let transcriber = services.speechTranscriber
        let sourceURL = project.sourceVideoURL
        let locale = Locale(identifier: transcriptionLocaleID)
        let source = transcriptionSource

        let outcome: Result<SpeechTranscriptionResult?, Error> = await runManagedOperation(
            registerCancel: { [weak self] cancel in
                guard let self, self.transcriptionGeneration == generation else { return }
                self.cancelActiveTranscription = cancel
            },
            operation: {
                let granted = await permissionRequester()
                try Task.checkCancellation()
                guard granted else { return nil }
                return try await transcriber(sourceURL, locale, source)
            }
        )

        guard !isShutDown, !Task.isCancelled, transcriptionGeneration == generation else { return }

        switch outcome {
        case .success(let maybeResult):
            guard let result = maybeResult else {
                transcriptionError = editorErrorMessage(EditorServiceError.speechPermissionDenied)
                transcriptionNeedsPermissionSettings = true
                return
            }
            guard subtitleCuesRevision == initialSubtitleRevision else { return }
            recordUndoSnapshot()
            project.subtitleCues = result.cues.sorted { $0.startTime < $1.startTime }
            project.subtitleStyle.enabled = true
            transcriptWords = result.words
        case .failure(let error):
            if !(error is CancellationError) {
                transcriptionError = editorErrorMessage(error)
            }
        }
    }

    func translateSubtitles() async {
        guard !isShutDown, !isTranslatingSubtitles, !project.subtitleCues.isEmpty else { return }
        translationGeneration &+= 1
        let generation = translationGeneration
        isTranslatingSubtitles = true
        translationError = nil
        defer {
            if translationGeneration == generation {
                isTranslatingSubtitles = false
                translationTask = nil
                cancelActiveTranslation = nil
            }
        }

        let snapshotCues = project.subtitleCues
        let targetLanguage = translationTargetLanguage
        let snapshotTextByID: [UUID: (primaryText: String, secondaryText: String?)] = Dictionary(
            snapshotCues.map { ($0.id, (primaryText: $0.primaryText, secondaryText: $0.secondaryText)) },
            uniquingKeysWith: { _, latest in latest }
        )

        let translator = services.bilingualTranslator
        let outcome: Result<[SubtitleCue], Error> = await runManagedOperation(
            registerCancel: { [weak self] cancel in
                guard let self, self.translationGeneration == generation else { return }
                self.cancelActiveTranslation = cancel
            },
            operation: {
                // Pass `sourceLanguage: nil` so `SubtitleTranslator` auto-detects the actual cue
                // language via `NLLanguageRecognizer` (including imported foreign `.srt` cues).
                try await translator(snapshotCues, targetLanguage, nil)
            }
        )

        guard !isShutDown, !Task.isCancelled, translationGeneration == generation else { return }

        switch outcome {
        case .success(let translated):
            let translatedSecondaryByID: [UUID: String] = Dictionary(
                translated.compactMap { cue in
                    guard let secondaryText = cue.secondaryText else { return nil }
                    return (cue.id, secondaryText)
                },
                uniquingKeysWith: { _, latest in latest }
            )

            var matchedCount = 0
            let mergedCues: [SubtitleCue] = project.subtitleCues.map { currentCue in
                guard let snap = snapshotTextByID[currentCue.id],
                      currentCue.primaryText == snap.primaryText,
                      currentCue.secondaryText == snap.secondaryText,
                      let translatedSecondary = translatedSecondaryByID[currentCue.id] else {
                    return currentCue
                }
                matchedCount += 1
                var updated = currentCue
                updated.secondaryText = translatedSecondary
                return updated
            }

            guard matchedCount > 0 else { return }

            let hasStateChange = mergedCues != project.subtitleCues
                || !project.subtitleStyle.showBilingual
                || !project.subtitleStyle.enabled
            if hasStateChange {
                recordUndoSnapshot()
                project.subtitleCues = mergedCues
                project.subtitleStyle.showBilingual = true
                project.subtitleStyle.enabled = true
            }
        case .failure(let error):
            if !(error is CancellationError) {
                translationError = editorErrorMessage(error)
            }
        }
    }

    func analyzeAcousticCuts() async {
        guard !isShutDown, !isAnalyzingAcoustics else { return }
        acousticAnalysisGeneration &+= 1
        let generation = acousticAnalysisGeneration
        isAnalyzingAcoustics = true
        acousticAnalysisError = nil
        defer {
            if acousticAnalysisGeneration == generation {
                isAnalyzingAcoustics = false
                acousticAnalysisTask = nil
                cancelActiveAcousticAnalysis = nil
            }
        }

        let analyzer = services.acousticAnalyzer
        let sourceURL = project.sourceVideoURL
        let words = transcriptWords
        let options = acousticOptions

        let outcome: Result<[AcousticCutCandidate], Error> = await runManagedOperation(
            registerCancel: { [weak self] cancel in
                guard let self, self.acousticAnalysisGeneration == generation else { return }
                self.cancelActiveAcousticAnalysis = cancel
            },
            operation: {
                try await analyzer(sourceURL, words, options)
            }
        )

        guard !isShutDown, !Task.isCancelled, acousticAnalysisGeneration == generation else { return }

        switch outcome {
        case .success(let candidates):
            acousticCandidates = candidates
        case .failure(let error):
            if !(error is CancellationError) {
                acousticAnalysisError = editorErrorMessage(error)
            }
        }
    }

    func applySelectedAcousticCuts() {
        let selected = acousticCandidates.filter(\.isSelected)
        guard !selected.isEmpty else { return }
        recordUndoSnapshot()
        let conversion = AcousticEditAnalyzer.makeTrimRegions(
            from: selected,
            existingRegions: project.trimRegions,
            videoDuration: duration
        )
        project.trimRegions = conversion.trimRegions
        showingAcousticTrimSheet = false
    }

    func previewAcousticCandidate(_ candidate: AcousticCutCandidate) {
        candidatePreviewTask?.cancel()
        let leadIn = max(0, candidate.startTime - 0.35)
        let previewEnd = min(duration, candidate.endTime + 0.35)
        play(from: leadIn)
        let holdDuration = max(0.3, previewEnd - leadIn)
        candidatePreviewTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(holdDuration))
            guard !Task.isCancelled, let self else { return }
            self.pause()
        }
    }

    func subtitleCueIndex(for id: UUID) -> Int? {
        if let cached = subtitleCueIndexByID[id],
           cached < project.subtitleCues.count,
           project.subtitleCues[cached].id == id {
            return cached
        }
        rebuildSubtitleCueIndex()
        return subtitleCueIndexByID[id]
    }

    private func rebuildSubtitleCueIndex() {
        subtitleCueIndexByID.removeAll(keepingCapacity: true)
        subtitleCueIndexByID.reserveCapacity(project.subtitleCues.count)
        for (index, cue) in project.subtitleCues.enumerated() {
            subtitleCueIndexByID[cue.id] = index
        }
    }

    func addSubtitleCue(at time: TimeInterval, text: String = "New subtitle") {
        let start = max(0, min(duration - 0.3, time))
        let end = min(duration, start + 2.5)
        guard end > start else { return }
        recordUndoSnapshot()
        let cue = SubtitleCue(startTime: start, endTime: end, primaryText: text)
        var updated = project.subtitleCues
        let insertIndex = updated.firstIndex(where: { $0.startTime > start }) ?? updated.endIndex
        updated.insert(cue, at: insertIndex)
        project.subtitleCues = updated
        project.subtitleStyle.enabled = true
        selectSubtitleCue(cue.id)
    }

    /// Updates only the text fields of a subtitle cue in `O(1)` amortized time,
    /// short-circuiting unchanged values, coalescing consecutive keystrokes into a single
    /// undo step per cue field, and never re-sorting `project.subtitleCues`.
    func updateSubtitleCueText(
        id: UUID,
        primaryText: String? = nil,
        secondaryText: String?? = nil
    ) {
        guard let idx = subtitleCueIndex(for: id) else { return }
        var cue = project.subtitleCues[idx]
        var changed = false
        var isSecondaryEdit = false

        if let primaryText, cue.primaryText != primaryText {
            cue.primaryText = primaryText
            changed = true
        }
        if let secondaryText, cue.secondaryText != secondaryText {
            cue.secondaryText = secondaryText
            changed = true
            isSecondaryEdit = true
        }
        guard changed else { return }

        beginOrContinueOwnedUndoGroup(.subtitleText(cueID: id, isSecondary: isSecondaryEdit))
        isSubtitleTextOnlyMutation = true
        project.subtitleCues[idx] = cue
        isSubtitleTextOnlyMutation = false
    }

    func moveSubtitleCue(id: UUID, to newStart: TimeInterval) {
        guard let idx = subtitleCueIndex(for: id) else { return }
        let existing = project.subtitleCues[idx]
        guard let moved = Self.movedSegmentRange(
            start: existing.startTime,
            end: existing.endTime,
            to: newStart,
            bounds: (0, duration)
        ) else { return }
        var updated = project.subtitleCues
        updated[idx].startTime = moved.start
        updated[idx].endTime = moved.end
        recordUndoSnapshot()
        project.subtitleCues = updated
    }

    func resizeSubtitleCue(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        guard let idx = subtitleCueIndex(for: id) else { return }
        let existing = project.subtitleCues[idx]
        guard let resized = Self.resizedSegmentRange(
            start: existing.startTime,
            end: existing.endTime,
            newStart: newStart,
            newEnd: newEnd,
            minDuration: 0.2,
            bounds: (0, duration)
        ) else { return }
        var updated = project.subtitleCues
        updated[idx].startTime = resized.start
        updated[idx].endTime = resized.end
        recordUndoSnapshot()
        project.subtitleCues = updated
    }

    func removeSubtitleCue(id: UUID) {
        recordUndoSnapshot()
        project.subtitleCues.removeAll { $0.id == id }
        if selectedSubtitleCueID == id { selectedSubtitleCueID = nil }
    }

    func importSRT(from url: URL) throws {
        let content = try String(contentsOf: url, encoding: .utf8)
        let parsed = SRTCodec.parse(content, options: SRTImportOptions(parseBilingualLines: true))
        guard !parsed.isEmpty else {
            let message = project.ownsSourceFile
                ? recordingText("The SRT file contains no valid subtitles.")
                : "No valid subtitle cues found in SRT file."
            throw EditorServiceError.invalidInput(message)
        }
        recordUndoSnapshot()
        project.subtitleCues = parsed
        project.subtitleStyle.enabled = true
        if parsed.contains(where: { $0.secondaryText != nil }) {
            project.subtitleStyle.showBilingual = true
        }
    }

    private func exportTimelineMap(fallbackDuration: TimeInterval = 0) -> TimelineMap {
        let sourceDuration = project.videoDuration > 0 ? project.videoDuration : fallbackDuration
        return TimelineMap(
            sourceDuration: max(0, sourceDuration),
            trimRegions: project.trimRegions,
            speedSegments: CompositorExporter.mergedForkSpeedSegments(for: project),
            freezeFrames: project.freezeFrameSegments
        )
    }

    func exportSRT(to url: URL) throws {
        let cuesToExport = project.videoDuration > 0
            ? exportTimelineMap().remapSubtitleCues(project.subtitleCues)
            : project.subtitleCues
        let serialized = SRTCodec.serialize(
            cuesToExport,
            options: SRTExportOptions(mode: project.subtitleStyle.showBilingual ? .bilingualStacked : .primaryOnly)
        )
        try serialized.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Cursor Telemetry Cache & Background Pipeline

    @ObservationIgnored private let telemetryLoader: TelemetryLoader
    @ObservationIgnored private let autoZoomDetector: AutoZoomDetectorHandler
    @ObservationIgnored private var _telemetrySnapshot: SortedCursorTelemetry?
    @ObservationIgnored private var _telemetryLoadCompleted = false
    @ObservationIgnored private var telemetryLoadGeneration: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var telemetryLoadTask: Task<SortedCursorTelemetry?, Never>?

    @ObservationIgnored private var cursorTimelineGeneration: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var cursorTimelineTask: Task<SmoothedCursorTimeline?, Never>?

    @ObservationIgnored private var cursorOverlayGeneration: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var cursorOverlayProviderTask: Task<CursorOverlayProvider?, Never>?

    // While an export awaits its snapshot, a newer preview may supersede these
    // tasks but must not cancel the work the exporter still needs.
    @ObservationIgnored private var exportTelemetry: (
        load: Task<SortedCursorTelemetry?, Never>?,
        timeline: Task<SmoothedCursorTimeline?, Never>?,
        overlay: Task<CursorOverlayProvider?, Never>?
    )?

    /// Cursor timeline — populated asynchronously off `@MainActor` when telemetry exists.
    /// Used by zoom follow-cursor AND cursor smoothing.
    private(set) var cursorTimeline: SmoothedCursorTimeline? {
        get { cursorSlice.cursorTimeline }
        set { cursorSlice.cursorTimeline = newValue }
    }
    private(set) var cursorTimelineRevision: Int {
        get { cursorSlice.cursorTimelineRevision }
        set { cursorSlice.cursorTimelineRevision = newValue }
    }

    /// Cursor overlay provider — populated and updated asynchronously off `@MainActor`
    /// reusing the cached pre-sorted telemetry snapshot.
    private(set) var cursorOverlayProvider: CursorOverlayProvider? {
        get { cursorSlice.cursorOverlayProvider }
        set { cursorSlice.cursorOverlayProvider = newValue }
    }

    private static func effectiveSmoothingConfig(for project: RecordingProject) -> CursorSmoothingConfig {
        project.cursorSmoothing.enabled
            ? project.cursorSmoothing
            : CursorSmoothingConfig(enabled: false)
    }

    private static func smoothingConfigsEqual(
        _ lhs: CursorSmoothingConfig,
        _ rhs: CursorSmoothingConfig
    ) -> Bool {
        lhs.enabled == rhs.enabled &&
            lhs.stiffness == rhs.stiffness &&
            lhs.damping == rhs.damping &&
            lhs.mass == rhs.mass
    }

    private func handleProjectTelemetrySettingsChange(
        from oldProject: RecordingProject,
        to newProject: RecordingProject
    ) {
        let oldSmoothing = Self.effectiveSmoothingConfig(for: oldProject)
        let newSmoothing = Self.effectiveSmoothingConfig(for: newProject)
        let urlChanged = oldProject.cursorTelemetryURL != newProject.cursorTelemetryURL
        let durationChanged = oldProject.videoDuration != newProject.videoDuration
        let smoothingChanged = !Self.smoothingConfigsEqual(oldSmoothing, newSmoothing)
        let overlayChanged = oldProject.showsCursor != newProject.showsCursor ||
            oldProject.hidesIdleCursor != newProject.hidesIdleCursor ||
            oldProject.cursorStyle != newProject.cursorStyle

        guard urlChanged || durationChanged || smoothingChanged || overlayChanged else {
            return
        }

        if urlChanged {
            startInitialTelemetryPipeline()
            return
        }

        if durationChanged || smoothingChanged {
            scheduleCursorTimelineRebuild()
        }
        if overlayChanged {
            if shouldRenderCursorOverlay {
                scheduleCursorOverlayProviderRebuild()
            } else {
                if cursorOverlayProviderTask != exportTelemetry?.overlay { cursorOverlayProviderTask?.cancel() }
                cursorOverlayProviderTask = nil
                cursorOverlayGeneration &+= 1
                cursorOverlayProvider = nil
            }
        }
    }

    private func startInitialTelemetryPipeline(preloadedTelemetry: CursorTelemetryData? = nil) {
        if telemetryLoadTask != exportTelemetry?.load { telemetryLoadTask?.cancel() }
        if cursorTimelineTask != exportTelemetry?.timeline { cursorTimelineTask?.cancel() }
        if cursorOverlayProviderTask != exportTelemetry?.overlay { cursorOverlayProviderTask?.cancel() }

        _telemetrySnapshot = nil
        _telemetryLoadCompleted = false
        telemetryLoadGeneration &+= 1
        cursorTimelineGeneration &+= 1
        cursorOverlayGeneration &+= 1

        guard let url = project.cursorTelemetryURL else {
            telemetryLoadTask = nil
            cursorTimelineTask = nil
            cursorOverlayProviderTask = nil
            if cursorTimeline != nil {
                cursorTimeline = nil
                cursorTimelineRevision &+= 1
            }
            cursorOverlayProvider = nil
            return
        }

        cursorOverlayProvider = nil

        let loader = telemetryLoader
        let loadGen = telemetryLoadGeneration
        let detachedLoad = Task.detached(priority: .userInitiated) { () -> SortedCursorTelemetry? in
            guard !Task.isCancelled else { return nil }
            let raw: CursorTelemetryData
            if let preloadedTelemetry {
                raw = preloadedTelemetry
            } else if let loaded = try? loader(url) {
                raw = loaded
            } else {
                return nil
            }
            guard !raw.events.isEmpty, !Task.isCancelled else { return nil }
            return SortedCursorTelemetry(telemetry: raw)
        }

        telemetryLoadTask = detachedLoad
        Task { @MainActor [weak self] in
            let snapshot = await detachedLoad.value
            guard let self, self.telemetryLoadGeneration == loadGen else { return }
            self._telemetrySnapshot = snapshot
            self._telemetryLoadCompleted = true
        }

        scheduleCursorTimelineRebuild()
        if shouldRenderCursorOverlay {
            scheduleCursorOverlayProviderRebuild()
        }
    }

    private func flushDeferredCursorTimelineRebuildIfNeeded() {
        guard hasPendingDeferredCursorRebuild || cursorTimelineDebounceTask != nil else { return }
        scheduleCursorTimelineRebuild(debounced: false)
    }

    private func scheduleCursorTimelineRebuild(debounced: Bool = false) {
        guard !isShutDown else { return }
        cursorTimelineDebounceTask?.cancel()
        cursorTimelineDebounceTask = nil
        if cursorTimelineTask != exportTelemetry?.timeline { cursorTimelineTask?.cancel() }
        cursorTimelineGeneration &+= 1
        let generation = cursorTimelineGeneration

        guard project.cursorTelemetryURL != nil else {
            hasPendingDeferredCursorRebuild = false
            cursorTimelineTask = nil
            if cursorTimeline != nil {
                cursorTimeline = nil
                cursorTimelineRevision &+= 1
            }
            return
        }

        if _telemetryLoadCompleted, _telemetrySnapshot == nil {
            hasPendingDeferredCursorRebuild = false
            cursorTimelineTask = nil
            if cursorTimeline != nil {
                cursorTimeline = nil
                cursorTimelineRevision &+= 1
            }
            return
        }

        if debounced && cursorTimelineDragDebounceNanoseconds > 0 {
            hasPendingDeferredCursorRebuild = true
            let delay = cursorTimelineDragDebounceNanoseconds
            cursorTimelineDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, let self, !self.isShutDown, self.cursorTimelineGeneration == generation else {
                    return
                }
                self.cursorTimelineDebounceTask = nil
                self.scheduleCursorTimelineRebuild(debounced: false)
            }
            return
        }

        hasPendingDeferredCursorRebuild = false

        let cachedSnapshot = _telemetryLoadCompleted ? _telemetrySnapshot : nil
        let loadTask = telemetryLoadTask
        let config = Self.effectiveSmoothingConfig(for: project)
        let videoDuration = project.videoDuration
        let trimRegions = project.trimRegions

        let task = Task<SmoothedCursorTimeline?, Never> { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> SmoothedCursorTimeline? in
                let snapshot: SortedCursorTelemetry?
                if let cachedSnapshot {
                    snapshot = cachedSnapshot
                } else {
                    snapshot = await loadTask?.value
                }
                guard !Task.isCancelled, let snapshot else { return nil }
                let smoother = CursorSmoother(sortedTelemetry: snapshot, config: config)
                if trimRegions.isEmpty {
                    return try? smoother.buildSmoothedTimelineCancellable(fps: 60, duration: videoDuration)
                }
                let keptRanges = TrimRegion.keptRanges(duration: videoDuration, removing: trimRegions)
                return try? smoother.buildSmoothedTimelineCancellable(
                    fps: 60,
                    duration: videoDuration,
                    keptRanges: keptRanges
                )
            }
            let timeline = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }

            guard let self,
                  !self.isShutDown,
                  !Task.isCancelled,
                  self.cursorTimelineGeneration == generation else {
                return timeline
            }
            self.cursorTimeline = timeline
            self.cursorTimelineRevision &+= 1
            return timeline
        }
        cursorTimelineTask = task
    }

    private func scheduleCursorOverlayProviderRebuild() {
        if cursorOverlayProviderTask != exportTelemetry?.overlay { cursorOverlayProviderTask?.cancel() }
        cursorOverlayGeneration &+= 1
        let generation = cursorOverlayGeneration

        guard shouldRenderCursorOverlay else {
            cursorOverlayProviderTask = nil
            cursorOverlayProvider = nil
            return
        }

        if _telemetryLoadCompleted, _telemetrySnapshot == nil {
            cursorOverlayProviderTask = nil
            cursorOverlayProvider = nil
            return
        }

        let cachedSnapshot = _telemetryLoadCompleted ? _telemetrySnapshot : nil
        let loadTask = telemetryLoadTask
        let hidesIdle = project.hidesIdleCursor
        let styleConfig = project.cursorStyle
        let previousProvider = cursorOverlayProvider

        let task = Task<CursorOverlayProvider?, Never> { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> CursorOverlayProvider? in
                let snapshot: SortedCursorTelemetry?
                if let cachedSnapshot {
                    snapshot = cachedSnapshot
                } else {
                    snapshot = await loadTask?.value
                }
                guard !Task.isCancelled, let snapshot else { return nil }
                if let previousProvider {
                    return previousProvider
                        .updatingHidesIdleCursor(hidesIdle, sortedEvents: snapshot.events)
                        .updatingStyleConfig(styleConfig)
                }
                return CursorOverlayProvider(
                    sortedTelemetry: snapshot,
                    hidesIdleCursor: hidesIdle,
                    styleConfig: styleConfig
                )
            }
            let provider = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }

            guard let self,
                  !Task.isCancelled,
                  self.cursorOverlayGeneration == generation,
                  self.shouldRenderCursorOverlay else {
                return provider
            }
            self.cursorOverlayProvider = provider
            return provider
        }
        cursorOverlayProviderTask = task
    }

    private func ensureTelemetrySnapshotLoaded() async -> SortedCursorTelemetry? {
        if _telemetryLoadCompleted {
            return _telemetrySnapshot
        }
        guard project.cursorTelemetryURL != nil else { return nil }
        if telemetryLoadTask == nil {
            startInitialTelemetryPipeline()
        }
        let loadGen = telemetryLoadGeneration
        let snapshot = await telemetryLoadTask?.value
        if !_telemetryLoadCompleted, telemetryLoadGeneration == loadGen {
            _telemetrySnapshot = snapshot
            _telemetryLoadCompleted = true
        }
        return snapshot
    }

    /// Awaits any in-flight telemetry loading, cursor smoothing, and overlay provider
    /// rebuild tasks so exports never drop cursor overlays or follow-cursor zoom.
    func prepareTelemetryForExport(for targetProject: RecordingProject? = nil) async -> (
        cursorTimeline: SmoothedCursorTimeline?,
        cursorOverlayProvider: CursorOverlayProvider?
    ) {
        let resolvedProject = targetProject ?? project
        flushDeferredCursorTimelineRebuildIfNeeded()
        let needsOverlay = Self.shouldRenderCursorOverlay(for: resolvedProject)
        guard needsOverlay || !resolvedProject.zoomSegments.isEmpty else { return (nil, nil) }
        let timeline = cursorTimelineTask
        let overlay = needsOverlay ? cursorOverlayProviderTask : nil
        exportTelemetry = (telemetryLoadTask, timeline, overlay)
        defer { exportTelemetry = nil }

        let resolvedTimeline = await timeline?.value
        let resolvedOverlay = await overlay?.value
        return (resolvedTimeline, resolvedOverlay)
    }

    /// Awaits all in-flight background telemetry tasks (used by unit tests).
    func waitForTelemetryReady() async {
        flushDeferredCursorTimelineRebuildIfNeeded()
        _ = await ensureTelemetrySnapshotLoaded()
        while true {
            let gen = cursorTimelineGeneration
            guard let task = cursorTimelineTask else { break }
            _ = await task.value
            if cursorTimelineGeneration == gen { break }
        }
        while true {
            let gen = cursorOverlayGeneration
            guard let task = cursorOverlayProviderTask else { break }
            _ = await task.value
            if cursorOverlayGeneration == gen { break }
        }
    }

    // MARK: - Cursor Overlay Image

    @ObservationIgnored private var _cursorSpriteBank: CursorSpriteBank?
    /// The height the cached sprites were requested at.
    @ObservationIgnored private var _cursorSpriteBankHeight: CGFloat?

    var cursorSpriteBank: CursorSpriteBank? {
        guard shouldRenderCursorOverlay else { return nil }
        let height = cursorSlice.cursorTargetHeight * CGFloat(cursorSlice.clampedCursorScale * cursorSlice.cursorStyle.scale)
        if _cursorSpriteBankHeight != height {
            _cursorSpriteBankHeight = height
            _cursorSpriteBank = VectorCursorRenderer.makeBank(targetHeight: height)
        }
        return _cursorSpriteBank
    }

    private func cursorSpriteBank(for targetProject: RecordingProject, renderCursor: Bool) -> CursorSpriteBank? {
        guard renderCursor else { return nil }
        let clampedScale = min(
            max(RecordingProject.cursorScaleRange.lowerBound, targetProject.cursorScale),
            RecordingProject.cursorScaleRange.upperBound
        )
        let height = targetProject.cursorTargetHeight * CGFloat(clampedScale * targetProject.cursorStyle.scale)
        if _cursorSpriteBankHeight == height, let cached = _cursorSpriteBank {
            return cached
        }
        let bank = VectorCursorRenderer.makeBank(targetHeight: height)
        if targetProject == project {
            _cursorSpriteBankHeight = height
            _cursorSpriteBank = bank
        }
        return bank
    }

    /// The arrow alone, for drawing without sprites.
    var cursorCIImage: CIImage? { cursorSpriteBank?.sprite(for: .arrow).image }

    // MARK: - Keystrokes

    private(set) var keystrokeTimeline = KeystrokeTimeline(events: [])

    var hasKeystrokes: Bool { !keystrokeTimeline.isEmpty }

    var hasVisibleKeystrokeOverlay: Bool {
        canvasSlice.keystrokeOverlay.enabled
            && keystrokeTimeline.hasVisibleEvents(shortcutsOnly: canvasSlice.keystrokeOverlay.shortcutsOnly)
    }

    func setKeystrokeOverlayEnabled(_ enabled: Bool) {
        mutateProject { $0.keystrokeOverlay.enabled = enabled }
    }

    func setKeystrokeShortcutsOnly(_ shortcutsOnly: Bool) {
        mutateProject { $0.keystrokeOverlay.shortcutsOnly = shortcutsOnly }
    }

    func setKeystrokePosition(_ position: KeystrokeOverlayPosition) {
        mutateProject { $0.keystrokeOverlay.position = position }
    }

    func setKeystrokeSize(_ size: KeystrokeOverlaySize) {
        mutateProject { $0.keystrokeOverlay.size = size }
    }

    func setKeystrokeAppearance(_ appearance: KeystrokeOverlayAppearance) {
        mutateProject { $0.keystrokeOverlay.appearance = appearance }
    }

    // MARK: - Captions

    private(set) var isGeneratingCaptions: Bool {
        get { captionSlice.isGeneratingCaptions }
        set { captionSlice.isGeneratingCaptions = newValue }
    }
    /// Why the last import, export or recognition didn't work.
    private(set) var captionStatusMessage: String? {
        get { captionSlice.captionStatusMessage }
        set { captionSlice.captionStatusMessage = newValue }
    }
    @ObservationIgnored private var captionGenerationTask: Task<[CaptionCue], Error>?
    /// Replaced in tests, as speech recognition needs the user's permission.
    @ObservationIgnored var captionGenerator: @Sendable (URL, [AudioTrackMix]) async throws -> [CaptionCue] = {
        try await SpeechCaptionGenerator.generate(from: $0, audioTracks: $1)
    }

    private(set) var captionTimeline: CaptionTimeline {
        get { captionSlice.captionTimeline }
        set { captionSlice.captionTimeline = newValue }
    }

    var hasVisibleCaptions: Bool { captionSlice.captionStyle.enabled && !captionSlice.captionTimeline.isEmpty }

    var canGenerateCaptions: Bool {
        audioSlice.hasAudio && !audioSlice.isAllAudioMuted && !captionSlice.isGeneratingCaptions && !isExporting
    }

    func setCaptionsEnabled(_ enabled: Bool) {
        mutateProject { $0.captionStyle.enabled = enabled }
    }

    func setCaptionPosition(_ position: CaptionPosition) {
        mutateProject { $0.captionStyle.position = position }
    }

    func setCaptionSize(_ size: CaptionSize) {
        mutateProject { $0.captionStyle.size = size }
    }

    func setCaptionAppearance(_ appearance: CaptionAppearance) {
        mutateProject { $0.captionStyle.appearance = appearance }
    }

    /// Replaces all captions with those of a `.srt` or `.vtt` file, unless it has none.
    /// Returns how many there are.
    @discardableResult
    func importSubtitles(from url: URL) throws -> Int {
        do {
            let cues = SubtitleFileCodec.parse(try Self.text(of: url))
            guard !cues.isEmpty else { throw SubtitleImportError.noCaptions }
            replaceCaptions(with: cues)
            captionStatusMessage = nil
            return cues.count
        } catch {
            captionStatusMessage = error.localizedDescription
            throw error
        }
    }

    /// Older subtitle files aren't always UTF-8.
    private static func text(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if let text = String(data: data, encoding: .utf8) { return text }
        var text: NSString?
        NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false], convertedString: &text, usedLossyConversion: nil)
        guard let text else { throw CocoaError(.fileReadUnknownStringEncoding) }
        return text as String
    }

    private func replaceCaptions(with cues: [CaptionCue]) {
        mutateProject {
            $0.captions = cues
            $0.captionStyle.enabled = true
        }
    }

    /// The times match the exported video, with its cuts, speed changes, and freeze frames.
    func exportSubtitles(to url: URL, format: SubtitleFormat) throws {
        do {
            let maxCueEnd = project.captions.map(\.endTime).max() ?? 0
            let cues = exportTimelineMap(fallbackDuration: maxCueEnd).remapCaptionCues(project.captions)
            try Data(SubtitleFileCodec.serialize(cues, format: format).utf8).write(to: url, options: .atomic)
            captionStatusMessage = nil
        } catch {
            captionStatusMessage = error.localizedDescription
            throw error
        }
    }

    /// Its own undo step, unless a transaction is open for typing in this caption.
    func updateCaptionText(id: UUID, text: String) {
        guard let index = project.captions.firstIndex(where: { $0.id == id }) else { return }
        guard undoStack.isCoalescing, activeUndoGroupOwner == .editTransaction(.captionText(id)) else {
            mutateProject { $0.captions[index].text = text }
            return
        }
        guard project.captions[index].text != text else { return }
        project.captions[index].text = text
    }

    func deleteCaption(id: UUID) {
        mutateProject { $0.captions.removeAll { $0.id == id } }
    }

    func clearCaptions() {
        mutateProject { $0.captions = [] }
    }

    /// Replaces all captions with what is said in the recording.
    func generateCaptions() async {
        guard canGenerateCaptions else { return }
        isGeneratingCaptions = true
        captionStatusMessage = nil
        defer {
            isGeneratingCaptions = false
            captionGenerationTask = nil
        }

        let task = Task { [captionGenerator, url = project.sourceVideoURL, tracks = project.audioTracks] in
            try await captionGenerator(url, tracks)
        }
        captionGenerationTask = task
        do {
            let cues = try await task.value
            // An export may have started in the meantime.
            guard !task.isCancelled, !isExporting else { return }
            guard !cues.isEmpty else { throw SpeechCaptionError.noSpeech }
            replaceCaptions(with: cues)
        } catch {
            guard !task.isCancelled else { return }
            NSLog("[Capso] Failed to generate captions: %@", String(describing: error))
            captionStatusMessage = (error as? SpeechCaptionError)?.errorDescription
                ?? String(localized: "Couldn't generate captions.")
        }
    }

    // MARK: - Export

    /// Small-budget `HTMLMotionRasterizer` defaults for sequential offline export so export
    /// never evicts the 128 MiB live preview cache or lingers after export completes.
    static let exportHTMLRasterizerMaxCacheEntries = 4
    static let exportHTMLRasterizerMaxCacheBytes = 16 * 1024 * 1024

    @ObservationIgnored var makeExportHTMLRasterizer: @MainActor () -> HTMLMotionRasterizer = {
        HTMLMotionRasterizer(
            maxCacheEntries: EditorCoordinator.exportHTMLRasterizerMaxCacheEntries,
            maxCacheBytes: EditorCoordinator.exportHTMLRasterizerMaxCacheBytes
        )
    }

    private struct FrozenCompositorExportInputs {
        let project: RecordingProject
        let renderCursor: Bool
        let hasCompositingEffects: Bool
        let cursorImage: SendableCIImage
        let cursorSprites: CursorSpriteBank?
        let keystrokeTimeline: KeystrokeTimeline
        let keystrokeOverlay: KeystrokeOverlayStyle
        let captionTimeline: CaptionTimeline
        let captionStyle: CaptionStyle
        let hasHTMLOverlays: Bool
        let blurEffects: [RecordingEffectSegment]
        let telemetryLoadTask: Task<SortedCursorTelemetry?, Never>?
        let cursorTimelineTask: Task<SmoothedCursorTimeline?, Never>?
        let cursorOverlayProviderTask: Task<CursorOverlayProvider?, Never>?
        let fallbackCursorTimeline: SmoothedCursorTimeline?
        let fallbackCursorOverlayProvider: CursorOverlayProvider?

        var hasTelemetryTasks: Bool {
            telemetryLoadTask != nil || cursorTimelineTask != nil || cursorOverlayProviderTask != nil
        }
    }

    private static func shouldRenderCursorOverlay(for targetProject: RecordingProject) -> Bool {
        targetProject.showsCursor && targetProject.cursorTelemetryURL != nil
    }

    private static func hasCompositingEffects(
        for targetProject: RecordingProject,
        rendersCursor: Bool,
        keystrokeTimeline: KeystrokeTimeline
    ) -> Bool {
        targetProject.backgroundStyle.enabled ||
            targetProject.effectSegments.contains { $0.kind != .speed } ||
            rendersCursor ||
            targetProject.cropRect != nil ||
            targetProject.aspectRatio != .auto ||
            targetProject.deviceFrame.kind != .none ||
            (targetProject.subtitleStyle.enabled && !targetProject.subtitleCues.isEmpty) ||
            targetProject.hasVisibleCameraOverlay ||
            (targetProject.keystrokeOverlay.enabled && keystrokeTimeline.hasVisibleEvents(shortcutsOnly: targetProject.keystrokeOverlay.shortcutsOnly)) ||
            (targetProject.captionStyle.enabled && !targetProject.captions.isEmpty)
    }

    private func captureCompositorExportInputs(for exportedProject: RecordingProject) -> FrozenCompositorExportInputs {
        flushDeferredCursorTimelineRebuildIfNeeded()
        let renderCursor: Bool = if _telemetryLoadCompleted {
            exportedProject.showsCursor && _telemetrySnapshot != nil && exportedProject.cursorTelemetryURL != nil
        } else {
            Self.shouldRenderCursorOverlay(for: exportedProject)
        }
        let frozenKeystrokeTimeline = keystrokeTimeline
        let hasCompositing = Self.hasCompositingEffects(
            for: exportedProject,
            rendersCursor: renderCursor,
            keystrokeTimeline: frozenKeystrokeTimeline
        )
        let cursorSprites = cursorSpriteBank(for: exportedProject, renderCursor: renderCursor)
        let cursorImage = SendableCIImage(cursorSprites?.sprite(for: .arrow).image)
        let needsTelemetry = renderCursor || !exportedProject.zoomSegments.isEmpty
        return FrozenCompositorExportInputs(
            project: exportedProject,
            renderCursor: renderCursor,
            hasCompositingEffects: hasCompositing,
            cursorImage: cursorImage,
            cursorSprites: cursorSprites,
            keystrokeTimeline: frozenKeystrokeTimeline,
            keystrokeOverlay: exportedProject.keystrokeOverlay,
            captionTimeline: CaptionTimeline(cues: exportedProject.captions),
            captionStyle: exportedProject.captionStyle,
            hasHTMLOverlays: exportedProject.effectSegments.contains { $0.kind == .htmlOverlay },
            blurEffects: exportedProject.effectSegments.filter { $0.kind == .blur },
            telemetryLoadTask: needsTelemetry ? telemetryLoadTask : nil,
            cursorTimelineTask: needsTelemetry ? cursorTimelineTask : nil,
            cursorOverlayProviderTask: renderCursor ? cursorOverlayProviderTask : nil,
            fallbackCursorTimeline: needsTelemetry ? cursorTimeline : nil,
            fallbackCursorOverlayProvider: renderCursor ? cursorOverlayProvider : nil
        )
    }

    /// Use CompositorExporter when visual effects need to be baked into the export.
    var hasCompositingEffects: Bool {
        hasCompositingEffects(for: project)
    }

    func hasCompositingEffects(for targetProject: RecordingProject) -> Bool {
        let rendersCursor = (targetProject == project)
            ? shouldRenderCursorOverlay
            : Self.shouldRenderCursorOverlay(for: targetProject)
        return Self.hasCompositingEffects(
            for: targetProject,
            rendersCursor: rendersCursor,
            keystrokeTimeline: keystrokeTimeline
        )
    }

    func hasTimelineEdits(for targetProject: RecordingProject) -> Bool {
        !targetProject.trimRegions.isEmpty ||
            !targetProject.speedSegments.isEmpty ||
            !targetProject.effectSegments.speedSegments.isEmpty ||
            !targetProject.freezeFrameSegments.isEmpty ||
            targetProject.hasCustomAudioMix ||
            targetProject.normalizeAudio
    }

    private var hasTimelineEdits: Bool {
        hasTimelineEdits(for: project)
    }

    /// Frame size before the export quality's scaling.
    var exportOutputSize: CGSize {
        FrameCompositor.Layout(
            sourceSize: canvasSlice.videoSize,
            backgroundStyle: canvasSlice.backgroundStyle,
            outputScale: 1.0,
            cropRect: canvasSlice.cropRect,
            aspectRatio: canvasSlice.aspectRatio,
            deviceFrame: canvasSlice.deviceFrame
        ).outputSize
    }

    var estimatedExportSizeText: String {
        ExportSizeEstimator.formattedEstimate(
            duration: timelineSlice.cachedSpeedMap.effectiveDuration,
            sourceSize: exportOutputSize,
            fps: sourceFPS,
            format: outputFormat.exportFormat,
            quality: exportQuality,
            codec: exportCodec,
            hasAudio: audioSlice.hasAudio && !audioSlice.isAllAudioMuted
        )
    }

    /// Computes the effective `GIFExportPlan` (dimensions, frame rate, frame count, and
    /// budget-constraint flag) matching the actual GIF export pipeline.
    func gifExportPlan(
        for targetProject: RecordingProject? = nil,
        quality: ExportQuality? = nil
    ) -> GIFExportPlan {
        let resolvedQuality = quality ?? exportQuality
        let outputDuration: TimeInterval
        let sourceSize: CGSize
        if let targetProject {
            outputDuration = TimelineMap(project: targetProject).outputDuration
            if hasCompositingEffects(for: targetProject) || hasTimelineEdits(for: targetProject) {
                sourceSize = FrameCompositor.Layout(project: targetProject, outputScale: 1.0).outputSize
            } else {
                sourceSize = targetProject.videoSize
            }
        } else {
            outputDuration = timelineSlice.effectiveOutputDuration
            let hasCanvasLayoutOverride = canvasSlice.backgroundEnabled
                || canvasSlice.cropRect != nil
                || canvasSlice.aspectRatio != .auto
                || canvasSlice.deviceFrame.kind != .none
            sourceSize = hasCanvasLayoutOverride ? exportOutputSize : canvasSlice.videoSize
        }
        return GIFExportPlan.make(
            sourceSize: sourceSize,
            quality: resolvedQuality,
            totalSeconds: outputDuration
        )
    }

    /// Returns the constrained `GIFExportPlan` when GIF is selected and memory-budget
    /// limits adjust the output resolution or frame rate; otherwise `nil`.
    var gifBudgetConstrainedPlan: GIFExportPlan? {
        guard outputFormat == .gif else { return nil }
        let plan = gifExportPlan()
        return plan.wasConstrainedByBudget ? plan : nil
    }

    func exportVideo(
        format: ExportFormat,
        quality: ExportQuality,
        codec: VideoCodec? = nil,
        destination: URL,
        copyToClipboard: ((URL) -> Bool)? = nil
    ) async throws -> URL {
        flushPendingProjectSave()
        let projectSnapshot = project
        let exportedProject = rebindProjectToLiveMedia(projectSnapshot)
        if exportedProject.ownsSourceFile {
            lastExportBanner = nil
            // Closing the editor removes its temporary recording. Saving over
            // that file would also delete the user's completed export.
            let resolvedDest = destination.resolvingSymlinksInPath()
            guard resolvedDest != exportedProject.sourceVideoURL.resolvingSymlinksInPath(),
                  resolvedDest != originalMedia.videoURL.resolvingSymlinksInPath() else {
                throw CocoaError(.fileWriteFileExists)
            }
        }
        // Freeze ALL immutable compositor & telemetry inputs synchronously before any `await`.
        let frozenInputs = captureCompositorExportInputs(for: exportedProject)
        let effectiveCodec = codec ?? exportCodec
        if frozenInputs.hasTelemetryTasks {
            exportTelemetry = (
                frozenInputs.telemetryLoadTask,
                frozenInputs.cursorTimelineTask,
                frozenInputs.cursorOverlayProviderTask
            )
        }
        let exportSessionToken = beginExportCallbackSession()
        isExporting = true
        exportProgress = 0
        exportStatusMessage = ExportStage.preparing.userDescription
        defer {
            invalidateExportCallbackSession(exportSessionToken)
            exportTelemetry = nil
            exportTask = nil
            isExporting = false
            exportStatusMessage = nil
        }
        let task = Task { [self] () async throws -> URL in
            let savingVideo = exportedProject.ownsSourceFile && copyToClipboard == nil && format != .m4a
            let staging = savingVideo ? ExportStagingFile(destination: destination, fallbackExtension: format.rawValue) : nil
            defer { staging?.cleanup() }
            let output = staging?.stagingURL ?? destination
            let encodedURL: URL
            switch format {
            case .gif:
                encodedURL = try await exportGIF(
                    frozenInputs,
                    quality: quality,
                    codec: effectiveCodec,
                    destination: output,
                    sessionToken: exportSessionToken
                )
            case .m4a:
                do {
                    encodedURL = try await exportM4A(
                        exportedProject,
                        quality: quality,
                        destination: output,
                        sessionToken: exportSessionToken
                    )
                } catch {
                    if exportedProject.ownsSourceFile, case ExportError.exportSessionFailed = error,
                       let tracks = try? await playerItem.asset.loadTracks(withMediaType: .audio), tracks.isEmpty {
                        throw EditorServiceError.invalidInput(recordingText("This recording has no audio track."))
                    }
                    throw error
                }
            case .mp4:
                encodedURL = try await exportMP4(
                    frozenInputs,
                    quality: quality,
                    codec: effectiveCodec,
                    destination: output,
                    sessionToken: exportSessionToken
                )
            }

            let exportedURL = staging?.destination ?? encodedURL
            let resolvedFormat: EditorOutputFormat
            switch format {
            case .mp4: resolvedFormat = .mp4
            case .gif: resolvedFormat = .gif
            case .m4a: resolvedFormat = .m4a
            }
            if let copyToClipboard {
                let copied = copyToClipboard(exportedURL)
                if exportedProject.ownsSourceFile, !copied {
                    throw EditorServiceError.serviceUnavailable(String(localized: "Copy failed"))
                }
            } else if let staging {
                // Another editor can publish to the same path before this task resumes.
                // Take the identity from our private output, never from the shared destination.
                let file = try await Task.detached(priority: .userInitiated) { [publishRecording] in
                    guard let file = ExportedFile(staging.stagingURL) else { throw CocoaError(.fileReadCorruptFile) }
                    try publishRecording(staging)
                    return file
                }.value
                guard ExportedFile(destination) == file else {
                    if let previous = savedRecording, ExportedFile(previous.url) != previous.file {
                        savedRecording = nil
                        isProjectDirtySinceSave = true
                    }
                    throw EditorServiceError.recordingExportChanged
                }
                savedRecording = (projectSnapshot, destination, file)
                isProjectDirtySinceSave = (projectSnapshot != project)
            }
            lastExportBanner = ExportCompletionBanner(
                url: exportedURL,
                format: resolvedFormat,
                copiedToClipboard: copyToClipboard != nil
            )
            return exportedURL
        }
        exportTask = task
        defer { exportTask = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
            Task { @MainActor [weak self] in
                self?.invalidateExportCallbackSession(exportSessionToken)
            }
        }
    }

    func cancelExport() {
        invalidateExportCallbackSession()
        exportTask?.cancel()
    }

    @discardableResult
    func beginExportCallbackSession() -> UUID {
        let token = UUID()
        activeExportSessionToken = token
        return token
    }

    func invalidateExportCallbackSession(_ token: UUID? = nil) {
        if let token {
            guard activeExportSessionToken == token else { return }
        }
        activeExportSessionToken = nil
    }

    private func withExportHTMLRasterizer<T>(
        hasHTMLOverlays: Bool,
        operation: ((any HTMLFrameRasterizing)?) async throws -> T
    ) async throws -> T {
        guard hasHTMLOverlays else {
            return try await operation(nil)
        }
        // Preserve explicitly injected test doubles while isolating production sequential exports
        // from the 128 MiB live-preview HTMLMotionRasterizer cache.
        if let customRasterizer = htmlFrameRasterizer, !(customRasterizer is HTMLMotionRasterizer) {
            return try await operation(customRasterizer)
        }
        let exportRasterizer = makeExportHTMLRasterizer()
        do {
            let result = try await operation(exportRasterizer)
            await exportRasterizer.shutdown()
            return result
        } catch {
            await exportRasterizer.shutdown()
            throw error
        }
    }

    func makeExportCallbacks(
        sessionToken: UUID,
        onCallbackHandled: (@MainActor () -> Void)? = nil
    ) -> (
        progress: @Sendable (Double) -> Void,
        status: @Sendable (ExportStatus) -> Void
    ) {
        let progress: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                defer { onCallbackHandled?() }
                guard let self, !self.isShutDown, self.activeExportSessionToken == sessionToken else { return }
                self.exportProgress = fraction
            }
        }
        let status: @Sendable (ExportStatus) -> Void = { [weak self] status in
            Task { @MainActor in
                defer { onCallbackHandled?() }
                guard let self, !self.isShutDown, self.activeExportSessionToken == sessionToken else { return }
                self.exportProgress = status.fractionCompleted
                self.exportStatusMessage = status.stage.userDescription
            }
        }
        return (progress, status)
    }

    private func exportMP4(
        _ inputs: FrozenCompositorExportInputs,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL,
        sessionToken: UUID
    ) async throws -> URL {
        let project = inputs.project
        let (progress, status) = makeExportCallbacks(sessionToken: sessionToken)

        let precomputedPlan = await resolvePrecomputedNormalizationPlan(for: project)

        if inputs.hasCompositingEffects {
            return try await exportWithCompositor(
                inputs,
                format: .mp4,
                quality: quality,
                codec: codec,
                destination: destination,
                precomputedNormalizationPlan: precomputedPlan,
                progress: progress,
                status: status
            )
        }

        let usesLegacyTimelineFeatures = !project.speedSegments.isEmpty
            || !project.freezeFrameSegments.isEmpty
            || project.audioMix != .default
        if usesLegacyTimelineFeatures && hasTimelineEdits(for: project) {
            let mergedSpeeds = CompositorExporter.mergedForkSpeedSegments(for: project)
            let mutedSourceRanges = CompositorExporter.mutedSpeedSourceRanges(for: project)
            return try await CutExporter.exportMP4(
                source: project.sourceVideoURL,
                trimRegions: project.trimRegions,
                quality: quality,
                destination: destination,
                codec: codec,
                speedSegments: mergedSpeeds,
                freezeFrameSegments: project.freezeFrameSegments,
                audioMix: project.audioMix,
                trackMix: project.audioTracks,
                normalizeAudio: project.normalizeAudio,
                precomputedNormalizationPlan: precomputedPlan,
                mutedSourceRanges: mutedSourceRanges,
                progress: progress,
                status: status
            )
        }

        if !project.trimRegions.isEmpty || project.hasSpeedChanges || project.hasCustomAudioMix || project.normalizeAudio {
            return try await CutExporter.exportMP4(
                source: project.sourceVideoURL,
                trimRegions: project.trimRegions,
                speedSegments: project.effectSegments.speedSegments,
                quality: quality,
                codec: codec,
                audioMix: project.audioTracks,
                normalizeAudio: project.normalizeAudio,
                precomputedNormalizationPlan: precomputedPlan,
                destination: destination,
                progress: progress,
                status: status
            )
        }

        return try await MP4Exporter.export(
            source: project.sourceVideoURL,
            quality: quality,
            destination: destination,
            codec: codec,
            audioMix: project.audioMix,
            progress: progress,
            status: status
        )
    }

    private func exportM4A(
        _ project: RecordingProject,
        quality: ExportQuality,
        destination: URL,
        sessionToken: UUID
    ) async throws -> URL {
        let (progress, status) = makeExportCallbacks(sessionToken: sessionToken)
        let precomputedPlan = await resolvePrecomputedNormalizationPlan(for: project)
        return try await M4AExporter.export(
            source: project.sourceVideoURL,
            quality: quality,
            destination: destination,
            trimRegions: project.trimRegions,
            speedSegments: CompositorExporter.mergedForkSpeedSegments(for: project),
            freezeFrameSegments: project.freezeFrameSegments,
            audioMix: project.audioMix,
            trackMix: project.audioTracks,
            normalizeAudio: project.normalizeAudio,
            precomputedNormalizationPlan: precomputedPlan,
            mutedSourceRanges: CompositorExporter.mutedSpeedSourceRanges(for: project),
            progress: progress,
            status: status
        )
    }

    private func exportGIF(
        _ inputs: FrozenCompositorExportInputs,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL,
        sessionToken: UUID
    ) async throws -> URL {
        let project = inputs.project
        let (progress, status) = makeExportCallbacks(sessionToken: sessionToken)

        if inputs.hasCompositingEffects || !project.speedSegments.isEmpty || !project.freezeFrameSegments.isEmpty {
            return try await exportWithCompositor(
                inputs,
                format: .gif,
                quality: quality,
                codec: codec,
                destination: destination,
                progress: progress,
                status: status
            )
        }

        if !project.trimRegions.isEmpty || project.hasSpeedChanges {
            return try await CutExporter.exportGIF(
                source: project.sourceVideoURL,
                trimRegions: project.trimRegions,
                speedSegments: project.effectSegments.speedSegments,
                quality: quality,
                destination: destination,
                progress: progress,
                status: status
            )
        }

        let options = ExportOptions(format: .gif, quality: quality, destination: destination)
        return try await VideoExporter.export(
            source: project.sourceVideoURL,
            options: options,
            progress: progress,
            status: status
        )
    }

    private func prepareCompositorExportInputs(for inputs: FrozenCompositorExportInputs) async -> (
        cursorTimeline: SmoothedCursorTimeline?,
        overlayProvider: CursorOverlayProvider?,
        zoomInterpolator: ZoomInterpolator?
    ) {
        let project = inputs.project
        let cursorTimeline: SmoothedCursorTimeline?
        if let timelineTask = inputs.cursorTimelineTask {
            cursorTimeline = await timelineTask.value
        } else {
            cursorTimeline = inputs.fallbackCursorTimeline
        }

        let overlayProvider: CursorOverlayProvider?
        if inputs.renderCursor {
            if let overlayTask = inputs.cursorOverlayProviderTask {
                overlayProvider = await overlayTask.value
            } else {
                overlayProvider = inputs.fallbackCursorOverlayProvider
            }
        } else {
            overlayProvider = nil
        }

        let zoomSegments = project.zoomSegments
        let videoSize = project.videoSize
        let cropRect = project.cropRect
        let zoomInterpolator: ZoomInterpolator?
        if !zoomSegments.isEmpty {
            zoomInterpolator = await Task.detached(priority: .userInitiated) {
                ZoomInterpolator(
                    segments: zoomSegments,
                    frameSize: videoSize,
                    cursorTimeline: cursorTimeline,
                    cropRect: cropRect
                )
            }.value
        } else {
            zoomInterpolator = nil
        }

        return (cursorTimeline, overlayProvider, zoomInterpolator)
    }

    private func exportWithCompositor(
        _ inputs: FrozenCompositorExportInputs,
        format: ExportFormat,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL,
        precomputedNormalizationPlan: AudioNormalizationPlan? = nil,
        progress: @escaping @Sendable (Double) -> Void,
        status: @escaping @Sendable (ExportStatus) -> Void
    ) async throws -> URL {
        let project = inputs.project
        let (cursorTimeline, overlayProvider, zoomInterpolator) = await prepareCompositorExportInputs(for: inputs)

        return try await withExportHTMLRasterizer(hasHTMLOverlays: inputs.hasHTMLOverlays) { activeRasterizer in
            switch format {
            case .mp4, .m4a:
                return try await CompositorExporter.export(
                    source: project.sourceVideoURL,
                    project: project,
                    cursorTimeline: cursorTimeline,
                    zoomInterpolator: zoomInterpolator,
                    blurEffects: inputs.blurEffects,
                    cursorImage: inputs.cursorImage,
                    cursorSprites: inputs.cursorSprites,
                    cursorOverlayProvider: overlayProvider,
                    keystrokeTimeline: inputs.keystrokeTimeline,
                    keystrokeOverlay: inputs.keystrokeOverlay,
                    captionTimeline: inputs.captionTimeline,
                    captionStyle: inputs.captionStyle,
                    applyTrimRegions: true,
                    destination: destination,
                    quality: quality,
                    codec: codec,
                    audioMix: project.audioTracks,
                    normalizeAudio: project.normalizeAudio,
                    precomputedNormalizationPlan: precomputedNormalizationPlan,
                    htmlRasterizer: activeRasterizer,
                    progress: progress,
                    status: status
                )
            case .gif:
                return try await CompositorExporter.exportGIF(
                    source: project.sourceVideoURL,
                    project: project,
                    cursorTimeline: cursorTimeline,
                    zoomInterpolator: zoomInterpolator,
                    blurEffects: inputs.blurEffects,
                    cursorImage: inputs.cursorImage,
                    cursorSprites: inputs.cursorSprites,
                    cursorOverlayProvider: overlayProvider,
                    keystrokeTimeline: inputs.keystrokeTimeline,
                    keystrokeOverlay: inputs.keystrokeOverlay,
                    captionTimeline: inputs.captionTimeline,
                    captionStyle: inputs.captionStyle,
                    applyTrimRegions: true,
                    destination: destination,
                    quality: quality,
                    htmlRasterizer: activeRasterizer,
                    progress: progress,
                    status: status
                )
            }
        }
    }

    // MARK: - Time Formatting

    func formatTime(_ seconds: TimeInterval) -> String {
        // Round once up front so 0.9999… reads 1.0 and 59.99 carries into the minute.
        let totalTenths: Int64
        if seconds.isFinite && seconds > 0 {
            let scaled = (seconds * 10).rounded()
            let maxTenths: Int64 = 1 << 62
            totalTenths = scaled >= Double(maxTenths) ? maxTenths : Int64(scaled)
        } else {
            totalTenths = 0
        }
        let mins = totalTenths / 600
        let secs = (totalTenths % 600) / 10
        let tenths = totalTenths % 10
        if ownsSourceFile && mins >= 60 {
            return String(format: "%lld:%02lld:%02lld.%lld", mins / 60, mins % 60, secs, tenths)
        }
        return String(format: "%lld:%02lld.%lld", mins, secs, tenths)
    }

    // MARK: - Private

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [weak self] cmTime in
            MainActor.assumeIsolated {
                self?.handlePeriodicTimeObserver(cmTime)
            }
        }
    }

    private func handlePeriodicTimeObserver(_ cmTime: CMTime) {
        guard !isShutDown, isPlaying, !isHoldingFreezeFrame, !shouldResumePlaybackAfterSeek else { return }
        let time = cmTime.seconds
        guard time.isFinite else { return }

        let mapper = timelineMap
        let adjusted = skipTrimRegions(from: time)
        if adjusted - time > 0.05 {
            if let entryFreeze = mapper.crossedFreezeSegment(
                from: lastObservedPlaybackTime,
                to: time,
                excluding: triggeredFreezeIDs
            ) {
                currentTime = entryFreeze.sourceTime
                lastObservedPlaybackTime = entryFreeze.sourceTime
                triggerFreezeHold(for: entryFreeze)
                return
            }
            if adjusted >= effectiveEndTime - 0.03 {
                if triggerTerminalFreezeIfNeeded(mapper: mapper) {
                    return
                }
                pause()
                currentTime = effectiveEndTime
                return
            }
            if let exitFreeze = mapper.freezeSegment(
                at: adjusted,
                excluding: triggeredFreezeIDs
            ) {
                currentTime = exitFreeze.sourceTime
                lastObservedPlaybackTime = exitFreeze.sourceTime
                triggerFreezeHold(for: exitFreeze)
                return
            }
            seek(to: adjusted, exact: true)
            return
        }

        // Check if playback crossed a FreezeFrameSegment
        if let freeze = mapper.crossedFreezeSegment(
            from: lastObservedPlaybackTime,
            to: time,
            excluding: triggeredFreezeIDs
        ) {
            currentTime = freeze.sourceTime
            lastObservedPlaybackTime = freeze.sourceTime
            triggerFreezeHold(for: freeze)
            return
        }

        // Dynamically apply SpeedSegment pitch mode and playback rate during live playback
        let params = mapper.playbackParameters(at: time)
        syncLivePlaybackPitch(at: time, mapper: mapper, precomputedParams: params)
        correctCameraDrift(at: time)
        applyPlaybackSpeed(at: time, timelineRate: params.rate)

        lastObservedPlaybackTime = time
        currentTime = time
        if time >= effectiveEndTime - 0.03 {
            if triggerTerminalFreezeIfNeeded(mapper: mapper) {
                return
            }
            pause()
            currentTime = effectiveEndTime
        }
    }

    private func setupEndObserver() {
        endObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handlePlaybackDidReachEnd()
            }
        }
    }

    private func handlePlaybackDidReachEnd() {
        guard !isShutDown, isPlaying, !isHoldingFreezeFrame, !shouldResumePlaybackAfterSeek else { return }
        let mapper = timelineMap
        if triggerTerminalFreezeIfNeeded(mapper: mapper) {
            return
        }
        pause()
        currentTime = effectiveEndTime
    }
}

/// Implements Apple QA1820-style in-flight seek coalescing so high-frequency
/// timeline scrubbing keeps at most one `AVPlayer.seek` in flight at a time
/// and chases to the latest requested target when it completes.
@MainActor
final class SeekCoalescer {
    struct Request: Equatable {
        let time: TimeInterval
        let exact: Bool
    }

    typealias PerformSeek = (
        _ time: CMTime,
        _ tolerance: CMTime,
        _ completion: @escaping @Sendable (Bool) -> Void
    ) -> Void

    static let approximateTolerance = CMTime(seconds: 0.05, preferredTimescale: 600)

    private let performSeek: PerformSeek
    private let onSeekSettled: (Request, Bool) -> Void

    private(set) var isSeekInProgress = false
    private(set) var pendingRequest: Request?
    private(set) var lastRequestedExact = true
    private var generation: UInt64 = 0

    init(
        performSeek: @escaping PerformSeek,
        onSeekSettled: @escaping (Request, Bool) -> Void = { _, _ in }
    ) {
        self.performSeek = performSeek
        self.onSeekSettled = onSeekSettled
    }

    func requestSeek(to time: TimeInterval, exact: Bool) {
        let request = Request(time: time, exact: exact)
        lastRequestedExact = exact

        if isSeekInProgress {
            pendingRequest = request
            return
        }

        dispatch(request)
    }

    func cancelPending() {
        generation &+= 1
        isSeekInProgress = false
        pendingRequest = nil
        lastRequestedExact = true
    }

    private func dispatch(_ request: Request) {
        isSeekInProgress = true
        pendingRequest = nil

        let currentGeneration = generation
        let cmTime = CMTime(seconds: request.time, preferredTimescale: 600)
        let tolerance: CMTime = request.exact ? .zero : Self.approximateTolerance

        performSeek(cmTime, tolerance) { [weak self] finished in
            Task { @MainActor [weak self] in
                self?.handleSeekCompletion(
                    request: request,
                    finished: finished,
                    generation: currentGeneration
                )
            }
        }
    }

    private func handleSeekCompletion(
        request: Request,
        finished: Bool,
        generation completedGeneration: UInt64
    ) {
        guard completedGeneration == generation else { return }

        isSeekInProgress = false
        onSeekSettled(request, finished)

        if let next = pendingRequest {
            pendingRequest = nil
            dispatch(next)
        }
    }
}
