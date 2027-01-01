import Testing
import Foundation
@testable import RecordingKit

@Suite("Interrupted recording marker")
struct InterruptedRecordingTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "InterruptedRecordingTests.\(UUID().uuidString)"
        return UserDefaults(suiteName: suite)!
    }

    private func makeFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("interrupted_\(UUID().uuidString).mov")
        try Data([0]).write(to: url)
        return url
    }

    @Test(arguments: [true, false], [true, false])
    func cursorPolicySurvivesStopAndRecovery(visible: Bool, editor: Bool) throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let telemetry = try makeFile()
        defer { [video, telemetry].forEach { try? FileManager.default.removeItem(at: $0) } }

        var preferences = RecordingConfig(windowID: 1)
        preferences.configureCursor(visible: visible, openEditorAfterRecording: editor)
        let started = preferences
        #expect(started.showCursor == (visible && !editor))
        InterruptedRecording.mark(video, cursorTelemetryURL: telemetry,
                                  showsCursor: started.drawsCursorOverlay, defaults: defaults)

        // Changing preferences after capture starts must not change either saved decision.
        preferences.configureCursor(visible: !visible, openEditorAfterRecording: !editor)
        let result = RecordingResult(fileURL: video, duration: 2, config: started, size: .zero)
        let recovered = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(result.showsCursorInEditor == (visible && editor))
        #expect(recovered.showsCursor == result.showsCursorInEditor)
        #expect(recovered.cursorTelemetryURL?.path == telemetry.path)
    }

    @Test func bakedCursorTakesPrecedenceOverAnOverlayRequest() {
        var config = RecordingConfig(captureRect: .zero, displayID: 1, showCursor: true)
        config.showsCursorInEditor = true
        #expect(!config.drawsCursorOverlay)
    }

    @Test func failedHistoryInsertSurvivesAnotherRecordingAndSuccessForgetsOnlyItsOwnFiles() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let cursor = try makeFile()
        let other = try makeFile()
        defer { for url in [video, cursor, other] { try? FileManager.default.removeItem(at: url) } }
        let source = AgentRecordingSource(agentName: "Tester", appName: "Editor", bundleID: "app.editor", windowTitle: "Paper")
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, agentSource: source, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        InterruptedRecording.mark(other, agentSource: source, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        InterruptedRecording.forget(other, defaults: defaults)
        InterruptedRecording.mark(other, defaults: defaults)
        InterruptedRecording.clear(defaults: defaults)
        let pending = InterruptedRecording.prepareAgentRecovery(defaults: defaults)
        #expect(pending.count == 1)
        let recovered = try #require(pending.first)
        #expect(recovered.videoURL.path == video.path)
        #expect(recovered.cursorTelemetryURL?.path == cursor.path)
        #expect(recovered.agentSource == source)
        #expect(try Data(contentsOf: video) == Data([0]))
        #expect(InterruptedRecording.take(defaults: defaults) == nil)
    }

    @MainActor @Test func cleanupProtectsPendingAgentFiles() throws {
        let defaults = makeDefaults()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let video = folder.appendingPathComponent("video.mov")
        let cursor = folder.appendingPathComponent("cursor.json")
        let exports = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: exports) }
        let old = folder.appendingPathComponent("unrelated.mov")
        for file in [video, cursor, old] { try Data([1]).write(to: file) }
        let source = AgentRecordingSource(agentName: "Tester", appName: "Editor", bundleID: "test.app", windowTitle: "")
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, agentSource: source, defaults: defaults)
        #expect(InterruptedRecording.prepareAgentRecovery(defaults: defaults).count == 1)
        #expect(InterruptedRecording.take(defaults: defaults) == nil)
        ScreenRecorder.removeStaleRecordings(in: folder, before: .distantFuture, defaults: defaults, exportDirectory: exports)
        #expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == ["cursor.json", "video.mov"])
        #expect(InterruptedRecording.prepareAgentRecovery(defaults: defaults).first?.cursorTelemetryURL != nil)
        InterruptedRecording.forget(video, defaults: defaults)
        ScreenRecorder.removeStaleRecordings(in: folder, before: .distantFuture, defaults: defaults, exportDirectory: exports)
        #expect(try fm.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: exports.path).sorted() == ["unrelated.mov", "video.mov"])
    }

    @Test func pendingInsertKeepsEntryIDAcrossRelaunches() throws {
        let defaults = makeDefaults()
        let file = try makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let source = AgentRecordingSource(agentName: "Tester", appName: "Editor", bundleID: "test.app", windowTitle: "")
        InterruptedRecording.mark(file, agentSource: source, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        let id = UUID()
        InterruptedRecording.associate(file, with: id, defaults: defaults)
        for _ in 0..<2 {
            let pending = try #require(InterruptedRecording.prepareAgentRecovery(defaults: defaults).first)
            #expect(pending.entryID == id)
            #expect(pending.agentSource == source)
        }
        InterruptedRecording.forget(file, defaults: defaults)
        #expect(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
    }

    @Test("Nothing to recover when no recording was marked")
    func emptyByDefault() {
        #expect(InterruptedRecording.take(defaults: makeDefaults()) == nil)
    }

    @Test("A marked recording is returned once")
    func markedFileIsReturnedOnce() throws {
        let defaults = makeDefaults()
        let file = try makeFile()
        defer { try? FileManager.default.removeItem(at: file) }

        InterruptedRecording.mark(file, defaults: defaults)

        #expect(InterruptedRecording.take(defaults: defaults)?.videoURL.path == file.path)
        #expect(InterruptedRecording.take(defaults: defaults) == nil)
    }

    @Test("A finished recording is not recovered")
    func clearedMarkerIsIgnored() throws {
        let defaults = makeDefaults()
        let file = try makeFile()
        defer { try? FileManager.default.removeItem(at: file) }

        InterruptedRecording.mark(file, defaults: defaults)
        InterruptedRecording.clear(defaults: defaults)

        #expect(InterruptedRecording.take(defaults: defaults) == nil)
    }

    @Test("A marked file that no longer exists is dropped")
    func missingFileIsDropped() {
        let defaults = makeDefaults()
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing_\(UUID().uuidString).mov")

        InterruptedRecording.mark(missing, defaults: defaults)

        #expect(InterruptedRecording.take(defaults: defaults) == nil)
        #expect(defaults.string(forKey: InterruptedRecording.key) == nil)
    }

    @Test func recoversAgentSourceOnce() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }
        let source = AgentRecordingSource(agentName: "Atlas", appName: "Canvas",
                                          bundleID: "test.canvas", windowTitle: "Drawing")
        InterruptedRecording.mark(video, agentSource: source, defaults: defaults)
        #expect(InterruptedRecording.take(defaults: defaults)?.agentSource == source)
        #expect(InterruptedRecording.take(defaults: defaults) == nil)
        InterruptedRecording.mark(video, defaults: defaults)
        #expect(InterruptedRecording.take(defaults: defaults)?.agentSource == nil)
    }

    @Test("Cursor data and recording details come back with the video")
    func detailsAreRestored() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let telemetry = try makeFile()
        defer { [video, telemetry].forEach { try? FileManager.default.removeItem(at: $0) } }

        InterruptedRecording.mark(
            video, cursorTelemetryURL: telemetry, showsCursor: false,
            recordingAreaSize: CGSize(width: 1440, height: 900), defaults: defaults
        )

        let taken = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(taken.cursorTelemetryURL?.path == telemetry.path)
        #expect(taken.showsCursor == false)
        #expect(taken.recordingAreaSize == CGSize(width: 1440, height: 900))
        #expect(defaults.data(forKey: InterruptedRecording.detailsKey) == nil)
    }

    @Test("Cursor data that was never saved is left out")
    func missingTelemetryIsDropped() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }

        InterruptedRecording.mark(
            video, cursorTelemetryURL: URL(fileURLWithPath: "/nonexistent/cursor.json"), defaults: defaults
        )

        let taken = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(taken.cursorTelemetryURL == nil)
        #expect(taken.showsCursor == true)
    }

    @Test("A separate camera video comes back while its file exists")
    func cameraVideo() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let camera = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }

        InterruptedRecording.mark(video, cameraVideoURL: camera, defaults: defaults)
        #expect(InterruptedRecording.take(defaults: defaults)?.cameraVideoURL?.path == camera.path)

        InterruptedRecording.mark(video, cameraVideoURL: camera, defaults: defaults)
        try FileManager.default.removeItem(at: camera)
        let taken = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(taken.cameraVideoURL == nil)
    }

    @Test("Details saved before the camera was recorded separately still decode")
    func detailsWithoutCamera() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }
        defaults.set(video.path, forKey: InterruptedRecording.key)
        defaults.set(try JSONSerialization.data(withJSONObject: [
            "videoPath": video.path, "showsCursor": false, "recordingAreaWidth": 800, "recordingAreaHeight": 600,
        ]), forKey: InterruptedRecording.detailsKey)

        let taken = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(taken.showsCursor == false)
        #expect(taken.agentSource == nil)
        #expect(taken.cameraVideoURL == nil)
    }

    @Test("A marker from an older version still recovers the video")
    func legacyMarker() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }
        defaults.set(video.path, forKey: "inProgressRecordingPath")

        let taken = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(taken.videoURL.path == video.path)
        #expect(taken.cursorTelemetryURL == nil)
        #expect(taken.showsCursor == nil)
        #expect(taken.recordingAreaSize == nil)
    }

    @Test("Details left by a different recording are not used")
    func staleDetailsAreIgnored() throws {
        let defaults = makeDefaults()
        let old = try makeFile()
        let new = try makeFile()
        defer { [old, new].forEach { try? FileManager.default.removeItem(at: $0) } }
        InterruptedRecording.mark(old, showsCursor: false, defaults: defaults)
        defaults.set(new.path, forKey: InterruptedRecording.key)

        #expect(InterruptedRecording.take(defaults: defaults)?.showsCursor == nil)
    }
}
