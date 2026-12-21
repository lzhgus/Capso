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

    var project: RecordingProject {
        didSet {
            if savedRecording != nil && !isProjectDirtySinceSave {
                isProjectDirtySinceSave = true
            }
            if isSubtitleTextOnlyMutation {
                subtitleCuesRevision &+= 1
                subtitleTextRevision &+= 1
                return
            }

            let subtitlesChanged = oldValue.subtitleCues != project.subtitleCues
            var subtitleIDsChanged = false
            if subtitlesChanged {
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

            let trimsChanged = Self.trimRegionsChanged(oldValue.trimRegions, project.trimRegions)
            if !Self.idsMatch(oldValue.effectSegments, project.effectSegments)
                || !Self.idsMatch(oldValue.trimRegions, project.trimRegions)
                || !Self.idsMatch(oldValue.speedSegments, project.speedSegments)
                || !Self.idsMatch(oldValue.freezeFrameSegments, project.freezeFrameSegments)
                || subtitleIDsChanged {
                timelineStructureVersion &+= 1
            }

            handleProjectTelemetrySettingsChange(from: oldValue, to: project)

            if oldValue.audioMix != project.audioMix {
                scheduleAudioMixUpdate(immediate: !shouldDebounceAudioMix(for: project.audioMix))
            }

            if trimsChanged {
                rebuildTrimCache()
                scheduleCursorTimelineRebuild(debounced: isInteractiveTrimEdit)
            }

            let durationChanged = oldValue.videoDuration != project.videoDuration
            let speedChanged = oldValue.speedSegments != project.speedSegments
            let freezeChanged = oldValue.freezeFrameSegments != project.freezeFrameSegments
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
    var exportCodec: VideoCodec
    var exportQuality: ExportQuality = .maximum
    var selectedInspectorTab: InspectorTab = .frameStyle

    // MARK: - Playback

    let player: AVPlayer
    private(set) var isPlaying: Bool = false
    private(set) var isHoldingFreezeFrame: Bool = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var nominalFrameRate: Double = 30.0
    /// Source video track's display orientation transform (e.g., 90°/180°/270° rotated
    /// imported phone videos) applied in `MetalPreviewRenderer` before compositing.
    private(set) var videoPreferredTransform: CGAffineTransform
    @ObservationIgnored private let shouldResolveVideoPreferredTransform: Bool
    /// Incremented when a seek settles so Metal preview wakes on demand
    /// without observing 30Hz `currentTime` updates during playback.
    private(set) var seekRevision: Int = 0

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
    }

    private var undoStack = ProjectUndoStack(capacity: 60)
    @ObservationIgnored private var undoGroupBaseline: RecordingProject?
    @ObservationIgnored private var activeUndoGroupOwner: UndoGroupOwner?
    @ObservationIgnored private var isImplicitOwnedUndoGroup = false
    @ObservationIgnored nonisolated(unsafe) private var undoCoalesceIdleTask: Task<Void, Never>?

    var canUndo: Bool { undoStack.canUndo }
    var canRedo: Bool { undoStack.canRedo }

    func recordUndoSnapshot() {
        if isImplicitOwnedUndoGroup {
            commitUndoGroup()
        }
        undoStack.recordBeforeMutation(project)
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
    }

    func commitUndoGroup(owner: UndoGroupOwner? = nil, changed: Bool? = nil) {
        if let owner, activeUndoGroupOwner != owner {
            return
        }
        undoCoalesceIdleTask?.cancel()
        undoCoalesceIdleTask = nil
        let didChange = changed ?? (undoGroupBaseline.map { $0 != project } ?? false)
        undoGroupBaseline = nil
        activeUndoGroupOwner = nil
        isImplicitOwnedUndoGroup = false
        invalidateSnapTargetsCache()
        undoStack.commitCoalescedEdit(changed: didChange)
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
        Binding(
            get: { self.project[keyPath: keyPath] },
            set: { newValue in
                guard self.project[keyPath: keyPath] != newValue else { return }
                self.recordUndoSnapshot()
                self.project[keyPath: keyPath] = newValue
            }
        )
    }

    func coalescedUndoBinding<Value: Equatable>(
        _ keyPath: WritableKeyPath<RecordingProject, Value>
    ) -> Binding<Value> {
        Binding(
            get: { self.project[keyPath: keyPath] },
            set: { newValue in
                guard self.project[keyPath: keyPath] != newValue else { return }
                if !self.undoStack.isCoalescing || self.isImplicitOwnedUndoGroup {
                    self.recordUndoSnapshot()
                }
                self.project[keyPath: keyPath] = newValue
            }
        )
    }

    func coalescedTextUndoBinding(
        _ keyPath: WritableKeyPath<RecordingProject, String>,
        owner: UndoGroupOwner
    ) -> Binding<String> {
        Binding(
            get: { self.project[keyPath: keyPath] },
            set: { newValue in
                guard self.project[keyPath: keyPath] != newValue else { return }
                self.beginOrContinueOwnedUndoGroup(owner)
                self.project[keyPath: keyPath] = newValue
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
            let didChange = undoGroupBaseline.map { $0 != project } ?? false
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

    func undo() {
        undoCoalesceIdleTask?.cancel()
        undoCoalesceIdleTask = nil
        undoGroupBaseline = nil
        activeUndoGroupOwner = nil
        isImplicitOwnedUndoGroup = false
        guard let previous = undoStack.undo(current: project) else { return }
        invalidateSnapTargetsCache()
        project = previous
        refreshProjectDirtySinceSave()
        reconcileSelectionsAfterProjectRestore()
    }

    func redo() {
        undoCoalesceIdleTask?.cancel()
        undoCoalesceIdleTask = nil
        undoGroupBaseline = nil
        activeUndoGroupOwner = nil
        isImplicitOwnedUndoGroup = false
        guard let next = undoStack.redo(current: project) else { return }
        invalidateSnapTargetsCache()
        project = next
        refreshProjectDirtySinceSave()
        reconcileSelectionsAfterProjectRestore()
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

    private(set) var timelineThumbnails: [TimelineThumbnailItem] = []
    private(set) var audioWaveformPeaks: [Float] = []
    private(set) var audioTrackCount: Int = 0
    var showsAudioWaveform: Bool = true
    var activeSnapGuideTime: TimeInterval?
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
    private(set) var timelineStructureVersion: UInt64 = 0

    /// Cached immutable `TimelineMap` snapshot rebuilt only when `videoDuration`,
    /// `trimRegions`, `speedSegments`, or `freezeFrameSegments` change.
    private(set) var timelineMap: TimelineMap
    private(set) var timelineMapBuildCount: Int = 0

    private func rebuildTimelineMap() {
        timelineMap = TimelineMap(project: project)
        timelineMapBuildCount += 1
    }

    var effectiveOutputDuration: TimeInterval {
        timelineMap.outputDuration
    }

    // MARK: - Export State & Completion Banner

    var isExporting: Bool = false
    var exportProgress: Double = 0
    var exportStatusMessage: String?
    var lastExportBanner: ExportCompletionBanner?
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
        let dirty = savedRecording.project != project
        if isProjectDirtySinceSave != dirty {
            isProjectDirtySinceSave = dirty
        }
    }

    var hasUnsavedRecording: Bool {
        project.ownsSourceFile && (savedRecording == nil || isProjectDirtySinceSave)
    }

    var needsRecordingSave: Bool {
        guard project.ownsSourceFile else { return false }
        guard let savedRecording else { return true }
        if isProjectDirtySinceSave {
            if savedRecording.project != project {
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

    /// Idempotent session teardown invoked on confirmed window close (`windowWillClose`).
    /// Immediately stops playback, cancels pending seeks and all background/UI tasks,
    /// removes observers, invalidates generations, and shrinks shared render caches when
    /// the last live editor session closes.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true

        // Stop playback and pending seeks immediately.
        pause()
        seekCoalescer?.cancelPending()
        playerItem.cancelPendingSeeks()

        // Invalidate all async generations so any late completion is discarded.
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
    private(set) var subtitleTimingRevision: UInt64 = 0
    /// Incremented on every subtitle text or timing mutation.
    private(set) var subtitleTextRevision: UInt64 = 0
    @ObservationIgnored private var isSubtitleTextOnlyMutation = false
    @ObservationIgnored private var subtitleCueIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var appliedLiveAudioTimePitchAlgorithm: AVAudioTimePitchAlgorithm?
    @ObservationIgnored private var triggeredFreezeIDs: Set<UUID> = []
    let playerItem: AVPlayerItem

    @ObservationIgnored private var sortedTrimRegions: [TrimRegion] = []
    @ObservationIgnored private var mergedTrimRanges: [(start: TimeInterval, end: TimeInterval)] = []
    @ObservationIgnored private var isInteractiveTrimEdit = false
    @ObservationIgnored private var hasPendingDeferredCursorRebuild = false
    @ObservationIgnored nonisolated(unsafe) private var cursorTimelineDebounceTask: Task<Void, Never>?
    @ObservationIgnored var cursorTimelineDragDebounceNanoseconds: UInt64 = 120_000_000
    private(set) var rebuildTrimCacheCount: Int = 0
    private(set) var effectiveStartTime: TimeInterval = 0
    private(set) var effectiveEndTime: TimeInterval = 0
    private(set) var timelineCuts: [TrimRegion] = []

    // MARK: - Init

    init(
        project: RecordingProject,
        outputFormat: EditorOutputFormat,
        exportCodec: VideoCodec = AppSettings().recordingVideoCodec,
        videoPreferredTransform: CGAffineTransform? = nil,
        telemetryLoader: @escaping TelemetryLoader = { try CursorTelemetry.load(from: $0) },
        autoZoomDetector: @escaping AutoZoomDetectorHandler = {
            AutoZoomDetector.detect(sortedTelemetry: $0, duration: $1)
        },
        services: EditorServiceContainer? = nil
    ) {
        self.project = project
        self.outputFormat = outputFormat
        self.exportCodec = exportCodec
        self.videoPreferredTransform = videoPreferredTransform ?? .identity
        self.shouldResolveVideoPreferredTransform = (videoPreferredTransform == nil)
        self.telemetryLoader = telemetryLoader
        self.autoZoomDetector = autoZoomDetector
        let resolvedServices = services ?? EditorServiceContainer.live(translationBridge: translationBridge)
        self.services = resolvedServices
        self.htmlFrameRasterizer = resolvedServices.htmlFrameRasterizer

        let asset = AVURLAsset(url: project.sourceVideoURL)
        self.playerItem = AVPlayerItem(asset: asset)
        self.player = AVPlayer(playerItem: playerItem)
        self.duration = project.videoDuration
        self.effectiveEndTime = project.videoDuration
        self.timelineMap = TimelineMap(project: project)
        self.timelineMapBuildCount = 1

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
        startInitialTelemetryPipeline()
        startTimelineMediaLoad()
        scheduleAudioMixUpdate(immediate: true)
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
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserverToken {
            NotificationCenter.default.removeObserver(endObserverToken)
        }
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
                        self.project.videoSize = orientedSize
                        if self.project.recordingAreaSize == loadedNaturalSize {
                            self.project.recordingAreaSize = orientedSize
                        }
                    }
                }
            }

            let media = await loader(url, videoDuration)
            guard !Task.isCancelled, let self else { return }
            self.nominalFrameRate = fps
            self.timelineThumbnails = media.thumbnails
            self.audioWaveformPeaks = media.waveformPeaks
            self.audioTrackCount = media.audioTrackCount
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
        let targetAlgorithm: AVAudioTimePitchAlgorithm = preservesPitch ? .timeDomain : .varispeed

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
            let targetAlgorithm: AVAudioTimePitchAlgorithm = self.timelineMap
                .preservesPitch(at: self.currentTime) ? .timeDomain : .varispeed
            if self.playerItem.audioTimePitchAlgorithm != targetAlgorithm {
                self.playerItem.audioTimePitchAlgorithm = targetAlgorithm
            }
            self.appliedLiveAudioTimePitchAlgorithm = targetAlgorithm
            if let mix {
                self.playerItem.audioMix = AudioMixHelper.applyingAudioTimePitchAlgorithm(
                    targetAlgorithm,
                    to: mix
                )
            } else {
                self.playerItem.audioMix = nil
            }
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
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [capturedTime, expectedGeneration] in
                guard !self.isShutDown, self.playbackGeneration == expectedGeneration else { return }
                self.currentTime = capturedTime
                self.lastObservedPlaybackTime = capturedTime
                let mapper = self.timelineMap
                let params = mapper.playbackParameters(at: capturedTime)
                self.syncLivePlaybackPitch(at: capturedTime, mapper: mapper, precomputedParams: params)
                self.isPlaying = true
                if let initialFreeze = mapper.freezeSegment(
                    at: capturedTime,
                    excluding: self.triggeredFreezeIDs
                ) {
                    self.currentTime = initialFreeze.sourceTime
                    self.lastObservedPlaybackTime = initialFreeze.sourceTime
                    self.triggerFreezeHold(for: initialFreeze)
                } else {
                    let rate = Float(params.rate)
                    self.player.playImmediately(atRate: rate)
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
        isPlaying = false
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
        seekCoalescer?.requestSeek(to: adjusted, exact: exact)
    }

    /// Coalesced approximate seek for interactive scrubbing/dragging.
    func scrub(to time: TimeInterval) {
        seek(to: time, exact: false)
    }

    /// Steps backward or forward by a single video frame (`←` / `→`).
    func stepFrame(forward: Bool) {
        if isPlaying { pause() }
        let frameDuration = 1.0 / max(1.0, nominalFrameRate)
        let delta = forward ? frameDuration : -frameDuration
        let target = max(0, min(duration, currentTime + delta))
        seek(to: target, exact: true)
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
                return
            }
            self.isHoldingFreezeFrame = false
            self.currentTime = segment.sourceTime
            self.lastObservedPlaybackTime = segment.sourceTime
            let params = mapper.playbackParameters(at: segment.sourceTime)
            self.syncLivePlaybackPitch(at: segment.sourceTime, mapper: mapper, precomputedParams: params)
            let rate = Float(params.rate)
            self.player.playImmediately(atRate: rate)
        }
    }

    // MARK: - Selection Management

    var selectedCutRegionID: UUID?
    var selectedEffectSegmentID: UUID?
    var selectedSpeedSegmentID: UUID?
    var selectedFreezeSegmentID: UUID?
    var selectedSubtitleCueID: UUID?
    var isCropModeActive: Bool = false

    var selectedCutRegion: TrimRegion? {
        guard let id = selectedCutRegionID else { return nil }
        return project.trimRegions.first { $0.id == id }
    }

    var selectedEffectSegment: RecordingEffectSegment? {
        guard let id = selectedEffectSegmentID else { return nil }
        return project.effectSegments.first { $0.id == id }
    }

    var selectedSpeedSegment: SpeedSegment? {
        guard let id = selectedSpeedSegmentID else { return nil }
        return project.speedSegments.first { $0.id == id }
    }

    var selectedFreezeSegment: FreezeFrameSegment? {
        guard let id = selectedFreezeSegmentID else { return nil }
        return project.freezeFrameSegments.first { $0.id == id }
    }

    var selectedSubtitleCue: SubtitleCue? {
        guard let id = selectedSubtitleCueID else { return nil }
        return project.subtitleCues.first { $0.id == id }
    }

    func clearSelection() {
        selectedCutRegionID = nil
        selectedEffectSegmentID = nil
        selectedSpeedSegmentID = nil
        selectedFreezeSegmentID = nil
        selectedSubtitleCueID = nil
    }

    func selectCut(_ id: UUID?) {
        clearSelection()
        selectedCutRegionID = id
        if id != nil { selectedInspectorTab = .effects }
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
        clearSelection()
        selectedSpeedSegmentID = id
        if id != nil { selectedInspectorTab = .effects }
    }

    func selectFreeze(_ id: UUID?) {
        clearSelection()
        selectedFreezeSegmentID = id
        if id != nil { selectedInspectorTab = .effects }
    }

    func selectSubtitleCue(_ id: UUID?) {
        clearSelection()
        selectedSubtitleCueID = id
        if id != nil { selectedInspectorTab = .subtitles }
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

    func updateMarker(id: UUID, label: String) {
        guard let idx = project.markers.firstIndex(where: { $0.id == id }) else { return }
        recordUndoSnapshot()
        project.markers[idx].label = label
    }

    // MARK: - Trim & Cut

    private func rebuildTrimCache() {
        rebuildTrimCacheCount += 1
        let sorted = project.trimRegions.sorted { $0.startTime < $1.startTime }
        sortedTrimRegions = sorted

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

    func setHeadTrim(to time: TimeInterval, exact: Bool = true) {
        let clampedEnd = min(max(0, time), duration)
        let existingHeadIndices = project.trimRegions.indices.filter { project.trimRegions[$0].startTime < 0.01 }

        if time > 0.01 {
            if existingHeadIndices.count == 1 {
                let existing = project.trimRegions[existingHeadIndices[0]]
                if abs(existing.startTime) <= 1e-9 && abs(existing.endTime - clampedEnd) <= 1e-9 {
                    if exact { flushDeferredCursorTimelineRebuildIfNeeded() }
                    if currentTime < time {
                        seek(to: time, exact: exact)
                    }
                    return
                }
            }
            let reusedID = existingHeadIndices.first.map { project.trimRegions[$0].id } ?? UUID()
            var updated = project.trimRegions
            updated.removeAll { $0.startTime < 0.01 }
            updated.append(TrimRegion(id: reusedID, startTime: 0, endTime: clampedEnd))
            recordUndoSnapshot()
            isInteractiveTrimEdit = !exact
            project.trimRegions = updated
            isInteractiveTrimEdit = false
        } else if !existingHeadIndices.isEmpty {
            var updated = project.trimRegions
            updated.removeAll { $0.startTime < 0.01 }
            recordUndoSnapshot()
            isInteractiveTrimEdit = !exact
            project.trimRegions = updated
            isInteractiveTrimEdit = false
        }

        if exact {
            flushDeferredCursorTimelineRebuildIfNeeded()
        }
        if currentTime < time {
            seek(to: time, exact: exact)
        }
    }

    func setTailTrim(to time: TimeInterval, exact: Bool = true) {
        let clampedStart = max(0, min(time, duration))
        let existingTailIndices = project.trimRegions.indices.filter { project.trimRegions[$0].endTime >= duration - 0.01 }

        if time < duration - 0.01 {
            if existingTailIndices.count == 1 {
                let existing = project.trimRegions[existingTailIndices[0]]
                if abs(existing.startTime - clampedStart) <= 1e-9 && abs(existing.endTime - duration) <= 1e-9 {
                    if exact { flushDeferredCursorTimelineRebuildIfNeeded() }
                    if currentTime > time {
                        seek(to: time, exact: exact)
                    }
                    return
                }
            }
            let reusedID = existingTailIndices.first.map { project.trimRegions[$0].id } ?? UUID()
            var updated = project.trimRegions
            updated.removeAll { $0.endTime >= duration - 0.01 }
            updated.append(TrimRegion(id: reusedID, startTime: clampedStart, endTime: duration))
            recordUndoSnapshot()
            isInteractiveTrimEdit = !exact
            project.trimRegions = updated
            isInteractiveTrimEdit = false
        } else if !existingTailIndices.isEmpty {
            var updated = project.trimRegions
            updated.removeAll { $0.endTime >= duration - 0.01 }
            recordUndoSnapshot()
            isInteractiveTrimEdit = !exact
            project.trimRegions = updated
            isInteractiveTrimEdit = false
        }

        if exact {
            flushDeferredCursorTimelineRebuildIfNeeded()
        }
        if currentTime > time {
            seek(to: time, exact: exact)
        }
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
        recordUndoSnapshot()
        let region = TrimRegion(startTime: time, endTime: time + dur)
        project.trimRegions.append(region)
        selectCut(region.id)
        if currentTime >= region.startTime && currentTime < region.endTime {
            seek(to: region.endTime)
        }
    }

    func moveCutRegion(id: UUID, to newStart: TimeInterval, exact: Bool = true) {
        guard let index = project.trimRegions.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.trimRegions[index]
        let dur = existing.duration
        let clamped = max(0, min(duration - dur, newStart))
        let clampedEnd = clamped + dur
        if abs(existing.startTime - clamped) <= 1e-9 && abs(existing.endTime - clampedEnd) <= 1e-9 {
            if exact { flushDeferredCursorTimelineRebuildIfNeeded() }
            if currentTime >= clamped && currentTime < clampedEnd {
                seek(to: clampedEnd, exact: exact)
            }
            return
        }
        var updated = project.trimRegions
        updated[index].startTime = clamped
        updated[index].endTime = clampedEnd
        recordUndoSnapshot()
        isInteractiveTrimEdit = !exact
        project.trimRegions = updated
        isInteractiveTrimEdit = false
        if exact {
            flushDeferredCursorTimelineRebuildIfNeeded()
        }
        if currentTime >= clamped && currentTime < clampedEnd {
            seek(to: clampedEnd, exact: exact)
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
        var nextStart = existing.startTime
        var nextEnd = existing.endTime
        if let newStart {
            nextStart = max(0, min(nextEnd - 0.2, newStart))
        }
        if let newEnd {
            nextEnd = min(duration, max(nextStart + 0.2, newEnd))
        }
        if abs(existing.startTime - nextStart) <= 1e-9 && abs(existing.endTime - nextEnd) <= 1e-9 {
            if exact { flushDeferredCursorTimelineRebuildIfNeeded() }
            return
        }
        var updated = project.trimRegions
        updated[index].startTime = nextStart
        updated[index].endTime = nextEnd
        recordUndoSnapshot()
        isInteractiveTrimEdit = !exact
        project.trimRegions = updated
        isInteractiveTrimEdit = false
        if exact {
            flushDeferredCursorTimelineRebuildIfNeeded()
        }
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

    func addSpeedSegment(at time: TimeInterval, rate: Double = 2.0) {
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
        let dur = existing.sourceDuration
        let clamped = max(0, min(duration - dur, newStart))
        let clampedEnd = clamped + dur
        guard abs(existing.startTime - clamped) > 1e-9 || abs(existing.endTime - clampedEnd) > 1e-9 else { return }
        recordUndoSnapshot()
        project.speedSegments[idx].startTime = clamped
        project.speedSegments[idx].endTime = clampedEnd
    }

    func resizeSpeedSegment(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        guard let idx = project.speedSegments.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.speedSegments[idx]
        var nextStart = existing.startTime
        var nextEnd = existing.endTime
        if let newStart {
            nextStart = max(0, min(nextEnd - 0.25, newStart))
        }
        if let newEnd {
            nextEnd = min(duration, max(nextStart + 0.25, newEnd))
        }
        guard abs(existing.startTime - nextStart) > 1e-9 || abs(existing.endTime - nextEnd) > 1e-9 else { return }
        recordUndoSnapshot()
        project.speedSegments[idx].startTime = nextStart
        project.speedSegments[idx].endTime = nextEnd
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

    func addZoomSegment(at time: TimeInterval) {
        let dur = min(3.0, self.duration - time)
        guard dur > 0.5 else { return }
        recordUndoSnapshot()
        let segment = RecordingEffectSegment(
            startTime: time,
            endTime: time + dur,
            payload: .zoom(ZoomEffectPayload(zoomLevel: 1.5, focusMode: .followCursor))
        )
        project.effectSegments.append(segment)
        selectEffect(segment.id)
    }

    func addBlurEffect(at time: TimeInterval) {
        let dur = min(3.0, self.duration - time)
        guard dur > 0.5 else { return }
        recordUndoSnapshot()
        let segment = RecordingEffectSegment(
            startTime: time,
            endTime: time + dur,
            payload: .blur(BlurEffectPayload())
        )
        project.effectSegments.append(segment)
        selectEffect(segment.id)
    }

    func addSpotlightEffect(at time: TimeInterval) {
        let dur = min(3.0, self.duration - time)
        guard dur > 0.5 else { return }
        recordUndoSnapshot()
        let segment = RecordingEffectSegment(
            startTime: time,
            endTime: time + dur,
            payload: .spotlight(SpotlightEffectPayload())
        )
        project.effectSegments.append(segment)
        selectEffect(segment.id)
    }

    func addMotion3DEffect(at time: TimeInterval) {
        let dur = min(3.0, self.duration - time)
        guard dur > 0.5 else { return }
        recordUndoSnapshot()
        let segment = RecordingEffectSegment(
            startTime: time,
            endTime: time + dur,
            payload: .motion3d(Motion3DEffectPayload())
        )
        project.effectSegments.append(segment)
        selectEffect(segment.id)
    }

    func addStickerEffect(
        at time: TimeInterval,
        assetIdentifier: String = "badge.star",
        customImagePath: String? = nil
    ) {
        let dur = min(3.0, self.duration - time)
        guard dur > 0.5 else { return }
        recordUndoSnapshot()
        let segment = RecordingEffectSegment(
            startTime: time,
            endTime: time + dur,
            payload: .sticker(
                StickerEffectPayload(
                    assetIdentifier: assetIdentifier,
                    customImagePath: customImagePath
                )
            )
        )
        project.effectSegments.append(segment)
        selectEffect(segment.id)
    }

    func addHTMLOverlay(template: BuiltInMotionTemplate, at time: TimeInterval) {
        let start = max(0, min(duration - 0.5, time))
        let dur = min(template.defaultDuration, duration - start)
        guard dur >= 0.5 else { return }
        recordUndoSnapshot()
        let payload = template.makeDefaultPayload()
        let segment = RecordingEffectSegment(
            startTime: start,
            endTime: start + dur,
            payload: .htmlOverlay(payload)
        )
        project.effectSegments.append(segment)
        selectEffect(segment.id)
    }

    func addCustomHTMLOverlay(
        html: String,
        templateID: String,
        schema: [HTMLParamSchema],
        at time: TimeInterval
    ) {
        let start = max(0, min(duration - 0.5, time))
        let dur = min(3.5, duration - start)
        guard dur >= 0.5 else { return }
        recordUndoSnapshot()
        let defaults = HTMLMotionContract.defaultParameters(from: schema)
        let payload = HTMLOverlayPayload(
            templateID: templateID,
            customHTMLContent: html,
            parameters: defaults,
            rect: NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        )
        let segment = RecordingEffectSegment(
            startTime: start,
            endTime: start + dur,
            payload: .htmlOverlay(payload)
        )
        project.effectSegments.append(segment)
        selectEffect(segment.id)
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
        project.cursorTelemetryURL != nil
    }

    /// Render a software cursor only when this project is meant to show a
    /// cursor and telemetry exists to drive it.
    var shouldRenderCursorOverlay: Bool {
        project.showsCursor && project.cursorTelemetryURL != nil
    }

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
        recordUndoSnapshot()
        var updated = project.zoomSegments.filter { $0.source != .auto }
        updated.append(contentsOf: suggested)
        updated.sort { $0.startTime < $1.startTime }
        project.zoomSegments = updated

        if let selID = selectedEffectSegmentID,
           !project.effectSegments.contains(where: { $0.id == selID }) {
            selectedEffectSegmentID = nil
        }

        return suggested.count
    }

    func removeEffectSegment(id: UUID) {
        recordUndoSnapshot()
        project.effectSegments.removeAll { $0.id == id }
        if selectedEffectSegmentID == id { selectedEffectSegmentID = nil }
    }

    func moveEffectSegment(id: UUID, to newStart: TimeInterval) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.effectSegments[index]
        let dur = existing.duration
        let clamped = max(0, min(duration - dur, newStart))
        let clampedEnd = clamped + dur
        guard abs(existing.startTime - clamped) > 1e-9 || abs(existing.endTime - clampedEnd) > 1e-9 else { return }
        recordUndoSnapshot()
        project.effectSegments[index].startTime = clamped
        project.effectSegments[index].endTime = clampedEnd
    }

    func resizeEffectSegment(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }) else { return }
        let existing = project.effectSegments[index]
        var nextStart = existing.startTime
        var nextEnd = existing.endTime
        if let newStart {
            nextStart = max(0, min(nextEnd - 0.5, newStart))
        }
        if let newEnd {
            nextEnd = min(duration, max(nextStart + 0.5, newEnd))
        }
        guard abs(existing.startTime - nextStart) > 1e-9 || abs(existing.endTime - nextEnd) > 1e-9 else { return }
        recordUndoSnapshot()
        project.effectSegments[index].startTime = nextStart
        project.effectSegments[index].endTime = nextEnd
    }

    func setZoomLevel(id: UUID, level: Double) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .zoom(var payload) = project.effectSegments[index].payload else { return }
        let clamped = max(1.25, min(5.0, level))
        guard abs(payload.zoomLevel - clamped) > 1e-9 else { return }
        recordUndoSnapshot()
        payload.zoomLevel = clamped
        project.effectSegments[index].payload = .zoom(payload)
    }

    func setZoomFocusMode(id: UUID, mode: ZoomFocusMode) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .zoom(var payload) = project.effectSegments[index].payload else { return }
        guard payload.focusMode != mode else { return }
        recordUndoSnapshot()
        payload.focusMode = mode
        project.effectSegments[index].payload = .zoom(payload)
    }

    func setBlurRadius(id: UUID, radius: Double) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .blur(var payload) = project.effectSegments[index].payload else { return }
        let clamped = max(2, min(48, radius))
        guard abs(payload.radius - clamped) > 1e-9 else { return }
        recordUndoSnapshot()
        payload.radius = clamped
        project.effectSegments[index].payload = .blur(payload)
    }

    func setBlurRect(id: UUID, rect: NormalizedRect) {
        setEffectRect(id: id, rect: rect)
    }

    /// Unified rect updater serving Blur, Spotlight, Sticker, and HTML Overlay regions.
    func setEffectRect(id: UUID, rect: NormalizedRect) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              let existingRect = project.effectSegments[index].payload.regionRect else { return }
        let clamped = rect.clamped(minSize: 0.04)
        guard existingRect != clamped else { return }
        recordUndoSnapshot()
        project.effectSegments[index].payload.regionRect = clamped
    }

    func updateSpotlight(
        id: UUID,
        dimOpacity: Double? = nil,
        cornerRadius: Double? = nil,
        feather: Double? = nil
    ) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .spotlight(let existing) = project.effectSegments[index].payload else { return }
        var payload = existing
        if let dimOpacity { payload.dimOpacity = max(0, min(0.95, dimOpacity)) }
        if let cornerRadius { payload.cornerRadius = max(0, min(80, cornerRadius)) }
        if let feather { payload.feather = max(0, min(60, feather)) }
        guard payload != existing else { return }
        recordUndoSnapshot()
        project.effectSegments[index].payload = .spotlight(payload)
    }

    func updateMotion3D(
        id: UUID,
        tiltX: Double? = nil,
        tiltY: Double? = nil,
        pushScale: Double? = nil,
        easeIn: TimeInterval? = nil,
        easeOut: TimeInterval? = nil
    ) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .motion3d(let existing) = project.effectSegments[index].payload else { return }
        var payload = existing
        if let tiltX { payload.tiltX = max(-25, min(25, tiltX)) }
        if let tiltY { payload.tiltY = max(-25, min(25, tiltY)) }
        if let pushScale { payload.pushScale = max(0.85, min(1.35, pushScale)) }
        if let easeIn { payload.easeIn = max(0.05, min(1.5, easeIn)) }
        if let easeOut { payload.easeOut = max(0.05, min(1.5, easeOut)) }
        guard payload != existing else { return }
        recordUndoSnapshot()
        project.effectSegments[index].payload = .motion3d(payload)
    }

    func updateSticker(
        id: UUID,
        assetIdentifier: String? = nil,
        customImagePath: String?? = nil,
        opacity: Double? = nil,
        fadeDuration: TimeInterval? = nil
    ) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .sticker(let existing) = project.effectSegments[index].payload else { return }
        var payload = existing
        if let assetIdentifier { payload.assetIdentifier = assetIdentifier }
        if let customImagePath { payload.customImagePath = customImagePath }
        if let opacity { payload.opacity = max(0, min(1, opacity)) }
        if let fadeDuration { payload.fadeDuration = max(0, min(1.5, fadeDuration)) }
        guard payload != existing else { return }
        recordUndoSnapshot()
        project.effectSegments[index].payload = .sticker(payload)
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

    var isTranscribing: Bool = false
    var transcriptionError: String?
    var transcriptionNeedsPermissionSettings: Bool = false
    var transcriptionLocaleID: String = LocalSpeechTranscriber.normalizedSpeechLocaleID(Locale.current.identifier)
    var transcriptionSource: SpeechTranscriptionSource = .auto
    var transcriptWords: [TranscriptWord] = []

    var isTranslatingSubtitles: Bool = false
    var translationError: String?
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

    /// Updates a subtitle cue's time bounds, re-sorting only when ordering changes.
    func updateSubtitleCueTiming(id: UUID, startTime: TimeInterval, endTime: TimeInterval) {
        guard let idx = subtitleCueIndex(for: id) else { return }
        let existing = project.subtitleCues[idx]
        guard existing.startTime != startTime || existing.endTime != endTime else { return }
        recordUndoSnapshot()
        var updated = project.subtitleCues
        updated[idx].startTime = startTime
        updated[idx].endTime = endTime
        let needsSort = (idx > 0 && updated[idx - 1].startTime > startTime)
            || (idx + 1 < updated.count && startTime > updated[idx + 1].startTime)
        if needsSort {
            updated.sort { $0.startTime < $1.startTime }
        }
        project.subtitleCues = updated
    }

    func updateSubtitleCue(_ updated: SubtitleCue) {
        guard let idx = subtitleCueIndex(for: updated.id) else { return }
        let existing = project.subtitleCues[idx]
        guard existing != updated else { return }

        let timingChanged = existing.startTime != updated.startTime || existing.endTime != updated.endTime
        recordUndoSnapshot()
        if timingChanged {
            var list = project.subtitleCues
            list[idx] = updated
            let needsSort = (idx > 0 && list[idx - 1].startTime > updated.startTime)
                || (idx + 1 < list.count && updated.startTime > list[idx + 1].startTime)
            if needsSort {
                list.sort { $0.startTime < $1.startTime }
            }
            project.subtitleCues = list
        } else {
            isSubtitleTextOnlyMutation = true
            project.subtitleCues[idx] = updated
            isSubtitleTextOnlyMutation = false
        }
    }

    func moveSubtitleCue(id: UUID, to newStart: TimeInterval) {
        guard let idx = subtitleCueIndex(for: id) else { return }
        let existing = project.subtitleCues[idx]
        let dur = existing.duration
        let clamped = max(0, min(duration - dur, newStart))
        let clampedEnd = clamped + dur
        guard abs(existing.startTime - clamped) > 1e-9 || abs(existing.endTime - clampedEnd) > 1e-9 else {
            return
        }
        var updated = project.subtitleCues
        updated[idx].startTime = clamped
        updated[idx].endTime = clampedEnd
        recordUndoSnapshot()
        project.subtitleCues = updated
    }

    func resizeSubtitleCue(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        guard let idx = subtitleCueIndex(for: id) else { return }
        let existing = project.subtitleCues[idx]
        var nextStart = existing.startTime
        var nextEnd = existing.endTime
        if let newStart {
            nextStart = max(0, min(nextEnd - 0.2, newStart))
        }
        if let newEnd {
            nextEnd = min(duration, max(nextStart + 0.2, newEnd))
        }
        guard abs(existing.startTime - nextStart) > 1e-9 || abs(existing.endTime - nextEnd) > 1e-9 else {
            return
        }
        var updated = project.subtitleCues
        updated[idx].startTime = nextStart
        updated[idx].endTime = nextEnd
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

    func exportSRT(to url: URL) throws {
        let cuesToExport = project.videoDuration > 0
            ? timelineMap.remapSubtitleCues(project.subtitleCues)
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
    private(set) var cursorTimeline: SmoothedCursorTimeline?
    private(set) var cursorTimelineRevision: Int = 0

    /// Cursor overlay provider — populated and updated asynchronously off `@MainActor`
    /// reusing the cached pre-sorted telemetry snapshot.
    private(set) var cursorOverlayProvider: CursorOverlayProvider?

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

    private func startInitialTelemetryPipeline() {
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
            guard let raw = try? loader(url) else { return nil }
            guard !Task.isCancelled else { return nil }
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

    @ObservationIgnored private var _cursorCIImage: CIImage?
    @ObservationIgnored private var _cursorImageLoaded = false

    var cursorCIImage: CIImage? {
        guard shouldRenderCursorOverlay else { return nil }
        if !_cursorImageLoaded {
            _cursorImageLoaded = true
            _cursorCIImage = loadSystemCursorImage()
        }
        return _cursorCIImage
    }

    private func loadSystemCursorImage() -> CIImage? {
        let targetHeight = cursorTargetHeight()

        if let cgImage = resolvedSystemCursorCGImage(),
           let scaled = scaleCursorImage(cgImage, targetHeight: targetHeight) {
            return scaled
        }

        return makeFallbackCursorImage(targetHeight: targetHeight)
    }

    private func cursorTargetHeight() -> CGFloat {
        let displayScale: CGFloat
        if project.recordingAreaSize.height > 0 {
            displayScale = max(CGFloat(1.0), project.videoSize.height / project.recordingAreaSize.height)
        } else {
            displayScale = CGFloat(1.0)
        }

        let fromScale = CGFloat(18.0) * displayScale
        let fromVideo = project.videoSize.height * 0.038
        return min(max(fromScale, fromVideo), CGFloat(48.0))
    }

    private func resolvedSystemCursorCGImage() -> CGImage? {
        let nsImage = NSCursor.arrow.image

        if let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil),
           cgImage.width > 0,
           cgImage.height > 0 {
            return cgImage
        }

        if let tiffData = nsImage.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiffData),
           let cgImage = bitmap.cgImage,
           cgImage.width > 0,
           cgImage.height > 0 {
            return cgImage
        }

        return nil
    }

    private func scaleCursorImage(_ cgImage: CGImage, targetHeight: CGFloat) -> CIImage? {
        guard CGFloat(cgImage.height) > 0 else { return nil }
        let scale = targetHeight / CGFloat(cgImage.height)
        return CIImage(cgImage: cgImage).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    private func makeFallbackCursorImage(targetHeight: CGFloat) -> CIImage? {
        let baseSize = CGSize(width: 128, height: 128)
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let context = CGContext(
            data: nil,
            width: Int(baseSize.width),
            height: Int(baseSize.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        context.clear(CGRect(origin: .zero, size: baseSize))
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)

        let path = CGMutablePath()
        path.move(to: CGPoint(x: 18, y: 112))
        path.addLine(to: CGPoint(x: 58, y: 16))
        path.addLine(to: CGPoint(x: 69, y: 47))
        path.addLine(to: CGPoint(x: 92, y: 35))
        path.addLine(to: CGPoint(x: 108, y: 68))
        path.addLine(to: CGPoint(x: 82, y: 79))
        path.addLine(to: CGPoint(x: 93, y: 112))
        path.closeSubpath()

        context.addPath(path)
        context.setFillColor(NSColor.white.cgColor)
        context.fillPath()

        context.addPath(path)
        context.setStrokeColor(NSColor.black.cgColor)
        context.setLineWidth(6)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.strokePath()

        guard let cgImage = context.makeImage() else { return nil }
        return scaleCursorImage(cgImage, targetHeight: targetHeight)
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

    private static func shouldRenderCursorOverlay(for targetProject: RecordingProject) -> Bool {
        targetProject.showsCursor && targetProject.cursorTelemetryURL != nil
    }

    /// Use CompositorExporter when visual effects need to be baked into the export.
    var hasCompositingEffects: Bool {
        hasCompositingEffects(for: project)
    }

    func hasCompositingEffects(for targetProject: RecordingProject) -> Bool {
        targetProject.backgroundStyle.enabled ||
            !targetProject.effectSegments.isEmpty ||
            Self.shouldRenderCursorOverlay(for: targetProject) ||
            targetProject.cropRect != nil ||
            targetProject.aspectRatio != .auto ||
            targetProject.deviceFrame.kind != .none ||
            (targetProject.subtitleStyle.enabled && !targetProject.subtitleCues.isEmpty)
    }

    func hasTimelineEdits(for targetProject: RecordingProject) -> Bool {
        !targetProject.trimRegions.isEmpty ||
            !targetProject.speedSegments.isEmpty ||
            !targetProject.freezeFrameSegments.isEmpty
    }

    private var hasTimelineEdits: Bool {
        hasTimelineEdits(for: project)
    }

    /// Computes the effective `GIFExportPlan` (dimensions, frame rate, frame count, and
    /// budget-constraint flag) matching the actual GIF export pipeline.
    func gifExportPlan(
        for targetProject: RecordingProject? = nil,
        quality: ExportQuality? = nil
    ) -> GIFExportPlan {
        let resolvedProject = targetProject ?? project
        let resolvedQuality = quality ?? exportQuality
        let outputDuration = targetProject.map { TimelineMap(project: $0).outputDuration } ?? effectiveOutputDuration
        let sourceSize: CGSize
        if hasCompositingEffects(for: resolvedProject) || hasTimelineEdits(for: resolvedProject) {
            sourceSize = FrameCompositor.Layout(project: resolvedProject, outputScale: 1.0).outputSize
        } else {
            sourceSize = resolvedProject.videoSize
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
        let exportedProject = project
        if exportedProject.ownsSourceFile {
            lastExportBanner = nil
            // Closing the editor removes its temporary recording. Saving over
            // that file would also delete the user's completed export.
            guard destination.resolvingSymlinksInPath() != exportedProject.sourceVideoURL.resolvingSymlinksInPath() else {
                throw CocoaError(.fileWriteFileExists)
            }
        }
        isExporting = true
        exportProgress = 0
        exportStatusMessage = ExportStage.preparing.userDescription
        defer {
            isExporting = false
            exportStatusMessage = nil
        }

        let effectiveCodec = codec ?? exportCodec
        let savingVideo = exportedProject.ownsSourceFile && copyToClipboard == nil && format != .m4a
        let staging = savingVideo ? ExportStagingFile(destination: destination, fallbackExtension: format.rawValue) : nil
        defer { staging?.cleanup() }
        let output = staging?.stagingURL ?? destination
        let encodedURL: URL
        switch format {
        case .gif:
            encodedURL = try await exportGIF(exportedProject, quality: quality, destination: output)
        case .m4a:
            do {
                encodedURL = try await exportM4A(exportedProject, quality: quality, destination: output)
            } catch {
                if exportedProject.ownsSourceFile, case ExportError.exportSessionFailed = error,
                   let tracks = try? await playerItem.asset.loadTracks(withMediaType: .audio), tracks.isEmpty {
                    throw EditorServiceError.invalidInput(recordingText("This recording has no audio track."))
                }
                throw error
            }
        case .mp4:
            encodedURL = try await exportMP4(exportedProject, quality: quality, codec: effectiveCodec, destination: output)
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
            savedRecording = (exportedProject, destination, file)
            isProjectDirtySinceSave = (exportedProject != project)
        }
        lastExportBanner = ExportCompletionBanner(
            url: exportedURL,
            format: resolvedFormat,
            copiedToClipboard: copyToClipboard != nil
        )
        return exportedURL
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

    private func exportMP4(
        _ project: RecordingProject,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL
    ) async throws -> URL {
        if hasCompositingEffects(for: project) {
            return try await exportWithCompositor(
                project,
                quality: quality,
                codec: codec,
                destination: destination
            )
        }

        if hasTimelineEdits(for: project) {
            return try await CutExporter.exportMP4(
                source: project.sourceVideoURL,
                trimRegions: project.trimRegions,
                quality: quality,
                destination: destination,
                codec: codec,
                speedSegments: project.speedSegments,
                freezeFrameSegments: project.freezeFrameSegments,
                audioMix: project.audioMix
            ) { [weak self] progress in
                Task { @MainActor in
                    self?.exportProgress = progress
                }
            } status: { [weak self] status in
                Task { @MainActor in
                    self?.exportProgress = status.fractionCompleted
                    self?.exportStatusMessage = status.stage.userDescription
                }
            }
        }

        return try await MP4Exporter.export(
            source: project.sourceVideoURL,
            quality: quality,
            destination: destination,
            codec: codec,
            audioMix: project.audioMix
        ) { [weak self] progress in
            Task { @MainActor in
                self?.exportProgress = progress
            }
        } status: { [weak self] status in
            Task { @MainActor in
                self?.exportProgress = status.fractionCompleted
                self?.exportStatusMessage = status.stage.userDescription
            }
        }
    }

    private func exportM4A(
        _ project: RecordingProject,
        quality: ExportQuality,
        destination: URL
    ) async throws -> URL {
        try await M4AExporter.export(
            source: project.sourceVideoURL,
            quality: quality,
            destination: destination,
            trimRegions: project.trimRegions,
            speedSegments: project.speedSegments,
            freezeFrameSegments: project.freezeFrameSegments,
            audioMix: project.audioMix
        ) { [weak self] progress in
            Task { @MainActor in
                self?.exportProgress = progress
            }
        } status: { [weak self] status in
            Task { @MainActor in
                self?.exportProgress = status.fractionCompleted
                self?.exportStatusMessage = status.stage.userDescription
            }
        }
    }

    private func exportGIF(_ project: RecordingProject, quality: ExportQuality, destination: URL) async throws -> URL {
        if hasCompositingEffects(for: project) || hasTimelineEdits(for: project) {
            let cursorImage = SendableCIImage(Self.shouldRenderCursorOverlay(for: project) ? cursorCIImage : nil)
            let hasHTMLOverlays = project.effectSegments.contains { $0.kind == .htmlOverlay }
            let (cursorTimeline, overlayProvider, zoomInterpolator) = await prepareCompositorExportInputs(for: project)

            return try await withExportHTMLRasterizer(hasHTMLOverlays: hasHTMLOverlays) { activeRasterizer in
                try await CompositorExporter.exportGIF(
                    source: project.sourceVideoURL,
                    project: project,
                    cursorTimeline: cursorTimeline,
                    zoomInterpolator: zoomInterpolator,
                    cursorImage: cursorImage,
                    cursorOverlayProvider: overlayProvider,
                    applyTrimRegions: true,
                    destination: destination,
                    quality: quality,
                    htmlRasterizer: activeRasterizer
                ) { [weak self] progress in
                    Task { @MainActor in
                        self?.exportProgress = progress
                    }
                } status: { [weak self] status in
                    Task { @MainActor in
                        self?.exportProgress = status.fractionCompleted
                        self?.exportStatusMessage = status.stage.userDescription
                    }
                }
            }
        }

        let options = ExportOptions(format: .gif, quality: quality, destination: destination)
        return try await VideoExporter.export(
            source: project.sourceVideoURL,
            options: options
        ) { [weak self] progress in
            Task { @MainActor in
                self?.exportProgress = progress
            }
        } status: { [weak self] status in
            Task { @MainActor in
                self?.exportProgress = status.fractionCompleted
                self?.exportStatusMessage = status.stage.userDescription
            }
        }
    }

    private func prepareCompositorExportInputs(for project: RecordingProject) async -> (
        cursorTimeline: SmoothedCursorTimeline?,
        overlayProvider: CursorOverlayProvider?,
        zoomInterpolator: ZoomInterpolator?
    ) {
        let telemetryInputs = await prepareTelemetryForExport(for: project)
        let cursorTimeline = telemetryInputs.cursorTimeline
        let overlayProvider = telemetryInputs.cursorOverlayProvider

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
        _ project: RecordingProject,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL
    ) async throws -> URL {
        let cursorImage = SendableCIImage(Self.shouldRenderCursorOverlay(for: project) ? cursorCIImage : nil)
        let hasHTMLOverlays = project.effectSegments.contains { $0.kind == .htmlOverlay }
        let (cursorTimeline, overlayProvider, zoomInterpolator) = await prepareCompositorExportInputs(for: project)

        return try await withExportHTMLRasterizer(hasHTMLOverlays: hasHTMLOverlays) { activeRasterizer in
            try await CompositorExporter.export(
                source: project.sourceVideoURL,
                project: project,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoomInterpolator,
                cursorImage: cursorImage,
                cursorOverlayProvider: overlayProvider,
                applyTrimRegions: true,
                destination: destination,
                quality: quality,
                codec: codec,
                htmlRasterizer: activeRasterizer
            ) { [weak self] progress in
                Task { @MainActor in
                    self?.exportProgress = progress
                }
            } status: { [weak self] status in
                Task { @MainActor in
                    self?.exportProgress = status.fractionCompleted
                    self?.exportStatusMessage = status.stage.userDescription
                }
            }
        }
    }

    // MARK: - Time Formatting

    func formatTime(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        let mins = Int(clamped) / 60
        let secs = Int(clamped) % 60
        let frac = project.ownsSourceFile
            ? Int(clamped * 10) % 10
            : Int((clamped - Double(Int(clamped))) * 10)
        if project.ownsSourceFile, mins >= 60 {
            return String(format: "%d:%02d:%02d.%d", mins / 60, mins % 60, secs, frac)
        }
        return String(format: "%d:%02d.%d", mins, secs, frac)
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
        let targetRate = Float(params.rate)
        if abs(player.rate - targetRate) > 0.01 {
            player.rate = targetRate
        }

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
    private(set) var activeRequest: Request?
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
        activeRequest = nil
        lastRequestedExact = true
    }

    private func dispatch(_ request: Request) {
        isSeekInProgress = true
        activeRequest = request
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
        activeRequest = nil
        onSeekSettled(request, finished)

        if let next = pendingRequest {
            pendingRequest = nil
            dispatch(next)
        }
    }
}
