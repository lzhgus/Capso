import AppKit
import EditorKit
import EffectsKit
import XCTest
@testable import Capso

@MainActor
final class EditorVideoAnnotationTests: XCTestCase {
    func testPlacementDragsAndUndo() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = CursorTelemetryData(recordingAreaWidth: 1000, recordingAreaHeight: 500, events: [
            .init(timestamp: 0.1, x: 0.3, y: 0.8, type: .leftClick),
            .init(timestamp: 1, x: 0.2, y: 0.4, type: .move),
            .init(timestamp: 1.4, x: 0.6, y: 0.3, type: .rightClick)
        ])
        try JSONEncoder().encode(data).write(to: url)
        let size = CGSize(width: 1000, height: 500)
        let project = RecordingProject(sourceVideoURL: URL(fileURLWithPath: "/fixture.mov"), cursorTelemetryURL: url,
            videoDuration: 10, videoSize: size, recordingAreaSize: size)
        let editor = EditorCoordinator(project: project, outputFormat: .mp4)
        defer { editor.closeEditor() }
        editor.addAnnotation(at: 1)
        let box = try XCTUnwrap(editor.selectedAnnotation)
        XCTAssertEqual(box.startTime, 1)
        XCTAssertEqual(box.endTime, 4)
        XCTAssertEqual(box.shape.handles[0].x, 0.51, accuracy: 0.001)
        XCTAssertEqual(box.shape.handles[0].y, 0.25, accuracy: 0.001)
        let zoom = FrameTransform(scale: 2, translateX: 0.6, translateY: 0.3)
        for handle: Int? in [nil, 0, 1, 2, 3] {
            editor.beginEditTransaction()
            for dx in [5, 20] {
                editor.updateAnnotation(box.id) {
                    $0.shape = box.shape.dragged(handle: handle, by: .init(width: dx, height: 15), size: size, zoom: zoom)
                }
            }
            editor.endEditTransaction()
            let changed = try XCTUnwrap(editor.selectedAnnotation)
            let index = handle ?? 0
            let before = box.shape.handles[index]
            let after = changed.shape.handles[index]
            XCTAssertEqual((after.x - before.x) * 2 * size.width, 20, accuracy: 0.001)
            XCTAssertEqual((after.y - before.y) * 2 * size.height, 15, accuracy: 0.001)
            editor.undo()
            XCTAssertEqual(editor.selectedAnnotation, box)
        }
        editor.updateAnnotation(box.id) { $0.color = .orange }
        editor.undo()
        XCTAssertEqual(editor.selectedAnnotation, box)
        editor.redo()
        XCTAssertEqual(editor.selectedAnnotation?.color, .orange)
        editor.addAnnotation(at: 9, arrow: true)
        let arrow = try XCTUnwrap(editor.selectedAnnotation)
        XCTAssertEqual(arrow.endTime, 10)
        XCTAssertEqual(arrow.shape.handles.last, CGPoint(x: 0.5, y: 0.5))
        for i in [0, 1] {
            let moved = arrow.shape.dragged(handle: i, by: .init(width: 80, height: 40), size: size, zoom: zoom)
            XCTAssertEqual(moved.handles[1-i], arrow.shape.handles[1-i])
            XCTAssertNotEqual(moved.handles[i], arrow.shape.handles[i])
        }
        editor.addCut(at: 1)
        XCTAssertNil(editor.selectedAnnotation)
    }
}
