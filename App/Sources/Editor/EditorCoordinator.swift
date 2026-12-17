import AppKit
import AVFoundation
import AVKit
import Observation
import EditorKit
import EffectsKit
import ExportKit
import SharedKit

@MainActor @Observable
final class EditorCoordinator {

    // MARK: - Project

    typealias TelemetryLoader = @Sendable (URL) throws -> CursorTelemetryData

    var project: RecordingProject {
        didSet {
            handleProjectTelemetrySettingsChange(from: oldValue, to: project)
        }
    }
    let outputFormat: EditorOutputFormat

    // MARK: - Playback

    let player: AVPlayer
    private(set) var isPlaying: Bool = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    /// Incremented when a seek settles so Metal preview wakes on demand
    /// without observing 30Hz `currentTime` updates during playback.
    private(set) var seekRevision: Int = 0

    // MARK: - Export state

    var isExporting: Bool = false
    var exportProgress: Double = 0
    var exportStatusMessage: String?

    // MARK: - Window lifecycle

    /// Called when the editor should close itself (e.g. after a successful export).
    /// Set by the owner (RecordingCoordinator) to tear down the window.
    var onClose: (() -> Void)?

    func closeEditor() {
        onClose?()
    }

    // MARK: - Private

    @ObservationIgnored nonisolated(unsafe) private var timeObserver: Any?
    @ObservationIgnored nonisolated(unsafe) private var endObserverToken: NSObjectProtocol?
    @ObservationIgnored private var seekCoalescer: SeekCoalescer?
    @ObservationIgnored private var playbackGeneration: UInt64 = 0
    let playerItem: AVPlayerItem

    @ObservationIgnored private var sortedTrimRegions: [TrimRegion] = []
    private(set) var effectiveStartTime: TimeInterval = 0
    private(set) var effectiveEndTime: TimeInterval = 0
    private(set) var timelineCuts: [TrimRegion] = []

    // MARK: - Init

    init(
        project: RecordingProject,
        outputFormat: EditorOutputFormat,
        telemetryLoader: @escaping TelemetryLoader = { try CursorTelemetry.load(from: $0) }
    ) {
        self.project = project
        self.outputFormat = outputFormat
        self.telemetryLoader = telemetryLoader
        let asset = AVURLAsset(url: project.sourceVideoURL)
        self.playerItem = AVPlayerItem(asset: asset)
        self.player = AVPlayer(playerItem: playerItem)
        self.duration = project.videoDuration
        self.effectiveEndTime = project.videoDuration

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
            onSeekSettled: { [weak self] _, _ in
                self?.seekRevision &+= 1
            }
        )

        rebuildTrimCache()
        setupTimeObserver()
        setupEndObserver()
        startInitialTelemetryPipeline()
    }

    deinit {
        telemetryLoadTask?.cancel()
        cursorTimelineTask?.cancel()
        cursorOverlayProviderTask?.cancel()
        pendingAutoZoomTask?.cancel()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserverToken {
            NotificationCenter.default.removeObserver(endObserverToken)
        }
    }

    // MARK: - Playback Controls

    func togglePlayback() {
        if isPlaying { pause() } else { play() }
    }

    func play(from time: TimeInterval? = nil) {
        if let time {
            let clamped = max(0, min(duration, time))
            currentTime = skipTrimRegions(from: clamped)
        }

        let start = effectiveStartTime
        let end = effectiveEndTime

        // Determine where to begin playback
        var playFrom = currentTime

        // If at or past effective end, restart from beginning
        if playFrom >= end - 0.05 {
            playFrom = start + 0.1
        }
        // If at or before effective start (inside head trim), jump past it
        else if playFrom <= start + 0.05 {
            playFrom = start + 0.1
        }

        seekCoalescer?.cancelPending()
        playbackGeneration &+= 1
        let expectedGeneration = playbackGeneration

        let cmTime = CMTime(seconds: playFrom, preferredTimescale: 600)
        let capturedTime = playFrom
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [capturedTime, expectedGeneration] in
                guard self.playbackGeneration == expectedGeneration else { return }
                self.currentTime = capturedTime
                self.player.play()
                self.isPlaying = true
            }
        }
    }

    func pause() {
        playbackGeneration &+= 1
        player.pause()
        isPlaying = false
    }

    func seek(to time: TimeInterval, exact: Bool = true) {
        let clamped = max(0, min(duration, time))
        let adjusted = skipTrimRegions(from: clamped)
        playbackGeneration &+= 1
        currentTime = adjusted
        seekCoalescer?.requestSeek(to: adjusted, exact: exact)
    }

    /// Coalesced approximate seek for interactive scrubbing/dragging.
    func scrub(to time: TimeInterval) {
        seek(to: time, exact: false)
    }

    /// Issues a final frame-accurate seek at `currentTime` if the most recent
    /// interactive seek used approximate tolerance.
    func commitExactSeekIfNeeded() {
        guard let seekCoalescer, !seekCoalescer.lastRequestedExact else { return }
        seek(to: currentTime, exact: true)
    }

    // MARK: - Trim

    private func rebuildTrimCache() {
        let sorted = project.trimRegions.sorted { $0.startTime < $1.startTime }
        sortedTrimRegions = sorted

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
        project.trimRegions.removeAll { $0.startTime < 0.01 }
        if time > 0.01 {
            project.trimRegions.append(
                TrimRegion(startTime: 0, endTime: min(time, duration))
            )
        }
        rebuildTrimCache()
        if currentTime < time {
            seek(to: time, exact: exact)
        }
    }

    func setTailTrim(to time: TimeInterval, exact: Bool = true) {
        project.trimRegions.removeAll { $0.endTime >= duration - 0.01 }
        if time < duration - 0.01 {
            project.trimRegions.append(
                TrimRegion(startTime: max(0, time), endTime: duration)
            )
        }
        rebuildTrimCache()
        if currentTime > time {
            seek(to: time, exact: exact)
        }
    }

    func removeTrimRegion(id: UUID) {
        project.trimRegions.removeAll { $0.id == id }
        rebuildTrimCache()
        if selectedCutRegionID == id { selectedCutRegionID = nil }
    }

    func addCut(at time: TimeInterval) {
        let dur = min(1.0, duration - time)
        guard dur > 0.2 else { return }
        let region = TrimRegion(startTime: time, endTime: time + dur)
        project.trimRegions.append(region)
        rebuildTrimCache()
        selectedCutRegionID = region.id
        selectedEffectSegmentID = nil
        if currentTime >= region.startTime && currentTime < region.endTime {
            seek(to: region.endTime)
        }
    }

    var selectedCutRegionID: UUID?

    var selectedCutRegion: TrimRegion? {
        guard let id = selectedCutRegionID else { return nil }
        return project.trimRegions.first { $0.id == id }
    }

    func moveCutRegion(id: UUID, to newStart: TimeInterval, exact: Bool = true) {
        guard let index = project.trimRegions.firstIndex(where: { $0.id == id }) else { return }
        let dur = project.trimRegions[index].duration
        let clamped = max(0, min(duration - dur, newStart))
        project.trimRegions[index].startTime = clamped
        project.trimRegions[index].endTime = clamped + dur
        rebuildTrimCache()
        if currentTime >= clamped && currentTime < clamped + dur {
            seek(to: clamped + dur, exact: exact)
        }
    }

    func resizeCutRegion(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        guard let index = project.trimRegions.firstIndex(where: { $0.id == id }) else { return }
        if let newStart {
            project.trimRegions[index].startTime = max(0, min(project.trimRegions[index].endTime - 0.2, newStart))
        }
        if let newEnd {
            project.trimRegions[index].endTime = min(duration, max(project.trimRegions[index].startTime + 0.2, newEnd))
        }
        rebuildTrimCache()
    }

    func skipTrimRegions(from time: TimeInterval) -> TimeInterval {
        var result = time
        for trim in sortedTrimRegions {
            if trim.startTime > result { break }
            if result >= trim.startTime && result < trim.endTime {
                result = trim.endTime
            }
        }
        return min(result, duration)
    }

    // MARK: - Timeline Effects

    var selectedEffectSegmentID: UUID?

    var selectedEffectSegment: RecordingEffectSegment? {
        guard let id = selectedEffectSegmentID else { return nil }
        return project.effectSegments.first { $0.id == id }
    }

    func addZoomSegment(at time: TimeInterval) {
        let dur = min(3.0, self.duration - time)
        guard dur > 0.5 else { return }
        let segment = RecordingEffectSegment(
            startTime: time,
            endTime: time + dur,
            payload: .zoom(ZoomEffectPayload(zoomLevel: 1.5, focusMode: .followCursor))
        )
        project.effectSegments.append(segment)
        selectedEffectSegmentID = segment.id
        selectedCutRegionID = nil
    }

    func addBlurEffect(at time: TimeInterval) {
        let dur = min(3.0, self.duration - time)
        guard dur > 0.5 else { return }
        let segment = RecordingEffectSegment(
            startTime: time,
            endTime: time + dur,
            payload: .blur(BlurEffectPayload())
        )
        project.effectSegments.append(segment)
        selectedEffectSegmentID = segment.id
        selectedCutRegionID = nil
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

        let events = snapshot.events
        let videoDuration = duration
        let suggested = await Task.detached(priority: .userInitiated) {
            AutoZoomDetector.detect(
                events: events,
                duration: videoDuration
            )
        }.value

        return applyAutoZoomSegments(suggested)
    }

    /// Synchronous entry point used by SwiftUI button actions.
    /// Reuses the cached pre-sorted telemetry snapshot when loaded; if background
    /// loading is still in flight, schedules an async pass that awaits completion
    /// without blocking `@MainActor`.
    @discardableResult
    func autoZoom() -> Int {
        guard project.cursorTelemetryURL != nil else {
            return 0
        }

        if _telemetryLoadCompleted {
            guard let snapshot = _telemetrySnapshot else { return 0 }
            let suggested = AutoZoomDetector.detect(
                events: snapshot.events,
                duration: duration
            )
            return applyAutoZoomSegments(suggested)
        }

        if pendingAutoZoomTask == nil {
            pendingAutoZoomTask = Task { @MainActor [weak self] in
                guard let self else { return 0 }
                defer { self.pendingAutoZoomTask = nil }
                return await self.autoZoom()
            }
        }
        return 0
    }

    private func applyAutoZoomSegments(_ suggested: [ZoomSegment]) -> Int {
        // Build the final segment list locally and assign once so `@Observable`
        // fires a single notification, avoiding visible intermediate-state
        // diffs in the timeline.
        var updated = project.zoomSegments.filter { $0.source != .auto }
        updated.append(contentsOf: suggested)
        updated.sort { $0.startTime < $1.startTime }
        project.zoomSegments = updated

        if let selID = selectedEffectSegmentID,
           !updated.contains(where: { $0.id == selID }) {
            selectedEffectSegmentID = nil
        }

        return suggested.count
    }

    func removeEffectSegment(id: UUID) {
        project.effectSegments.removeAll { $0.id == id }
        if selectedEffectSegmentID == id { selectedEffectSegmentID = nil }
    }

    func moveEffectSegment(id: UUID, to newStart: TimeInterval) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }) else { return }
        let dur = project.effectSegments[index].duration
        let clamped = max(0, min(duration - dur, newStart))
        project.effectSegments[index].startTime = clamped
        project.effectSegments[index].endTime = clamped + dur
    }

    func resizeEffectSegment(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }) else { return }
        if let newStart {
            project.effectSegments[index].startTime = max(0, min(project.effectSegments[index].endTime - 0.5, newStart))
        }
        if let newEnd {
            project.effectSegments[index].endTime = min(duration, max(project.effectSegments[index].startTime + 0.5, newEnd))
        }
    }

    func setZoomLevel(id: UUID, level: Double) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .zoom(var payload) = project.effectSegments[index].payload else { return }
        payload.zoomLevel = max(1.25, min(5.0, level))
        project.effectSegments[index].payload = .zoom(payload)
    }

    func setZoomFocusMode(id: UUID, mode: ZoomFocusMode) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .zoom(var payload) = project.effectSegments[index].payload else { return }
        payload.focusMode = mode
        project.effectSegments[index].payload = .zoom(payload)
    }

    func setBlurRadius(id: UUID, radius: Double) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .blur(var payload) = project.effectSegments[index].payload else { return }
        payload.radius = max(2, min(48, radius))
        project.effectSegments[index].payload = .blur(payload)
    }

    func setBlurRect(id: UUID, rect: NormalizedRect) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .blur(var payload) = project.effectSegments[index].payload else { return }
        payload.rect = rect.clamped(minSize: 0.04)
        project.effectSegments[index].payload = .blur(payload)
    }

    // MARK: - Cursor Telemetry Cache & Background Pipeline

    @ObservationIgnored private let telemetryLoader: TelemetryLoader
    @ObservationIgnored private var _telemetrySnapshot: SortedCursorTelemetry?
    @ObservationIgnored private var _telemetryLoadCompleted = false
    @ObservationIgnored private var telemetryLoadGeneration: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var telemetryLoadTask: Task<SortedCursorTelemetry?, Never>?

    @ObservationIgnored private var cursorTimelineGeneration: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var cursorTimelineTask: Task<SmoothedCursorTimeline?, Never>?

    @ObservationIgnored private var cursorOverlayGeneration: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var cursorOverlayProviderTask: Task<CursorOverlayProvider?, Never>?

    @ObservationIgnored nonisolated(unsafe) private var pendingAutoZoomTask: Task<Int, Never>?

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
            oldProject.hidesIdleCursor != newProject.hidesIdleCursor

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
                cursorOverlayProviderTask?.cancel()
                cursorOverlayProviderTask = nil
                cursorOverlayGeneration &+= 1
                cursorOverlayProvider = nil
            }
        }
    }

    private func startInitialTelemetryPipeline() {
        telemetryLoadTask?.cancel()
        cursorTimelineTask?.cancel()
        cursorOverlayProviderTask?.cancel()
        pendingAutoZoomTask?.cancel()
        pendingAutoZoomTask = nil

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

        // Reset derived overlay provider when switching telemetry URL so we never
        // reuse clicks/releases from a different recording.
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

    private func scheduleCursorTimelineRebuild() {
        cursorTimelineTask?.cancel()
        cursorTimelineGeneration &+= 1
        let generation = cursorTimelineGeneration

        guard project.cursorTelemetryURL != nil else {
            cursorTimelineTask = nil
            if cursorTimeline != nil {
                cursorTimeline = nil
                cursorTimelineRevision &+= 1
            }
            return
        }

        if _telemetryLoadCompleted, _telemetrySnapshot == nil {
            cursorTimelineTask = nil
            if cursorTimeline != nil {
                cursorTimeline = nil
                cursorTimelineRevision &+= 1
            }
            return
        }

        let cachedSnapshot = _telemetryLoadCompleted ? _telemetrySnapshot : nil
        let loadTask = telemetryLoadTask
        let config = Self.effectiveSmoothingConfig(for: project)
        let videoDuration = project.videoDuration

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
                return smoother.buildSmoothedTimeline(fps: 60, duration: videoDuration)
            }
            let timeline = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }

            guard let self, !Task.isCancelled, self.cursorTimelineGeneration == generation else {
                return timeline
            }
            self.cursorTimeline = timeline
            self.cursorTimelineRevision &+= 1
            return timeline
        }
        cursorTimelineTask = task
    }

    private func scheduleCursorOverlayProviderRebuild() {
        cursorOverlayProviderTask?.cancel()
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
                    return previousProvider.updatingHidesIdleCursor(
                        hidesIdle,
                        sortedEvents: snapshot.events
                    )
                }
                return CursorOverlayProvider(
                    sortedTelemetry: snapshot,
                    hidesIdleCursor: hidesIdle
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
    func prepareTelemetryForExport() async -> (
        cursorTimeline: SmoothedCursorTimeline?,
        cursorOverlayProvider: CursorOverlayProvider?
    ) {
        let needsTimeline = !project.zoomSegments.isEmpty || shouldRenderCursorOverlay
        let needsOverlay = shouldRenderCursorOverlay

        var resolvedTimeline: SmoothedCursorTimeline?
        if needsTimeline {
            while true {
                let currentGen = cursorTimelineGeneration
                if let task = cursorTimelineTask {
                    let value = await task.value
                    if cursorTimelineGeneration == currentGen {
                        resolvedTimeline = value
                        break
                    }
                } else {
                    resolvedTimeline = cursorTimeline
                    break
                }
            }
        }

        var resolvedOverlay: CursorOverlayProvider?
        if needsOverlay {
            while true {
                let currentGen = cursorOverlayGeneration
                if let task = cursorOverlayProviderTask {
                    let value = await task.value
                    if cursorOverlayGeneration == currentGen {
                        resolvedOverlay = value
                        break
                    }
                } else {
                    resolvedOverlay = cursorOverlayProvider
                    break
                }
            }
        }

        return (resolvedTimeline, resolvedOverlay)
    }

    /// Awaits all in-flight background telemetry tasks (used by unit tests).
    func waitForTelemetryReady() async {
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
        if let autoZoomTask = pendingAutoZoomTask {
            _ = await autoZoomTask.value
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

    /// Use CompositorExporter when visual effects need to be baked into the export.
    var hasCompositingEffects: Bool {
        project.backgroundStyle.enabled || !project.effectSegments.isEmpty || shouldRenderCursorOverlay
    }

    func exportVideo(format: ExportFormat, quality: ExportQuality, destination: URL) async throws -> URL {
        isExporting = true
        exportProgress = 0
        exportStatusMessage = ExportStage.preparing.userDescription
        defer {
            isExporting = false
            exportStatusMessage = nil
        }

        if format == .gif {
            return try await exportGIF(quality: quality, destination: destination)
        }

        if hasCompositingEffects {
            let rendered = try await exportWithCompositor(quality: quality, destination: destination)
            if !project.trimRegions.isEmpty {
                let cutDestination = destination
                let uncutDestination = rendered.deletingLastPathComponent()
                    .appendingPathComponent("\(UUID().uuidString)-uncut.mp4")
                try FileManager.default.moveItem(at: rendered, to: uncutDestination)
                defer { try? FileManager.default.removeItem(at: uncutDestination) }
                return try await CutExporter.exportMP4(
                    source: uncutDestination,
                    trimRegions: project.trimRegions,
                    quality: quality,
                    destination: cutDestination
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
            return rendered
        } else {
            if !project.trimRegions.isEmpty {
                return try await CutExporter.exportMP4(
                    source: project.sourceVideoURL,
                    trimRegions: project.trimRegions,
                    quality: quality,
                    destination: destination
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

            let options = ExportOptions(format: .mp4, quality: quality, destination: destination)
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
    }

    private func exportGIF(quality: ExportQuality, destination: URL) async throws -> URL {
        var source = project.sourceVideoURL
        var temporaryFiles: [URL] = []
        defer {
            for url in temporaryFiles {
                try? FileManager.default.removeItem(at: url)
            }
        }

        if hasCompositingEffects {
            let compositedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString)-composited")
                .appendingPathExtension("mp4")
            temporaryFiles.append(compositedURL)
            source = try await exportWithCompositor(quality: quality, destination: compositedURL)
        }

        if !project.trimRegions.isEmpty {
            let trimmedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString)-trimmed")
                .appendingPathExtension("mp4")
            temporaryFiles.append(trimmedURL)
            source = try await CutExporter.exportMP4(
                source: source,
                trimRegions: project.trimRegions,
                quality: quality,
                destination: trimmedURL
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

        let options = ExportOptions(format: .gif, quality: quality, destination: destination)
        return try await VideoExporter.export(
            source: source,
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

    private func exportWithCompositor(
        quality: ExportQuality,
        destination: URL
    ) async throws -> URL {
        // Await any in-flight background telemetry load / smoothing / overlay build
        // so exporting right after opening the editor never drops cursor or zoom overlays.
        let telemetryInputs = await prepareTelemetryForExport()
        let cursorTimeline = telemetryInputs.cursorTimeline
        let overlayProvider = telemetryInputs.cursorOverlayProvider

        let zoomSegments = project.zoomSegments
        let videoSize = project.videoSize
        let zoomInterpolator: ZoomInterpolator?
        if !zoomSegments.isEmpty {
            zoomInterpolator = await Task.detached(priority: .userInitiated) {
                ZoomInterpolator(
                    segments: zoomSegments,
                    frameSize: videoSize,
                    cursorTimeline: cursorTimeline
                )
            }.value
        } else {
            zoomInterpolator = nil
        }
        let blurEffects = project.effectSegments.filter { $0.kind == .blur }

        // Wrap `cursorCIImage` (MainActor-isolated, non-Sendable CIImage) in
        // a Sendable box so Swift 6.0's region analysis lets us cross into
        // the nonisolated `CompositorExporter.export`. See `SendableCIImage`
        // in ExportKit for why a plain `sending CIImage?` parameter isn't
        // enough on CI's older toolchain.
        return try await CompositorExporter.export(
            source: project.sourceVideoURL,
            project: project,
            cursorTimeline: cursorTimeline,
            zoomInterpolator: zoomInterpolator,
            blurEffects: blurEffects,
            cursorImage: SendableCIImage(cursorCIImage),
            cursorOverlayProvider: overlayProvider,
            applyTrimRegions: false,
            destination: destination,
            quality: quality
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

    // MARK: - Time Formatting

    func formatTime(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        let frac = Int((seconds - Double(Int(seconds))) * 10)
        return String(format: "%d:%02d.%d", mins, secs, frac)
    }

    // MARK: - Private

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [weak self] cmTime in
            guard let self else { return }
            Task { @MainActor in
                guard self.isPlaying else { return }
                let time = cmTime.seconds
                let adjusted = self.skipTrimRegions(from: time)
                // Only seek if we're meaningfully inside a trim region (>0.05s difference).
                // Small differences are floating-point noise at boundaries.
                if adjusted - time > 0.05 {
                    self.seek(to: adjusted, exact: true)
                    return
                }
                self.currentTime = time
                if time >= self.effectiveEndTime - 0.03 {
                    self.pause()
                    self.currentTime = self.effectiveEndTime
                }
            }
        }
    }

    private func setupEndObserver() {
        endObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.pause()
            }
        }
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
