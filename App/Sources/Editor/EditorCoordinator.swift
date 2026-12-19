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

    // MARK: - Project

    /// Changed only through the editing methods below, so every edit can be undone.
    private(set) var project: RecordingProject
    let outputFormat: EditorOutputFormat

    // MARK: - Playback

    let player: AVPlayer
    /// Follows `player`. `nil` without a separately recorded camera.
    let cameraPlayer: AVPlayer?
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
        sourcePropertiesTask?.cancel()
        waveformTask?.cancel()
        normalizationTask?.cancel()
        captionGenerationTask?.cancel()
        flushPendingProjectSave()
        onClose?()
    }

    // MARK: - Private

    nonisolated(unsafe) private var timeObserver: Any?
    let playerItem: AVPlayerItem
    private var sourceAudioTracks: [AVAssetTrack] = []
    @ObservationIgnored private var isCameraSeeking = false

    // MARK: - Init

    init(
        project: RecordingProject,
        outputFormat: EditorOutputFormat,
        initialQuality: ExportQuality = .maximum,
        initialCodec: VideoCodec = .h264,
        persistenceTarget: ProjectPersistenceTarget? = nil
    ) {
        self.project = project
        self.outputFormat = outputFormat
        self.exportQuality = initialQuality
        self.videoCodec = initialCodec
        self.persistenceTarget = persistenceTarget
        if case .projectBundle = persistenceTarget {
            self.bundleMedia = (project.sourceVideoURL, project.cursorTelemetryURL, project.cameraVideoURL)
        }
        let asset = AVURLAsset(url: project.sourceVideoURL)
        self.playerItem = AVPlayerItem(asset: asset)
        playerItem.audioTimePitchAlgorithm = .spectral
        self.player = AVPlayer(playerItem: playerItem)
        self.cameraPlayer = project.cameraVideoURL.map { url in
            let player = AVPlayer(url: url)
            player.isMuted = true
            return player
        }
        self.duration = project.videoDuration
        if let url = project.cursorTelemetryURL, let data = try? CursorTelemetry.load(from: url) {
            self.keystrokeTimeline = KeystrokeTimeline(events: data.keystrokes ?? [])
        }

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
        sourcePropertiesTask?.cancel()
        waveformTask?.cancel()
        normalizationTask?.cancel()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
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
    }

    func undo() {
        guard !isExporting, let restored = history.undo(current: project) else { return }
        restore(restored)
    }

    func redo() {
        guard !isExporting, let restored = history.redo(current: project) else { return }
        restore(restored)
    }

    private func restore(_ snapshot: RecordingProject) {
        var restored = snapshot
        // Edits made before the source's tracks were read have none in their snapshot.
        if restored.audioTracks.isEmpty { restored.audioTracks = project.audioTracks }
        replaceProject(with: restored)

        if selectedCutRegion == nil { selectedCutRegionID = nil }
        if selectedEffectSegment == nil { selectedEffectSegmentID = nil }
        if skipTrimRegions(from: currentTime) != currentTime { seek(to: currentTime) }
    }

    private func replaceProject(with next: RecordingProject) {
        guard next != project else { return }
        let previous = project
        project = next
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

    private func applyAudioMixToPlayer() {
        guard project.hasCustomAudioMix || project.normalizeAudio else {
            playerItem.audioMix = nil
            return
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = sourceAudioTracks.enumerated().map { index, track in
            let parameters = AVMutableAudioMixInputParameters(track: track)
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

    // MARK: - Playback Controls

    func togglePlayback() {
        if isPlaying { pause() } else { play() }
    }

    func play() {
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

        let cmTime = CMTime(seconds: playFrom, preferredTimescale: 600)
        let capturedTime = playFrom
        seekCamera(to: playFrom)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [capturedTime] in
                self.currentTime = capturedTime
                let speed = self.project.speedMap.speed(atSourceTime: capturedTime)
                self.player.isMuted = speed.muteAudio
                self.player.rate = Float(speed.rate)
                self.cameraPlayer?.rate = Float(speed.rate)
                self.isPlaying = true
            }
        }
    }

    func pause() {
        player.pause()
        cameraPlayer?.pause()
        isPlaying = false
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
        let clamped = max(0, min(duration, time))
        let adjusted = skipTrimRegions(from: clamped)
        let cmTime = CMTime(seconds: adjusted, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        seekCamera(to: adjusted)
        currentTime = adjusted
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
        let rate = project.speedMap.speed(atSourceTime: time).rate
        // The same delay in reading the clocks spans more of the video at a higher speed.
        guard abs(cameraPlayer.currentTime().seconds - target) > 0.08 * max(1, rate) else { return }
        seekCamera(to: target)
        // It stops by itself at its end, which may come before the recording's.
        if target == time { cameraPlayer.rate = Float(rate) }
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

    var selectedCutRegionID: UUID?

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
        var result = time
        let sorted = project.trimRegions.sorted { $0.startTime < $1.startTime }
        for trim in sorted {
            if result >= trim.startTime && result < trim.endTime {
                result = trim.endTime
            }
        }
        return min(result, duration)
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

    // MARK: - Timeline Effects

    var selectedEffectSegmentID: UUID?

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

    func addBlurEffect(at time: TimeInterval) {
        let dur = min(3.0, self.duration - time)
        guard dur > 0.5 else { return }
        let segment = RecordingEffectSegment(
            startTime: time,
            endTime: time + dur,
            payload: .blur(BlurEffectPayload())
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
            duration: duration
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

    func setBlurRect(id: UUID, rect: NormalizedRect) {
        guard let index = project.effectSegments.firstIndex(where: { $0.id == id }),
              case .blur(var payload) = project.effectSegments[index].payload else { return }
        payload.rect = rect.clamped(minSize: 0.04)
        updateProject { $0.effectSegments[index].payload = .blur(payload) }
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

    private(set) var isGeneratingCaptions: Bool = false
    /// Why the last import, export or recognition didn't work.
    private(set) var captionStatusMessage: String?
    @ObservationIgnored private var captionGenerationTask: Task<[CaptionCue], Error>?
    /// Replaced in tests, as speech recognition needs the user's permission.
    @ObservationIgnored var captionGenerator: @Sendable (URL, [AudioTrackMix]) async throws -> [CaptionCue] = {
        try await SpeechCaptionGenerator.generate(from: $0, audioTracks: $1)
    }

    var captionTimeline: CaptionTimeline { CaptionTimeline(cues: project.captions) }

    var hasVisibleCaptions: Bool { project.captionStyle.enabled && !captionTimeline.isEmpty }

    var canGenerateCaptions: Bool {
        hasAudio && !project.isAllAudioMuted && !isGeneratingCaptions && !isExporting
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
            let cues = SubtitleFileCodec.remapForExport(project.captions, speedMap: project.speedMap)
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

    /// Use CompositorExporter when visual effects need to be baked into the export.
    /// Speed changes alone only need re-encoding.
    var hasCompositingEffects: Bool {
        project.backgroundStyle.enabled || project.effectSegments.contains { $0.kind != .speed }
            || shouldRenderCursorOverlay
            || project.hasVisibleCameraOverlay
            || hasVisibleKeystrokeOverlay
            || hasVisibleCaptions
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

        if hasCompositingEffects {
            return try await exportWithCompositor(
                format: format,
                quality: quality,
                codec: codec,
                destination: destination,
                progress: progress,
                status: status
            )
        }
        if !project.trimRegions.isEmpty || project.hasSpeedChanges {
            switch format {
            case .mp4:
                return try await CutExporter.exportMP4(
                    source: project.sourceVideoURL,
                    trimRegions: project.trimRegions,
                    speedSegments: project.effectSegments.speedSegments,
                    quality: quality,
                    codec: codec,
                    audioMix: project.audioTracks,
                    normalizeAudio: project.normalizeAudio,
                    destination: destination,
                    progress: progress,
                    status: status
                )
            case .gif:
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
        }
        return try await VideoExporter.export(
            source: project.sourceVideoURL,
            options: ExportOptions(
                format: format,
                quality: quality,
                codec: codec,
                destination: destination,
                audioMix: project.audioTracks,
                normalizeAudio: project.normalizeAudio
            ),
            progress: progress,
            status: status
        )
    }

    private func exportWithCompositor(
        format: ExportFormat,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL,
        progress: @escaping @Sendable (Double) -> Void,
        status: @escaping @Sendable (ExportStatus) -> Void
    ) async throws -> URL {
        let cursorTimeline = (!project.zoomSegments.isEmpty || shouldRenderCursorOverlay)
            ? self.cursorTimeline
            : nil

        let blurEffects = project.effectSegments.filter { $0.kind == .blur }

        let cursorSprites = cursorSpriteBank

        switch format {
        case .mp4:
            return try await CompositorExporter.export(
                source: project.sourceVideoURL,
                project: project,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoomInterpolator,
                blurEffects: blurEffects,
                cursorSprites: cursorSprites,
                cursorOverlayProvider: cursorOverlayProvider,
                keystrokeTimeline: keystrokeTimeline,
                keystrokeOverlay: project.keystrokeOverlay,
                captionTimeline: captionTimeline,
                captionStyle: project.captionStyle,
                applyTrimRegions: true,
                destination: destination,
                quality: quality,
                codec: codec,
                audioMix: project.audioTracks,
                normalizeAudio: project.normalizeAudio,
                progress: progress,
                status: status
            )
        case .gif:
            return try await CompositorExporter.exportGIF(
                source: project.sourceVideoURL,
                project: project,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoomInterpolator,
                blurEffects: blurEffects,
                cursorSprites: cursorSprites,
                cursorOverlayProvider: cursorOverlayProvider,
                keystrokeTimeline: keystrokeTimeline,
                keystrokeOverlay: project.keystrokeOverlay,
                captionTimeline: captionTimeline,
                captionStyle: project.captionStyle,
                applyTrimRegions: true,
                destination: destination,
                quality: quality,
                progress: progress,
                status: status
            )
        }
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
        ) { [weak self] cmTime in
            guard let self else { return }
            Task { @MainActor in
                guard self.isPlaying else { return }
                let time = cmTime.seconds
                let adjusted = self.skipTrimRegions(from: time)
                // Only seek if we're meaningfully inside a trim region (>0.05s difference).
                // Small differences are floating-point noise at boundaries.
                if adjusted - time > 0.05 {
                    self.seek(to: adjusted)
                    return
                }
                self.currentTime = time
                self.correctCameraDrift(at: time)
                if time >= self.effectiveEndTime - 0.03 {
                    self.pause()
                    self.currentTime = self.effectiveEndTime
                } else {
                    self.applyPlaybackSpeed(at: time)
                }
            }
        }
    }

    private func setupEndObserver() {
        NotificationCenter.default.addObserver(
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
