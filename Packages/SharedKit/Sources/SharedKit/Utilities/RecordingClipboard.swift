import AppKit

public enum RecordingClipboard {
    /// Clipboard exports may still be read after a card is dismissed. Keep
    /// recent exports and any files referenced by the clipboard or live cards.
    public static func pruneStaleExports(
        in directory: URL,
        preserving liveFiles: Set<URL>,
        pasteboard: NSPasteboard = .general,
        now: Date = Date()
    ) {
        let clipboardFiles = pasteboard.pasteboardItems?.compactMap {
            $0.string(forType: .fileURL).flatMap(URL.init(string:))?.standardizedFileURL
        } ?? []
        let preserved = liveFiles.union(clipboardFiles)
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for file in files where file.lastPathComponent.hasPrefix("capso_clipboard_") &&
            !preserved.contains(file.standardizedFileURL) {
            guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Copies a finished recording as a file URL so it can be pasted into apps
    /// that accept video or GIF attachments.
    @discardableResult
    public static func copy(
        fileURL: URL,
        cleaningDirectory directory: URL? = nil,
        fileManager: FileManager = .default,
        pasteboard: NSPasteboard = .general,
        write: ((NSPasteboard, URL) -> Bool)? = nil
    ) -> Bool {
        guard fileURL.isFileURL,
              fileManager.isReadableFile(atPath: fileURL.path) else {
            return false
        }

        let wrote: Bool
        if let write {
            wrote = write(pasteboard, fileURL)
        } else {
            pasteboard.clearContents()
            wrote = pasteboard.writeObjects([fileURL as NSURL])
        }
        guard wrote else {
            try? fileManager.removeItem(at: fileURL)
            return false
        }

        if let directory,
           let files = try? fileManager.contentsOfDirectory(
               at: directory,
               includingPropertiesForKeys: nil
           ) {
            let currentURL = fileURL.resolvingSymlinksInPath()
            for staleURL in files
            where staleURL.resolvingSymlinksInPath() != currentURL {
                try? fileManager.removeItem(at: staleURL)
            }
        }
        return true
    }
}
