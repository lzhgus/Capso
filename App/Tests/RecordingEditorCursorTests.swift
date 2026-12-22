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

    private func makeCoordinator(events: [CursorEvent]) throws -> EditorCoordinator {
        let telemetry = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: telemetry) }
        try JSONEncoder().encode(CursorTelemetryData(recordingAreaWidth: 1920, recordingAreaHeight: 1080, events: events))
            .write(to: telemetry)
        return EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: URL(fileURLWithPath: "/nonexistent.mov"), cursorTelemetryURL: telemetry,
                videoDuration: 2, videoSize: CGSize(width: 3840, height: 2160),
                recordingAreaSize: CGSize(width: 1920, height: 1080)
            ),
            outputFormat: .mp4
        )
    }

    func testTelemetryWithoutEventsDrawsNoCursor() async throws {
        let coordinator = try makeCoordinator(events: [])
        await coordinator.waitForTelemetryReady()
        XCTAssertTrue(coordinator.project.showsCursor)
        XCTAssertNil(coordinator.cursorTimeline)
        XCTAssertNil(coordinator.cursorOverlayProvider)
        XCTAssertNil(coordinator.cursorSpriteBank)
        XCTAssertNil(coordinator.cursorCIImage)
        XCTAssertFalse(coordinator.shouldRenderCursorOverlay)
        XCTAssertFalse(coordinator.hasCompositingEffects)

        coordinator.mutateProject { $0.cursorSmoothing.enabled.toggle() }
        coordinator.mutateProject { $0.hidesIdleCursor.toggle() }
        await coordinator.waitForTelemetryReady()
        XCTAssertNil(coordinator.cursorTimeline)
        XCTAssertNil(coordinator.cursorOverlayProvider)
    }

    func testTelemetryWithEventsDrawsTheCursor() async throws {
        let coordinator = try makeCoordinator(events: [CursorEvent(timestamp: 0, x: 0.5, y: 0.5, type: .move)])
        await coordinator.waitForTelemetryReady()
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
