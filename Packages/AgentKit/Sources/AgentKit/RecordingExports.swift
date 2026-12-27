import Foundation

/// Only the final MP4 is visible at its stable path. Every attempt gets its own
/// directory so a cancelled writer cannot overwrite the next attempt.
@MainActor
final class RecordingExports {
    private let directory: URL
    private let files = FileManager.default
    private var delivered: Set<UUID> = []
    private var cleanup: Task<Void, Never>?
    private let now: () -> Date
    private static let lifetime: TimeInterval = 24 * 60 * 60

    init(directory: URL, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
        sweep(startup: true)
    }

    private func destination(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".mp4")
    }

    private func isDirectory(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        return values?.isSymbolicLink == false && values?.isDirectory == true
    }

    private var hasExportDirectory: Bool {
        isDirectory(directory.deletingLastPathComponent()) && isDirectory(directory)
    }

    func stage() throws -> URL {
        let folder = directory.appendingPathComponent(".job-" + UUID().uuidString, isDirectory: true)
        for url in [directory.deletingLastPathComponent(), directory, folder] {
            try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard isDirectory(url) else { throw AgentFailure.storage }
        }
        return folder.appendingPathComponent("video.mp4")
    }

    func publish(_ stage: URL, id: UUID) throws -> URL {
        guard hasExportDirectory, isDirectory(stage.deletingLastPathComponent()) else { throw AgentFailure.storage }
        let attributes = try files.attributesOfItem(atPath: stage.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue > 0 else { throw AgentFailure.storage }
        let url = destination(id)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stage.path)
        try files.moveItem(at: stage, to: url)
        delivered.insert(id)
        discard(stage)
        return url
    }

    func discard(_ stage: URL) {
        guard hasExportDirectory else { return }
        try? files.removeItem(at: stage.deletingLastPathComponent())
    }

    func endAccess(_ id: UUID) {
        guard delivered.remove(id) != nil, hasExportDirectory else { return }
        try? files.setAttributes([.modificationDate: now()], ofItemAtPath: destination(id).path)
        sweep()
    }

    func delete(_ id: UUID?) {
        guard hasExportDirectory else { return }
        if let id {
            delivered.remove(id)
            try? files.removeItem(at: destination(id))
        } else {
            delivered.removeAll()
            sweep(startup: true, deleteAll: true)
        }
    }

    func sweep(startup: Bool = false, deleteAll: Bool = false) {
        cleanup?.cancel()
        guard hasExportDirectory, let children = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let instant = now()
        var next: TimeInterval?
        for url in children {
            if startup, url.lastPathComponent.hasPrefix(".job-"),
               UUID(uuidString: String(url.lastPathComponent.dropFirst(5))) != nil {
                try? files.removeItem(at: url)
                continue
            }
            guard url.pathExtension == "mp4", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  !delivered.contains(id),
                  let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            let remaining = Self.lifetime + modified.timeIntervalSince(instant)
            if deleteAll || remaining <= 0 { try? files.removeItem(at: url) }
            else { next = min(remaining, next ?? remaining) }
        }
        if let next {
            cleanup = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(next)) } catch { return }
                self?.sweep()
            }
        }
    }
}
