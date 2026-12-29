import Foundation
import GRDB
import Testing
@testable import HistoryKit

@MainActor
struct CloudLinkContentionTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let entry = HistoryEntry(captureMode: .window, imageWidth: 1, imageHeight: 1,
                                     thumbnailFileName: "thumb", fullImageFileName: "capture", fileSize: 42)

    // Use a separate process so this exercises the same file locks as an
    // external reader, without sharing SQLite's in-process file descriptors.
    private func withReader(_ body: @MainActor (HistoryStore, FileHandle) async throws -> Void) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        try store.insert(entry)
        let reader = Process()
        let input = Pipe()
        let output = Pipe()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        reader.arguments = ["-readonly", root.appending(path: "history.sqlite").path]
        reader.standardInput = input
        reader.standardOutput = output
        try reader.run()
        let handle = input.fileHandleForWriting
        defer { try? handle.close() }
        try handle.write(contentsOf: Data("BEGIN; SELECT count(*) FROM history_entries;\n".utf8))
        let ready = try output.fileHandleForReading.read(upToCount: 2)
        try #require(ready == Data("1\n".utf8))
        try await body(store, handle)
    }

    @Test(arguments: [false, true])
    func shortReadDoesNotLosePublishedLink(recovery: Bool) async throws {
        try await withReader { store, handle in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) { try? handle.close() }
            let saved = try recovery ? store.restoreCloudURL(id: entry.id, url: "sample", version: nil)
                                     : store.setCloudURL(id: entry.id, url: "sample")
            #expect(saved)
            let stored = try store.fetchAll().first?.cloudURL
            #expect(stored == "sample")
        }
    }

    @Test func persistentReadDoesNotHoldSynchronousCommitIndefinitely() async throws {
        try await withReader { store, _ in
            let start = ContinuousClock.now
            do {
                _ = try store.setCloudURL(id: entry.id, url: "sample")
                Issue.record("Committed while an external reader held a shared lock")
            } catch let error as DatabaseError {
                #expect(error.resultCode == .SQLITE_BUSY)
            }
            #expect(start.duration(to: .now) < .seconds(1))
            let stored = try store.fetchAll().first?.cloudURL
            #expect(stored == nil)
        }
    }

    @Test(arguments: [true, false])
    func recoveryYieldsOnlyBetweenAttempts(stillCurrent: Bool) async throws {
        try await withReader { store, handle in
            var attempts = 0
            var released = false
            let saved = await store.restoreCloudURLWhenReady(id: entry.id, url: "sample", version: nil) {
                attempts += 1
                if attempts == 1 {
                    // A queued edit also releases the reader. If the checked write yields,
                    // it can now commit a stale link without ever checking again.
                    Task { @MainActor in
                        released = true
                        try? handle.close()
                    }
                }
                return !released || stillCurrent
            }
            #expect(released && attempts >= 2)
            #expect(saved == stillCurrent)
            let stored = try store.fetchAll().first?.cloudURL
            #expect(stored == (stillCurrent ? "sample" : nil))
        }
    }

    @Test func recoveryFailsAfterBoundedContention() async throws {
        try await withReader { store, _ in
            let start = ContinuousClock.now
            var checks = 0
            let saved = await store.restoreCloudURLWhenReady(id: entry.id, url: "sample", version: nil) {
                checks += 1
                return true
            }
            #expect(checks <= 9)
            let elapsed = start.duration(to: .now)
            #expect(!saved)
            #expect(elapsed >= .seconds(2) && elapsed < .seconds(5))
            let stored = try store.fetchAll().first?.cloudURL
            #expect(stored == nil)
        }
    }

    @Test func staleRecoveryStopsBeforeTheNextWrite() async throws {
        try await withReader { store, _ in
            var checks = 0
            let saved = await store.restoreCloudURLWhenReady(id: entry.id, url: "sample", version: nil) {
                checks += 1
                return checks == 1
            }
            #expect(!saved && checks == 2)
            let stored = try store.fetchAll().first?.cloudURL
            #expect(stored == nil)
        }
    }

    @Test(arguments: [false, true])
    func missingEntryOrNewerLinkDoesNotRetry(deleted: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        try store.insert(entry)
        if deleted { try store.delete(id: entry.id) }
        else { try store.setCloudURL(id: entry.id, url: "newer") }
        var checks = 0
        let saved = await store.restoreCloudURLWhenReady(id: entry.id, url: "sample", version: nil) {
            checks += 1
            return true
        }
        #expect(!saved && checks == 1)
        #expect(try store.fetchAll().first?.cloudURL == (deleted ? nil : "newer"))
    }
}
