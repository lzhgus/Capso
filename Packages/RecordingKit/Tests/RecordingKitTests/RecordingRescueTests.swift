import Foundation
import Testing
@testable import RecordingKit

@MainActor
struct RecordingRescueTests {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let defaults = UserDefaults(suiteName: "Rescue.\(UUID())")!
    private var exports: URL { root.appendingPathComponent("Exports") }
    private var video: URL { root.appendingPathComponent("capso_recording_\(root.lastPathComponent).mov") }
    private var camera: URL { root.appendingPathComponent("face.camera.mov") }
    private var cursor: URL { root.appendingPathComponent("events.json") }
    private let data = Data(repeating: 17, count: 8192)

    private func makeFiles() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        for file in [video, camera, cursor] { try data.write(to: file) }
    }

    private func start() throws -> InterruptedRecording {
        try makeFiles()
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, cameraVideoURL: camera, defaults: defaults)
        return try #require(InterruptedRecording.prepareRecovery(defaults: defaults).first)
    }

    private func sweep() -> [URL] {
        ScreenRecorder.removeStaleRecordings(in: root, before: .distantFuture, defaults: defaults, exportDirectory: exports)
    }

    @Test func staleOrphansAreDeliveredOnceWithoutOverwriting() throws {
        defer { try? fm.removeItem(at: root) }
        try makeFiles()
        try fm.createDirectory(at: exports, withIntermediateDirectories: false)
        let old = exports.appendingPathComponent(video.lastPathComponent)
        try Data([42]).write(to: old)
        let header = root.appendingPathComponent("empty.mov")
        try Data([0,0,0,12,102,116,121,112,113,116,32,32]).write(to: header)
        let moved = sweep()
        #expect(moved.count == 2)
        for file in moved { #expect(try Data(contentsOf: file) == data) }
        #expect(try Data(contentsOf: old) == Data([42]))
        #expect(!fm.fileExists(atPath: header.path))
        #expect(sweep().isEmpty)
    }

    @Test func unavailableDestinationPreservesOldMovieAndIgnoresLinks() throws {
        defer { try? fm.removeItem(at: root) }
        try makeFiles()
        try Data().write(to: exports)
        let link = root.appendingPathComponent("link.mov")
        try fm.createSymbolicLink(at: link, withDestinationURL: video)
        #expect(sweep().isEmpty)
        #expect(try Data(contentsOf: video) == data)
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == video.path)
    }

    @Test func pendingAndDeliveredMoviesAreNotOrphans() throws {
        defer { try? fm.removeItem(at: root) }
        let item = try start()
        #expect(sweep().isEmpty)
        #expect(fm.fileExists(atPath: video.path))
        let entry = root.appendingPathComponent("entry")
        try fm.createDirectory(at: entry, withIntermediateDirectories: false)
        let movie = entry.appendingPathComponent(video.lastPathComponent)
        try fm.copyItem(at: video, to: movie)
        try fm.copyItem(at: camera, to: entry.appendingPathComponent("camera.mov"))
        try fm.copyItem(at: cursor, to: entry.appendingPathComponent("cursor.json"))
        #expect(item.save.finish(.history, historyVideo: movie, defaults: defaults))
        #expect(sweep().isEmpty)
        #expect(!fm.fileExists(atPath: video.path))
        #expect(try Data(contentsOf: movie) == data)
    }

    @Test func exportFailureFallsBackEvenAfterRelaunchWithoutTranscodingAgain() async throws {
        defer { try? fm.removeItem(at: root) }
        let item = try start()
        let output = exports.appendingPathComponent("movie.mp4")
        var attempts = 0
        let first = await item.recoverToFolder(output, defaults: defaults) { _ in
            attempts += 1
            try? self.fm.removeItem(at: self.exports)
            try? Data().write(to: self.exports)
            return false
        }
        #expect(first == nil)
        #expect(try Data(contentsOf: video) == data)
        let retry = try #require(InterruptedRecording.prepareRecovery(defaults: defaults).first)
        try fm.removeItem(at: exports)
        let result = await retry.recoverToFolder(output, defaults: defaults) { _ in attempts += 1; return false }
        #expect(attempts == 1)
        guard case .original(let url) = result else { Issue.record("Missing original"); return }
        #expect(try Data(contentsOf: url) == data)
        #expect(try Data(contentsOf: url.deletingPathExtension().appendingPathExtension("camera.mov")) == data)
        #expect(!InterruptedRecording.isPending(video, defaults: defaults))
    }

    @Test func repairExistingEntryInPlaceWithoutOverwritingEdits() throws {
        defer { try? fm.removeItem(at: root) }
        _ = try start()
        let id = UUID()
        InterruptedRecording.associate(video, with: id, defaults: defaults)
        let item = try #require(InterruptedRecording.prepareRecovery(defaults: defaults).first)
        let dir = root.appendingPathComponent(id.uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let edits = dir.appendingPathComponent("project.json")
        try Data([33]).write(to: edits)
        #expect(try !item.needsInsert(entries: root, defaults: defaults) { $0 == id })
        for name in [video.lastPathComponent, "camera.mov", "cursor.json"] {
            #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == data)
        }
        #expect(try Data(contentsOf: edits) == Data([33]))
        #expect(!InterruptedRecording.isPending(video, defaults: defaults))
    }

    @Test(arguments: [true, false])
    func retryOnceWithNewIDAndKeepPendingOnFailure(succeeds: Bool) async throws {
        defer { try? fm.removeItem(at: root) }
        let item = try start()
        var ids = [UUID]()
        let result = await item.save.insertWithRetry(defaults: defaults, prepareRetry: { _ in true }) { id in
            ids.append(id)
            guard succeeds, ids.count == 2 else { return nil }
            let dir = self.root.appendingPathComponent(id.uuidString)
            do {
                try self.fm.createDirectory(at: dir, withIntermediateDirectories: false)
                let target = dir.appendingPathComponent(self.video.lastPathComponent)
                try self.fm.copyItem(at: self.video, to: target)
                try self.fm.copyItem(at: self.camera, to: dir.appendingPathComponent("camera.mov"))
                try self.fm.copyItem(at: self.cursor, to: dir.appendingPathComponent("cursor.json"))
                return target
            } catch { Issue.record(error); return nil }
        }
        #expect(Set(ids).count == 2)
        #expect(ids.count == 2)
        #expect(result == (succeeds ? ids.last : nil))
        #expect(InterruptedRecording.isPending(video, defaults: defaults) == !succeeds)
    }
}
