import EffectsKit
import Foundation

public extension CapsoProjectManifest {
    /// Both the editor and the background export open this exact snapshot.
    static func agentRecording(video: URL, cursor: URL?, duration: Double, pixels: CGSize,
                               area: CGSize) throws -> CapsoProjectManifest {
        let events = try cursor.map { try CursorTelemetry.load(from: $0).events } ?? []
        let project = RecordingProject(
            sourceVideoURL: video, cursorTelemetryURL: cursor, showsCursor: true,
            videoDuration: duration, videoSize: pixels,
            recordingAreaSize: area == .zero ? pixels : area,
            zoomSegments: AutoZoomDetector.detect(events: events, duration: duration)
        )
        return CapsoProjectManifest(outputFormat: "mp4", exportQualityRawValue: "maximum",
                                    videoCodecRawValue: "h264", project: project)
    }
}
