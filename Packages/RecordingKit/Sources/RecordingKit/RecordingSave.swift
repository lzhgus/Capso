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
        InterruptedRecording.forget(video, defaults: defaults)
        return true
    }

    private static func regularFile(_ file: URL) -> Bool {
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
            save.finish(.history, historyVideo: directory.appendingPathComponent(videoURL.lastPathComponent),
                        defaults: defaults)
            return false
        }
        try save.removeInterruptedCopy(in: directory)
        return true
    }

    /// Only discard a demonstrably empty movie. Even small unknown files go back to the user.
    @discardableResult
    public func moveUnreadable(to destination: URL, defaults: UserDefaults = .standard) throws -> Bool {
        let fm = FileManager.default
        let size = try videoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if let size, size <= 4096, Self.headerOnly(try Data(contentsOf: videoURL)) {
            try fm.removeItem(at: videoURL)
            Self.forget(videoURL, defaults: defaults)
            return false
        }
        try fm.moveItem(at: videoURL, to: destination)
        Self.forget(videoURL, defaults: defaults)
        return true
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
            InterruptedRecording.forget(video, defaults: defaults)
            return output
        } catch { return nil }
    }
}
