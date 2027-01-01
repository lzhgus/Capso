import EditorKit
import EffectsKit
import XCTest
@testable import Capso

@MainActor
final class RecordingEditorCursorTests: XCTestCase {
    func testWindowIsCenteredOnAnyScreen() {
        let size = NSSize(width: 960, height: 640)
        XCTAssertEqual(
            RecordingEditorWindow.centeredOrigin(for: size, in: NSRect(x: 0, y: 0, width: 1440, height: 900)),
            NSPoint(x: 240, y: 130)
        )
        // A second screen to the left of and below the main one.
        XCTAssertEqual(
            RecordingEditorWindow.centeredOrigin(for: size, in: NSRect(x: -1920, y: -200, width: 1920, height: 1040)),
            NSPoint(x: -1440, y: 0)
        )
    }

    private func makeCoordinator(events: [CursorEvent], showsCursor: Bool = true) throws -> EditorCoordinator {
        let telemetry = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: telemetry) }
        try JSONEncoder().encode(CursorTelemetryData(recordingAreaWidth: 1920, recordingAreaHeight: 1080, events: events))
            .write(to: telemetry)
        return EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: URL(fileURLWithPath: "/nonexistent.mov"), cursorTelemetryURL: telemetry,
                showsCursor: showsCursor, videoDuration: 2, videoSize: CGSize(width: 3840, height: 2160),
                recordingAreaSize: CGSize(width: 1920, height: 1080)
            ),
            outputFormat: .mp4
        )
    }

    func testBakedCursorStillDrivesAutoZoomWithoutDrawingAnotherArrow() throws {
        let coordinator = try makeCoordinator(events: [
            CursorEvent(timestamp: 0, x: 0.1, y: 0.2, type: .move),
            CursorEvent(timestamp: 1, x: 0.8, y: 0.6, type: .leftClick)
        ], showsCursor: false)
        XCTAssertTrue(coordinator.canAutoZoom)
        coordinator.addZoomSegment(at: 0)
        let original = try XCTUnwrap(coordinator.selectedZoomSegment)
        XCTAssertGreaterThan(coordinator.autoZoom(), 0)
        XCTAssertEqual(coordinator.project.zoomSegments.first { $0.source == .manual }, original)
        XCTAssertEqual(coordinator.project.zoomSegments.first { $0.source == .auto }?.zoomLevel, 2.25)
        coordinator.undo()
        XCTAssertEqual(coordinator.project.zoomSegments, [original])
        XCTAssertNotNil(coordinator.cursorTimeline)
        XCTAssertFalse(coordinator.shouldRenderCursorOverlay)
        XCTAssertNil(coordinator.cursorSpriteBank)
        XCTAssertNil(coordinator.cursorOverlayProvider)
        XCTAssertNil(coordinator.cursorCIImage)
    }

    func testTelemetryWithoutEventsDrawsNoCursor() throws {
        let coordinator = try makeCoordinator(events: [])
        XCTAssertTrue(coordinator.project.showsCursor)
        XCTAssertNil(coordinator.cursorTimeline)
        XCTAssertNil(coordinator.cursorOverlayProvider)
        XCTAssertNil(coordinator.cursorSpriteBank)
        XCTAssertNil(coordinator.cursorCIImage)
        XCTAssertFalse(coordinator.shouldRenderCursorOverlay)
        XCTAssertFalse(coordinator.hasCompositingEffects)

        coordinator.mutateProject { $0.cursorSmoothing.enabled.toggle() }
        coordinator.mutateProject { $0.hidesIdleCursor.toggle() }
        XCTAssertNil(coordinator.cursorTimeline)
        XCTAssertNil(coordinator.cursorOverlayProvider)
    }

    func testTelemetryWithEventsDrawsTheCursor() throws {
        let coordinator = try makeCoordinator(events: [CursorEvent(timestamp: 0, x: 0.5, y: 0.5, type: .move)])
        XCTAssertNotNil(coordinator.cursorTimeline)
        XCTAssertNotNil(coordinator.cursorOverlayProvider)
        XCTAssertTrue(coordinator.hasCompositingEffects)
    }

    func testSpritesFollowTheCursorSize() throws {
        let coordinator = try makeCoordinator(events: [CursorEvent(timestamp: 0, x: 0.5, y: 0.5, type: .move)])
        XCTAssertEqual(coordinator.cursorSpriteBank?.targetHeight, 48)
        coordinator.mutateProject { $0.cursorScale = 2 }
        XCTAssertEqual(coordinator.cursorSpriteBank?.targetHeight, 96)
        XCTAssertEqual(coordinator.cursorCIImage?.extent.height, 96)
        coordinator.undo()
        XCTAssertEqual(coordinator.cursorSpriteBank?.targetHeight, 48)
        coordinator.mutateProject { $0.showsCursor = false }
        XCTAssertNil(coordinator.cursorSpriteBank)
    }
}
