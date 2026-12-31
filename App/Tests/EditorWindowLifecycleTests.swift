import AVFoundation
import EditorKit
import HistoryKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class EditorWindowLifecycleTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var owner: RecordingCoordinator!

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        owner = RecordingCoordinator(settings: AppSettings(defaults: defaults))
    }

    override func tearDown() async throws {
        for (window, _) in editors { window.close() }
        owner = nil
        UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
        try? FileManager.default.removeItem(at: root)
    }

    private var editors: [(RecordingEditorWindow, EditorCoordinator)] {
        NSApp.windows.compactMap { window in
            guard let window = window as? RecordingEditorWindow, window.isVisible,
                  let host = window.contentView?.subviews.compactMap({ $0 as? NSHostingView<RecordingEditorView> }).first,
                  let url = host.rootView.coordinator.persistenceTarget?.url,
                  url.pathComponents.contains(root.lastPathComponent) else { return nil }
            return (window, host.rootView.coordinator)
        }.sorted { $0.0.isKeyWindow && !$1.0.isKeyWindow }
    }

    private func bundle(_ name: String, video: URL? = nil) throws -> URL {
        let url = root.appendingPathComponent(name + ".capso")
        let media = video ?? root.appendingPathComponent("fixture.mov")
        if video == nil { try Data("fixture".utf8).write(to: media) }
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(
            sourceVideoURL: media, videoDuration: 15, videoSize: size, recordingAreaSize: size,
            audioTracks: [.init(id: 0, label: "Audio")]
        )
        let editor = EditorCoordinator(project: project, outputFormat: .mp4)
        defer { editor.closeEditor() }
        try editor.saveProjectBundle(to: url)
        return url
    }

    private func recording(_ name: String) throws -> HistoryRecordingSource {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("rec.mov")
        try Data("fixture".utf8).write(to: video)
        let source = history(video)
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(sourceVideoURL: video, videoDuration: 15, videoSize: size, recordingAreaSize: size)
        try CapsoProjectBundle.saveManifest(.init(outputFormat: "mp4", project: project), to: source.projectManifestURL)
        return source
    }

    private func history(_ video: URL) -> HistoryRecordingSource {
        let entry = HistoryEntry(captureMode: .recording, imageWidth: 160, imageHeight: 120,
                                 thumbnailFileName: "thumbnail.jpg", fullImageFileName: video.lastPathComponent, fileSize: 0)
        return HistoryRecordingSource(entry: entry, videoURL: video)
    }

    func testReopeningHistoryAfterAnotherEditorPreservesBothEdits() throws {
        let a = try recording("A")
        owner.openEditor(for: a)
        let (first, original) = try XCTUnwrap(editors.first)
        owner.openEditor(for: try recording("B"))
        owner.openEditor(for: a)
        let (front, reopened) = try XCTUnwrap(editors.first)

        // A stale second copy would save its own cut over the first editor's.
        original.addCut(at: 2)
        XCTAssertTrue(original.flushPendingProjectSave())
        reopened.addCut(at: 8)
        XCTAssertTrue(reopened.flushPendingProjectSave())
        let saved = try CapsoProjectBundle.loadManifest(from: a.projectManifestURL,
                                                        rebindingVideoURL: a.videoURL, cursorTelemetryURL: nil)
        XCTAssertEqual(saved.project.trimRegions.map(\.startTime), [2, 8])
        XCTAssertTrue(front === first)
        XCTAssertEqual(editors.count, 2)
    }

    func testBundleAndHistoryShareOneEditorThroughSymlinksInEitherOrder() throws {
        let a = try bundle("A")
        let alias = root.appendingPathComponent("Link.capso")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: a)
        let source = history(try CapsoProjectBundle.loadBundle(at: a).project.sourceVideoURL)
        owner.openProjectBundle(at: alias)
        let (first, _) = try XCTUnwrap(editors.first)
        owner.openEditor(for: source)
        XCTAssertTrue(editors.first?.0 === first)
        XCTAssertEqual(editors.count, 1)
        first.close()

        owner.openEditor(for: source)
        let (second, _) = try XCTUnwrap(editors.first)
        XCTAssertFalse(second === first)
        owner.openProjectBundle(at: alias)
        XCTAssertTrue(editors.first?.0 === second)
        XCTAssertEqual(editors.count, 1)
        let editor = try XCTUnwrap(editors.first?.1)
        editor.addCut(at: 5)
        XCTAssertTrue(editor.flushPendingProjectSave())
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: a).project.trimRegions.count, 1)
    }

    func testHistoryFlushCommitsOnlyTheMatchingBackgroundEditor() throws {
        let a = try bundle("A")
        let source = history(try CapsoProjectBundle.loadBundle(at: a).project.sourceVideoURL)
        owner.openProjectBundle(at: a)
        let (_, background) = try XCTUnwrap(editors.first)
        owner.openEditor(for: try recording("B"))
        let (_, foreground) = try XCTUnwrap(editors.first)
        background.beginEditTransaction()
        background.setHeadTrim(to: 2)
        foreground.beginEditTransaction()
        foreground.setHeadTrim(to: 3)

        XCTAssertTrue(owner.flushHistoryEdits(at: source.projectManifestURL))
        XCTAssertFalse(background.history.hasOpenTransaction)
        XCTAssertTrue(foreground.history.hasOpenTransaction)
        let saved = try CapsoProjectBundle.loadBundle(at: a)
        XCTAssertEqual(saved.project.trimRegions.first?.endTime, 2)
    }

    func testHistoryFlushReportsBackgroundSaveFailure() throws {
        let source = try recording("A")
        owner.openEditor(for: source)
        let (_, background) = try XCTUnwrap(editors.first)
        owner.openProjectBundle(at: try bundle("B"))
        background.addCut(at: 2)
        try FileManager.default.removeItem(at: source.projectManifestURL)
        try FileManager.default.createDirectory(at: source.projectManifestURL, withIntermediateDirectories: false)
        XCTAssertFalse(owner.flushHistoryEdits(at: source.projectManifestURL))
    }
}
