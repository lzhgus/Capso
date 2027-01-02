import AppKit
import AVFoundation
import HistoryKit
@testable import RecordingKit
import SharedKit
@testable import ShareKit
import XCTest
@testable import Capso

@MainActor
final class UserRecordingRecoveryTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let defaults: UserDefaults
        let store: HistoryStore
        let owner: RecordingCoordinator
        var result: RecordingResult {
            RecordingResult(fileURL: video, duration: 0.5, format: .video, size: CGSize(width: 160, height: 120))
        }
        var video: URL { root.appendingPathComponent("capture.mov") }
        var cursor: URL { root.appendingPathComponent("events.json") }
        var camera: URL { root.appendingPathComponent("face.mov") }
        var exports: URL { root.appendingPathComponent("exports") }

        func pending(id: UUID? = nil) throws -> InterruptedRecording {
            InterruptedRecording.mark(video, cursorTelemetryURL: cursor, cameraVideoURL: camera,
                                      format: .gif, defaults: defaults)
            InterruptedRecording.awaitHistoryInsert(defaults: defaults)
            if let id { InterruptedRecording.associate(video, with: id, defaults: defaults) }
            return try XCTUnwrap(InterruptedRecording.prepareRecovery(defaults: defaults).first)
        }
    }

    private func makeFixture(history: Bool = true) async throws -> Fixture {
        let suite = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try HistoryStore(directory: root)
        let settings = AppSettings(defaults: defaults)
        settings.historyEnabled = history
        settings.recordingAutoCopy = false
        settings.openEditorAfterRecording = false
        let owner = RecordingCoordinator(settings: settings)
        owner.historyCoordinator = HistoryCoordinator(settings: settings, store: store, sidebarDefaults: defaults)
        let f = Fixture(root: root, defaults: defaults, store: store, owner: owner)
        settings.setExportLocation(f.exports)
        try FileManager.default.moveItem(at: await DualAudioFixture.make(), to: f.video)
        try FileManager.default.copyItem(at: f.video, to: f.camera)
        try Data("[]".utf8).write(to: f.cursor)
        return f
    }

    @MainActor
    private final class UploadProbe: ShareDestination {
        let request = XCTestExpectation(description: "Automatic recording upload")
        private(set) var entryIDs: [UUID?] = []

        nonisolated func publicURL(for key: String) -> URL? { nil }
        func validateConfig() async throws {}
        func delete(key: String) async throws {}

        func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
            entryIDs.append(UploadActivity.current?.history?.id)
            request.fulfill()
            throw CancellationError()
        }
    }

    private func deliverWithAutoUpload(_ f: Fixture, failInsert: Bool = false) async throws -> UploadProbe {
        let history = try XCTUnwrap(f.owner.historyCoordinator)
        history.settings.cloudShareAutoUploadEnabled = true
        let probe = UploadProbe()
        probe.request.isInverted = failInsert
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        history.shareCoordinator = ShareCoordinator(
            pasteboard: board, destination: probe, networkPolicy: NetworkPolicy(isOffline: false)
        )
        let item = try f.pending()
        // Fail both history copies while keeping the movie playable and uploadable.
        if failInsert { try FileManager.default.removeItem(at: f.cursor) }
        var notices = [String]()
        await f.owner.deliverRecording(f.result, save: item.save, defaults: f.defaults) { title, _ in
            notices.append(title)
        }
        XCTAssertEqual(notices, failInsert ? [String(localized: "Couldn't save recording")] : [])
        let editor = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RecordingEditorWindow }.first {
            $0.coordinator.project.sourceVideoURL == f.video
        })
        defer { editor.close() }
        if failInsert {
            XCTAssertNil(editor.coordinator.persistenceTarget)
            XCTAssertTrue(InterruptedRecording.isPending(f.video, defaults: f.defaults))
        }
        await fulfillment(of: [probe.request], timeout: failInsert ? 2 : 8)
        return probe
    }

    func testFailedHistoryInsertSkipsAutomaticUpload() async throws {
        let f = try await makeFixture()
        let probe = try await deliverWithAutoUpload(f, failInsert: true)
        XCTAssertTrue(try f.store.fetchAll().isEmpty)
        XCTAssertEqual(probe.entryIDs, [])
    }

    func testAutomaticUploadUsesSavedHistoryID() async throws {
        let f = try await makeFixture()
        let probe = try await deliverWithAutoUpload(f)
        let entry = try XCTUnwrap(f.store.fetchAll().first)
        XCTAssertEqual(probe.entryIDs, [entry.id])
    }

    func testAutomaticUploadStillRunsWithHistoryOff() async throws {
        let f = try await makeFixture(history: false)
        let probe = try await deliverWithAutoUpload(f)
        XCTAssertTrue(try f.store.fetchAll().isEmpty)
        XCTAssertEqual(probe.entryIDs.count, 1)
    }

    func testHistoryCopiesOriginalAndSidecarsAndSkipsCommittedID() async throws {
        let f = try await makeFixture()
        var notices = 0
        await f.owner.recoverUserRecording(try f.pending(), defaults: f.defaults) { _, _ in notices += 1 }
        let entry = try XCTUnwrap(f.store.fetchAll().first)
        XCTAssertEqual(entry.captureMode, .gif)
        let directory = f.store.entriesDirectory.appendingPathComponent(entry.id.uuidString)
        for (source, name) in [(f.video, "capture.mov"), (f.cursor, "cursor.json"), (f.camera, "camera.mov")] {
            XCTAssertEqual(try Data(contentsOf: source), try Data(contentsOf: directory.appendingPathComponent(name)))
        }
        XCTAssertTrue(InterruptedRecording.prepareRecovery(defaults: f.defaults).isEmpty)
        // Simulate a quit between the database commit and acknowledgment.
        await f.owner.recoverUserRecording(try f.pending(id: entry.id), defaults: f.defaults) { _, _ in notices += 1 }
        XCTAssertEqual(try f.store.fetchAll().count, 1)
        XCTAssertEqual(notices, 1)
        XCTAssertTrue(InterruptedRecording.prepareRecovery(defaults: f.defaults).isEmpty)
    }

    func testFailedSidecarCopyRetriesWithFreshID() async throws {
        let f = try await makeFixture()
        let item = try f.pending()
        try FileManager.default.removeItem(at: f.cursor)
        var failures = [String]()
        await f.owner.recoverUserRecording(item, defaults: f.defaults) { _, body in failures.append(body) }
        XCTAssertEqual(failures, [String(localized: "The recording is still here. Capso will try to save it to History again the next time you open the app.")])
        XCTAssertTrue(try f.store.fetchAll().isEmpty)
        let retry = try XCTUnwrap(InterruptedRecording.prepareRecovery(defaults: f.defaults).first)
        let oldID = try XCTUnwrap(retry.entryID)
        let partial = f.store.entriesDirectory.appendingPathComponent(oldID.uuidString)
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
        await f.owner.recoverUserRecording(retry, defaults: f.defaults) { _, _ in }
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        let entry = try XCTUnwrap(f.store.fetchAll().first)
        XCTAssertNotEqual(entry.id, oldID)
        XCTAssertTrue(InterruptedRecording.prepareRecovery(defaults: f.defaults).isEmpty)
    }

    func testRepairCommittedMovieAndMissingCameraPreservesTheHistoryID() async throws {
        let f = try await makeFixture()
        await f.owner.recoverUserRecording(try f.pending(), defaults: f.defaults) { _, _ in }
        let entry = try XCTUnwrap(f.store.fetchAll().first)
        let dir = f.store.entriesDirectory.appendingPathComponent(entry.id.uuidString)
        let movie = dir.appendingPathComponent(f.video.lastPathComponent)
        let camera = dir.appendingPathComponent("camera.mov")
        try FileManager.default.removeItem(at: movie)
        try FileManager.default.removeItem(at: camera)
        await f.owner.recoverUserRecording(try f.pending(id: entry.id), defaults: f.defaults) { _, _ in }
        XCTAssertEqual(try f.store.fetchAll().map(\.id), [entry.id])
        XCTAssertEqual(try Data(contentsOf: movie), try Data(contentsOf: f.video))
        XCTAssertEqual(try Data(contentsOf: camera), try Data(contentsOf: f.camera))
        XCTAssertFalse(InterruptedRecording.isPending(f.video, defaults: f.defaults))
    }

    func testOfflineExportFolderRecoversOriginalAfterReconnection() async throws {
        let f = try await makeFixture(history: false)
        let data = try Data(contentsOf: f.video)
        try Data().write(to: f.exports)
        await f.owner.recoverUserRecording(try f.pending(), defaults: f.defaults) { _, _ in XCTFail() }
        let retry = try XCTUnwrap(InterruptedRecording.prepareRecovery(defaults: f.defaults).first)
        try FileManager.default.removeItem(at: f.exports)
        var messages = [String]()
        await f.owner.recoverUserRecording(retry, defaults: f.defaults) { _, body in messages.append(body) }
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(try Data(contentsOf: f.exports.appendingPathComponent("capture.mov")), data)
        XCTAssertFalse(InterruptedRecording.isPending(f.video, defaults: f.defaults))
    }

    func testInvalidCameraStaysOutsideHistory() async throws {
        let f = try await makeFixture()
        try Data([42]).write(to: f.camera)
        await f.owner.recoverUserRecording(try f.pending(), defaults: f.defaults) { _, _ in }
        let entry = try XCTUnwrap(f.store.fetchAll().first)
        let directory = f.store.entriesDirectory.appendingPathComponent(entry.id.uuidString)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("camera.mov").path))
        XCTAssertEqual(try Data(contentsOf: f.camera), Data([42]))
        XCTAssertTrue(InterruptedRecording.prepareRecovery(defaults: f.defaults).isEmpty)
    }

    func testHistoryOffExportsMP4AndSeparateCamera() async throws {
        let f = try await makeFixture(history: false)
        await f.owner.recoverUserRecording(try f.pending(), defaults: f.defaults) { _, _ in }
        let files = try FileManager.default.contentsOfDirectory(at: f.exports, includingPropertiesForKeys: nil)
        let movie = try XCTUnwrap(files.first { $0.pathExtension == "mp4" })
        let playable = try await AVURLAsset(url: movie).load(.isPlayable)
        XCTAssertTrue(playable)
        let camera = movie.deletingPathExtension().appendingPathExtension("camera.mov")
        XCTAssertEqual(try Data(contentsOf: camera), try Data(contentsOf: f.camera))
        XCTAssertTrue(try f.store.fetchAll().isEmpty)
        XCTAssertTrue(InterruptedRecording.prepareRecovery(defaults: f.defaults).isEmpty)
    }

    func testUnreadableOriginalMovesOnlyAfterFolderBecomesAvailable() async throws {
        let f = try await makeFixture()
        let original = Data(repeating: 7, count: 8192)
        try original.write(to: f.video)
        try Data().write(to: f.exports)
        await f.owner.recoverUserRecording(try f.pending(), defaults: f.defaults) { _, _ in XCTFail() }
        XCTAssertEqual(try Data(contentsOf: f.video), original)
        try FileManager.default.removeItem(at: f.exports)
        let retry = try XCTUnwrap(InterruptedRecording.prepareRecovery(defaults: f.defaults).first)
        var message = ""
        await f.owner.recoverUserRecording(retry, defaults: f.defaults) { _, body in message = body }
        let moved = f.exports.appendingPathComponent(f.video.lastPathComponent)
        XCTAssertTrue(message.contains(moved.lastPathComponent))
        XCTAssertEqual(try Data(contentsOf: moved), original)
        XCTAssertTrue(InterruptedRecording.prepareRecovery(defaults: f.defaults).isEmpty)
    }

    func testQuitReservesRecordingSlotUntilCancelled() async throws {
        let f = try await makeFixture()
        XCTAssertFalse(f.owner.blocksAgentCapture)
        let countdown = CountdownWindow(selectionRect: .zero, screen: try XCTUnwrap(NSScreen.main))
        f.owner.countdownWindow = countdown
        countdown.runCountdown { XCTFail("Cancelled countdown started recording") }
        f.owner.prepareForQuit()
        await f.owner.finishForQuit()
        XCTAssertNil(f.owner.countdownWindow)
        XCTAssertFalse(countdown.isVisible)
        XCTAssertTrue(f.owner.blocksAgentCapture)
        f.owner.cancelQuit()
        XCTAssertFalse(f.owner.blocksAgentCapture)
    }

    func testQuitWaitsForOneHistoryInsertOrKeepsTheOriginalWhenHistoryIsOff() async throws {
        for enabled in [true, false] {
            let f = try await makeFixture(history: enabled)
            let item = try f.pending()
            f.owner.prepareForQuit()
            await f.owner.deliverRecording(f.result, save: item.save, defaults: f.defaults)
            await f.owner.finishForQuit()
            await f.owner.finishForQuit()
            XCTAssertFalse(f.owner.finishingRecording)
            XCTAssertEqual(try f.store.fetchAll().count, enabled ? 1 : 0)
            XCTAssertEqual(InterruptedRecording.isPending(f.video, defaults: f.defaults), !enabled)
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.video.path))
            XCTAssertFalse(NSApp.windows.contains { $0.isVisible && ($0 is RecordingEditorWindow || $0 is RecordingPreviewWindow) })
        }
    }

    func testHistoryOffHandsOffToPreviewAndDismissesWithoutRecovery() async throws {
        let f = try await makeFixture(history: false)
        try FileManager.default.removeItem(at: f.camera)
        let item = try f.pending()
        await f.owner.deliverRecording(f.result, save: item.save, defaults: f.defaults)
        let preview = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RecordingPreviewWindow }.first { $0.isVisible })
        defer { if preview.isVisible { preview.close() } }
        XCTAssertFalse(InterruptedRecording.isPending(f.video, defaults: f.defaults))
        preview.onClose?()
        // Closing the preview animates before ordering the panel out.
        let deadline = ContinuousClock.now + .seconds(2)
        while preview.isVisible && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(preview.isVisible)
        XCTAssertTrue(InterruptedRecording.prepareRecovery(defaults: f.defaults).isEmpty)
    }

    func testHistoryOffHandsOffToEditorWithCamera() async throws {
        let f = try await makeFixture(history: false)
        let item = try f.pending()
        await f.owner.deliverRecording(f.result, save: item.save, defaults: f.defaults)
        let editor = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RecordingEditorWindow }.first { $0.isVisible })
        defer { editor.close() }
        XCTAssertEqual(editor.coordinator.project.sourceVideoURL.path, f.video.path)
        XCTAssertEqual(editor.coordinator.project.cameraVideoURL?.path, f.camera.path)
        XCTAssertTrue(InterruptedRecording.prepareRecovery(defaults: f.defaults).isEmpty)
    }
}
