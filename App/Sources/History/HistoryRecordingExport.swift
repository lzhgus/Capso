import AppKit
import CryptoKit
import EditorKit
import EffectsKit
import ExportKit
import HistoryKit
import Observation
import SharedKit
import ShareKit

extension Notification.Name {
    static let historyRecordingProjectChanged = Notification.Name("HistoryRecordingProjectChanged")
}

extension HistoryEntry {
    var isRecording: Bool { captureMode == .recording || captureMode == .gif }
}

extension HistoryRecordingSource {
    enum EditState {
        case untouched, edited, unreadable
    }

    /// Inspect both names together. A directory read failure never authorizes a raw export.
    static func editState(at manifest: URL) -> EditState {
        guard let files = try? FileManager.default.contentsOfDirectory(
            atPath: manifest.deletingLastPathComponent().path
        ) else { return .unreadable }
        if files.contains(where: { $0.lowercased() == manifest.lastPathComponent }) { return .edited }
        return files.contains(where: { $0.lowercased() == unreadableFileName }) ? .unreadable : .untouched
    }

    static let unreadableFileName = "project-unreadable.json"
}

enum RecordingDeliveryError: LocalizedError {
    enum Action {
        case upload, copy, save

        var stopped: String {
            switch self {
            case .upload: String(localized: "Nothing was uploaded.")
            case .copy: String(localized: "Nothing was copied.")
            case .save: String(localized: "Nothing was saved.")
            }
        }
    }

    case analyzingBlur
    case unreadable(Action), cannotSave(Action), missing, exportFailed(String)
    case cannotSaveLink, copyFailed, formatChanged, originalStopped(String)

    static var recovery: String {
        String(localized: "Edits can’t be read. Open the recording in the editor and edit it again.")
    }

    var errorDescription: String? {
        switch self {
        case .analyzingBlur: String(localized: "Blur analysis is still in progress. Try again later.")
        case .unreadable(let action): "\(action.stopped) \(Self.recovery)"
        case .cannotSave(let action):
            "\(String(localized: "Couldn’t save your latest edits.")) \(action.stopped)"
        case .originalStopped(let detail):
            "\(detail) \(String(localized: "The original recording’s upload was also stopped."))"
        case .cannotSaveLink: String(localized: "The link couldn’t be saved in history. Capso will try to remove the uploaded file.")
        case .copyFailed: String(localized: "Nothing was copied.")
        case .formatChanged: String(localized: "The export format changed. Try saving again.")
        case .missing: String(localized: "The recording file is missing.")
        case .exportFailed(let reason): String(localized: "Couldn’t export the edited recording. \(reason)")
        }
    }
}

/// A single disk snapshot. The version and the decoded edits must describe identical bytes.
struct HistoryRecordingExport: Sendable {
    let source: URL
    let project: RecordingProject?
    let format: ExportFormat
    let quality: ExportQuality
    let codec: VideoCodec
    let version: String

    var contentType: String { format == .gif ? "image/gif" : "video/mp4" }
    var fileFormat: FileFormat { format == .gif ? .gif : .mp4 }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    init(source: HistoryRecordingSource, settings: AppSettings, action: RecordingDeliveryError.Action) throws {
        self.source = source.videoURL
        switch HistoryRecordingSource.editState(at: source.projectManifestURL) {
        case .unreadable:
            throw RecordingDeliveryError.unreadable(action)
        case .untouched:
            version = "raw"
            format = source.mode == .gif ? .gif : .mp4
            quality = settings.exportQuality
            codec = settings.videoExportCodec
            project = nil
        case .edited:
            do {
                let bytes = try Data(contentsOf: source.projectManifestURL)
                let manifest = try CapsoProjectBundle.loadManifest(
                    from: bytes, rebindingVideoURL: source.videoURL,
                    cursorTelemetryURL: source.cursorTelemetryURL, cameraVideoURL: source.cameraVideoURL
                )
                version = Self.digest(bytes)
                project = manifest.project
                format = manifest.outputFormat == "gif" ? .gif : .mp4
                quality = manifest.exportQualityRawValue.flatMap(ExportQuality.init) ?? settings.exportQuality
                codec = manifest.videoCodecRawValue.flatMap(VideoCodec.init) ?? settings.videoExportCodec
            } catch {
                throw RecordingDeliveryError.unreadable(action)
            }
        }
    }

    /// Keep the saved project and its version even when only its metadata changed.
    /// Decide at render time so opening a save panel never has to load telemetry.
    var projectExporter: RecordingProjectExporter? {
        guard let project else { return nil }
        let exporter = RecordingProjectExporter(project: project)
        if !project.trimRegions.isEmpty || !project.effectSegments.isEmpty ||
            project.hasCustomAudioMix || project.normalizeAudio ||
            RecordingProjectExporter.needsCompositor(
                project, cursor: false, keystrokes: false,
                captions: project.captionStyle.enabled && !project.captionVisibility.timeline.isEmpty
            ) {
            return exporter
        }
        guard project.showsCursor || project.keystrokeOverlay.enabled,
              let url = project.cursorTelemetryURL,
              let data = try? CursorTelemetry.load(from: url) else { return nil }
        let cursor = project.showsCursor && !data.events.isEmpty
        let keys = project.keystrokeOverlay.enabled && KeystrokeTimeline(events: data.keystrokes ?? [])
            .hasVisibleEvents(shortcutsOnly: project.keystrokeOverlay.shortcutsOnly)
        guard cursor || keys else { return nil }
        return RecordingProjectExporter(project: project, loadedTelemetry: data)
    }

    func render(to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        if let exporter = projectExporter {
            _ = try await exporter.export(
                format: format, quality: quality, codec: codec, destination: destination,
                progress: progress, status: { progress($0.fractionCompleted) }
            )
        } else {
            _ = try await VideoExporter.export(
                source: source,
                options: ExportOptions(format: format, quality: quality, codec: codec, destination: destination),
                progress: progress
            )
        }
    }
}

/// Owned by history, so scrolling a card off screen doesn't cancel or restart work.
@MainActor
@Observable
final class HistoryRecordingExports {
    enum Phase: Equatable {
        case exporting(Double), uploading
    }

    struct Notice {
        let text: String
        let warning: Bool
        let id = UUID()
    }

    @ObservationIgnored var renderFile: (
        HistoryRecordingExport, URL, @escaping @Sendable (Double) -> Void
    ) async throws -> Void = { snapshot, url, progress in
        try await snapshot.render(to: url, progress: progress)
    }
    var isAnalyzingBlur: (URL) -> Bool = { _ in false }
    var flushEdits: (URL) -> Bool = { _ in true }
    private(set) var phases: [UUID: Phase] = [:]
    var notices: [UUID: Notice] = [:]
    private var revision = 0
    private var failedSaves: Set<URL> = []
    @ObservationIgnored private var versions: [URL: (date: Date, size: Int, digest: String)] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Error>] = [:]
    @ObservationIgnored private var active: UUID?
    @ObservationIgnored private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    @ObservationIgnored private var destinations: [UUID: URL] = [:]

    init() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(projectChanged), name: .historyRecordingProjectChanged, object: nil
        )
    }

    @objc private func projectChanged(_ notification: Notification) {
        guard let url = notification.object as? URL else { return }
        failedSaves.remove(url.standardizedFileURL)
        invalidate(url)
    }

    func flush(_ url: URL) -> Bool {
        guard flushEdits(url) else {
            failedSaves.insert(url.standardizedFileURL)
            return false
        }
        failedSaves.remove(url.standardizedFileURL)
        return true
    }

    func invalidate(_ url: URL) {
        versions[url.standardizedFileURL] = nil
        revision &+= 1
    }

    func state(at url: URL) -> HistoryRecordingSource.EditState {
        _ = revision
        return HistoryRecordingSource.editState(at: url)
    }

    func version(at url: URL) -> String {
        // A failed final flush leaves the disk hash unchanged even though the editor has moved on.
        if failedSaves.contains(url.standardizedFileURL) { return "unreadable" }
        switch state(at: url) {
        case .untouched: return "raw"
        case .unreadable: return "unreadable"
        case .edited:
            let key = url.standardizedFileURL
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let date = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? Int else { return "unreadable" }
            if let cached = versions[key], cached.date == date, cached.size == size { return cached.digest }
            guard let bytes = try? Data(contentsOf: url) else { return "unreadable" }
            let digest = HistoryRecordingExport.digest(bytes)
            versions[key] = (date, size, digest)
            return digest
        }
    }

    func notify(_ id: UUID, _ text: String, warning: Bool = true) {
        let notice = Notice(text: text, warning: warning)
        notices[id] = notice
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(warning ? 7 : 3))
            if self?.notices[id]?.id == notice.id { self?.notices[id] = nil }
        }
    }

    func cancel(_ id: UUID) {
        guard case .exporting = phases[id] else { return }
        tasks[id]?.cancel()
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    func cancelAll() {
        for id in tasks.keys { cancel(id) }
    }

    func finish(_ id: UUID) {
        phases[id] = nil
        tasks[id] = nil
        destinations[id] = nil
    }

    func startUpload(_ id: UUID) throws {
        try checkCancellation(id)
        phases[id] = .uploading
    }

    func checkCancellation(_ id: UUID) throws {
        try Task.checkCancellation()
        if tasks[id]?.isCancelled == true { throw CancellationError() }
    }

    private func acquire(_ id: UUID) async throws {
        if active == nil {
            active = id
        } else {
            try await withCheckedThrowingContinuation { waiting.append((id, $0)) }
        }
    }

    private func advance() {
        guard !waiting.isEmpty else { active = nil; return }
        let next = waiting.removeFirst()
        active = next.id
        next.continuation.resume()
    }

    /// Serialize just the expensive renders. Upload and clipboard delivery don't hold the queue.
    func render(_ snapshot: HistoryRecordingExport, id: UUID,
                in directory: URL = FileManager.default.temporaryDirectory) async throws -> URL {
        guard phases[id] == nil else { throw CancellationError() }
        phases[id] = .exporting(0)
        notices[id] = nil
        let destination = directory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(snapshot.format.rawValue)
        destinations[id] = destination
        let progress: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let self, self.destinations[id] == destination,
                      case .exporting(let old) = self.phases[id], value.isFinite else { return }
                self.phases[id] = .exporting(min(1, max(old, value)))
            }
        }
        let task = Task {
            try Task.checkCancellation()
            try await acquire(id)
            defer { advance() }
            try Task.checkCancellation()
            try await renderFile(snapshot, destination, progress)
            try Task.checkCancellation()
        }
        tasks[id] = task
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
                Task { @MainActor in
                    if self.destinations[id] == destination { self.cancel(id) }
                }
            }
            try checkCancellation(id)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: destination)
            if task.isCancelled || error is CancellationError { throw CancellationError() }
            if snapshot.project != nil { throw RecordingDeliveryError.exportFailed(error.localizedDescription) }
            throw error
        }
    }
}

extension HistoryCoordinator {
    func recordingState(_ entry: HistoryEntry) -> HistoryRecordingSource.EditState {
        guard entry.isRecording, let url = storedManifestURL(for: entry.id) else { return .untouched }
        return recordingExports.state(at: url)
    }

    func hasOlderLink(_ entry: HistoryEntry) -> Bool {
        guard entry.isRecording, entry.cloudURL != nil,
              let url = storedManifestURL(for: entry.id) else { return false }
        return recordingExports.version(at: url) != (entry.cloudVersion ?? "raw")
    }

    func blurAnalysisInProgress(for id: UUID) -> Bool {
        guard let manifest = storedManifestURL(for: id) else { return false }
        return recordingExports.isAnalyzingBlur(manifest)
    }

    // Analysis may start while a render or an automatic copy is in flight.
    // Check before reading the project and again before delivery.
    func checkBlurAnalysis(_ id: UUID) throws {
        if blurAnalysisInProgress(for: id) { throw RecordingDeliveryError.analyzingBlur }
    }

    func recordingSnapshot(
        _ entry: HistoryEntry, action: RecordingDeliveryError.Action
    ) throws -> HistoryRecordingExport {
        guard recordingExports.phases[entry.id] == nil ||
                (action == .upload && replaceableRecordingTransfer(entry) != nil) else { throw CancellationError() }
        guard entry.isRecording, let manifest = storedManifestURL(for: entry.id),
              let video = fullImageURL(for: entry) else { throw RecordingDeliveryError.missing }
        try checkBlurAnalysis(entry.id)
        guard recordingExports.flush(manifest) else { throw RecordingDeliveryError.cannotSave(action) }
        return try HistoryRecordingExport(
            source: HistoryRecordingSource(entry: entry, videoURL: video), settings: settings, action: action
        )
    }

    func uploadHistoryRecording(
        _ entry: HistoryEntry, snapshot: HistoryRecordingExport, using sharing: ShareCoordinator, deletePrevious: Bool,
        progress: @escaping @MainActor (UploadProgress) -> Void
    ) async throws -> URL {
        defer { recordingExports.finish(entry.id) }
        let staging = try UploadStaging()
        defer { withExtendedLifetime(staging) {} }
        let file = try await recordingExports.render(snapshot, id: entry.id, in: staging.directory)
        try checkBlurAnalysis(entry.id)
        try recordingExports.startUpload(entry.id)
        var warnings: [String] = []
        let link = try await sharing.upload(file: file, contentType: snapshot.contentType, progress: progress) { url in
            if let manifest = self.storedManifestURL(for: entry.id) {
                let saved = self.recordingExports.flush(manifest)
                self.recordingExports.invalidate(manifest)
                if !saved || self.recordingExports.version(at: manifest) != snapshot.version {
                    warnings.append(String(localized: "The link includes only edits made before the upload started."))
                }
            }
            guard self.setCloudURL(id: entry.id, url: url.absoluteString, version: snapshot.version,
                                  allowPendingInsert: false) else {
                throw RecordingDeliveryError.cannotSaveLink
            }
        }
        if snapshot.format == .mp4, let cloud = sharing.destination as? CloudDestination,
           UploadActivity.current?.publishedAfterCancel != true {
            let file = UploadActivity.current?.cloudFile
            recordingPublished(entry.id, link: link, uploaded: snapshot.project, access: cloud.access,
                               owner: file?.owner, file: file?.id)
        } else {
            transcriptPages[entry.id]?.detach()
        }
        if deletePrevious && UploadActivity.current?.publishedAfterCancel != true, let warning = await deletePreviousFile(entry, replacingWith: link, using: sharing) {
            warnings.append(warning)
        }
        if !warnings.isEmpty { recordingExports.notify(entry.id, warnings.joined(separator: " ")) }
        return link
    }

    func copyRecording(
        _ entry: HistoryEntry, pasteboard: NSPasteboard = .general,
        directory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-clipboard-exports", isDirectory: true)
    ) async throws {
        let snapshot = try recordingSnapshot(entry, action: .copy)
        guard snapshot.project != nil else {
            pasteboard.clearContents()
            pasteboard.writeObjects([snapshot.source as NSURL])
            return
        }
        defer { recordingExports.finish(entry.id) }
        let file = try await recordingExports.render(snapshot, id: entry.id)
        defer { try? FileManager.default.removeItem(at: file) }
        try recordingExports.checkCancellation(entry.id)
        try checkBlurAnalysis(entry.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let clipboardFile = directory.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.moveItem(at: file, to: clipboardFile)
        guard RecordingClipboard.copy(fileURL: clipboardFile, cleaningDirectory: directory, pasteboard: pasteboard) else {
            throw RecordingDeliveryError.copyFailed
        }
        recordingExports.notify(entry.id, String(localized: "Copied"), warning: false)
    }

    func saveRecording(_ entry: HistoryEntry, to destination: URL, requiresProject: Bool = false) async throws {
        let snapshot = try recordingSnapshot(entry, action: .save)
        if requiresProject && snapshot.project == nil { throw RecordingDeliveryError.unreadable(.save) }
        guard destination.pathExtension.lowercased() == snapshot.format.rawValue else {
            throw RecordingDeliveryError.formatChanged
        }
        defer { recordingExports.finish(entry.id) }
        let file: URL
        if snapshot.project == nil && snapshot.source.pathExtension.lowercased() == snapshot.format.rawValue {
            file = snapshot.source
        } else {
            file = try await recordingExports.render(snapshot, id: entry.id)
        }
        defer {
            if file != snapshot.source { try? FileManager.default.removeItem(at: file) }
        }
        // Stage beside the destination so cancellation also preserves an existing file.
        let fm = FileManager.default
        let staged = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staged) }
        try await Task.detached(priority: .utility) {
            try FileManager.default.copyItem(at: file, to: staged)
        }.value
        try recordingExports.checkCancellation(entry.id)
        try checkBlurAnalysis(entry.id)
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staged)
        } else {
            try fm.moveItem(at: staged, to: destination)
        }
    }
}
