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
            #expect(try store.agentCapture(id: row.id, enabledSince: start).imageURL.lastPathComponent == "capture.png")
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
            try store.replaceSource(id: row.id, width: 10, height: 10, fileSize: 1, cloudURL: nil)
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
                try store.replaceSource(id: row.id, width: width - 2, height: 10, fileSize: 1, cloudURL: nil)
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
            #expect(try store.agentCapture(id: row.id, enabledSince: start).annotations.isEmpty)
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
            try store.replaceSource(id: row.id, width: 10, height: 10, fileSize: Int64(userImage.count), cloudURL: nil)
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
