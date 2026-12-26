import EffectsKit
import Foundation
import Testing
@testable import EditorKit

struct AgentRecordingProjectTests {
    @Test func persistedSnapshotContainsDetectedZoomAndCursor() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("source.mov")
        let cursor = root.appendingPathComponent("cursor.json")
        let manifest = root.appendingPathComponent("project.json")
        let events = [CursorEvent(timestamp: 1, x: 0.7, y: 0.3, type: .leftClick)]
        let data = CursorTelemetryData(recordingAreaWidth: 640, recordingAreaHeight: 360, events: events)
        try JSONEncoder().encode(data).write(to: cursor)
        let snapshot = try CapsoProjectManifest.agentRecording(
            video: video, cursor: cursor, duration: 5, pixels: CGSize(width: 1280, height: 720),
            area: CGSize(width: 640, height: 360)
        )
        try CapsoProjectBundle.saveManifest(snapshot, to: manifest)
        let restored = try CapsoProjectBundle.loadManifest(from: manifest, rebindingVideoURL: video, cursorTelemetryURL: cursor)
        #expect(restored.videoCodecRawValue == "h264")
        #expect(restored.outputFormat == "mp4")
        #expect(restored.project.showsCursor)
        #expect(restored.project.cursorTelemetryURL == cursor)
        #expect(restored.project.recordingAreaSize.width == 640)
        #expect(restored.project.videoSize.width == 1280)
        #expect(!restored.project.zoomSegments.isEmpty)
        #expect(restored.project.zoomSegments == snapshot.project.zoomSegments)
    }

    @Test func noClicksDoesNotInventEffects() throws {
        let project = try CapsoProjectManifest.agentRecording(
            video: URL(fileURLWithPath: "/unused.mov"), cursor: nil, duration: 5,
            pixels: CGSize(width: 800, height: 600), area: .zero
        ).project
        #expect(project.zoomSegments.isEmpty)
        #expect(project.videoSize == project.recordingAreaSize)
    }
}
