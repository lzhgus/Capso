import AppKit
import AVFoundation
import AVKit
import Observation
import EditorKit
import EffectsKit
import ExportKit
import SharedKit

enum SubtitleImportError: LocalizedError {
    case noCaptions

    var errorDescription: String? { String(localized: "No captions found in this file.") }
}

@MainActor @Observable
final class EditorCoordinator {

    // A single capability gates every chapter control, including the context menu.
    var transcriptPage: TranscriptPage?
    private var localChapters = false
    var chaptersEnabled: Bool {
        get { transcriptPage?.enabled ?? localChapters }
        set { localChapters = newValue }
    }

    // Undoing an edit must never silently opt a recording back into sharing.
    private var removingTranscript = false

    func setTranscriptSharing(_ enabled: Bool) {
        guard !isExporting, let page = transcriptPage,
              enabled ? page.enabled && project.transcript != nil : page.permission != nil else { return }
        endEditTransaction()
        project.showTranscriptOnSharePage = enabled
        removingTranscript = !enabled
        scheduleAutoSave()
        flushPendingProjectSave()
    }

    func retryTranscriptSharing() {
        if let page = transcriptPage, page.state(for: project) == .lookupFailed {
            Task { await page.refresh() }
        } else if hasUnsavedChanges {
            flushPendingProjectSave()
        } else {
            transcriptPage?.saved(project, removing: !project.showTranscriptOnSharePage)
        }
    }

    // MARK: - Project

    /// Changed only through the editing methods below, so every edit can be undone.
    private(set) var project: RecordingProject
    let outputFormat: EditorOutputFormat

    let blurFollow = BlurFollowSession()

    // MARK: - Playback

    let player: PreviewPlayer
    /// Follows `player`. `nil` without a separately recorded camera.
    let cameraPlayer: PreviewPlayer?
    private(set) var isPlaying: Bool = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0

    // MARK: - Export state

    var isExporting: Bool = false
    var exportProgress: Double = 0
    var exportStatusMessage: String?
    var exportQuality: ExportQuality {
        didSet { if exportQuality != oldValue { scheduleAutoSave() } }
    }
    var videoCodec: VideoCodec {
        didSet { if videoCodec != oldValue { scheduleAutoSave() } }
    }
    private(set) var sourceFPS: Double = 30.0
    private(set) var hasAudio: Bool = true
    private var exportTask: Task<URL, Error>?

    // MARK: - Undo state

    enum EditTransactionSource: Equatable {
        case gesture
        /// Stays open for as long as the colour panel does, so any other edit ends it.
        case colorPanel
        /// Open while the caption with this id is being typed in.
        case captionText(UUID)
    }

    private(set) var history = ProjectHistory<RecordingProject>()
    private var transactionSource: EditTransactionSource = .gesture

    var canUndo: Bool { (history.canUndo || history.hasOpenTransaction) && !isExporting }
    var canRedo: Bool { history.canRedo && !isExporting }

    // MARK: - Persistence state

    enum ProjectPersistenceTarget: Equatable {
        /// `project.json` next to a recording in history.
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
    @ObservationIgnored private var autoSaveTask: Task<Void, Never>?
    @ObservationIgnored private var saveStatusTask: Task<Void, Never>?
    /// The current package's own media. The player keeps using `project.sourceVideoURL`,
    /// which still points at the original after saving as a new package.
    @ObservationIgnored private var bundleMedia: (videoURL: URL, cursorURL: URL?, cameraURL: URL?)?

    var projectBundleURL: URL? {
        guard case .projectBundle(let url) = persistenceTarget else { return nil }
        return url
    }

    // MARK: - Window lifecycle

    /// Called when the editor should close itself (e.g. after a successful export).
    /// Set by the owner (RecordingCoordinator) to tear down the window.
    var onClose: (() -> Void)?
    /// Brings the editor back to the front. AppKit may hand focus to another window,
    /// such as History, when a save panel closes.
    @ObservationIgnored var onRestoreFocus: (() -> Void)?

    func closeEditor() {
        if let onClose {
            onClose()
        } else {
            prepareForClose()
        }
    }

    /// Both the close button and successful exports pass through the window's close().
    func prepareForClose() {
        blurFollow.reset()
        pause()
        idlePreparation?.cancel()
        sourcePropertiesTask?.cancel()
        waveformTask?.cancel()
        normalizationTask?.cancel()
        cancelCaptionGeneration()
        flushPendingProjectSave()
    }

    // MARK: - Private

    nonisolated(unsafe) private var timeObserver: Any?
    @ObservationIgnored nonisolated(unsafe) private var endObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var auditionObserver: Any?
    @ObservationIgnored private var auditionEnd: TimeInterval?
    @ObservationIgnored private(set) var pendingPlay: UUID?
    @ObservationIgnored private var playbackCuts: [TrimRegion] = []
    private static let seekScale: CMTimeScale = 60_000
    private let sourceItem: AVPlayerItem
    var playerItem: AVPlayerItem { player.currentItem ?? sourceItem }
    @ObservationIgnored private var preparedSource: CompositionTimeline.SourceTracks?
    @ObservationIgnored private var cachedPlayback: EditedPlayback?
    @ObservationIgnored private var pendingTime: Double?
    @ObservationIgnored private var idlePreparation: Task<Void, Never>?
    @ObservationIgnored private var preparedPosition: Double?
    private let allowsComposition: Bool
    @ObservationIgnored private var fallback = false
    @ObservationIgnored var buildPlayback = EditedPlayback.init(source:kept:)
    private var sourceAudioTracks: [AVAssetTrack] = []
    private let cameraSourceItem: AVPlayerItem?
    @ObservationIgnored private var preparedCamera: CompositionTimeline.SourceTracks?
    @ObservationIgnored private var cachedCamera: EditedPlayback?
    @ObservationIgnored private var isCameraSeeking = false

    // MARK: - Init

    init(
        project: RecordingProject,
        outputFormat: EditorOutputFormat,
        initialQuality: ExportQuality = .maximum,
        initialCodec: VideoCodec = .h264,
        persistenceTarget: ProjectPersistenceTarget? = nil,
        forceSourcePlayback: Bool = false
    ) {
        if #available(macOS 26, *) {
            allowsComposition = !forceSourcePlayback
        } else {
            allowsComposition = false
        }
        self.project = project
        self.captionVisibility = project.captionVisibility
        self.outputFormat = outputFormat
        self.exportQuality = initialQuality
        self.videoCodec = initialCodec
        self.persistenceTarget = persistenceTarget
        if case .projectBundle = persistenceTarget {
            self.bundleMedia = (project.sourceVideoURL, project.cursorTelemetryURL, project.cameraVideoURL)
        }
        let asset = AVURLAsset(url: project.sourceVideoURL)
        self.sourceItem = AVPlayerItem(asset: asset)
        sourceItem.audioTimePitchAlgorithm = .spectral
        self.player = PreviewPlayer(playerItem: sourceItem)
        cameraSourceItem = project.cameraVideoURL.map { AVPlayerItem(url: $0) }
        self.cameraPlayer = cameraSourceItem.map { item in
            let player = PreviewPlayer(playerItem: item)
            player.isMuted = true
            return player
        }
        self.duration = project.videoDuration
        if let url = project.cursorTelemetryURL, let data = try? CursorTelemetry.load(from: url) {
            self.keystrokeTimeline = KeystrokeTimeline(events: data.keystrokes ?? [])
        }

        updatePlaybackCuts()
        setupTimeObserver()
        setupEndObserver()
        sourcePropertiesTask = Task { [weak self] in await self?.loadSourceProperties(of: asset) }
    }

    private func loadSourceProperties(of asset: AVURLAsset) async {
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let rate = try? await track.load(.nominalFrameRate), rate > 0 {
            sourceFPS = Double(rate)
        }
        if let tracks = try? await asset.loadTracks(withMediaType: .audio) {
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
            if project.audioTracks.isEmpty { project.audioTracks = mixes }
            refreshAudioNormalization()
            if hasAudio { loadWaveform() }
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
        idlePreparation?.cancel()
        sourcePropertiesTask?.cancel()
        waveformTask?.cancel()
        normalizationTask?.cancel()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let auditionObserver { player.removeTimeObserver(auditionObserver) }
        cameraPlayer?.replaceCurrentItem(with: nil)
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Editing

    /// Applies a one-off edit and records it as its own undo step.
    func mutateProject(_ update: (inout RecordingProject) -> Void) {
        endEditTransaction()
        let previous = project
        var next = project
        update(&next)
        replaceProject(with: next)
        history.record(previous: previous, current: next)
    }

    /// Applies one tick of a continuous edit. Inside a gesture's transaction the
    /// whole gesture becomes one undo step; otherwise the tick is its own step.
    func updateProject(_ update: (inout RecordingProject) -> Void) {
        guard history.hasOpenTransaction, transactionSource == .gesture else {
            mutateProject(update)
            return
        }
        var next = project
        update(&next)
        replaceProject(with: next)
    }

    /// Safe to call on every tick: a transaction already open for `source` continues.
    func beginEditTransaction(for source: EditTransactionSource = .gesture) {
        if history.hasOpenTransaction {
            guard transactionSource != source else { return }
            endEditTransaction()
        }
        transactionSource = source
        history.beginTransaction(current: project)
    }

    func endEditTransaction() {
        guard history.hasOpenTransaction else { return }
        history.commitTransaction(current: project)
        if transactionSource == .gesture { updatePlaybackCuts() }
    }

    func undo() {
        blurFollow.reset()
        guard !isExporting, let restored = history.undo(current: project) else { return }
        restore(restored)
    }

    func redo() {
        blurFollow.reset()
        guard !isExporting, let restored = history.redo(current: project) else { return }
        restore(restored)
    }

    private func restore(_ snapshot: RecordingProject) {
        var restored = snapshot
        restored.showTranscriptOnSharePage = project.showTranscriptOnSharePage
        // Edits made before the source's tracks were read have none in their snapshot.
        if restored.audioTracks.isEmpty { restored.audioTracks = project.audioTracks }
        replaceProject(with: restored)

        if selectedCutRegion == nil { selectedCutRegionID = nil }
        if selectedEffectSegment == nil { selectedEffectSegmentID = nil }
        if selectedAnnotation == nil { selectedAnnotationID = nil }
        if skipTrimRegions(from: currentTime) != currentTime { seek(to: currentTime) }
    }

    private func replaceProject(with next: RecordingProject) {
        guard next != project else { return }
        let previous = project
        blurFollow.projectWillChange(from: previous, to: next)
        project = next
        if previous.captions != next.captions || previous.transcript != next.transcript ||
            previous.trimRegions != next.trimRegions || previous.effectSegments.speedSegments != next.effectSegments.speedSegments {
            captionVisibility = next.captionVisibility
        }
        if previous.trimRegions != next.trimRegions {
            cancelAudition()
            updatePlaybackCuts()
        }
        if previous.cursorSmoothing != next.cursorSmoothing {
            _cursorTimelineBuilt = false
            cachedZoomInterpolator = nil
        }
        if previous.zoomSegments != next.zoomSegments { cachedZoomInterpolator = nil }
        if previous.audioTracks != next.audioTracks || previous.normalizeAudio != next.normalizeAudio
            || (next.normalizeAudio && previous.audibleRanges != next.audibleRanges) {
            refreshAudioNormalization()
        }
        scheduleAutoSave()
    }

    /// Live updates from the colour panel, collapsed into one undo step until it
    /// closes or another edit is made.
    func setBackgroundColorFromPanel(_ color: CodableColor) {
        beginEditTransaction(for: .colorPanel)
        var next = project
        next.backgroundStyle.solidColor = color
        replaceProject(with: next)
    }

    // MARK: - Project Persistence

    func currentManifest() -> CapsoProjectManifest {
        var manifest = CapsoProjectManifest(
            outputFormat: outputFormat.fileExtension,
            exportQualityRawValue: exportQuality.rawValue,
            videoCodecRawValue: videoCodec.rawValue,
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

    private func scheduleAutoSave() {
        hasUnsavedChanges = true
        guard persistenceTarget != nil else { return }
        autoSaveTask?.cancel()
        autoSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.flushPendingProjectSave()
        }
    }

    /// Writes unsaved edits now. Returns `false` if they couldn't be written.
    @discardableResult
    func flushPendingProjectSave() -> Bool {
        autoSaveTask?.cancel()
        autoSaveTask = nil
        guard hasUnsavedChanges, let persistenceTarget else { return true }
        do {
            switch persistenceTarget {
            case .historyManifest(let url):
                try CapsoProjectBundle.saveManifest(currentManifest(), to: url)
                NotificationCenter.default.post(name: .historyRecordingProjectChanged, object: url)
                transcriptPage?.saved(project, removing: removingTranscript)
                removingTranscript = false
            case .projectBundle(let url):
                try CapsoProjectBundle.saveBundle(currentManifest(), to: url)
            }
            hasUnsavedChanges = false
            if saveStatusTask == nil { projectSaveStatusText = nil }
            return true
        } catch {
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
            // The current package was moved or deleted; the original may still be there.
            manifest.project = project
        }
        try CapsoProjectBundle.saveBundle(manifest, to: url)
        let saved = try CapsoProjectBundle.loadBundle(at: url)

        bundleMedia = (saved.project.sourceVideoURL, saved.project.cursorTelemetryURL, saved.project.cameraVideoURL)
        persistenceTarget = .projectBundle(url)
        transcriptPage = CloudAccess.shared.transcripts.makePage()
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

    // MARK: - Audio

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

    private(set) var waveformData: AudioWaveformData = .empty
    private(set) var normalizationPlan: AudioNormalizationPlan = .identity
    private(set) var isAnalyzingNormalization: Bool = false
    @ObservationIgnored private var sourcePropertiesTask: Task<Void, Never>?
    @ObservationIgnored private var waveformTask: Task<Void, Never>?
    @ObservationIgnored private var normalizationTask: Task<Void, Never>?

    /// The waveform as it sounds with the current mix, 0–1.
    var displayedWaveformAmplitudes: [Float] {
        waveformData.mixedAmplitudes(
            audioTracks: project.audioTracks,
            gain: project.normalizeAudio ? normalizationPlan.linearGain : 1,
            applyLimiter: project.normalizeAudio
        )
    }

    private func loadWaveform() {
        let url = project.sourceVideoURL
        waveformTask?.cancel()
        waveformTask = Task { [weak self] in
            do {
                let data = try await AudioWaveformExtractor.extract(from: url, bucketCount: 240)
                guard !Task.isCancelled else { return }
                self?.waveformData = data
            } catch {
                guard !Task.isCancelled else { return }
                NSLog("[Capso] Failed to read the waveform: %@", String(describing: error))
            }
        }
    }

    /// Updates the player's mix, and measures the loudness again if it is being normalized.
    /// Until that is done the previous gain stays.
    private func refreshAudioNormalization() {
        normalizationTask?.cancel()
        normalizationTask = nil
        isAnalyzingNormalization = project.normalizeAudio
        if !project.normalizeAudio { normalizationPlan = .identity }
        applyAudioMixToPlayer()
        guard project.normalizeAudio else { return }

        let project = project
        normalizationTask = Task { [weak self] in
            // Dragging a volume slider or trim handle gets here on every tick.
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            var plan = AudioNormalizationPlan.identity
            do {
                plan = try await AudioNormalizer.analyze(
                    url: project.sourceVideoURL, audioTracks: project.audioTracks, keptRanges: project.audibleRanges
                )
            } catch {
                if !Task.isCancelled { NSLog("[Capso] Failed to measure loudness: %@", String(describing: error)) }
            }
            guard !Task.isCancelled, let self else { return }
            normalizationPlan = plan
            isAnalyzingNormalization = false
            applyAudioMixToPlayer()
        }
    }

    private func applyAudioMixToPlayer(to item: AVPlayerItem? = nil) {
        let playerItem = item ?? self.playerItem
        let edited = playerItem as? EditedPlayback
        let cuts = edited?.seams ?? (fallback ? playbackCuts.map {
            TrimRegion.TimeRange(start: $0.startTime, end: $0.endTime)
        } : [])
        guard project.hasCustomAudioMix || project.normalizeAudio || !cuts.isEmpty else {
            playerItem.audioMix = nil
            return
        }
        let mix = AVMutableAudioMix()
        let tracks: [(Int, AVAssetTrack)] = edited?.audio.map { ($0.sourceIndex, $0.track) }
            ?? sourceAudioTracks.enumerated().map { ($0.offset, $0.element) }
        mix.inputParameters = tracks.map { index, track in
            let parameters = AVMutableAudioMixInputParameters(track: track)
            let volume = project.audioTracks.first { $0.id == index }?.effectiveVolume ?? 1
            let gain = normalizationPlan.isIdentity ? nil : volume * normalizationPlan.linearGain
            // Only normalization and source-file fallback need sample processing.
            if volume > 0, gain != nil || (fallback && !cuts.isEmpty),
               let tap = AudioGainTap.makeTap(gain: gain, cuts: cuts) {
                parameters.setVolume(gain == nil ? volume : 1, at: .zero)
                parameters.audioTapProcessor = tap
            } else {
                parameters.setVolume(volume, at: .zero)
                if volume > 0 { edited?.fadeSeams(on: parameters, volume: volume) }
            }
            return parameters
        }
        playerItem.audioMix = mix
    }

    // MARK: - Playback Controls

    func togglePlayback() {
        if isPlaying || pendingPlay != nil { pause() } else { play() }
    }

    func play() {
        // A cancelled drag can miss onEnded. Commit its cuts before choosing the start time.
        if transactionSource == .gesture { endEditTransaction() }
        let start = effectiveStartTime
        let end = effectiveEndTime

        // Determine where to begin playback
        var playFrom = currentTime

        // If at or past effective end, restart from beginning
        if playFrom >= end - 0.05 {
            playFrom = start + 0.1
        }
        // If at or before effective start (inside head trim), jump past it
        else if playFrom <= start + 0.05, preparedPosition != playFrom {
            playFrom = start + 0.1
        }

        cancelAudition()
        startPlayback(from: skipTrimRegions(from: playFrom))
    }

    /// Audition in edited time, skipping any other cuts on either side.
    func auditionSeam(_ cut: TrimRegion) {
        if transactionSource == .gesture { endEditTransaction() }
        let map = project.speedMap
        let join = map.effectiveTime(forSourceTime: cut.startTime)
        let timeline = CompositionTimeline(keptRanges: keptRanges, speedSegments: project.effectSegments)
        let start = timeline.sourceTime(forCompositionTime: max(0, join - 1.5))
        let end = timeline.sourceTime(forCompositionTime: min(timeline.totalDuration, join + 1.5))
        guard end > start else { return }
        pause()
        auditionEnd = end
        startPlayback(from: start)
    }

    private func installAuditionObserver() {
        guard let end = auditionEnd else { return }
        let time = itemTime(for: end)
        auditionObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: time)], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.auditionEnd == end, self.isPlaying, self.pendingPlay == nil else { return }
                self.finishAudition(at: end)
            }
        }
    }

    private func cancelAudition() {
        if let auditionObserver { player.removeTimeObserver(auditionObserver) }
        auditionObserver = nil
        auditionEnd = nil
    }

    private func finishAudition(at end: Double) {
        stopPlayback(at: end)
    }

    private var keptRanges: [TrimRegion.TimeRange] {
        TrimRegion.keptRanges(duration: duration, removing: playbackCuts)
    }

    private var sourceTime: Double {
        if let pendingTime { return pendingTime }
        let clock = player.currentTime()
        guard clock.isNumeric else { return currentTime }
        return (playerItem as? EditedPlayback)?.timeline.sourceTime(forCompositionTime: clock.seconds) ?? clock.seconds
    }

    private func itemTime(for source: Double) -> CMTime {
        let seconds = (playerItem as? EditedPlayback)?.itemTime(for: source) ?? source
        // Never truncate a seek back into the cut it was meant to skip.
        let ticks = (seconds * Double(Self.seekScale)).rounded(.up)
        return CMTime(value: CMTimeValue(ticks), timescale: Self.seekScale)
    }

    private func updatePlaybackCuts() {
        // Keep the running item's edit list stable until the drag commits.
        let dragging = history.hasOpenTransaction
        let old = playbackCuts
        if !dragging {
            playbackCuts = TrimRegion.merging(project.trimRegions, with: [], duration: duration)
            guard old != playbackCuts else { return }
        }
        guard isPlaying || pendingPlay != nil else {
            cancelPreparation()
            if playerItem is EditedPlayback {
                switchItem(to: sourceItem, fallback: false)
                player.position(at: itemTime(for: currentTime))
                seekCamera(to: currentTime)
            }
            prepareWhileIdle()
            return
        }
        guard !dragging else { return }
        let before = TrimRegion.keptRanges(duration: duration, removing: old)
        let after = keptRanges
        guard before.count > 1 || after.count > 1 else { return }
        let time = sourceTime
        if !allowsComposition {
            switchItem(to: sourceItem, fallback: after.count > 1)
            return
        }
        if (after.count > 1 || before.count <= 1),
           EditedPlayback.sameRemainder(before, after, from: time) { return }
        startPlayback(from: skipTrimRegions(from: time))
    }

    private func prepareTracks() async {
        await sourcePropertiesTask?.value
        if preparedSource == nil, let asset = sourceItem.asset as? AVURLAsset {
            preparedSource = try? await CompositionTimeline.SourceTracks(asset: asset)
        }
        if preparedCamera == nil, let asset = cameraSourceItem?.asset as? AVURLAsset {
            preparedCamera = try? await CompositionTimeline.SourceTracks(asset: asset)
        }
    }

    private func cancelPreparation() {
        guard let idlePreparation else { return }
        idlePreparation.cancel()
        self.idlePreparation = nil
        preparedPosition = nil
        player.cancelPendingPrerolls()
    }

    /// Only warm a new edit list. Ordinary resumes keep the cached-item path.
    private func prepareWhileIdle() {
        guard allowsComposition, !isPlaying, pendingPlay == nil, !history.hasOpenTransaction,
              !playbackCuts.isEmpty, keptRanges.count > 1,
              currentTime == skipTrimRegions(from: currentTime), currentTime < effectiveEndTime - 0.05,
              cachedPlayback?.kept != keptRanges else { return }
        cancelPreparation()
        idlePreparation = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            await prepareTracks()
            guard !Task.isCancelled, let preparedSource else { return }
            let kept = keptRanges
            guard let item = try? buildPlayback(preparedSource, kept) else { return }
            let time = currentTime
            cachedPlayback = item
            switchItem(to: item, fallback: false)
            seekCamera(to: time)
            let finished = await withCheckedContinuation { continuation in
                player.position(at: itemTime(for: time)) { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled, finished else { return }
            for _ in 0..<50 where item.status == .unknown && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            guard !Task.isCancelled, player.status == .readyToPlay, item.status == .readyToPlay else { return }
            preparedPosition = time
            _ = await player.preroll(atRate: Float(project.speedMap.speed(atSourceTime: time).rate))
        }
    }

    private func startPlayback(from time: Double) {
        if preparedPosition == time, let item = playerItem as? EditedPlayback,
           item.kept == keptRanges, item.status == .readyToPlay {
            idlePreparation = nil
            preparedPosition = nil
            resumePlayback(at: time)
            return
        }
        cancelPreparation()
        let request = UUID()
        pendingPlay = request
        pendingTime = time
        let kept = keptRanges
        guard allowsComposition, kept.count > 1 else {
            beginPlayback(source: time, edited: nil, request: request, fallback: kept.count > 1)
            return
        }
        player.pause()
        cameraPlayer?.pause()
        if preparedSource != nil && (cameraSourceItem == nil || preparedCamera != nil) {
            playEdited(kept, from: time, request: request)
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.pendingPlay == request else { return }
            await self.prepareTracks()
            guard self.pendingPlay == request else { return }
            self.playEdited(kept, from: time, request: request)
        }
    }

    private func playEdited(_ kept: [TrimRegion.TimeRange], from time: Double, request: UUID) {
        if cachedPlayback?.kept != kept || cachedPlayback?.status == .failed {
            cachedPlayback = preparedSource.flatMap { try? buildPlayback($0, kept) }
        }
        beginPlayback(source: time, edited: cachedPlayback, request: request, fallback: cachedPlayback == nil)
    }

    private func switchItem(to item: AVPlayerItem, fallback: Bool) {
        let changed = playerItem !== item
        guard changed || fallback || self.fallback else { return }
        self.fallback = fallback
        applyAudioMixToPlayer(to: item)
        if changed {
            player.show(item)
            switchCameraItem(for: item as? EditedPlayback)
            setupEndObserver()
        }
    }

    private func beginPlayback(source time: Double, edited: EditedPlayback?, request: UUID, fallback: Bool) {
        switchItem(to: edited ?? sourceItem, fallback: fallback)
        seekCamera(to: time)
        player.position(at: itemTime(for: time)) { [weak self] finished in
            guard let self, self.pendingPlay == request else { return }
            if !finished || self.playerItem.status == .failed {
                if self.playerItem is EditedPlayback {
                    self.beginPlayback(source: time, edited: nil, request: request, fallback: true)
                } else {
                    self.stopPlayback(at: time)
                }
                return
            }
            self.resumePlayback(at: time)
        }
    }

    private func resumePlayback(at time: Double) {
        pendingPlay = nil
        pendingTime = nil
        currentTime = time
        installAuditionObserver()
        let speed = project.speedMap.speed(atSourceTime: time)
        player.isMuted = speed.muteAudio
        player.rate = Float(speed.rate)
        cameraPlayer?.rate = Float(speed.rate)
        isPlaying = true
    }

    func pause() {
        stopPlayback(at: isPlaying && playerItem is EditedPlayback ? sourceTime : currentTime)
    }

    private func stopPlayback(at time: Double) {
        cancelPreparation()
        pendingPlay = nil
        pendingTime = nil
        cancelAudition()
        player.pause()
        cameraPlayer?.pause()
        isPlaying = false
        let changed = playerItem !== sourceItem
        switchItem(to: sourceItem, fallback: false)
        if changed {
            player.position(at: itemTime(for: time))
            seekCamera(to: time)
        }
        currentTime = time
    }

    /// Keeps both players at the speed of the part being played. One that stopped by itself
    /// stays stopped. Muting the player leaves the tracks' own mix alone.
    private func applyPlaybackSpeed(at time: TimeInterval) {
        let speed = project.speedMap.speed(atSourceTime: time)
        let rate = Float(speed.rate)
        if player.isMuted != speed.muteAudio { player.isMuted = speed.muteAudio }
        for player in [player, cameraPlayer].compactMap({ $0 }) where player.rate != 0 && player.rate != rate {
            player.rate = rate
        }
    }

    func seek(to time: TimeInterval) {
        cancelAudition()
        seekPlayer(to: time)
    }

    private func seekPlayer(to time: TimeInterval) {
        let clamped = max(0, min(duration, time))
        let adjusted = skipTrimRegions(from: clamped)
        let needsRefresh = allowsComposition && isPlaying && !fallback && !playbackCuts.isEmpty
            && keptRanges.count > 1 && (playerItem as? EditedPlayback)?.kept != keptRanges
        if pendingPlay != nil || needsRefresh {
            startPlayback(from: adjusted)
            return
        }
        if !isPlaying {
            cancelPreparation()
            if playerItem is EditedPlayback { switchItem(to: sourceItem, fallback: false) }
        }
        player.position(at: itemTime(for: adjusted))
        seekCamera(to: adjusted)
        currentTime = adjusted
    }

    private func switchCameraItem(for edited: EditedPlayback?) {
        guard let cameraPlayer, let cameraSourceItem else { return }
        var item = cameraSourceItem
        if let edited, let preparedCamera {
            if cachedCamera?.kept != edited.kept || cachedCamera?.status == .failed {
                cachedCamera = try? EditedPlayback(source: preparedCamera, kept: edited.kept)
            }
            if let cachedCamera { item = cachedCamera }
        }
        cameraPlayer.show(item)
    }

    /// Past the end of a shorter camera video, its last frame stays.
    private func cameraTime(for time: TimeInterval) -> TimeInterval {
        if let edited = cameraPlayer?.currentItem as? EditedPlayback { return edited.cameraTime(for: time) }
        guard let duration = cameraPlayer?.currentItem?.duration, duration.isNumeric else { return time }
        return min(time, max(0, duration.seconds - 0.05))
    }

    private func seekCamera(to time: TimeInterval) {
        guard let cameraPlayer else { return }
        isCameraSeeking = true
        cameraPlayer.position(at: CMTime(seconds: cameraTime(for: time), preferredTimescale: 600)) { [weak self] finished in
            // A newer seek interrupts this one and is still running.
            guard finished else { return }
            self?.isCameraSeeking = false
        }
    }

    private func correctCameraDrift(at time: TimeInterval) {
        guard let cameraPlayer, !isCameraSeeking else { return }
        let target = cameraTime(for: time)
        let rate = project.speedMap.speed(atSourceTime: time).rate
        // The same delay in reading the clocks spans more of the video at a higher speed.
        guard abs(cameraPlayer.currentTime().seconds - target) > 0.08 * max(1, rate) else { return }
        seekCamera(to: time)
        // Compare in the camera item's own time, including after a join.
        let end = cameraPlayer.currentItem?.duration.seconds ?? .infinity
        if target < end - 0.05 { cameraPlayer.rate = Float(rate) }
    }

    // MARK: - Trim

    var effectiveStartTime: TimeInterval {
        project.trimRegions
            .filter { $0.startTime < 0.01 }
            .map(\.endTime)
            .max() ?? 0
    }

    var effectiveEndTime: TimeInterval {
        project.trimRegions
            .filter { $0.endTime >= duration - 0.01 }
            .map(\.startTime)
            .min() ?? duration
    }

    /// `currentTime` on the edited timeline, so it never exceeds `project.effectiveDuration`.
    var effectiveCurrentTime: TimeInterval {
        project.speedMap.effectiveTime(forSourceTime: currentTime)
    }

    func setHeadTrim(to time: TimeInterval) {
        updateProject { project in
            Self.replaceEdgeTrim(
                in: &project,
                with: time > 0.01 ? (0, min(time, duration)) : nil
            ) { $0.startTime < 0.01 }
        }
        if currentTime < time {
            seek(to: time)
        }
    }

    func setTailTrim(to time: TimeInterval) {
        updateProject { project in
            Self.replaceEdgeTrim(
                in: &project,
                with: time < duration - 0.01 ? (max(0, time), duration) : nil
            ) { $0.endTime >= duration - 0.01 }
        }
        if currentTime > time {
            seek(to: time)
        }
    }

    /// Keeps the region's id and position, so dragging a handle back to where it
    /// started leaves the project unchanged.
    private static func replaceEdgeTrim(
        in project: inout RecordingProject,
        with range: (start: TimeInterval, end: TimeInterval)?,
        where isEdge: (TrimRegion) -> Bool
    ) {
        let index = project.trimRegions.firstIndex(where: isEdge)
        let id = index.map { project.trimRegions[$0].id } ?? UUID()
        project.trimRegions.removeAll(where: isEdge)
        guard let range else { return }
        project.trimRegions.insert(
            TrimRegion(id: id, startTime: range.start, endTime: range.end),
            at: index ?? project.trimRegions.count
        )
    }

    func addTrimRegion(start: TimeInterval, end: TimeInterval) {
        guard end > start else { return }
        mutateProject { $0.trimRegions.append(TrimRegion(startTime: start, endTime: end)) }
        if currentTime >= start && currentTime < end {
            seek(to: end)
        }
    }

    func removeTrimRegion(id: UUID) {
        mutateProject { $0.trimRegions.removeAll { $0.id == id } }
        if selectedCutRegionID == id { selectedCutRegionID = nil }
    }

    func addCut(at time: TimeInterval) {
        let dur = min(1.0, duration - time)
        guard dur > 0.2 else { return }
        let region = TrimRegion(startTime: time, endTime: time + dur)
        mutateProject { $0.trimRegions.append(region) }
        selectedCutRegionID = region.id
        selectedEffectSegmentID = nil
        if currentTime >= region.startTime && currentTime < region.endTime {
            seek(to: region.endTime)
        }
    }

    var selectedCutRegionID: UUID? {
        didSet { if selectedCutRegionID != nil { selectedAnnotationID = nil } }
    }

    var selectedCutRegion: TrimRegion? {
        guard let id = selectedCutRegionID else { return nil }
        return project.trimRegions.first { $0.id == id }
    }

    var timelineCuts: [TrimRegion] {
        project.trimRegions
            .filter { $0.startTime > 0.01 && $0.endTime < duration - 0.01 }
            .sorted { $0.startTime < $1.startTime }
    }

    func moveCutRegion(id: UUID, to newStart: TimeInterval) {
        guard let index = project.trimRegions.firstIndex(where: { $0.id == id }) else { return }
        let dur = project.trimRegions[index].duration
        let clamped = max(0, min(duration - dur, newStart))
        updateProject {
            $0.trimRegions[index].startTime = clamped
            $0.trimRegions[index].endTime = clamped + dur
        }
        if currentTime >= clamped && currentTime < clamped + dur {
            seek(to: clamped + dur)
        }
    }

    func resizeCutRegion(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        guard let index = project.trimRegions.firstIndex(where: { $0.id == id }) else { return }
        updateProject { project in
            if let newStart {
                project.trimRegions[index].startTime = max(0, min(project.trimRegions[index].endTime - 0.2, newStart))
            }
            if let newEnd {
                project.trimRegions[index].endTime = min(duration, max(project.trimRegions[index].startTime + 0.2, newEnd))
            }
        }
    }

    func skipTrimRegions(from time: TimeInterval) -> TimeInterval {
        let cuts = history.hasOpenTransaction && !isPlaying
            ? TrimRegion.merging(project.trimRegions, with: [], duration: duration) : playbackCuts
        return min(TrimRegion.playbackTime(time, skipping: cuts), duration)
    }

    // MARK: - Silences

    private(set) var isDetectingSilences = false

    /// Cuts out every long silence as one undo step.
    /// Returns how many were cut, not counting those already trimmed.
    @discardableResult
    func cutSilences() async -> Int {
        guard !isDetectingSilences, !isExporting else { return 0 }
        isDetectingSilences = true
        defer { isDetectingSilences = false }

        let silences: [TrimRegion]
        do {
            silences = try await SilenceDetector.detectSilences(
                in: project.sourceVideoURL, audioTracks: project.audioTracks
            )
        } catch {
            NSLog("[Capso] Failed to detect silences: %@", String(describing: error))
            return 0
        }
        // The project may have been edited or an export started in the meantime.
        guard !isExporting else { return 0 }

        let kept = TrimRegion.keptRanges(duration: duration, removing: project.trimRegions)
        let added = silences.filter { silence in
            kept.contains { min($0.end, silence.endTime) - max($0.start, silence.startTime) > 0.01 }
        }
        guard !added.isEmpty else { return 0 }
        let merged = TrimRegion.merging(project.trimRegions, with: added, duration: duration, tolerance: 0.01)
        let remaining = TrimRegion.keptRanges(duration: duration, removing: merged).reduce(0) { $0 + $1.duration }
        guard remaining >= SilenceDetector.minimumRemainingDuration else { return 0 }

        mutateProject { $0.trimRegions = merged }
        if selectedCutRegion == nil { selectedCutRegionID = nil }
        if skipTrimRegions(from: currentTime) != currentTime { seek(to: currentTime) }
        return added.count
    }

    @discardableResult
    func applyTranscriptEdits(_ edits: [TranscriptEdit]) throws -> TranscriptChanges {
        guard !isExporting else { throw TranscriptEditError.exportInProgress }
        let result = try project.applyingTranscriptEdits(edits)
        mutateProject { $0 = result.project }
        if selectedCutRegion == nil { selectedCutRegionID = nil }
        if skipTrimRegions(from: currentTime) != currentTime { seek(to: currentTime) }
        return result.changes
    }

    // MARK: - Timeline Effects

    var selectedAnnotationID: UUID? {
        didSet {
            if selectedAnnotationID != nil {
                selectedCutRegionID = nil
                selectedEffectSegmentID = nil
            }
        }
    }

    var selectedAnnotation: VideoAnnotation? {
        project.annotations.first { $0.id == selectedAnnotationID }
    }

    func addAnnotation(at time: Double, arrow: Bool = false) {
        let start = max(0, time)
        let end = min(duration, start + 3)
        guard end > start else { return }
        let click = cursorTelemetry?.events.lazy.filter {
            ($0.type == .leftClick || $0.type == .rightClick) && abs($0.timestamp - start) <= 1.5
        }.min { abs($0.timestamp - start) < abs($1.timestamp - start) }
        let x = min(1, max(0, click?.x ?? 0.5))
        let y = min(1, max(0, click?.y ?? 0.5))
        let shape: VideoAnnotation.Shape
        if arrow {
            shape = .arrow(start: CGPoint(x: x + (x < 0.2 ? 0.14 : -0.14), y: y + (y > 0.8 ? -0.12 : 0.12)),
                           end: CGPoint(x: x, y: y))
        } else {
            shape = .box(NormalizedRect(x: x - 0.09, y: y - 0.05, width: 0.18, height: 0.1).clamped())
        }
        let mark = VideoAnnotation(startTime: start, endTime: end, shape: shape)
        mutateProject { $0.annotations.append(mark) }
        selectedAnnotationID = mark.id
    }

    func updateAnnotation(_ id: UUID, _ edit: (inout VideoAnnotation) -> Void) {
        guard let index = project.annotations.firstIndex(where: { $0.id == id }) else { return }
        updateProject { edit(&$0.annotations[index]) }
    }

    func removeAnnotation(_ id: UUID) {
        mutateProject { $0.annotations.removeAll { $0.id == id } }
        if selectedAnnotationID == id { selectedAnnotationID = nil }
    }

    var selectedEffectSegmentID: UUID? {
        didSet {
            if selectedEffectSegmentID != oldValue { blurFollow.reset() }
            if selectedEffectSegmentID != nil { selectedAnnotationID = nil }
        }
    }

    var selectedEffectSegment: RecordingEffectSegment? {
        guard let id = selectedEffectSegmentID else { return nil }
        return project.effectSegments.first { $0.id == id }
    }

    var selectedZoomSegment: ZoomSegment? {
        selectedEffectSegment?.zoomSegment
    }

    func addZoomSegment(at time: TimeInterval) {
        let dur = min(3.0, self.duration - time)
        guard dur > 0.5 else { return }
        let segment = RecordingEffectSegment(
            startTime: time,
            endTime: time + dur,
            payload: .zoom(ZoomEffectPayload(zoomLevel: 1.5, focusMode: .followCursor))
        )
        mutateProject { $0.effectSegments.append(segment) }
        selectedEffectSegmentID = segment.id
        selectedCutRegionID = nil
    }

    func addChapter(at time: Double) {
        guard chaptersEnabled, !isExporting, project.transcript != nil, project.chapters.count < 100 else { return }
        mutateProject { $0.addChapter(at: time) }
    }

    func renameChapter(at time: Double, to title: String) {
        guard chaptersEnabled, !isExporting else { return }
        mutateProject { $0.renameChapter(at: time, to: title) }
    }

    func suggestChapters() {
        guard chaptersEnabled, !isExporting else { return }
        mutateProject { $0.suggestChapters() }
    }

    func addBlurEffect(at time: TimeInterval) {
        let dur = min(3.0, self.duration - time)
        guard dur > 0.5 else { return }
        let segment = RecordingEffectSegment(
            startTime: time,
            endTime: time + dur,
            payload: .blur(BlurEffectPayload(boxTime: currentTime))
        )
        mutateProject { $0.effectSegments.append(segment) }
        selectedEffectSegmentID = segment.id
        selectedCutRegionID = nil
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
        project.showsCursor && cursorTelemetry != nil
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
    /// Returns the number of new `.auto` segments inserted.
    @discardableResult
    func autoZoom() -> Int {
        guard let url = project.cursorTelemetryURL,
              let data = try? CursorTelemetry.load(from: url) else {
            return 0
        }

        let suggested = AutoZoomDetector.detect(
            events: data.events,
            duration: duration,
            recordingWidth: project.recordingAreaSize.width > 0 ? project.recordingAreaSize.width : data.recordingAreaWidth
        )

        // Build the final segment list locally and assign once so `@Observable`
        // fires a single notification, avoiding visible intermediate-state
        // diffs in the timeline.
        var updated = project.zoomSegments.filter { $0.source != .auto }
        updated.append(contentsOf: suggested)
        updated.sort { $0.startTime < $1.startTime }
        mutateProject { $0.zoomSegments = updated }

        if let selID = selectedEffectSegmentID,
           !updated.contains(where: { $0.id == selID }) {
            selectedEffectSegmentID = nil
        }

        return suggested.count
    }

    func removeZoomSegment(id: UUID) {
        removeEffectSegment(id: id)
    }

    func removeEffectSegment(id: UUID) {
        mutateProject { $0.effectSegments.removeAll { $0.id == id } }
        if selectedEffectSegmentID == id { selectedEffectSegmentID = nil }
    }

    /// Returns `false` when nothing on the timeline is selected.
    func removeSelectedSegment() -> Bool {
        if let cut = selectedCutRegion {
            removeTrimRegion(id: cut.id)
        } else if let mark = selectedAnnotation {
            removeAnnotation(mark.id)
        } else if let segment = selectedEffectSegment {
            removeEffectSegment(id: segment.id)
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
        let dur = project.effectSegments[index].duration
        let limits = timelineLimits(for: project.effectSegments[index])
        let clamped = max(limits.lower, min(limits.upper - dur, newStart))
        updateProject {
            $0.effectSegments[index].startTime = clamped
            $0.effectSegments[index].endTime = clamped + dur
        }
    }

    func resizeZoomSegment(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        resizeEffectSegment(id: id, newStart: newStart, newEnd: newEnd)
    }

    func resizeEffectSegment(id: UUID, newStart: TimeInterval? = nil, newEnd: TimeInterval? = nil) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }) else { return }
        let limits = timelineLimits(for: project.effectSegments[index])
        updateProject { project in
            if let newStart {
                project.effectSegments[index].startTime = max(limits.lower, min(project.effectSegments[index].endTime - 0.5, newStart))
            }
            if let newEnd {
                project.effectSegments[index].endTime = min(limits.upper, max(project.effectSegments[index].startTime + 0.5, newEnd))
            }
        }
    }

    func setZoomLevel(id: UUID, level: Double) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .zoom(var payload) = project.effectSegments[index].payload else { return }
        payload.zoomLevel = max(1.25, min(5.0, level))
        updateProject { $0.effectSegments[index].payload = .zoom(payload) }
    }

    func setZoomFocusMode(id: UUID, mode: ZoomFocusMode) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .zoom(var payload) = project.effectSegments[index].payload else { return }
        payload.focusMode = mode
        mutateProject { $0.effectSegments[index].payload = .zoom(payload) }
    }

    func setBlurRadius(id: UUID, radius: Double) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .blur(var payload) = project.effectSegments[index].payload else { return }
        payload.radius = max(2, min(48, radius))
        updateProject { $0.effectSegments[index].payload = .blur(payload) }
    }

    func setBlurRect(id: UUID, rect: NormalizedRect, at time: Double? = nil) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .blur(let payload) = project.effectSegments[index].payload else { return }
        let box = BlurEffectPayload(rect: rect.clamped(minSize: 0.04), radius: payload.radius, boxTime: time ?? currentTime)
        updateProject { $0.effectSegments[index].payload = .blur(box) }
    }

    func updateSpeedRate(id: UUID, rate: Double) {
        updateSpeed(id: id) {
            let wasFast = $0.clampedRate >= 2
            $0.rate = rate
            $0.rate = $0.clampedRate
            if wasFast != ($0.rate >= 2) { $0.showLabel = $0.rate >= 2 }
        }
    }

    func updateSpeedLabel(id: UUID, show: Bool) {
        updateSpeed(id: id) { $0.showLabel = show }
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

    // MARK: - Cursor Timeline

    /// Cursor timeline — always loaded if telemetry has any events.
    /// Used by zoom follow-cursor AND cursor smoothing.
    private var _cursorTimeline: SmoothedCursorTimeline?
    private var _cursorTimelineBuilt = false

    var cursorTimeline: SmoothedCursorTimeline? {
        if !_cursorTimelineBuilt {
            _cursorTimelineBuilt = true
            if let data = cursorTelemetry {
                // Use smoothing config if enabled, otherwise raw positions
                let config = project.cursorSmoothing.enabled
                    ? project.cursorSmoothing
                    : CursorSmoothingConfig(enabled: false)
                let smoother = CursorSmoother(telemetry: data, config: config)
                _cursorTimeline = smoother.buildSmoothedTimeline(fps: 60, duration: project.videoDuration)
            }
        }
        return _cursorTimeline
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

    // MARK: - Cursor Overlay

    @ObservationIgnored private var _cursorSpriteBank: CursorSpriteBank?
    /// The height the cached sprites were requested at.
    @ObservationIgnored private var _cursorSpriteBankHeight: CGFloat?

    var cursorSpriteBank: CursorSpriteBank? {
        guard shouldRenderCursorOverlay else { return nil }
        let height = project.cursorTargetHeight * CGFloat(project.clampedCursorScale)
        if _cursorSpriteBankHeight != height {
            _cursorSpriteBankHeight = height
            _cursorSpriteBank = VectorCursorRenderer.makeBank(targetHeight: height)
        }
        return _cursorSpriteBank
    }

    /// The arrow alone, for drawing without sprites.
    var cursorCIImage: CIImage? { cursorSpriteBank?.sprite(for: .arrow).image }

    private var _cursorOverlayProvider: CursorOverlayProvider?
    /// The `hidesIdleCursor` value the cached provider was built with.
    private var _cursorOverlayProviderHidesIdle: Bool?

    var cursorOverlayProvider: CursorOverlayProvider? {
        guard shouldRenderCursorOverlay else { return nil }
        let hidesIdle = project.hidesIdleCursor
        if _cursorOverlayProviderHidesIdle != hidesIdle {
            _cursorOverlayProviderHidesIdle = hidesIdle
            _cursorOverlayProvider = cursorTelemetry.map {
                CursorOverlayProvider(events: $0.events, hidesIdleCursor: hidesIdle)
            }
        }
        return _cursorOverlayProvider
    }

    // MARK: - Keystrokes

    private(set) var keystrokeTimeline = KeystrokeTimeline(events: [])

    var hasKeystrokes: Bool { !keystrokeTimeline.isEmpty }

    var hasVisibleKeystrokeOverlay: Bool {
        project.keystrokeOverlay.enabled
            && keystrokeTimeline.hasVisibleEvents(shortcutsOnly: project.keystrokeOverlay.shortcutsOnly)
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

    var captionLanguages: CaptionLanguages?
    private(set) var recognizingTranscript = false
    private(set) var transcriptCancelled = false
    private(set) var captionPhase: SpeechCaptionGenerator.Phase?
    var isGeneratingCaptions: Bool { captionPhase != nil }
    /// Why the last import, export or recognition didn't work.
    private(set) var captionStatusMessage: String? {
        didSet { statusIsTranscript = false }
    }
    private(set) var statusIsTranscript = false
    private enum RecognitionResult {
        case captions([CaptionCue])
        case transcript(Transcript)
    }

    @ObservationIgnored private var captionGeneration: (id: UUID, task: Task<RecognitionResult, Error>)?
    /// Replaced in tests to avoid model downloads and permission prompts.
    @ObservationIgnored var captionGenerator: (@Sendable (
        URL, [AudioTrackMix], Locale, CaptionLanguages.Engine, SpeechCaptionGenerator.Report
    ) async throws -> [CaptionCue])?

    @ObservationIgnored var transcriptGenerator: (@Sendable (
        URL, [AudioTrackMix], Locale, Double, SpeechCaptionGenerator.Report
    ) async throws -> Transcript)?

    func loadCaptionLanguages() async {
        guard captionLanguages == nil else { return }
        do {
            let languages = try await CaptionLanguages.available()
            guard !Task.isCancelled else { return }
            captionLanguages = languages
        } catch {
            guard !Task.isCancelled else { return }
            captionStatusMessage = SpeechCaptionError.message(for: error)
        }
    }

    func selectCaptionLanguage(_ locale: Locale?) {
        guard !isGeneratingCaptions, !isExporting, let locale else { return }
        captionLanguages?.select(locale)
        captionStatusMessage = nil
        transcriptCancelled = false
    }

    private(set) var captionVisibility: CaptionVisibility
    var captionTimeline: CaptionTimeline { captionVisibility.timeline }

    var hasVisibleCaptions: Bool { project.captionStyle.enabled && !captionTimeline.isEmpty }

    var canGenerateCaptions: Bool {
        captionLanguages?.selected != nil && hasAudio && !project.isAllAudioMuted && !isGeneratingCaptions && !isExporting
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

    /// The times match the exported video, with its cuts and speed changes.
    func exportSubtitles(to url: URL, format: SubtitleFormat) throws {
        do {
            let cues = SubtitleFileCodec.remapForExport(captionTimeline.cues, speedMap: project.speedMap)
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
        guard history.hasOpenTransaction, transactionSource == .captionText(id) else {
            mutateProject { $0.captions[index].text = text }
            return
        }
        var next = project
        next.captions[index].text = text
        replaceProject(with: next)
    }

    func deleteCaption(id: UUID) {
        mutateProject { $0.captions.removeAll { $0.id == id } }
    }

    func clearCaptions() {
        mutateProject { $0.captions = [] }
    }

    func cancelCaptionGeneration() {
        if isGeneratingCaptions && recognizingTranscript { transcriptCancelled = true }
        let previous = captionGeneration
        captionGeneration = nil
        captionPhase = nil
        previous?.task.cancel()
    }

    /// Replaces all captions with what is said in the recording.
    func generateCaptions() async {
        guard let languages = captionLanguages, let locale = languages.selected else { return }
        let generate = captionGenerator ?? SpeechCaptionGenerator.generate
        await recognize { [url = project.sourceVideoURL, tracks = project.audioTracks] report in
            .captions(try await generate(url, tracks, locale, languages.engine, report))
        }
    }

    @available(macOS 26, *)
    func generateTranscript() async {
        guard captionLanguages?.engine == .transcriber, let locale = captionLanguages?.selected else { return }
        let generate = transcriptGenerator ?? SpeechCaptionGenerator.generateTranscript
        await recognize(transcript: true) { [url = project.sourceVideoURL, tracks = project.audioTracks,
                           duration = project.videoDuration] report in
            .transcript(try await generate(url, tracks, locale, duration, report))
        }
    }

    private func recognize(
        transcript: Bool = false,
        _ run: @escaping @Sendable (SpeechCaptionGenerator.Report) async throws -> RecognitionResult
    ) async {
        guard canGenerateCaptions, let languages = captionLanguages else { return }
        recognizingTranscript = transcript
        transcriptCancelled = false
        captionPhase = .generating
        captionStatusMessage = nil
        let id = UUID()
        let task = Task { [weak self] in
            let report: SpeechCaptionGenerator.Report = { [weak self] phase in
                guard let self, self.captionGeneration?.id == id else { return }
                self.captionPhase = phase
            }
            return try await run(report)
        }
        captionGeneration = (id, task)
        let result = await task.result
        // A cancelled download may finish after a new generation has started.
        guard captionGeneration?.id == id else { return }
        captionGeneration = nil
        captionPhase = nil
        do {
            let generation = try result.get()
            // An export may have started in the meantime.
            guard !task.isCancelled, !isExporting else { return }
            switch generation {
            case .captions(let cues):
                guard !cues.isEmpty else { throw SpeechCaptionError.noSpeech }
                replaceCaptions(with: cues)
            case .transcript(let transcript):
                guard !transcript.texts.isEmpty else { throw SpeechCaptionError.noSpeech }
                mutateProject { $0.transcript = transcript }
            }
        } catch {
            guard !task.isCancelled, let message = SpeechCaptionError.message(for: error, languages: languages) else { return }
            NSLog("[Capso] Speech recognition failed: %@", String(describing: error))
            captionStatusMessage = transcript && !(error is SpeechCaptionError)
                ? SpeechCaptionError.recognitionFailed.errorDescription : message
            statusIsTranscript = transcript
        }
    }

    // MARK: - Export

    /// Use CompositorExporter when visual effects need to be baked into the export.
    /// Speed changes alone only need re-encoding.
    var hasCompositingEffects: Bool {
        RecordingProjectExporter.needsCompositor(
            project, cursor: shouldRenderCursorOverlay,
            keystrokes: hasVisibleKeystrokeOverlay, captions: hasVisibleCaptions
        )
    }

    /// Frame size before the export quality's scaling.
    var exportOutputSize: CGSize {
        FrameCompositor.canvasLayout(
            sourceSize: project.videoSize,
            backgroundStyle: project.backgroundStyle,
            outputScale: 1.0
        ).canvasSize
    }

    var estimatedExportSizeText: String {
        ExportSizeEstimator.formattedEstimate(
            duration: project.effectiveDuration,
            sourceSize: exportOutputSize,
            fps: sourceFPS,
            format: outputFormat.exportFormat,
            quality: exportQuality,
            codec: videoCodec,
            hasAudio: hasAudio && !project.isAllAudioMuted
        )
    }

    func exportVideo(
        format: ExportFormat,
        quality: ExportQuality,
        codec: VideoCodec = .h264,
        destination: URL
    ) async throws -> URL {
        flushPendingProjectSave()
        isExporting = true
        exportProgress = 0
        exportStatusMessage = ExportStage.preparing.userDescription
        let task = Task {
            try await performExport(format: format, quality: quality, codec: codec, destination: destination)
        }
        exportTask = task
        defer {
            exportTask = nil
            isExporting = false
            exportStatusMessage = nil
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func cancelExport() {
        exportTask?.cancel()
    }

    private func performExport(
        format: ExportFormat,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL
    ) async throws -> URL {
        let progress: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                self?.exportProgress = fraction
            }
        }
        let status: @Sendable (ExportStatus) -> Void = { [weak self] status in
            Task { @MainActor in
                self?.exportProgress = status.fractionCompleted
                self?.exportStatusMessage = status.stage.userDescription
            }
        }

        return try await RecordingProjectExporter(project: project).export(
            format: format, quality: quality, codec: codec, destination: destination,
            progress: progress, status: status
        )
    }

    // MARK: - Time Formatting

    func formatTime(_ seconds: TimeInterval) -> String {
        // Round once up front so 0.9999… reads 1.0 and 59.99 carries into the minute.
        let totalTenths = max(0, Int((seconds * 10).rounded()))
        let mins = totalTenths / 600
        let secs = (totalTenths % 600) / 10
        let tenths = totalTenths % 10
        return String(format: "%d:%02d.%d", mins, secs, tenths)
    }

    // MARK: - Private

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, self.pendingPlay == nil else { return }
                let time = self.sourceTime
                if let end = self.auditionEnd, time >= end {
                    self.finishAudition(at: end)
                    return
                }
                if !(self.playerItem is EditedPlayback) {
                    let adjusted = self.skipTrimRegions(from: time)
                    if ((adjusted - time) * Double(Self.seekScale)).rounded() > 1 {
                        self.seekPlayer(to: adjusted)
                        return
                    }
                }
                self.currentTime = time
                self.correctCameraDrift(at: time)
                if !(self.playerItem is EditedPlayback), time >= self.effectiveEndTime - 0.03 {
                    self.pause()
                    self.currentTime = self.effectiveEndTime
                } else {
                    self.applyPlaybackSpeed(at: time)
                }
            }
        }
    }

    private func setupEndObserver() {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        let item = playerItem
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, self.playerItem === item, self.isPlaying, self.pendingPlay == nil else { return }
                self.stopPlayback(at: self.effectiveEndTime)
            }
        }
    }
}
