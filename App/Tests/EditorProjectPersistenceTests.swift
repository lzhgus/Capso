import EditorKit
import HistoryKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class EditorProjectPersistenceTests: XCTestCase {
    private var dir: URL!
    private var video: URL!
    private var manifestURL: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-project-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        video = dir.appendingPathComponent("rec.mov")
        manifestURL = dir.appendingPathComponent("entry/project.json")
        try Data("video".utf8).write(to: video)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeCoordinator(
        target: EditorCoordinator.ProjectPersistenceTarget? = nil
    ) -> EditorCoordinator {
        EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                videoDuration: 60,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                audioTracks: [
                    AudioTrackMix(id: 0, label: "System Audio"),
                    AudioTrackMix(id: 1, label: "Microphone"),
                ],
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            outputFormat: .mp4,
            persistenceTarget: target
        )
    }

    func testExportCompletionClosesOnlyItsOwnEditor() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = RecordingCoordinator(settings: AppSettings(defaults: defaults))
        func open(_ name: String) throws -> (RecordingEditorWindow, EditorCoordinator) {
            let url = dir.appendingPathComponent(name)
            try makeCoordinator().saveProjectBundle(to: url)
            owner.openProjectBundle(at: url)
            let window = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RecordingEditorWindow }
                .first { $0.title == name && $0.isVisible })
            let host = try XCTUnwrap(window.contentView?.subviews.compactMap {
                $0 as? NSHostingView<RecordingEditorView>
            }.first)
            return (window, host.rootView.coordinator)
        }

        let (first, exporting) = try open("First.capso")
        defer { first.close() }
        let (second, editing) = try open("Second.capso")
        defer { second.close() }
        editing.addCut(at: 5)
        // Both export destinations call closeEditor() on success.
        exporting.closeEditor()
        XCTAssertFalse(first.isVisible)
        XCTAssertTrue(second.isVisible)
        let secondURL = dir.appendingPathComponent("Second.capso")
        XCTAssertTrue(owner.flushHistoryEdits(at: secondURL))
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: secondURL).project.trimRegions.count, 1)
        editing.closeEditor()
        XCTAssertFalse(second.isVisible)
    }

    private func makeHistoryCoordinator() -> EditorCoordinator {
        makeCoordinator(target: .historyManifest(manifestURL))
    }

    private func loadHistoryManifest() throws -> CapsoProjectManifest {
        try CapsoProjectBundle.loadManifest(
            from: manifestURL, rebindingVideoURL: video, cursorTelemetryURL: nil
        )
    }

    private func edit(_ coordinator: EditorCoordinator) {
        coordinator.addCut(at: 5)
        coordinator.addBlurEffect(at: 10)
        coordinator.mutateProject { $0.backgroundStyle.enabled = true }
        coordinator.setAudioTrackVolume(id: 0, volume: 0.3)
        coordinator.setAudioTrackMuted(id: 1, isMuted: true)
        coordinator.exportQuality = .web
        coordinator.videoCodec = .hevc
    }

    // MARK: - History

    func testFlushSavesEveryEditToHistory() throws {
        let coordinator = makeHistoryCoordinator()
        edit(coordinator)
        XCTAssertTrue(coordinator.flushPendingProjectSave())

        let loaded = try loadHistoryManifest()
        XCTAssertEqual(loaded.project, coordinator.project)
        XCTAssertEqual(loaded.exportQualityRawValue, "web")
        XCTAssertEqual(loaded.videoCodecRawValue, "hevc")
        XCTAssertEqual(loaded.outputFormat, "mp4")
    }

    func testOpeningWithoutEditingWritesNothing() {
        let coordinator = makeHistoryCoordinator()
        coordinator.flushPendingProjectSave()
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL.path))
    }

    func testEditsAndUndoAreSavedAutomatically() async throws {
        let coordinator = makeHistoryCoordinator()
        coordinator.addCut(at: 5)
        try await waitUntil { (try? self.loadHistoryManifest().project.trimRegions.count) == 1 }
        coordinator.undo()
        try await waitUntil { (try? self.loadHistoryManifest().project.trimRegions.count) == 0 }
        coordinator.exportQuality = .social
        try await waitUntil { (try? self.loadHistoryManifest().exportQualityRawValue) == "social" }
    }

    func testClosingTheWindowSavesTheLastEdit() throws {
        let coordinator = makeHistoryCoordinator()
        let window = RecordingEditorWindow(coordinator: coordinator)
        coordinator.addCut(at: 5)
        window.close()
        XCTAssertEqual(try loadHistoryManifest().project, coordinator.project)
    }

    func testUnreadableHistoryProjectIsSetAside() throws {
        let entry = HistoryEntry(
            captureMode: .recording, imageWidth: 0, imageHeight: 0,
            thumbnailFileName: "thumbnail.jpg", fullImageFileName: "rec.mov", fileSize: 0
        )
        let source = HistoryRecordingSource(entry: entry, videoURL: video)
        XCTAssertFalse(source.hasSavedProject)
        try Data("newer".utf8).write(to: source.projectManifestURL)
        XCTAssertTrue(source.hasSavedProject)

        XCTAssertTrue(source.setAsideSavedProject())
        XCTAssertFalse(source.hasSavedProject)
        XCTAssertEqual(
            try Data(contentsOf: dir.appendingPathComponent("project-unreadable.json")), Data("newer".utf8)
        )
    }

    func testMotionBlurIsSavedToHistoryAndBundles() throws {
        let coordinator = makeHistoryCoordinator()
        coordinator.mutateProject { $0.motionBlur = .medium }
        XCTAssertTrue(coordinator.flushPendingProjectSave())
        XCTAssertEqual(try loadHistoryManifest().project.motionBlur, .medium)

        let bundle = dir.appendingPathComponent("Blur.capso")
        try coordinator.saveProjectBundle(to: bundle)
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: bundle).project.motionBlur, .medium)

        coordinator.mutateProject { $0.motionBlur = .high }
        XCTAssertTrue(coordinator.saveCurrentProjectInPlace())
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: bundle).project.motionBlur, .high)
    }

    func testAspectRatioAndGradientAreSavedToHistoryAndBundles() throws {
        let coordinator = makeHistoryCoordinator()
        coordinator.mutateProject {
            $0.backgroundStyle.enabled = true
            $0.backgroundStyle.colorType = .gradient
            $0.backgroundStyle.aspectRatio = .portrait4x5
            $0.backgroundStyle.gradientFrom = BackgroundGradientPreset.forest.from
            $0.backgroundStyle.gradientTo = BackgroundGradientPreset.forest.to
            $0.backgroundStyle.gradientAngle = BackgroundGradientPreset.forest.angle
        }
        XCTAssertTrue(coordinator.flushPendingProjectSave())
        XCTAssertEqual(try loadHistoryManifest().project.backgroundStyle, coordinator.project.backgroundStyle)

        let bundle = dir.appendingPathComponent("Ratio.capso")
        try coordinator.saveProjectBundle(to: bundle)
        let loaded = try CapsoProjectBundle.loadBundle(at: bundle).project.backgroundStyle
        XCTAssertEqual(loaded.aspectRatio, .portrait4x5)
        XCTAssertTrue(BackgroundGradientPreset.forest.matches(loaded))
    }

    // MARK: - Project bundles

    func testCursorSizeIsSavedToHistoryAndBundles() throws {
        let coordinator = makeHistoryCoordinator()
        coordinator.mutateProject { $0.cursorScale = 1.8 }
        XCTAssertTrue(coordinator.flushPendingProjectSave())
        XCTAssertEqual(try loadHistoryManifest().project.cursorScale, 1.8)

        let bundle = dir.appendingPathComponent("Cursor.capso")
        try coordinator.saveProjectBundle(to: bundle)
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: bundle).project.cursorScale, 1.8)
    }

    func testSavingABundleRedirectsLaterEditsToIt() throws {
        let coordinator = makeHistoryCoordinator()
        let window = RecordingEditorWindow(coordinator: coordinator)
        XCTAssertFalse(coordinator.saveCurrentProjectInPlace())
        edit(coordinator)

        let bundle = dir.appendingPathComponent("Demo.capso")
        try coordinator.saveProjectBundle(to: bundle)
        XCTAssertEqual(coordinator.persistenceTarget, .projectBundle(bundle))
        XCTAssertEqual(coordinator.projectBundleURL, bundle)
        XCTAssertEqual(window.title, "Demo.capso")
        XCTAssertNotNil(coordinator.projectSaveStatusText)

        // Would fail if saving again had to copy the original video.
        try FileManager.default.removeItem(at: video)
        coordinator.addCut(at: 20)
        XCTAssertTrue(coordinator.saveCurrentProjectInPlace())

        let loaded = try CapsoProjectBundle.loadBundle(at: bundle)
        XCTAssertEqual(loaded.project.trimRegions, coordinator.project.trimRegions)
        XCTAssertEqual(loaded.project.trimRegions.count, 2)
        XCTAssertEqual(loaded.project.effectSegments, coordinator.project.effectSegments)
        XCTAssertEqual(loaded.mediaFileName, "media.mov")
        XCTAssertEqual(try loadHistoryManifest().project.trimRegions.count, 1)
    }

    func testReopenedBundleSavesInPlaceAndAsACopy() throws {
        let first = dir.appendingPathComponent("First.capso")
        try makeCoordinator().saveProjectBundle(to: first)
        let manifest = try CapsoProjectBundle.loadBundle(at: first)

        let coordinator = EditorCoordinator(
            project: manifest.project, outputFormat: .mp4, persistenceTarget: .projectBundle(first)
        )
        coordinator.addCut(at: 5)
        XCTAssertTrue(coordinator.flushPendingProjectSave())

        let second = dir.appendingPathComponent("Second.capso")
        try coordinator.saveProjectBundle(to: second)
        coordinator.addCut(at: 20)
        XCTAssertTrue(coordinator.flushPendingProjectSave())

        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: first).project.trimRegions.count, 1)
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: second).project.trimRegions.count, 2)
    }

    func testDeletedBundleIsNotRecreatedButCanBeSavedAgain() throws {
        let coordinator = makeCoordinator()
        let bundle = dir.appendingPathComponent("Demo.capso")
        try coordinator.saveProjectBundle(to: bundle)
        try FileManager.default.removeItem(at: bundle)

        coordinator.addCut(at: 5)
        XCTAssertFalse(coordinator.saveCurrentProjectInPlace())
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.path))

        try coordinator.saveProjectBundle(to: bundle)
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: bundle).project.trimRegions.count, 1)
    }

    func testEditorReturnsToTheFrontAfterTheSavePanel() throws {
        let coordinator = makeCoordinator()
        let editor = RecordingEditorWindow(coordinator: coordinator)
        let other = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        other.isReleasedWhenClosed = false
        defer {
            editor.close()
            other.close()
        }
        let bundle = dir.appendingPathComponent("Demo.capso")

        for choice in [nil, bundle] {
            editor.makeKeyAndOrderFront(nil)
            coordinator.presentSaveProjectPanel(using: SavePanelPresentation(
                schedule: { $0() },
                chooseURL: { _ in
                    other.makeKeyAndOrderFront(nil)
                    XCTAssertEqual(self.frontmost(of: [editor, other]), other)
                    return choice
                }
            ))
            XCTAssertEqual(frontmost(of: [editor, other]), editor)
        }
        XCTAssertEqual(coordinator.projectBundleURL, bundle)
    }

    // MARK: - Undo

    func testOpenTransactionCanBeUndone() {
        let coordinator = makeCoordinator()
        let original = coordinator.project
        XCTAssertFalse(coordinator.canUndo)

        coordinator.beginEditTransaction(for: .colorPanel)
        XCTAssertTrue(coordinator.canUndo)
        coordinator.setBackgroundColorFromPanel(.white)
        coordinator.undo()
        XCTAssertEqual(coordinator.project, original)
        XCTAssertFalse(coordinator.canUndo)
    }

    /// `orderedIndex` ignores panels, and the editor is one.
    private func frontmost(of windows: [NSWindow]) -> NSWindow? {
        NSWindow.windowNumbers(options: [])?.lazy
            .compactMap { number in windows.first { $0.windowNumber == number.intValue } }
            .first
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out")
    }
}
