import Darwin
import Foundation
import GRDB
import SharedKit

extension HistoryStore {
    /// Called on the serial edit task. Encode once, outside the database queue.
    public func saveEditedImage(
        id: UUID, png: Data, thumbnail: Data, width: Int, height: Int,
        cloudURL: String?, edit: HistoryEdit?, snapshot: AnnotationSnapshot?
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            do {
                try await saveAttempt(id: id, png: png, thumbnail: thumbnail, width: width, height: height,
                                      cloudURL: cloudURL, edit: edit, snapshot: snapshot, deadline: deadline)
                return
            } catch SaveConflict.rowChanged {
                // Rebuild against the latest row, including its privacy state.
                guard ContinuousClock.now + .milliseconds(50) < deadline else { throw AgentReadError.unavailable }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private enum SaveConflict: Error { case rowChanged }

    private func saveAttempt(
        id: UUID, png: Data, thumbnail: Data, width: Int, height: Int,
        cloudURL: String?, edit: HistoryEdit?, snapshot: AnnotationSnapshot?, deadline: ContinuousClock.Instant
    ) async throws {
        let original = try await retryBusy(until: deadline) {
            try dbQueue.read { db in
                guard let row = try HistoryEntry.fetchOne(db, id: id) else { throw AgentReadError.notFound }
                return row
            }
        }
        guard original.captureMode != .recording, original.captureMode != .gif else { throw AgentReadError.unsupportedMode }
        var row = original
        row.imageWidth = width
        row.imageHeight = height
        row.fileSize = Int64(png.count)
        row.cloudURL = cloudURL
        row.cloudVersion = nil

        let folder = entriesDirectory.appending(path: id.uuidString)
        let (stage, lock) = try HistoryImageStage.create(in: entriesDirectory)
        defer { close(lock) }
        let staged = stage.image
        let fm = FileManager.default
        var holdsOriginal = false
        defer {
            if holdsOriginal { stage.preserveOriginal() }
            else { try? fm.removeItem(at: stage.directory) }
        }
        // Keep the old directory intact until the last step. Copying on APFS
        // clones the files, including any unrelated files owned by this entry.
        guard fm.fileExists(atPath: folder.appending(path: row.fullImageFileName).path) else {
            throw AgentReadError.missingImage
        }

        try fm.copyItem(at: folder, to: staged)
        try png.write(to: staged.appending(path: row.fullImageFileName), options: .atomic)
        try thumbnail.write(to: staged.appending(path: row.thumbnailFileName), options: .atomic)
        let annotated = staged.appending(path: "annotated.png")
        let annotations = staged.appending(path: "annotations.json")
        for file in [annotated, annotations] where fm.fileExists(atPath: file.path) {
            try fm.removeItem(at: file)
        }
        if let edit, let snapshot {
            guard edit.entryID == id else {
                throw AgentReadError.unavailable
            }
            row.prepareExport(edit)
            let publication = try Self.publication(snapshot, for: row, flattened: true)
            if let files = publication.files {
                try files.png.write(to: annotated)
                try files.json.write(to: annotations)
            }
            publication.apply(to: &row)
        } else {
            row.agentState = .unavailable
            row.annotationDigest = nil
            row.annotationFileName = nil
            row.restoreState = nil
        }
        let revision = UUID()
        row.sourceRevision = revision
        try stage.prepare(entry: id, revision: revision)
        let replacement = row
        try await retryBusy(until: deadline) {
            try dbQueue.writeWithoutTransaction { db in
                // Take the exclusive lock *before* replacing any visible file.
                // A busy reader therefore never sees a partial replacement.
                do {
                    try db.inTransaction(.exclusive) {
                        guard let current = try HistoryEntry.fetchOne(db, id: id) else { throw AgentReadError.notFound }
                        guard current == original else { throw SaveConflict.rowChanged }
                        try replacement.update(db)
                        try stage.swap(with: folder)
                        holdsOriginal = true
                        return .commit
                    }
                    holdsOriginal = false
                } catch {
                    if holdsOriginal {
                        try stage.swap(with: folder)
                        holdsOriginal = false
                    }
                    throw error
                }
            }
        }
    }

    private func retryBusy<T>(until deadline: ContinuousClock.Instant, _ work: () throws -> T) async throws -> T {
        var delay = Duration.milliseconds(100)
        while true {
            do { return try work() }
            // A read-only handle in this process can fail an exclusive lock
            // with IOERR_LOCK. Do not retry general I/O or encoding failures.
            catch let error as DatabaseError where error.resultCode == .SQLITE_BUSY
                || error.extendedResultCode == .SQLITE_IOERR_LOCK {
                guard ContinuousClock.now + delay < deadline else { throw error }
                try await Task.sleep(for: delay)
                delay = min(delay * 2, .milliseconds(400))
            }
        }
    }
}
