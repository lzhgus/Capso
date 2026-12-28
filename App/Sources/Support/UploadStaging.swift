import Darwin
import Foundation

/// Each transfer owns a private directory. A crash releases its lock, while
/// another running instance keeps its files even if no stream is open.
final class UploadStaging: Sendable {
    static let root = FileManager.default.temporaryDirectory.appending(path: "capso-upload-staging")
    let directory: URL
    private let descriptor: Int32

    private static func lock(_ directory: URL, blocking: Bool) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        guard flock(fd, blocking ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw POSIXError(.EBUSY)
        }
        return fd
    }

    init(root: URL = UploadStaging.root) throws {
        let manager = FileManager.default
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: permissions)
        // Cover the gap between creation and locking. The sweeper only tries nonblocking locks.
        let parent = try Self.lock(root, blocking: true)
        defer { close(parent) }
        let path = root.appending(path: UUID().uuidString + ".upload")
        try manager.createDirectory(at: path, withIntermediateDirectories: false, attributes: permissions)
        do {
            descriptor = try Self.lock(path, blocking: false)
            directory = path
        } catch {
            try? manager.removeItem(at: path)
            throw error
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
        close(descriptor)
    }

    static func removeAbandoned(in root: URL = UploadStaging.root) {
        guard let parent = try? lock(root, blocking: false) else { return }
        let candidates: [URL]
        do {
            defer { close(parent) }
            candidates = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        } catch { return }
        for path in candidates {
            guard let id = UUID(uuidString: path.deletingPathExtension().lastPathComponent),
                  path.lastPathComponent == id.uuidString + ".upload",
                  let descriptor = try? lock(path, blocking: false) else { continue }
            defer { close(descriptor) }
            try? FileManager.default.removeItem(at: path)
        }
    }
}
