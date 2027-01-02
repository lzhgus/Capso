import Foundation

/// Remembers the recording in progress so it can be recovered if the app quits
/// before the recording is finalized.
public struct InterruptedRecording: Sendable, Equatable {
    /// What the editor needs besides the video. Missing for recordings made by older versions.
    struct Details: Codable, Sendable, Equatable {
        var format: RecordingFormat?
        var deliverOriginal: Bool?
        var entryID: UUID?
        var agentSource: AgentRecordingSource?
        var videoPath: String
        var cursorTelemetryPath: String?
        var cameraVideoPath: String?
        var showsCursor: Bool
        var recordingAreaWidth: Double
        var recordingAreaHeight: Double
    }

    public let format: RecordingFormat?
    let deliverOriginal: Bool
    public let entryID: UUID?
    public let agentSource: AgentRecordingSource?
    public let videoURL: URL
    public let cursorTelemetryURL: URL?
    /// The separately recorded camera video, if there is one.
    public let cameraVideoURL: URL?
    public let showsCursor: Bool?
    public let recordingAreaSize: CGSize?

    static let key = "inProgressRecordingPath"
    static let detailsKey = "inProgressRecordingDetails"
    private static let pendingKey = "pendingAgentRecordingSaves"

    /// Keep finalized recordings recoverable even if another recording starts before relaunch.
    static func awaitHistoryInsert(defaults: UserDefaults = .standard) {
        guard let path = defaults.string(forKey: key) else { return }
        let data = defaults.data(forKey: detailsKey)
        let details = data.flatMap { try? JSONDecoder().decode(Details.self, from: $0) }
        // Older releases may have recorded only the path.
        let encoded: Data
        if let data, details?.videoPath == path {
            encoded = data
        } else {
            let fallback = Details(videoPath: path, showsCursor: true, recordingAreaWidth: 0, recordingAreaHeight: 0)
            guard let data = try? JSONEncoder().encode(fallback) else { return }
            encoded = data
        }
        var pending = defaults.dictionary(forKey: pendingKey) ?? [:]
        if pending[path] == nil { pending[path] = encoded }
        defaults.set(pending, forKey: pendingKey)
        clear(defaults: defaults)
    }

    /// Bind the retry marker before the database insert, including on a recovery attempt.
    public static func associate(_ url: URL, with entryID: UUID, defaults: UserDefaults = .standard) {
        update(url, defaults: defaults) { $0.entryID = entryID }
    }

    private static func update(_ url: URL, defaults: UserDefaults, change: (inout Details) -> Void) {
        guard var pending = defaults.dictionary(forKey: pendingKey), let data = pending[url.path] as? Data,
              var details = try? JSONDecoder().decode(Details.self, from: data) else { return }
        change(&details)
        guard let updated = try? JSONEncoder().encode(details) else { return }
        pending[url.path] = updated
        defaults.set(pending, forKey: pendingKey)
    }

    static func requireOriginal(_ url: URL, defaults: UserDefaults) {
        update(url, defaults: defaults) { $0.deliverOriginal = true }
    }

    public static func forget(_ url: URL, defaults: UserDefaults = .standard) {
        guard var pending = defaults.dictionary(forKey: pendingKey) else { return }
        pending[url.path] = nil
        if pending.isEmpty { defaults.removeObject(forKey: pendingKey) }
        else { defaults.set(pending, forKey: pendingKey) }
    }

    static func mark(
        _ url: URL,
        cursorTelemetryURL: URL? = nil,
        cameraVideoURL: URL? = nil,
        showsCursor: Bool = true,
        recordingAreaSize: CGSize = .zero,
        agentSource: AgentRecordingSource? = nil,
        format: RecordingFormat? = nil,
        defaults: UserDefaults = .standard
    ) {
        let details = Details(
            format: format, agentSource: agentSource,
            videoPath: url.path,
            cursorTelemetryPath: cursorTelemetryURL?.path,
            cameraVideoPath: cameraVideoURL?.path,
            showsCursor: showsCursor,
            recordingAreaWidth: recordingAreaSize.width,
            recordingAreaHeight: recordingAreaSize.height
        )
        defaults.set(try? JSONEncoder().encode(details), forKey: detailsKey)
        defaults.set(url.path, forKey: key)
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: detailsKey)
    }

    /// Returns the recording left behind by an unfinished session, if its video
    /// still exists, and forgets it so recovery runs at most once.
    public static func take(defaults: UserDefaults = .standard) -> InterruptedRecording? {
        guard let path = defaults.string(forKey: key) else { return nil }
        let data = defaults.data(forKey: detailsKey)
        clear(defaults: defaults)
        return recover(path, data: data)
    }

    /// Promote before probing files. A second quit must not consume a failed recovery.
    public static func prepareRecovery(defaults: UserDefaults = .standard) -> [InterruptedRecording] {
        awaitHistoryInsert(defaults: defaults)
        for path in (defaults.dictionary(forKey: pendingKey) ?? [:]).keys {
            // An unreadable file or a permissions error is not proof of deletion.
            if access(path, F_OK) != 0 && errno == ENOENT {
                forget(URL(fileURLWithPath: path), defaults: defaults)
            }
        }
        return pendingRecordings(defaults: defaults)
    }

    public static func isPending(_ url: URL, defaults: UserDefaults = .standard) -> Bool {
        defaults.dictionary(forKey: pendingKey)?[url.path] != nil
    }

    public static func updateFiles(_ save: RecordingSave, defaults: UserDefaults = .standard) {
        update(save.video, defaults: defaults) {
            $0.cursorTelemetryPath = save.cursor?.path
            $0.cameraVideoPath = save.camera?.path
        }
    }

    /// At launch, give an interrupted agent session the same retry semantics as a failed insert.
    public static func prepareAgentRecovery(defaults: UserDefaults = .standard) -> [InterruptedRecording] {
        if let data = defaults.data(forKey: detailsKey),
           let details = try? JSONDecoder().decode(Details.self, from: data),
           details.agentSource != nil, details.videoPath == defaults.string(forKey: key) {
            awaitHistoryInsert(defaults: defaults)
        }
        return pendingAgentRecordings(defaults: defaults)
    }

    static func pendingAgentRecordings(defaults: UserDefaults) -> [InterruptedRecording] {
        pendingRecordings(defaults: defaults).filter { $0.agentSource != nil }
    }

    static func pendingRecordings(defaults: UserDefaults) -> [InterruptedRecording] {
        (defaults.dictionary(forKey: pendingKey) ?? [:]).compactMap { path, data in
            recover(path, data: data as? Data)
        }.sorted { $0.videoURL.path < $1.videoURL.path }
    }

    private static func recover(_ path: String, data: Data?) -> InterruptedRecording? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let details = data.flatMap { try? JSONDecoder().decode(Details.self, from: $0) }
            .flatMap { $0.videoPath == path ? $0 : nil }
        return InterruptedRecording(
            format: details?.format, deliverOriginal: details?.deliverOriginal == true, entryID: details?.entryID,
            agentSource: details?.agentSource,
            videoURL: URL(fileURLWithPath: path),
            cursorTelemetryURL: details?.cursorTelemetryPath.flatMap(existingFile),
            cameraVideoURL: details?.cameraVideoPath.flatMap(existingFile),
            showsCursor: details?.showsCursor,
            recordingAreaSize: details.map { CGSize(width: $0.recordingAreaWidth, height: $0.recordingAreaHeight) }
        )
    }

    private static func existingFile(atPath path: String) -> URL? {
        FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }
}
