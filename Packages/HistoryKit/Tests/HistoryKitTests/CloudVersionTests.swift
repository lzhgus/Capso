import Foundation
import GRDB
import Testing
@testable import HistoryKit

struct CloudVersionTests {
    @Test func pendingAutomaticUploadKeepsItsVersionUntilPersistence() {
        var tracker = PendingHistoryCloudURLTracker()
        let id = UUID()
        tracker.begin(id: id)
        tracker.hold(url: "recording", for: id, version: "raw")
        #expect(tracker.finish(id: id) == "recording")
        #expect(tracker.heldVersions[id] == "raw")
        tracker.completePersistence(id: id)
        #expect(tracker.heldVersions[id] == nil)
    }

    @Test func migrationKeepsLegacyRecordingLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID()
        do {
            let queue = try DatabaseQueue(path: root.appendingPathComponent("history.sqlite").path)
            try HistoryStore.migrator().migrate(queue, upTo: "v4_agent_annotations")
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO history_entries
                    (id, createdAt, captureMode, imageWidth, imageHeight, thumbnailFileName, fullImageFileName, fileSize, cloudURL)
                    VALUES (?, ?, 'recording', 10, 10, 'thumbnail.jpg', 'recording.mov', 1, 'existing')
                    """, arguments: [id, Date()])
            }
        }
        let store = try HistoryStore(directory: root)
        let old = try #require(store.fetchAll().first)
        #expect(old.id == id && old.cloudURL == "existing")
        #expect(old.cloudVersion == nil)
        try store.setCloudURL(id: id, url: "replacement", version: "digest")
        let updated = try #require(store.fetchAll().first)
        #expect(updated.cloudURL == "replacement" && updated.cloudVersion == "digest")
        try store.setCloudURL(id: id, url: nil)
        #expect(try store.fetchAll().first?.cloudVersion == nil)
    }
}
