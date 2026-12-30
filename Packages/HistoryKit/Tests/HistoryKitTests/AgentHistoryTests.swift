import CoreGraphics
import Foundation
import GRDB
import SharedKit
import Testing
@testable import HistoryKit

@Suite struct AgentHistoryTests {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let mask = CGRect(x: 1, y: 1, width: 6, height: 4)

    private func withStore(_ body: (HistoryStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(HistoryStore(directory: root))
    }

    private func entry(_ mode: HistoryCaptureMode = .window, name: String? = nil) -> HistoryEntry {
        HistoryEntry(createdAt: start.addingTimeInterval(1), captureMode: mode, imageWidth: 10,
                     imageHeight: 10, thumbnailFileName: "thumbnail.jpg", fullImageFileName: "capture.png",
                     fileSize: 0, agentName: name, agentHistoryStart: start)
    }

    // Simulate a source revision between preparing and publishing an edit.
    private func changeRevision(_ store: HistoryStore, id: UUID, width: Int = 10, link: String? = nil) throws {
        try store.dbQueue.write { db in
            let fetched = try HistoryEntry.fetchOne(db, id: id)
            var entry = try #require(fetched)
            entry.sourceRevision = UUID()
            entry.imageWidth = width
            entry.cloudURL = link
            try entry.update(db)
        }
    }

    private func snapshot(_ hidden: [CGRect] = []) throws -> AnnotationSnapshot {
        let context = try #require(CGContext(data: nil, width: 10, height: 10, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        return AnnotationSnapshot(annotatedImage: image,
                                  annotations: hidden.map { CaptureAnnotation(kind: .redaction, bounds: $0) },
                                  crop: nil, canvasOffset: .zero, hiddenRegions: hidden, masks: hidden)
    }

    @discardableResult
    private func makeFolder(_ store: HistoryStore, _ entry: HistoryEntry) throws -> URL {
        let dir = store.entriesDirectory.appendingPathComponent(entry.id.uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try #require(ImageUtilities.pngData(from: snapshot().annotatedImage))
        try data.write(to: dir.appendingPathComponent("capture.png"))
        return dir
    }

    @Test func failedCommitRestoresAllFilesAndKeepsOriginalPrivate() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        var row = entry()
        row.cloudURL = "previous"
        let folder = try makeFolder(store, row)
        let thumb = folder.appending(path: row.thumbnailFileName)
        try Data([1]).write(to: thumb)
        try store.insert(row, exporting: snapshot())
        let edit = HistoryEdit(entryID: row.id)
        try store.beginEditing(edit)
        let original = try #require(store.fetchAll().first)
        func files() throws -> [String: Data] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return try Dictionary(uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: folder.appending(path: $0))) })
        }
        let before = try files()
        // Make the UPDATE succeed and reject only COMMIT, after the directory swap.
        try await store.dbQueue.write { db in
            try db.execute(sql: """
                CREATE TABLE parent(id INTEGER PRIMARY KEY);
                CREATE TABLE child(ref INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED);
                CREATE TRIGGER reject_commit AFTER UPDATE ON history_entries
                BEGIN INSERT INTO child VALUES(1); END;
                """)
        }
        func save() async throws {
            try await store.saveEditedImage(id: row.id, png: Data([2]), thumbnail: Data([3]),
                                            width: 10, height: 10, cloudURL: nil,
                                            edit: edit, snapshot: snapshot([mask]))
        }
        do {
            try await save()
            Issue.record("The deferred constraint should have rejected the commit")
        } catch let error as DatabaseError {
            #expect(error.resultCode == .SQLITE_CONSTRAINT)
        }
        #expect(try store.fetchAll().first == original)
        #expect(try files() == before)
        #expect(throws: AgentReadError.editing) { try store.agentCapture(id: row.id, enabledSince: start) }
        try await store.dbQueue.write { try $0.execute(sql: "DROP TRIGGER reject_commit") }
        try await save()
        let capture = try store.agentCapture(id: row.id, enabledSince: start)
        #expect(capture.imageURL.lastPathComponent == "annotated.png")
        #expect(capture.annotations.map(\.kind) == [.redaction])
        #expect(try Data(contentsOf: thumb) == Data([3]))
        #expect(try store.fetchAll().first?.cloudURL == nil)
    }

    @Test(arguments: [false, true])
    func staleEditorCanSaveButCannotPublishToAgent(replaced: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(directory: root)
        let row = entry()
        let folder = try makeFolder(store, row)
        try store.insert(row, exporting: snapshot())
        let first = HistoryEdit(entryID: row.id)
        try store.beginEditing(first)
        if replaced {
            try changeRevision(store, id: row.id, link: "previous")
        } else {
            try store.beginEditing(HistoryEdit(entryID: row.id))
        }
        let png = try #require(ImageUtilities.pngData(from: snapshot().annotatedImage))
        try await store.saveEditedImage(id: row.id, png: png, thumbnail: Data([1]), width: 10, height: 10,
                                        cloudURL: nil, edit: first, snapshot: snapshot([mask]))
        let saved = try #require(store.fetchAll().first)
        #expect(saved.hasRedactions && saved.cloudURL == nil && saved.agentState == .unavailable)
        #expect(try Data(contentsOf: folder.appending(path: row.fullImageFileName)) == png)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "annotated.png").path))
        #expect(throws: AgentReadError.unavailable) { try store.agentCapture(id: row.id, enabledSince: start) }
    }

    @Test(arguments: ["staged", "swapped", "committed", "deleted"])
    func reopenAfterInterruptedSave(_ phase: String) throws {
        try withStore { store in
            var row = entry()
            row.cloudURL = "previous"
            let folder = try makeFolder(store, row)
            let image = folder.appending(path: row.fullImageFileName)
            let original = try Data(contentsOf: image)
            try store.insert(row)
            let replacement = Data([1, 2, 3])
            let revision = UUID()
            let (stage, lock) = try HistoryImageStage.create(in: store.entriesDirectory)
            try FileManager.default.copyItem(at: folder, to: stage.image)
            try replacement.write(to: stage.image.appending(path: row.fullImageFileName))
            try stage.prepare(entry: row.id, revision: revision)
            if phase != "staged" { try stage.swap(with: folder) }
            if phase == "committed" {
                try store.dbQueue.write { db in
                    row.sourceRevision = revision
                    row.cloudURL = nil
                    try row.update(db)
                }
            }
            if phase == "deleted" { try store.delete(id: row.id) }
            close(lock) // Simulate exit before normal cleanup.
            let reopened = try HistoryStore(directory: store.storageDirectory)
            #expect(!FileManager.default.fileExists(atPath: stage.directory.path))
            if phase == "deleted" {
                #expect(try !reopened.containsEntry(row.id))
                #expect(!FileManager.default.fileExists(atPath: folder.path))
            } else {
                #expect(try Data(contentsOf: image) == (phase == "committed" ? replacement : original))
                #expect(try reopened.fetchAll().first?.cloudURL == row.cloudURL)
            }
        }
    }

    @Test func inaccessibleStageDoesNotBlockHistoryOrOtherCleanup() throws {
        try withStore { store in
            let fm = FileManager.default, root = store.entriesDirectory
            let first = entry(), next = entry()
            try store.insert(first)
            let blocked = root.appending(path: ".save-" + UUID().uuidString)
            let stale = root.appending(path: ".save-" + UUID().uuidString)
            try fm.createDirectory(at: blocked, withIntermediateDirectories: false)
            try fm.createDirectory(at: stale, withIntermediateDirectories: false)
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
            let opened = try HistoryStore(directory: store.storageDirectory)
            #expect(try opened.containsEntry(first.id))
            try opened.insert(next)
            #expect(try opened.containsEntry(next.id))
            #expect(fm.fileExists(atPath: blocked.path))
            #expect(!fm.fileExists(atPath: stale.path))
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
            _ = try HistoryStore(directory: store.storageDirectory)
            #expect(!fm.fileExists(atPath: blocked.path))
        }
    }

    @Test func directoryListingFailureDoesNotBlockHistory() throws {
        try withStore { store in
            let fm = FileManager.default, root = store.entriesDirectory
            let row = entry()
            try store.insert(row)
            try fm.setAttributes([.posixPermissions: 0o300], ofItemAtPath: root.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
            #expect(throws: (any Error).self) { try fm.contentsOfDirectory(atPath: root.path) }
            let opened = try HistoryStore(directory: store.storageDirectory)
            #expect(try opened.containsEntry(row.id))
        }
    }

    @Test func reopeningRetriesFailedRollback() throws {
        try withStore { store in
            let row = entry(), fm = FileManager.default
            let folder = try makeFolder(store, row)
            try store.insert(row)
            let image = folder.appending(path: row.fullImageFileName)
            let original = try Data(contentsOf: image)
            let (stage, lock) = try HistoryImageStage.create(in: store.entriesDirectory)
            try fm.copyItem(at: folder, to: stage.image)
            try Data([9]).write(to: stage.image.appending(path: row.fullImageFileName))
            try stage.prepare(entry: row.id, revision: UUID())
            try stage.swap(with: folder)
            stage.preserveOriginal()
            close(lock)
            _ = try HistoryStore(directory: store.storageDirectory)
            #expect(try Data(contentsOf: image) == original)
            #expect(try fm.contentsOfDirectory(atPath: store.entriesDirectory.path) == [row.id.uuidString])
        }
    }

    @Test(arguments: [false, true])
    func migratedOriginalSurvivesUntilEntryDeletion(retention: Bool) throws {
        try withStore { store in
            let row = entry(), fm = FileManager.default, root = store.entriesDirectory
            let folder = try makeFolder(store, row)
            try store.insert(row)
            let original = try Data(contentsOf: folder.appending(path: row.fullImageFileName))
            let (stage, lock) = try HistoryImageStage.create(in: root)
            try fm.copyItem(at: folder, to: stage.image)
            try Data([9]).write(to: stage.image.appending(path: row.fullImageFileName))
            try stage.prepare(entry: row.id, revision: UUID())
            try stage.swap(with: folder)
            // A copied history tree no longer has the recorded inode on either side.
            let copy = root.appending(path: "copy")
            try fm.copyItem(at: folder, to: copy)
            try fm.removeItem(at: folder)
            try fm.moveItem(at: copy, to: folder)
            close(lock)
            let reopened = try HistoryStore(directory: store.storageDirectory)
            let rescue = try #require(fm.contentsOfDirectory(atPath: root.path).first { $0.hasPrefix(".recovery-") })
            let url = root.appending(path: rescue + "/image/" + row.fullImageFileName)
            #expect(try Data(contentsOf: url) == original)
            let other = entry()
            try reopened.insert(other)
            try reopened.delete(id: other.id)
            #expect(try Data(contentsOf: url) == original)
            if retention {
                #expect(try HistoryCleanup.enforce(store: reopened, retention: .oneWeek) == 1)
            } else {
                try reopened.delete(id: row.id)
            }
            #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    @Test func batchDeletionCleansOnlySelectedEntriesAndTheirRecoveryFiles() throws {
        try withStore { store in
            let fm = FileManager.default, root = store.entriesDirectory
            let first = entry(), second = entry(), kept = entry()
            for row in [first, second, kept] {
                try store.insert(row)
                let folder = try makeFolder(store, row)
                let (stage, lock) = try HistoryImageStage.create(in: root)
                try fm.copyItem(at: folder, to: stage.image)
                try stage.prepare(entry: row.id, revision: UUID())
                stage.preserveOriginal()
                close(lock)
            }
            try store.delete(ids: [first.id, second.id])
            #expect(try store.fetchAll().map(\.id) == [kept.id])
            let names = try fm.contentsOfDirectory(atPath: root.path)
            #expect(names.contains(kept.id.uuidString))
            #expect(names.count == 2 && names.filter { $0.hasPrefix(".recovery-") }.count == 1)
            try store.delete(id: kept.id)
            #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    @Test func unidentifiedRecoveryExpiresByDirectoryAge() throws {
        try withStore { store in
            let fm = FileManager.default, root = store.entriesDirectory
            for days in [29, 31] {
                let dir = root.appending(path: ".recovery-" + UUID().uuidString)
                try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                try Data([0]).write(to: dir.appending(path: "prepared.json"))
                let date = Date().addingTimeInterval(-Double(days * 86400))
                try fm.setAttributes([.modificationDate: date], ofItemAtPath: dir.path)
                _ = try HistoryStore(directory: store.storageDirectory)
                #expect(fm.fileExists(atPath: dir.path) == (days < 30))
            }
        }
    }

    @Test func unreadableReceiptKeepsTheBackupAndDoesNotDisableHistory() throws {
        try withStore { store in
            let fm = FileManager.default, root = store.entriesDirectory
            let (stage, lock) = try HistoryImageStage.create(in: root)
            try Data([0]).write(to: stage.directory.appending(path: "prepared.json"))
            close(lock)
            let reopened = try HistoryStore(directory: store.storageDirectory)
            #expect(try fm.contentsOfDirectory(atPath: root.path).first?.hasPrefix(".recovery-") == true)
            try HistoryCleanup.clearAll(store: reopened)
            #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    @Test func cleanupSkipsActiveSavesAndKeepsRescuedOriginalUntilClearAll() throws {
        try withStore { store in
            let fm = FileManager.default, root = store.entriesDirectory
            let stale = root.appending(path: ".save-" + UUID().uuidString)
            try fm.createDirectory(at: stale, withIntermediateDirectories: false)
            try fm.createDirectory(at: stale.appending(path: "image"), withIntermediateDirectories: false)
            try Data([9]).write(to: stale.appending(path: "image/capture.png"))
            let (active, lock) = try HistoryImageStage.create(in: root)
            let (failed, other) = try HistoryImageStage.create(in: root)
            try fm.createDirectory(at: failed.image, withIntermediateDirectories: false)
            try Data([7]).write(to: failed.image.appending(path: "capture.png"))
            failed.preserveOriginal()
            close(other)
            let reopened = try HistoryStore(directory: store.storageDirectory)
            let rescue = try #require(fm.contentsOfDirectory(atPath: root.path).first { $0.hasPrefix(".recovery-") })
            #expect(try Data(contentsOf: root.appending(path: rescue + "/image/capture.png")) == Data([7]))
            #expect(!fm.fileExists(atPath: stale.path))
            #expect(fm.fileExists(atPath: active.directory.path))
            try fm.createDirectory(at: stale, withIntermediateDirectories: false)
            try HistoryCleanup.clearAll(store: reopened)
            #expect(try fm.contentsOfDirectory(atPath: root.path) == [active.directory.lastPathComponent])
            close(lock)
            _ = try HistoryStore(directory: store.storageDirectory)
            #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    @Test func migrationKeepsExistingEntriesPrivate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID()
        do {
            let queue = try DatabaseQueue(path: root.appendingPathComponent("history.sqlite").path)
            try HistoryStore.migrator().migrate(queue, upTo: "v3_add_history_collections")
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO history_entries
                    (id, createdAt, captureMode, imageWidth, imageHeight, thumbnailFileName, fullImageFileName, fileSize, cloudURL)
                    VALUES (?, ?, 'area', 10, 10, 'thumbnail.jpg', 'capture.png', 1, 'existing')
                    """, arguments: [id, Date()])
            }
        }
        let store = try HistoryStore(directory: root)
        let old = try #require(store.fetchAll().first)
        #expect(old.id == id && old.cloudURL == "existing")
        #expect(old.agentName == nil && !old.hasAnnotations && !old.hasRedactions)
        #expect(old.agentState == .unavailable)
        #expect(throws: AgentReadError.beforeActivation) { try store.agentCapture(id: id, enabledSince: start) }
    }

    @Test(arguments: [HistoryCaptureMode.pdfPage, .recording, .gif])
    func unsupportedModes(_ mode: HistoryCaptureMode) throws {
        try withStore { store in
            let row = entry(mode)
            try store.insert(row)
            #expect(throws: AgentReadError.unsupportedMode) { try store.agentCapture(id: row.id, enabledSince: start) }
        }
    }

    @Test func crashAndUnchangedClose() throws {
        try withStore { store in
            let row = entry()
            try makeFolder(store, row)
            try store.insert(row)
            let edit = HistoryEdit(entryID: row.id)
            try store.beginEditing(edit)
            let reopened = try HistoryStore(directory: store.storageDirectory)
            #expect(throws: AgentReadError.editing) { try reopened.agentCapture(id: row.id, enabledSince: start) }
            try store.closeUnchanged(edit)
            let original = try store.agentCapture(id: row.id, enabledSince: start)
            #expect(original.imageURL.lastPathComponent == "capture.png")
            #expect(original.isOriginal)
            #expect(throws: AgentReadError.disabled) { try store.agentCapture(id: row.id, enabledSince: nil) }
            #expect(throws: AgentReadError.beforeActivation) {
                try store.agentCapture(id: row.id, enabledSince: start.addingTimeInterval(1))
            }
        }
    }

    @Test func missingAndMismatchedFilesCannotExposeOriginal() throws {
        try withStore { store in
            let row = entry(name: "Local Client")
            let dir = try makeFolder(store, row)
            try store.insert(row, exporting: snapshot([mask]))
            let stored = try #require(store.fetchAll().first)
            #expect(stored.agentName == "Local Client" && stored.hasAnnotations && stored.hasRedactions)
            let json = dir.appendingPathComponent("annotations.json")
            let data = try Data(contentsOf: json)
            try Data("{}".utf8).write(to: json)
            #expect(throws: AgentReadError.invalidFiles) { try store.agentCapture(id: row.id, enabledSince: start) }
            try FileManager.default.removeItem(at: json)
            #expect(throws: AgentReadError.missingAnnotations) { try store.agentCapture(id: row.id, enabledSince: start) }
            try data.write(to: json)
            try FileManager.default.removeItem(at: dir.appendingPathComponent("annotated.png"))
            #expect(throws: AgentReadError.missingImage) { try store.agentCapture(id: row.id, enabledSince: start) }
        }
    }

    @Test func insertWhileEditingAndStaleRowUpdatesAreClosed() throws {
        try withStore { store in
            let row = entry()
            try makeFolder(store, row)
            let edit = HistoryEdit(entryID: row.id)
            try store.insert(row, editing: edit)
            try store.update(row)
            #expect(throws: AgentReadError.editing) { try store.agentCapture(id: row.id, enabledSince: start) }
            try store.prepareExport(edit)
            try store.publish(snapshot([mask]), for: edit)
            let next = HistoryEdit(entryID: row.id)
            try store.beginEditing(next)
            try store.prepareExport(next)
            try changeRevision(store, id: row.id)
            try store.publish(snapshot([mask]), for: next, flattened: true)
            let updated = try #require(store.fetchAll().first)
            #expect(updated.sourceRevision != nil)
            let last = HistoryEdit(entryID: row.id, sourceRevision: updated.sourceRevision)
            try store.beginEditing(last)
            try store.prepareExport(last)
            try store.publish(snapshot(), for: last)
            #expect(throws: AgentReadError.unavailable) { try store.agentCapture(id: row.id, enabledSince: start) }
        }
    }

    @Test(arguments: [false, true])
    func flattenedMasksProtectEverySourcePixelAcrossReplacements(loupeOnly: Bool) throws {
        try withStore { store in
            let row = entry()
            try makeFolder(store, row)
            let crop = CGRect(x: 2, y: 0, width: 8, height: 10)
            let annotated = try #require(snapshot().annotatedImage.cropping(to: crop))
            let first = AnnotationSnapshot(
                annotatedImage: annotated,
                annotations: [CaptureAnnotation(kind: loupeOnly ? .loupe : .redaction, bounds: mask)],
                crop: crop, canvasOffset: .zero, hiddenRegions: [CGRect(x: 0, y: 0, width: 2, height: 10)],
                masks: [mask]
            )
            try store.insert(row, exporting: first)
            for width in [10, 8, 6] {
                let current = try #require(store.fetchAll().first)
                let data = try #require(current.hiddenRegions)
                #expect(try JSONDecoder().decode([CGRect].self, from: data) == [
                    CGRect(x: 0, y: 0, width: width, height: 10)
                ])
                if width == 10 {
                    #expect(current.agentState == .annotated)
                } else {
                    try expectUnavailable(store, id: row.id, annotations: false, redactions: false)
                }
                guard width > 6 else { break }
                let edit = HistoryEdit(entryID: row.id, sourceRevision: current.sourceRevision)
                try store.beginEditing(edit)
                try store.prepareExport(edit)
                try changeRevision(store, id: row.id, width: width - 2)
                try store.publish(snapshot(), for: edit, flattened: true)
            }
        }
    }

    @Test func flattenedCropWithoutMasksAllowsReediting() throws {
        try withStore { store in
            let row = entry()
            try makeFolder(store, row)
            let first = AnnotationSnapshot(
                annotatedImage: try snapshot().annotatedImage, annotations: [],
                crop: CGRect(x: 2, y: 0, width: 10, height: 10), canvasOffset: .zero,
                hiddenRegions: [CGRect(x: 0, y: 0, width: 2, height: 10)], masks: []
            )
            try store.insert(row, exporting: first)
            let edit = HistoryEdit(entryID: row.id)
            try store.beginEditing(edit)
            try store.prepareExport(edit)
            try store.publish(snapshot(), for: edit)
            let edited = try store.agentCapture(id: row.id, enabledSince: start)
            #expect(edited.annotations.isEmpty)
            #expect(!edited.isOriginal)
        }
    }

    @Test func failedWriteCannotBeRestored() throws {
        try withStore { store in
            let row = entry()
            let dir = try makeFolder(store, row)
            try store.insert(row)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("annotations.json"),
                                                    withIntermediateDirectories: true)
            let edit = HistoryEdit(entryID: row.id)
            try store.beginEditing(edit)
            try store.prepareExport(edit)
            #expect(throws: (any Error).self) { try store.publish(snapshot([mask]), for: edit) }
            try store.closeUnchanged(edit)
            #expect(throws: AgentReadError.editing) { try store.agentCapture(id: row.id, enabledSince: start) }
        }
    }

    @Test func coverageRequiresEveryPixelAcrossReopens() throws {
        try withStore { store in
            let row = entry()
            try makeFolder(store, row)
            try store.insert(row)
            let first = HistoryEdit(entryID: row.id)
            try store.beginEditing(first)
            try store.prepareExport(first)
            try store.publish(snapshot([mask]), for: first)
            let second = HistoryEdit(entryID: row.id)
            try store.beginEditing(second)
            try store.closeUnchanged(second)
            #expect(try store.agentCapture(id: row.id, enabledSince: start).annotations.count == 1)
            try store.beginEditing(second)
            try store.prepareExport(second)
            let left = CGRect(x: 1, y: 1, width: 3, height: 4)
            let right = left.offsetBy(dx: 3, dy: 0)
            try store.publish(snapshot([left, right]), for: second)
            #expect(try store.agentCapture(id: row.id, enabledSince: start).annotations.count == 2)
            try store.prepareExport(second)
            try store.publish(snapshot([left, right.offsetBy(dx: 1, dy: 0)]), for: second)
            #expect(throws: AgentReadError.unavailable) { try store.agentCapture(id: row.id, enabledSince: start) }
        }
    }

    private func expectUnavailable(_ store: HistoryStore, id: UUID, annotations: Bool, redactions: Bool) throws {
        let row = try #require(store.fetchAll().first { $0.id == id })
        #expect(row.agentState == .unavailable)
        #expect(row.annotationFileName == nil)
        #expect(row.annotationDigest == nil)
        #expect(row.hasAnnotations == annotations)
        #expect(row.hasRedactions == redactions)
        let dir = store.entriesDirectory.appendingPathComponent(id.uuidString)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["capture.png"])
        #expect(throws: AgentReadError.unavailable) { try store.agentCapture(id: id, enabledSince: start) }
    }

    @Test(arguments: [false, true])
    func reeditingWithoutPriorMaskOrCropDiscardsAgentFiles(cropped: Bool) throws {
        try withStore { store in
            let row = entry()
            let dir = try makeFolder(store, row)
            try store.insert(row)
            let first = HistoryEdit(entryID: row.id)
            try store.beginEditing(first)
            try store.prepareExport(first)
            let source = try snapshot().annotatedImage
            let crop = CGRect(x: 2, y: 0, width: 8, height: 10)
            let initial = cropped ? AnnotationSnapshot(
                annotatedImage: try #require(source.cropping(to: crop)), annotations: [], crop: crop,
                canvasOffset: .zero, hiddenRegions: [CGRect(x: 0, y: 0, width: 2, height: 10)], masks: []
            ) : try snapshot([mask])
            try store.publish(initial, for: first)
            let published = try #require(store.fetchAll().first)
            #expect(published.annotationFileName == "annotations.json" && published.annotationDigest != nil)
            #expect(try store.agentCapture(id: row.id, enabledSince: start).imageURL.lastPathComponent == "annotated.png")

            let second = HistoryEdit(entryID: row.id)
            try store.beginEditing(second)
            try store.prepareExport(second)
            let arrow = CaptureAnnotation(kind: .arrow, bounds: CGRect(x: 8, y: 8, width: 1, height: 1))
            let export = AnnotationSnapshot(annotatedImage: source, annotations: [arrow], crop: nil,
                                            canvasOffset: .zero, hiddenRegions: [], masks: [])
            let userImage = try #require(ImageUtilities.pngData(from: source))
            let original = dir.appendingPathComponent("capture.png")
            try userImage.write(to: original)
            try changeRevision(store, id: row.id)
            try store.publish(export, for: second, flattened: true)
            try expectUnavailable(store, id: row.id, annotations: true, redactions: false)
            #expect(try Data(contentsOf: original) == userImage)

            let reopened = try HistoryStore(directory: store.storageDirectory)
            for masks in [[mask], []] {
                let latest = try #require(reopened.fetchAll().first)
                let edit = HistoryEdit(entryID: row.id, sourceRevision: latest.sourceRevision)
                try reopened.beginEditing(edit)
                try reopened.prepareExport(edit)
                try reopened.publish(snapshot(masks), for: edit)
                try expectUnavailable(reopened, id: row.id, annotations: !masks.isEmpty, redactions: !masks.isEmpty)
            }
        }
    }

    @Test func cleanupFailureCannotRollBackDenial() throws {
        try withStore { store in
            let row = entry()
            let dir = try makeFolder(store, row)
            try store.insert(row)
            let edit = HistoryEdit(entryID: row.id)
            try store.beginEditing(edit)
            try store.prepareExport(edit)
            try store.publish(snapshot([mask]), for: edit)
            try store.prepareExport(edit)
            // A directory cannot be unlinked as a file. Cleanup must still attempt the JSON.
            let png = dir.appendingPathComponent("annotated.png")
            try FileManager.default.removeItem(at: png)
            try FileManager.default.createDirectory(at: png, withIntermediateDirectories: false)
            #expect(throws: POSIXError.self) { try store.publish(snapshot(), for: edit) }
            let reopened = try HistoryStore(directory: store.storageDirectory)
            try reopened.closeUnchanged(edit)
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("annotations.json").path))
            let stored = try #require(reopened.fetchAll().first)
            #expect(stored.agentState == .unavailable)
            #expect(stored.annotationFileName == nil && stored.annotationDigest == nil)
            #expect(throws: AgentReadError.unavailable) { try reopened.agentCapture(id: row.id, enabledSince: start) }
        }
    }

    @Test func rejectedInsertSkipsBothAgentFiles() throws {
        try withStore { store in
            let sequence = HistoryExportSequence()
            let first = entry()
            try makeFolder(store, first)
            try store.insert(first, exporting: snapshot([mask]), sequence: sequence)
            let second = entry()
            try makeFolder(store, second)
            try store.insert(second, exporting: snapshot(), sequence: sequence)
            try expectUnavailable(store, id: second.id, annotations: false, redactions: false)

            let upload = entry()
            let dir = try makeFolder(store, upload)
            for name in ["annotated.png", "annotations.json"] {
                try Data("old".utf8).write(to: dir.appendingPathComponent(name))
            }
            try store.insert(upload, exporting: snapshot([mask]), parent: HistoryEdit(entryID: second.id))
            try expectUnavailable(store, id: upload.id, annotations: true, redactions: true)
        }
    }

    @Test func deletionClearAndRetentionRemoveBothFiles() throws {
        try withStore { store in
            for operation in 0..<3 {
                let row = entry()
                let dir = try makeFolder(store, row)
                try store.insert(row, exporting: snapshot([mask]))
                switch operation {
                case 0: try store.delete(id: row.id)
                case 1: try HistoryCleanup.clearAll(store: store)
                default: try HistoryCleanup.enforce(store: store, retention: .oneWeek)
                }
                #expect(!FileManager.default.fileExists(atPath: dir.path))
                #expect(try store.count() == 0)
            }
        }
    }
}
