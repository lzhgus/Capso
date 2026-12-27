import EffectsKit
import Foundation
import Testing
@testable import EditorKit

struct AgentRecordingProjectTests {
    private func reported(_ marks: [CursorEvent]) throws -> CursorTelemetryData {
        let telemetry = CursorTelemetry(recordingRect: CGRect(x: 0, y: 0, width: 900, height: 692), reportsOnly: true)
        telemetry.start()
        telemetry.alignOrigin(toHostTime: 0)
        for mark in marks {
            let time = telemetry.report(x: mark.x, y: mark.y, type: mark.type, at: mark.timestamp)
            #expect(time == mark.timestamp)
        }
        telemetry.stop()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try telemetry.save(to: url)
        return try CursorTelemetry.load(from: url)
    }

    @Test func reportedMovesArriveBeforeClicksWithoutChangingAutomaticZoom() throws {
        let marks = [
            CursorEvent(timestamp: 1.949, x: 0.1, y: 82.0 / 692, type: .leftClick),
            CursorEvent(timestamp: 6.248, x: 0.5, y: 0.5, type: .leftClick),
            CursorEvent(timestamp: 10.697, x: 804.0 / 900, y: 602.0 / 692, type: .leftClick),
            CursorEvent(timestamp: 15.083, x: 896.0 / 900, y: 230.0 / 692, type: .leftClick)
        ]
        let data = try reported(marks)
        let original = marks.flatMap { [CursorEvent(timestamp: $0.timestamp, x: $0.x, y: $0.y, type: .move), $0] }
        let before = AutoZoomDetector.detect(events: original, duration: 19)
        let after = AutoZoomDetector.detect(events: data.events, duration: 19)
        #expect(after.count == 4)
        #expect(after.count == before.count)
        for (old, new) in zip(before, after) {
            #expect(old.startTime == new.startTime && old.endTime == new.endTime)
            #expect(old.zoomLevel == new.zoomLevel && old.focusMode == new.focusMode)
        }

        let timeline = CursorSmoother(telemetry: data, config: .smooth).buildSmoothedTimeline(fps: 60, duration: 19)
        let overlay = CursorOverlayProvider(events: data.events, hidesIdleCursor: true)
        #expect(timeline.position(at: 0).x == marks[0].x)
        for mark in marks {
            let p = timeline.position(at: mark.timestamp)
            #expect(hypot((p.x - mark.x) * 1350, (p.y - mark.y) * 1038) <= 2)
            #expect(overlay.ripple(at: mark.timestamp) != nil)
        }
        let start = try #require(data.events[2].reportedMoveStart)
        #expect(overlay.opacity(at: start - 0.5) == 0)
        #expect(overlay.opacity(at: start) == 1)
        let midway = timeline.position(at: start + 0.08)
        #expect(midway.x > marks[0].x && midway.x < marks[1].x)
        let path = CursorFollowPath(timeline: timeline, from: 0, to: 19)
        let focus = path.position(at: marks[1].timestamp)
        #expect(hypot(focus.x - 0.5, focus.y - 0.5) < 0.01)
    }

    @Test func denseReportsKeepBothTargetsEvenBetweenSamples() throws {
        let marks = [
            CursorEvent(timestamp: 0, x: 0, y: 1, type: .leftClick),
            CursorEvent(timestamp: 0.103, x: 1, y: 0, type: .rightClick),
            CursorEvent(timestamp: 0.203, x: 0, y: 0, type: .keyDown),
            CursorEvent(timestamp: 0.303, x: 1, y: 1, type: .leftClick)
        ]
        let data = try reported(marks)
        #expect(data.events.compactMap(\.reportedMoveStart).min() == 0)
        let overlay = CursorOverlayProvider(events: data.events, hidesIdleCursor: true)
        for config in [CursorSmoothingConfig.smooth, .init(enabled: false)] {
            let timeline = CursorSmoother(telemetry: data, config: config).buildSmoothedTimeline(fps: 60, duration: 1)
            for mark in marks {
                for time in [mark.timestamp, mark.timestamp + 1.0 / 30] {
                    let p = timeline.position(at: time)
                    #expect(hypot((p.x - mark.x) * 7680, (p.y - mark.y) * 4320) <= 2)
                    #expect((overlay.ripple(at: time) != nil) == (mark.type != .keyDown))
                }
            }
        }
    }

    @Test func reportedSpringSettlesBeforeTheLastSampleIsPinned() {
        let config = CursorSmoothingConfig.smooth
        var spring = SpringSimulator(stiffness: config.stiffness, damping: config.damping, mass: config.mass)
        let position = spring.step(toward: 1, deltaTime: CursorEvent.reportedMoveDuration - 1.0 / 60).position
        #expect(abs(1 - position) * hypot(7680.0, 4320.0) <= 2)
    }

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
