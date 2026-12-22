import AppKit
import SharedKit

/// "Save As…" for screenshots: the user picks the name and folder each time.
@MainActor
enum ScreenshotSavePanel {
    /// Each accepted panel request has one outcome. Success and cancellation
    /// call completion with the written file or nil. A failed write calls
    /// onFailure with the chosen destination, or shows an alert and completes
    /// with nil if no error handler was supplied. Pending panels suppress new requests.
    static func save(
        _ image: CGImage,
        output: ScreenshotOutputOptions,
        pixelScale: CGFloat = 1,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String,
        presentation: SavePanelPresentation = .live,
        retrying destination: URL? = nil,
        onFailure: (@MainActor (Error, URL) -> Void)? = nil,
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        let fileFormat = output.format.fileFormat
        let panel = NSSavePanel()
        panel.nameFieldStringValue = FileNaming.generateFileName(
            for: .screenshot,
            format: fileFormat,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: template
        )
        panel.allowedContentTypes = [fileFormat.contentType]
        panel.canCreateDirectories = true

        presentation.present(panel, retrying: destination) { url in
            guard let url else {
                completion(nil)
                return
            }

            Task { @MainActor in
                do {
                    let written = try await Task.detached(priority: .userInitiated) {
                        try encodeAndWrite(image, output: output, pixelScale: pixelScale, to: url)
                    }.value
                    completion(written)
                } catch {
                    if let onFailure {
                        onFailure(error, url)
                    } else {
                        NSAlert(error: error).runModal()
                        completion(nil)
                    }
                }
            }
        }
    }

    nonisolated private static func encodeAndWrite(
        _ image: CGImage,
        output: ScreenshotOutputOptions,
        pixelScale: CGFloat,
        to url: URL
    ) throws -> URL {
        guard let data = ImageEncoders.default.encode(
            image, format: output.format, quality: output.quality, pixelScale: pixelScale
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url, options: .atomic)
        return url
    }
}
