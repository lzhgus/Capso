import Foundation
import SharedKit

/// Exports into a hidden sibling folder and only moves the file into place once
/// complete, so a failed or cancelled export leaves an existing destination untouched.
///
/// A folder rather than a lone file: ImageIO and AVFoundation drop scratch files
/// next to their output and can leave them behind.
public enum ExportStaging {
    public static func write(
        to destination: URL,
        cleanup: @Sendable (URL) -> Void = { try? FileManager.default.removeItem(at: $0) },
        _ body: (URL) async throws -> Void
    ) async throws {
        let foreground = ForegroundMedia.backgroundExport ? nil : ForegroundMedia()
        defer { withExtendedLifetime(foreground) {} }
        let fileManager = FileManager.default
        let folder = destination.deletingLastPathComponent()
            .appendingPathComponent(".capso-export-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { cleanup(folder) }

        let fileExtension = destination.pathExtension.isEmpty ? "tmp" : destination.pathExtension
        let stagingURL = folder.appendingPathComponent("export.\(fileExtension)")
        try await body(stagingURL)
        if Task.isCancelled { throw ExportError.cancelled }

        if fileManager.fileExists(atPath: destination.path(percentEncoded: false)) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: stagingURL)
        } else {
            try fileManager.moveItem(at: stagingURL, to: destination)
        }
    }
}
