import EditorKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class RecordingEditorPresentationTests: XCTestCase {
    private func makeEditor(source: URL, duration: TimeInterval, recording: Bool) -> EditorCoordinator {
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(
            sourceVideoURL: source, videoDuration: duration, videoSize: size,
            recordingAreaSize: size, ownsSourceFile: recording
        )
        return EditorCoordinator(project: project, outputFormat: .mp4)
    }

    func testPlaybackRowFitsEveryFormatAtMinimumIntermediateAndDefaultWidths() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        for duration in [5.0, 4427.4] {
            let editor = makeEditor(source: source, duration: duration, recording: true)
            defer { editor.closeEditor() }
            editor.seek(to: duration - 0.4)
            for format in EditorOutputFormat.allCases {
                editor.outputFormat = format
                let row = NSHostingController(rootView: EditorPlaybackControls(coordinator: editor))
                for width in [880, 960, 1080] {
                    // The inspector, divider and horizontal insets take 343 pt.
                    let available = CGFloat(width - 343)
                    let size = row.sizeThatFits(in: CGSize(width: available, height: 100))
                    XCTAssertLessThanOrEqual(size.width, available + 0.5, "\(format) at \(width)")
                    XCTAssertLessThanOrEqual(size.height, 30, "\(format) at \(width)")
                }
            }
        }
    }

    func testSourceTimeAndMarkerIdentitySurviveEditing() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 4427.4, recording: true)
        defer { editor.closeEditor() }
        XCTAssertEqual(editor.formatTime(editor.playbackDuration), "1:13:47.4")
        editor.addCut(at: 10)
        XCTAssertLessThan(editor.effectiveOutputDuration, editor.playbackDuration)
        editor.addMarker(at: 6)
        editor.addMarker(at: 4, label: "Motion")
        editor.addMarker(at: 2)
        let markers = editor.project.markers
        XCTAssertEqual(markers.map(\.time), [2, 4, 6])
        XCTAssertEqual(markers.map(\.label), [String(localized: "Marker \(3)"), "Motion", String(localized: "Marker \(1)")])
        for marker in markers {
            editor.seek(to: marker.time)
            XCTAssertEqual(editor.currentTime, marker.time)
        }
    }

    func testSavingCannotReplaceTheTemporaryRecording() async throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 5, recording: true)
        defer { editor.closeEditor() }
        let original = try Data(contentsOf: source)
        do {
            _ = try await editor.exportVideo(format: .mp4, quality: .maximum, destination: source.resolvingSymlinksInPath())
            XCTFail("Closing the editor would remove the only export")
        } catch CocoaError.fileWriteFileExists {
            XCTAssertTrue(editor.needsRecordingSave)
            XCTAssertFalse(editor.isExporting)
            XCTAssertNil(editor.lastExportBanner)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    func testImportedVideoKeepsOriginalLabelsTimeAndCloseBehavior() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 3900, recording: false)
        defer { editor.closeEditor() }
        XCTAssertEqual(editor.recordingText("Frame"), "Frame")
        XCTAssertEqual(editor.formatTime(3900), "65:00.0")
        editor.addMarker(at: 4)
        XCTAssertEqual(editor.project.markers.first?.label, "")
        editor.addCut(at: 3)
        XCTAssertEqual(editor.playbackDuration, editor.effectiveOutputDuration)
        XCTAssertFalse(editor.needsRecordingSave)
        let window = RecordingEditorWindow(coordinator: editor)
        defer { window.close() }
        XCTAssertTrue(window.windowShouldClose(window))
    }
}
