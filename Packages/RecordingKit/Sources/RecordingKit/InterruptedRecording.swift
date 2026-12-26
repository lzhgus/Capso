import Foundation

/// Remembers the recording in progress so it can be recovered if the app quits
/// before the recording is finalized.
public struct InterruptedRecording: Sendable, Equatable {
    /// What the editor needs besides the video. Missing for recordings made by older versions.
    struct Details: Codable, Sendable, Equatable {
        var agentSource: AgentRecordingSource?
        var videoPath: String
        var cursorTelemetryPath: String?
        var cameraVideoPath: String?
        var showsCursor: Bool
        var recordingAreaWidth: Double
        var recordingAreaHeight: Double
    }

    public let agentSource: AgentRecordingSource?
    public let videoURL: URL
    public let cursorTelemetryURL: URL?
    /// The separately recorded camera video, if there is one.
    public let cameraVideoURL: URL?
    public let showsCursor: Bool?
    public let recordingAreaSize: CGSize?

    static let key = "inProgressRecordingPath"
    static let detailsKey = "inProgressRecordingDetails"

    static func mark(
        _ url: URL,
        cursorTelemetryURL: URL? = nil,
        cameraVideoURL: URL? = nil,
        showsCursor: Bool = true,
        recordingAreaSize: CGSize = .zero,
        agentSource: AgentRecordingSource? = nil,
        defaults: UserDefaults = .standard
    ) {
        let details = Details(
            agentSource: agentSource,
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
        let details = defaults.data(forKey: detailsKey)
            .flatMap { try? JSONDecoder().decode(Details.self, from: $0) }
            .flatMap { $0.videoPath == path ? $0 : nil }
        clear(defaults: defaults)

        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return InterruptedRecording(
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
