import Foundation
import Testing
@testable import RecordingKit

@Suite("User recording delivery")
struct RecordingSaveTests {
    private let fm = FileManager.default
    private let defaults = UserDefaults(suiteName: "RecordingSaveTests.\(UUID())")!
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var video: URL { root.appendingPathComponent("capso_recording_\(root.lastPathComponent).mov") }
    private var cursor: URL { root.appendingPathComponent("events.json") }
    private var camera: URL { root.appendingPathComponent("camera.mov") }

    private func start() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        for file in [video, cursor, camera] { try Data(repeating: 7, count: 8192).write(to: file) }
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, cameraVideoURL: camera, defaults: defaults)
    }

    private func pending() throws -> InterruptedRecording {
        try start()
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        return try #require(InterruptedRecording.prepareRecovery(defaults: defaults).first)
    }

    @Test(arguments: [RecordingSave.Exit.history, .preview, .editor, .delete, .restart, .discardPreview])
    func forgetsOnlyAfterHandoff(_ exit: RecordingSave.Exit) throws {
        defer { try? fm.removeItem(at: root) }
        let item = try pending()
        let copy = root.appendingPathComponent("copy")
        if exit == .history {
            item.save.finish(exit, historyVideo: nil, defaults: defaults)
            try fm.createDirectory(at: copy, withIntermediateDirectories: false)
            try fm.copyItem(at: video, to: copy.appendingPathComponent(video.lastPathComponent))
            item.save.finish(exit, historyVideo: copy.appendingPathComponent(video.lastPathComponent), defaults: defaults)
            #expect(InterruptedRecording.prepareRecovery(defaults: defaults).count == 1)
            try fm.copyItem(at: cursor, to: copy.appendingPathComponent("cursor.json"))
            try fm.copyItem(at: camera, to: copy.appendingPathComponent("camera.mov"))
        }
        item.save.finish(exit, historyVideo: exit == .history ? copy.appendingPathComponent(video.lastPathComponent) : nil,
                         defaults: defaults)
        #expect(InterruptedRecording.prepareRecovery(defaults: defaults).isEmpty)
    }

    @Test func launchCanRetryAfterAnotherExit() throws {
        defer { try? fm.removeItem(at: root) }
        try start()
        _ = InterruptedRecording.prepareRecovery(defaults: defaults)
        #expect(InterruptedRecording.prepareRecovery(defaults: defaults).first?.videoURL.path == video.path)
    }

    @Test func insertedBeforeQuitDoesNotDuplicate() throws {
        defer { try? fm.removeItem(at: root) }
        _ = try pending()
        let id = UUID()
        InterruptedRecording.associate(video, with: id, defaults: defaults)
        let item = try #require(InterruptedRecording.prepareRecovery(defaults: defaults).first)
        let dir = root.appendingPathComponent(id.uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        for (file, name) in [(video,video.lastPathComponent), (cursor,"cursor.json"), (camera,"camera.mov")] {
            try fm.copyItem(at: file, to: dir.appendingPathComponent(name))
        }
        #expect(try !item.needsInsert(entries: root, defaults: defaults) { $0 == id })
        #expect(InterruptedRecording.prepareRecovery(defaults: defaults).isEmpty)
        #expect(fm.fileExists(atPath: dir.path))
    }

    @Test(arguments: ["partial", "unmarked", "unknown", "indexed", "link"])
    func interruptedCopy(_ kind: String) throws {
        defer { try? fm.removeItem(at: root) }
        _ = try pending()
        let id = UUID()
        InterruptedRecording.associate(video, with: id, defaults: defaults)
        let item = try #require(InterruptedRecording.prepareRecovery(defaults: defaults).first)
        let dir = root.appendingPathComponent(id.uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        if kind != "unmarked" { try item.save.beginCopy(in: dir) }
        try Data([1]).write(to: dir.appendingPathComponent(video.lastPathComponent))
        if kind == "unknown" { try Data([2]).write(to: dir.appendingPathComponent("user.mov")) }
        if kind == "link" {
            try fm.createSymbolicLink(at: dir.appendingPathComponent("camera.mov"), withDestinationURL: camera)
        }
        let retry = try item.needsInsert(entries: root, defaults: defaults) { _ in kind == "indexed" }
        #expect(retry == (kind != "indexed"))
        #expect(fm.fileExists(atPath: dir.path) == (kind != "partial"))
        #expect(fm.fileExists(atPath: camera.path))
        #expect(InterruptedRecording.prepareRecovery(defaults: defaults).count == (kind == "indexed" ? 0 : 1))
        if kind == "indexed" {
            #expect(try Data(contentsOf: dir.appendingPathComponent("camera.mov")) == Data(contentsOf: camera))
        }
    }

    @Test func unreadableMovieIsDeliveredOrRetried() throws {
        defer { try? fm.removeItem(at: root) }
        let item = try pending()
        let destination = root.appendingPathComponent("saved.mov")
        try Data([42]).write(to: destination)
        #expect(throws: (any Error).self) {
            try item.handOffOriginal(to: destination, defaults: defaults)
        }
        #expect(fm.fileExists(atPath: video.path))
        #expect(InterruptedRecording.prepareRecovery(defaults: defaults).count == 1)
        let other = try #require(try item.handOffOriginal(to: root.appendingPathComponent("exports"), defaults: defaults))
        #expect(try Data(contentsOf: other) == Data(repeating: 7, count: 8192))
        #expect(try Data(contentsOf: destination) == Data([42]))
        #expect(InterruptedRecording.prepareRecovery(defaults: defaults).isEmpty)
    }
}

extension RecordingSaveTests {
    @Test func missingSourceDropsOnlyThatPendingItem() throws {
        defer { try? fm.removeItem(at: root) }
        _ = try pending()
        try fm.removeItem(at: video)
        #expect(InterruptedRecording.prepareRecovery(defaults: defaults).isEmpty)
        #expect(!InterruptedRecording.isPending(video, defaults: defaults))
    }

    @Test func originalPathOnlyMarkerCanBeBoundAndRetried() throws {
        defer { try? fm.removeItem(at: root) }
        try start()
        defaults.removeObject(forKey: InterruptedRecording.detailsKey)
        let first = try #require(InterruptedRecording.prepareRecovery(defaults: defaults).first)
        let id = UUID()
        InterruptedRecording.associate(first.videoURL, with: id, defaults: defaults)
        #expect(InterruptedRecording.prepareRecovery(defaults: defaults).first?.entryID == id)
    }

    @MainActor @Test func formatAndFinalSidecarsSurviveCleanup() throws {
        defer { try? fm.removeItem(at: root) }
        try start()
        InterruptedRecording.mark(video, cameraVideoURL: camera, format: .gif, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        InterruptedRecording.updateFiles(RecordingSave(video: video, cursor: cursor), defaults: defaults)
        let moved = ScreenRecorder.removeStaleRecordings(in: root, before: .distantFuture, defaults: defaults,
                                                         exportDirectory: root.appendingPathComponent("exports"))
        #expect(moved.map(\.lastPathComponent) == [camera.lastPathComponent])
        let restored = try #require(InterruptedRecording.prepareRecovery(defaults: defaults).first)
        #expect(restored.format == .gif)
        #expect(restored.cursorTelemetryURL?.path == cursor.path)
        #expect(restored.cameraVideoURL == nil)
        #expect(!fm.fileExists(atPath: camera.path))
    }

    @Test func emptyMovieHeaderIsNotAnExport() throws {
        defer { try? fm.removeItem(at: root) }
        let item = try pending()
        try Data([0,0,0,12, 102,116,121,112, 113,116,32,32]).write(to: video)
        #expect(try item.handOffOriginal(to: root.appendingPathComponent("exports"), defaults: defaults) == nil)
        #expect(!fm.fileExists(atPath: video.path))
        #expect(fm.fileExists(atPath: camera.path))
        #expect(!InterruptedRecording.isPending(video, defaults: defaults))
    }

    @MainActor @Test func historyOffKeepsBothFilesAcrossAnExportFailure() async throws {
        defer { try? fm.removeItem(at: root) }
        let item = try pending()
        let output = root.appendingPathComponent("saved.mp4")
        let companion = root.appendingPathComponent("saved.camera.mov")
        let failed = await item.save.exportRecoveredMovie(to: output, defaults: defaults) { _ in false }
        #expect(failed == nil)
        #expect(!fm.fileExists(atPath: companion.path))
        #expect(InterruptedRecording.isPending(video, defaults: defaults))
        try Data([42]).write(to: companion)
        let exported = await item.save.exportRecoveredMovie(to: output, defaults: defaults) { destination in
            (try? Data([17]).write(to: destination)) != nil
        }
        #expect(exported?.lastPathComponent == "saved 2.mp4")
        #expect(try Data(contentsOf: companion) == Data([42]))
        #expect(try Data(contentsOf: root.appendingPathComponent("saved 2.camera.mov")) == Data(contentsOf: camera))
        #expect(!InterruptedRecording.isPending(video, defaults: defaults))
    }
}

#if compiler(>=6.3)
extension RecordingSaveTests {
    @Test func killedMidCopyCanRetryUnderANewID() async throws {
        defer { try? fm.removeItem(at: root) }
        _ = try pending()
        let firstID = UUID()
        InterruptedRecording.associate(video, with: firstID, defaults: defaults)
        let dir = root.appendingPathComponent(firstID.uuidString)
        let source = video
        try await #require(processExitsWith: .signal(SIGKILL)) { [source = source as URL, dir = dir as URL] in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            try RecordingSave(video: source).beginCopy(in: dir)
            let prefix = try Data(contentsOf: source).prefix(4096)
            try prefix.write(to: dir.appendingPathComponent(source.lastPathComponent))
            // Darwin can return from raise before the signal takes effect. Do not exit normally first.
            raise(SIGKILL)
            try await Task.sleep(for: .seconds(2))
        }
        #expect(try Data(contentsOf: dir.appendingPathComponent(source.lastPathComponent)).count == 4096)

        let item = try #require(InterruptedRecording.prepareRecovery(defaults: defaults).first)
        #expect(try item.needsInsert(entries: root, defaults: defaults) { _ in false })
        #expect(!fm.fileExists(atPath: dir.path))
        let retryID = UUID()
        InterruptedRecording.associate(video, with: retryID, defaults: defaults)
        let retry = root.appendingPathComponent(retryID.uuidString)
        try fm.createDirectory(at: retry, withIntermediateDirectories: false)
        try item.save.beginCopy(in: retry)
        let copy = retry.appendingPathComponent(source.lastPathComponent)
        try fm.copyItem(at: source, to: copy)
        try fm.copyItem(at: cursor, to: retry.appendingPathComponent("cursor.json"))
        try fm.copyItem(at: camera, to: retry.appendingPathComponent("camera.mov"))
        #expect(item.save.finish(.history, historyVideo: copy, defaults: defaults))
        #expect(try Data(contentsOf: copy).count == 8192)
        #expect(InterruptedRecording.prepareRecovery(defaults: defaults).isEmpty)
    }
}
#endif
