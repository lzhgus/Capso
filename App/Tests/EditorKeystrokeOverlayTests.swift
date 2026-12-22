import EditorKit
import EffectsKit
import XCTest
@testable import Capso

@MainActor
final class EditorKeystrokeOverlayTests: XCTestCase {
    private var dir: URL!
    private var video: URL!
    private var telemetry: URL!
    private let shortcut = KeystrokeEvent(timestamp: 1, label: "⌘S", isCommand: true)
    private let typing = KeystrokeEvent(timestamp: 3, label: "a", isCommand: false)

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-keystroke-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        video = dir.appendingPathComponent("rec.mov")
        telemetry = dir.appendingPathComponent("rec.cursor.json")
        try Data("video".utf8).write(to: video)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeCoordinator(keystrokes: [KeystrokeEvent]?) throws -> EditorCoordinator {
        let data = CursorTelemetryData(
            recordingAreaWidth: 160, recordingAreaHeight: 120, events: [], keystrokes: keystrokes
        )
        try JSONEncoder().encode(data).write(to: telemetry)
        return EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                cursorTelemetryURL: telemetry,
                showsCursor: false,
                videoDuration: 10,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                backgroundStyle: BackgroundStyle(enabled: false),
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            outputFormat: .mp4
        )
    }

    func testKeystrokesAreLoadedFromTelemetry() throws {
        let coordinator = try makeCoordinator(keystrokes: [shortcut, typing])
        XCTAssertTrue(coordinator.hasKeystrokes)
        XCTAssertEqual(coordinator.keystrokeTimeline.events, [shortcut, typing])

        let without = try makeCoordinator(keystrokes: nil)
        XCTAssertFalse(without.hasKeystrokes)
        XCTAssertFalse(without.hasVisibleKeystrokeOverlay)
        XCTAssertFalse(without.hasCompositingEffects)
    }

    func testEveryEditIsItsOwnUndoStep() throws {
        let coordinator = try makeCoordinator(keystrokes: [shortcut])
        let edits: [(EditorCoordinator) -> Void] = [
            { $0.setKeystrokeShortcutsOnly(true) },
            { $0.setKeystrokePosition(.topCenter) },
            { $0.setKeystrokeSize(.large) },
            { $0.setKeystrokeAppearance(.accent) },
            { $0.setKeystrokeOverlayEnabled(false) },
        ]
        var states = [coordinator.project.keystrokeOverlay]
        for edit in edits {
            edit(coordinator)
            states.append(coordinator.project.keystrokeOverlay)
        }
        XCTAssertEqual(states.last, KeystrokeOverlayStyle(
            enabled: false, shortcutsOnly: true, position: .topCenter, size: .large, appearance: .accent
        ))

        for state in states.dropLast().reversed() {
            coordinator.undo()
            XCTAssertEqual(coordinator.project.keystrokeOverlay, state)
        }
        XCTAssertFalse(coordinator.canUndo)
        for state in states.dropFirst() {
            coordinator.redo()
            XCTAssertEqual(coordinator.project.keystrokeOverlay, state)
        }
        XCTAssertFalse(coordinator.canRedo)
    }

    func testOnlyVisibleKeystrokesNeedCompositing() throws {
        let typingOnly = try makeCoordinator(keystrokes: [typing])
        XCTAssertTrue(typingOnly.hasCompositingEffects)
        typingOnly.setKeystrokeShortcutsOnly(true)
        XCTAssertTrue(typingOnly.hasKeystrokes)
        XCTAssertFalse(typingOnly.hasVisibleKeystrokeOverlay)
        XCTAssertFalse(typingOnly.hasCompositingEffects)

        let both = try makeCoordinator(keystrokes: [shortcut, typing])
        both.setKeystrokeShortcutsOnly(true)
        XCTAssertTrue(both.hasCompositingEffects)
        both.setKeystrokeOverlayEnabled(false)
        XCTAssertFalse(both.hasCompositingEffects)
    }

    func testBundlesCarryTheStyleAndTheKeystrokes() throws {
        let coordinator = try makeCoordinator(keystrokes: [shortcut, typing])
        coordinator.setKeystrokePosition(.bottomRight)
        coordinator.setKeystrokeAppearance(.light)
        let bundle = dir.appendingPathComponent("Keys.capso")
        try coordinator.saveProjectBundle(to: bundle)
        // From here on, only the package's own copies may be needed.
        try FileManager.default.removeItem(at: telemetry)
        coordinator.setKeystrokeSize(.small)
        XCTAssertTrue(coordinator.saveCurrentProjectInPlace())

        let reopened = EditorCoordinator(
            project: try CapsoProjectBundle.loadBundle(at: bundle).project,
            outputFormat: .mp4, persistenceTarget: .projectBundle(bundle)
        )
        XCTAssertEqual(reopened.project.keystrokeOverlay, KeystrokeOverlayStyle(
            position: .bottomRight, size: .small, appearance: .light
        ))
        XCTAssertEqual(reopened.keystrokeTimeline.events, [shortcut, typing])
    }

    func testQuickPreviewNeverRecordsDuplicateKeystrokes() {
        let quickPreview = RecordingCoordinator.keystrokeCapturePolicy(
            openEditorAfterRecording: RecordingCoordinator.shouldRenderOverlaysInEditor(
                isCameraOnly: false,
                completion: .preview
            )
        )
        XCTAssertFalse(quickPreview.excludeHUDFromCapture)
        XCTAssertFalse(quickPreview.recordTelemetry)

        let directSave = RecordingCoordinator.keystrokeCapturePolicy(
            openEditorAfterRecording: RecordingCoordinator.shouldRenderOverlaysInEditor(
                isCameraOnly: false,
                completion: .save
            )
        )
        XCTAssertFalse(directSave.excludeHUDFromCapture)
        XCTAssertFalse(directSave.recordTelemetry)

        let cameraOnlyEditor = RecordingCoordinator.keystrokeCapturePolicy(
            openEditorAfterRecording: RecordingCoordinator.shouldRenderOverlaysInEditor(
                isCameraOnly: true,
                completion: .edit
            )
        )
        XCTAssertFalse(cameraOnlyEditor.excludeHUDFromCapture)
        XCTAssertFalse(cameraOnlyEditor.recordTelemetry)

        let editorFlow = RecordingCoordinator.keystrokeCapturePolicy(
            openEditorAfterRecording: RecordingCoordinator.shouldRenderOverlaysInEditor(
                isCameraOnly: false,
                completion: .edit
            )
        )
        XCTAssertTrue(editorFlow.excludeHUDFromCapture)
        XCTAssertTrue(editorFlow.recordTelemetry)

        let telemetry = CursorTelemetry(recordingRect: CGRect(x: 0, y: 0, width: 1280, height: 720))
        XCTAssertNil(telemetry.exportData().keystrokes)
    }
}
