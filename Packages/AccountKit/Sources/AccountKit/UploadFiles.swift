import CryptoKit
import Darwin
import Foundation

struct UploadSource: Sendable {
    typealias Write = @Sendable (FileHandle, Data) throws -> Void
    let write: Write
    let url: URL
    let identity: String
    let size: Int64
    let modified: Int64
    let generation: String
    private let changed: Int64

    init(_ url: URL, write: @escaping Write = { try $0.write(contentsOf: $1) }) throws {
        self.write = write
        var info = stat()
        guard url.isFileURL, stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0 else { throw UploadError.sourceUnavailable }
        self.url = url
        size = info.st_size
        modified = Self.nanoseconds(info.st_mtimespec)
        changed = Self.nanoseconds(info.st_ctimespec)
        // Read uncached metadata. A content generation survives renames on
        // supported volumes and also catches edits that restore the old mtime.
        let values = try? URL(filePath: url.path).resourceValues(forKeys: [.generationIdentifierKey])
        if let data = values?.generationIdentifier as? Data {
            generation = data.base64EncodedString()
        } else {
            generation = "ctime:\(changed)"
        }
        // Moving the same file preserves this identity. A copy gets a fresh upload.
        identity = "\(info.st_dev)-\(info.st_ino)-\(Self.nanoseconds(info.st_birthtimespec))"
    }

    private static func nanoseconds(_ t: timespec) -> Int64 {
        Int64(t.tv_sec) * 1_000_000_000 + Int64(t.tv_nsec)
    }

    func validate() throws {
        guard let current = try? Self(url), current.identity == identity,
              current.modified == modified, current.changed == changed, current.generation == generation,
              current.size == size else { throw UploadError.sourceChanged }
    }

    func slice(offset: Int64, bytes: Int64, into target: URL) throws {
        try validate()
        do {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            try input.seek(toOffset: UInt64(offset))
            try Data().write(to: target, options: .withoutOverwriting)
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var remaining = bytes
            while remaining > 0 {
                try Task.checkCancellation()
                try autoreleasepool {
                    guard let chunk = try input.read(upToCount: Int(min(remaining, 256 * 1024))),
                          !chunk.isEmpty else { throw UploadError.sourceChanged }
                    try write(output, chunk)
                    remaining -= Int64(chunk.count)
                }
            }
            try output.close()
            try validate()
        } catch {
            try Task.checkCancellation()
            try validate()
            throw UploadFiles.failure(error)
        }
    }
}

struct UploadRecord: Codable, Sendable {
    enum Phase: String, Codable { case starting, open, completing, cancelling }
    let id: UUID
    let created: Date
    let identity: String
    let bytes: Int64
    let modified: Int64
    let generation: String
    let type: String
    var history: UploadHistory?
    // Drafts need a label too, even when there is no history row to attach.
    var editedImage: Bool?
    // Only for non-resumable staging copies. Older journals and durable
    // sources have no marker and keep their normal resume semantics.
    var temporaryWorkspace: UUID?
    var cancellationRequested: Bool?
    var phase = Phase.starting
    var tags: [Int: String] = [:]

    // Describe the uploaded snapshot, never the current contents of the history entry.
    func result(link: URL, cancelled: Bool = false) -> UploadResult {
        let kind: UploadResult.Kind
        switch type {
        case "image/gif": kind = .gif
        case "video/mp4", "video/quicktime":
            switch history?.version {
            case "raw": kind = .originalRecording
            case nil, "", "unreadable": kind = .recording
            default: kind = .editedRecording
            }
        default:
            switch editedImage {
            case true: kind = .editedScreenshot
            case false: kind = .originalScreenshot
            case nil: kind = .screenshot
            }
        }
        return UploadResult(kind: kind, bytes: bytes, id: id, link: link, history: history,
                            cancellationRequested: cancelled || cancellationRequested == true)
    }

    func matches(_ source: UploadSource, type: String) -> Bool {
        self.type == type && identity == source.identity && bytes == source.size &&
            modified == source.modified && generation == source.generation
    }
}

private final class DirectoryLock: Sendable {
    let fd: Int32

    init?(_ url: URL, mode: Int32 = LOCK_EX) {
        let handle = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard handle >= 0 else { return nil }
        guard flock(handle, mode | LOCK_NB) == 0 else { close(handle); return nil }
        fd = handle
    }

    deinit { close(fd) }
}

private func excludeFromBackup(_ directory: URL) throws {
    var url = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try url.setResourceValues(values)
}

struct UploadFiles: Sendable {
    let root: URL
    private var lease: DirectoryLock?

    init(root: URL) { self.root = root }

    // Keep the account directory in use through the last journal write,
    // including a deferred cancellation after the upload has returned.
    func inUse() throws -> Self {
        guard let lock = DirectoryLock(root, mode: LOCK_SH) else { throw UploadError.busy }
        var files = self
        files.lease = lock
        return files
    }

    static func location(bundleID: String, server: URL) -> URL {
        let namespace = SHA256.hash(data: Data(server.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory.appending(path: bundleID).appending(path: "Uploads").appending(path: namespace)
    }

    static func failure(_ error: Error) -> UploadError {
        let e = error as NSError
        if (e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError) ||
            (e.domain == NSPOSIXErrorDomain && e.code == ENOSPC) { return .diskFull }
        return .localStorage
    }

    func prepare() throws {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var info = stat()
            guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw UploadError.localStorage
            }
            try excludeFromBackup(root)
        } catch { throw Self.failure(error) }
    }

    func records(now: Date, expiredOnly: Bool = false) throws -> [UploadRecord] {
        // A second transfer may read atomic records but cannot prune live journals.
        let exclusive = DirectoryLock(root)
        if expiredOnly && exclusive == nil { return [] }
        defer { withExtendedLifetime(exclusive) {} }
        do {
            return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).compactMap { url in
                var info = stat()
                guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      url.lastPathComponent == id.uuidString + ".json",
                      lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
                guard let data = try? Data(contentsOf: url),
                      let item = try? JSONDecoder().decode(UploadRecord.self, from: data), item.id == id else {
                    if exclusive != nil { unlink(url.path) }
                    return nil
                }
                guard now.timeIntervalSince(item.created) < UploadAPI.lifetime else {
                    if exclusive != nil { unlink(url.path) }
                    return nil
                }
                return expiredOnly ? nil : item
            }
        } catch { throw Self.failure(error) }
    }

    private func path(_ id: UUID) -> URL { root.appending(path: id.uuidString + ".json") }

    func save(_ item: UploadRecord) throws {
        do { try JSONEncoder().encode(item).write(to: path(item.id), options: .atomic) }
        catch { throw Self.failure(error) }
    }

    func remove(_ id: UUID) { unlink(path(id).path) }
}

/// A directory lock lives as long as its transfer. A crash releases the lock,
/// so the next transfer can remove abandoned slices without consulting PIDs.
final class UploadWorkspace: Sendable {
    let id = UUID()
    let directory: URL
    private let lock: DirectoryLock

    // A live workspace is protected by its directory lock. A failed stat
    // (other than absence) is not proof that its owner has gone away.
    static func isGone(_ id: UUID, in root: URL) -> Bool {
        var info = stat()
        return lstat(root.appending(path: id.uuidString + ".parts").path, &info) == -1 && errno == ENOENT
    }

    private static func removeAbandonedParts(in root: URL) throws {
        let manager = FileManager.default
        for url in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  url.lastPathComponent == id.uuidString + ".parts",
                  let lock = DirectoryLock(url) else { continue }
            try withExtendedLifetime(lock) { try manager.removeItem(at: url) }
        }
    }

    static func cleanup(root: URL, now: Date) {
        guard let parent = DirectoryLock(root) else { return }
        withExtendedLifetime(parent) {
            try? removeAbandonedParts(in: root)
        }
        guard let accounts = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for url in accounts {
            guard let id = UUID(uuidString: url.lastPathComponent), url.lastPathComponent == id.uuidString else { continue }
            _ = try? UploadFiles(root: url).records(now: now, expiredOnly: true)
        }
    }

    init(root: URL) throws {
        guard let parent = DirectoryLock(root) else { throw UploadError.busy }
        defer { withExtendedLifetime(parent) {} }
        let path = root.appending(path: id.uuidString + ".parts")
        let manager = FileManager.default
        do {
            try Self.removeAbandonedParts(in: root)
            try manager.createDirectory(at: path, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
            do {
                try excludeFromBackup(path)
                guard let lock = DirectoryLock(path) else { throw UploadError.localStorage }
                self.directory = path
                self.lock = lock
            } catch {
                try? manager.removeItem(at: path)
                throw error
            }
        } catch { throw UploadFiles.failure(error) }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}
