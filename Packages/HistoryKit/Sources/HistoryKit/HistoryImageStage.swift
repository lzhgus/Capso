import Darwin
import Foundation
import GRDB
import OSLog

/// Lock the container, not its contents: the latter change places at commit.
struct HistoryImageStage {
    let directory: URL
    var image: URL { directory.appending(path: "image") }
    private var receipt: URL { directory.appending(path: "prepared.json") }

    private struct Prepared: Codable {
        let entry: UUID
        let revision: UUID
        let inode: UInt64
    }

    private static func lock(_ directory: URL, wait: Bool) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    /// Hold the parent lock only across creation and locking, never while saving.
    static func create(in root: URL) throws -> (stage: Self, lock: Int32) {
        let parent = try lock(root, wait: true)
        defer { close(parent) }
        let path = root.appending(path: ".save-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return (Self(directory: path), try lock(path, wait: false))
    }

    private static func inode(_ url: URL) throws -> UInt64? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return UInt64(info.st_ino)
    }

    // After a crash, the inode tells us whether the exchange happened.
    // The revision tells us whether SQLite committed that particular exchange.
    func prepare(entry: UUID, revision: UUID) throws {
        guard let inode = try Self.inode(image) else { throw POSIXError(.ENOENT) }
        let prepared = Prepared(entry: entry, revision: revision, inode: inode)
        try JSONEncoder().encode(prepared).write(to: receipt, options: .atomic)
    }

    func swap(with folder: URL) throws {
        guard renamex_np(folder.path, image.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func preserveOriginal() {
        guard !directory.lastPathComponent.hasPrefix(".recovery-") else { return }
        let backup = directory.deletingLastPathComponent().appending(path: ".recovery-" + UUID().uuidString)
        let retained = rename(directory.path, backup.path) == 0 ? backup : directory
        Logger(subsystem: "com.awesomemacapps.capso", category: "History")
            .error("History image recovery required in \(retained.lastPathComponent, privacy: .public)")
    }

    enum Cleanup {
        case startup
        case deleted(Set<UUID>)
        case all
    }

    private func shouldRemove(in store: HistoryStore, for action: Cleanup) throws -> Bool {
        if case .all = action { return true }
        let prepared: Prepared
        do {
            prepared = try JSONDecoder().decode(Prepared.self, from: Data(contentsOf: receipt))
        } catch {
            guard case .startup = action else { return false }
            // A save cannot swap directories until its receipt has been written.
            if let error = error as? CocoaError, error.code == .fileReadNoSuchFile {
                if directory.lastPathComponent.hasPrefix(".save-") { return true }
            } else if !(error is DecodingError) {
                throw error
            }
            let values = try directory.resourceValues(forKeys: [.contentModificationDateKey])
            if let date = values.contentModificationDate, date.timeIntervalSinceNow < -30 * 86400 {
                return true
            }
            preserveOriginal()
            return false
        }
        if case .deleted(let ids) = action { return ids.contains(prepared.entry) }

        let folder = store.entriesDirectory.appending(path: prepared.entry.uuidString)
        return try store.dbQueue.write { db in
            guard let row = try HistoryEntry.fetchOne(db, id: prepared.entry),
                  row.sourceRevision != prepared.revision else { return true }
            let staged = try Self.inode(image)
            if staged == prepared.inode { return true }
            // Moving history to another volume can invalidate both inode comparisons.
            // Keep a possible original until its entry is explicitly removed.
            guard staged != nil, try Self.inode(folder) == prepared.inode else {
                preserveOriginal()
                return false
            }
            do { try swap(with: folder) }
            catch {
                preserveOriginal()
                throw error
            }
            return true
        }
    }

    static func clean(in store: HistoryStore, for action: Cleanup = .startup) {
        if case .deleted(let ids) = action, ids.isEmpty { return }
        let root = store.entriesDirectory
        let fm = FileManager.default
        let log = Logger(subsystem: "com.awesomemacapps.capso", category: "History")
        let names: [String]
        do { names = try fm.contentsOfDirectory(atPath: root.path) }
        catch {
            log.error("Could not list history save directories")
            return
        }
        for name in names where name.hasPrefix(".save-") || name.hasPrefix(".recovery-") {
            let path = root.appending(path: name)
            do {
                let fd: Int32
                do {
                    let parent = try lock(root, wait: true)
                    defer { close(parent) }
                    fd = try lock(path, wait: false)
                } catch let error as POSIXError where [.EAGAIN, .ENOENT, .ENOTDIR, .ELOOP].contains(error.code) {
                    continue
                }
                defer { close(fd) }
                if try Self(directory: path).shouldRemove(in: store, for: action) {
                    try fm.removeItem(at: path)
                }
            } catch {
                log.error("Could not clean history save directory \(name, privacy: .public)")
            }
        }
    }
}
