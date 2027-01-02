import Foundation

/// A user recording stays in InProgress until its next owner accepts it.
public struct RecordingSave: Sendable {
    public enum Exit: Sendable { case history, preview, editor, delete, restart, discardPreview }
    public let video: URL
    public let cursor: URL?
    public let camera: URL?

    public init(video: URL, cursor: URL? = nil, camera: URL? = nil) {
        self.video = video
        self.cursor = cursor
        self.camera = camera
    }

    @discardableResult
    public func finish(_ exit: Exit, historyVideo: URL? = nil, defaults: UserDefaults = .standard) -> Bool {
        if exit == .history {
            guard let historyVideo else { return false }
            let directory = historyVideo.deletingLastPathComponent()
            var expected = [historyVideo]
            if cursor != nil { expected.append(directory.appendingPathComponent("cursor.json")) }
            if camera != nil { expected.append(directory.appendingPathComponent("camera.mov")) }
            guard expected.allSatisfy(Self.regularFile) else { return false }
            unlink(marker(in: directory).path)
        }
        markDelivered()
        InterruptedRecording.forget(video, defaults: defaults)
        return true
    }

    // Completed sources stay in InProgress while an editor, preview or export is using them.
    // Without this receipt a lost preferences write is indistinguishable from a finished save.
    private static let receipt = "com.awesomemacapps.capso.recording-delivered"

    private func markDelivered() {
        for file in [video, camera].compactMap({ $0 }) where Self.regularFile(file) {
            var byte: UInt8 = 1
            _ = setxattr(file.path, Self.receipt, &byte, 1, 0, XATTR_NOFOLLOW)
        }
    }

    static func wasDelivered(_ file: URL) -> Bool {
        var byte: UInt8 = 0
        return getxattr(file.path, receipt, &byte, 1, 0, XATTR_NOFOLLOW) == 1 && byte == 1
    }

    static func regularFile(_ file: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular
    }

    // Created only inside a freshly created history entry, never an existing folder.
    private func marker(in directory: URL) -> URL {
        directory.appendingPathComponent(".capso-copying-" + video.lastPathComponent)
    }

    public func beginCopy(in directory: URL) throws {
        try Data().write(to: marker(in: directory), options: .withoutOverwriting)
    }

    fileprivate func removeInterruptedCopy(in directory: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path),
              try fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else { return }
        let flag = marker(in: directory)
        guard Self.regularFile(flag) else { return }
        var names = [flag.lastPathComponent, video.lastPathComponent, "recording.json", "thumbnail.jpg"]
        if cursor != nil { names.append("cursor.json") }
        if camera != nil { names.append("camera.mov") }
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        guard files.allSatisfy({ names.contains($0.lastPathComponent) && Self.regularFile($0) }) else { return }
        // Never recursively remove a directory. Leave anything that arrived after enumeration.
        for file in files where file.lastPathComponent != flag.lastPathComponent {
            if unlink(file.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        if unlink(flag.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        rmdir(directory.path)
    }
}

extension InterruptedRecording {
    public var save: RecordingSave { RecordingSave(video: videoURL, cursor: cursorTelemetryURL, camera: cameraVideoURL) }

    /// Consult the index before touching a previous attempt. The caller uses a fresh ID for retries.
    public func needsInsert(entries: URL, defaults: UserDefaults = .standard,
                            contains: (UUID) throws -> Bool) throws -> Bool {
        guard let entryID else { return true }
        let directory = entries.appendingPathComponent(entryID.uuidString, isDirectory: true)
        if try contains(entryID) {
            // An indexed entry owns its ID and its edits. Restore only absent media.
            let fm = FileManager.default
            if !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            guard try fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory
            else { throw CocoaError(.fileWriteNoPermission) }
            let movie = directory.appendingPathComponent(videoURL.lastPathComponent)
            for (source, name) in [(videoURL, videoURL.lastPathComponent), (cursorTelemetryURL, "cursor.json"),
                                   (cameraVideoURL, "camera.mov")] {
                guard let source else { continue }
                let target = directory.appendingPathComponent(name)
                if RecordingSave.regularFile(target) { continue }
                guard RecordingSave.regularFile(source) else { throw CocoaError(.fileReadNoSuchFile) }
                // Publish a complete file even if interrupted during a multi-gigabyte copy.
                let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                         appropriateFor: directory, create: true)
                defer { try? fm.removeItem(at: staging) }
                let temporary = staging.appendingPathComponent(name)
                try fm.copyItem(at: source, to: temporary)
                try fm.moveItem(at: temporary, to: target)
            }
            guard save.finish(.history, historyVideo: movie, defaults: defaults) else {
                throw CocoaError(.fileReadUnknown)
            }
            return false
        }
        try save.removeInterruptedCopy(in: directory)
        return true
    }

    /// A failed move must leave the pending item and its source together.
    public func handOffOriginal(to folder: URL, includeCamera: Bool = false,
                                defaults: UserDefaults = .standard) throws -> URL? {
        let source = RecordingSave(video: videoURL, camera: includeCamera ? cameraVideoURL : nil)
        let moved = try source.moveOriginal(to: folder)
        Self.forget(videoURL, defaults: defaults)
        return moved
    }

    static func emptyMovie(_ url: URL) throws -> Bool {
        guard RecordingSave.regularFile(url),
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 4096 else { return false }
        return headerOnly(try Data(contentsOf: url))
    }

    private static func headerOnly(_ data: Data) -> Bool {
        var rest = data[...]
        while !rest.isEmpty {
            guard rest.count >= 8 else { return false }
            let size = rest.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            let type = String(decoding: rest.dropFirst(4).prefix(4), as: UTF8.self)
            guard (8...rest.count).contains(size),
                  ["ftyp", "moov", "free", "wide"].contains(type) || (type == "mdat" && size == 8)
            else { return false }
            rest = rest.dropFirst(size)
        }
        return true
    }
}

extension RecordingSave {
    /// History is off. Publish a movie and its separate camera together without replacing an earlier export.
    @MainActor
    public func exportRecoveredMovie(to destination: URL, defaults: UserDefaults = .standard,
                                     export: (URL) async -> Bool) async -> URL? {
        let fm = FileManager.default
        let base = destination.deletingPathExtension()
        var output = destination
        var suffix = 2
        var companion: URL { output.deletingPathExtension().appendingPathExtension("camera.mov") }
        while fm.fileExists(atPath: output.path) || (camera != nil && fm.fileExists(atPath: companion.path)) {
            output = base.deletingLastPathComponent().appendingPathComponent("\(base.lastPathComponent) \(suffix).mp4")
            suffix += 1
        }
        do {
            if let camera {
                try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: camera, to: companion)
            }
            guard await export(output), Self.regularFile(output) else {
                if camera != nil { try? fm.removeItem(at: companion) }
                return nil
            }
            markDelivered()
            InterruptedRecording.forget(video, defaults: defaults)
            return output
        } catch { return nil }
    }
}

extension InterruptedRecording {
    public enum RecoveryDestination: Equatable { case exported(URL), original(URL) }
    @MainActor
    public func recoverToFolder(_ destination: URL, includeCamera: Bool = true, defaults: UserDefaults = .standard,
                                export: (URL) async -> Bool) async -> RecoveryDestination? {
        let save = RecordingSave(video: videoURL, camera: includeCamera ? cameraVideoURL : nil)
        if !deliverOriginal {
            if let url = await save.exportRecoveredMovie(to: destination, defaults: defaults, export: export) {
                return .exported(url)
            }
            // If the export volume is offline, retry the move, not the entire transcode.
            Self.requireOriginal(videoURL, defaults: defaults)
        }
        let folder = destination.deletingLastPathComponent()
        guard let moved = try? handOffOriginal(to: folder, includeCamera: includeCamera, defaults: defaults) else { return nil }
        return .original(moved)
    }
}

extension RecordingSave {
    /// Never replace a user file. A failed transfer keeps the original available for another launch.
    func moveOriginal(to folder: URL) throws -> URL? {
        let fm = FileManager.default
        guard Self.regularFile(video) else { throw CocoaError(.fileReadNoSuchFile) }
        if try InterruptedRecording.emptyMovie(video) {
            try fm.removeItem(at: video)
            return nil
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = video.deletingPathExtension().lastPathComponent
        var output = folder.appendingPathComponent(video.lastPathComponent)
        var companion: URL { output.deletingPathExtension().appendingPathExtension("camera.mov") }
        var suffix = 2
        while fm.fileExists(atPath: output.path) || (camera != nil && fm.fileExists(atPath: companion.path)) {
            output = folder.appendingPathComponent("\(base) \(suffix).mov")
            suffix += 1
        }
        if let camera { try fm.copyItem(at: camera, to: companion) }
        do {
            try fm.moveItem(at: video, to: output)
        } catch {
            if camera != nil { try? fm.removeItem(at: companion) }
            throw error
        }
        markDelivered()
        return output
    }

    @MainActor
    public func insertWithRetry(entryID: UUID = UUID(), defaults: UserDefaults = .standard,
                                prepareRetry: (InterruptedRecording) throws -> Bool,
                                insert: (UUID) async -> URL?) async -> UUID? {
        for id in [entryID, UUID()] {
            InterruptedRecording.associate(video, with: id, defaults: defaults)
            if finish(.history, historyVideo: await insert(id), defaults: defaults) { return id }
            guard id == entryID,
                  let item = InterruptedRecording.pendingRecordings(defaults: defaults).first(where: { $0.entryID == id }),
                  let retry = try? prepareRetry(item) else { return nil }
            if !retry { return id }
        }
        return nil
    }
}
