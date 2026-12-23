import AppKit
import SharedKit
import UniformTypeIdentifiers

/// "Save As…" for screenshots: the user picks the name and folder each time.
@MainActor
enum ScreenshotSavePanel {
    /// Calls `completion` with the written file, or nil when the user cancels
    /// or the write fails. Returns before the panel is shown; see
    /// `SavePanelPresentation`.
    static func save(
        _ image: CGImage,
        output: ScreenshotOutputOptions,
        pixelScale: CGFloat = 1,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String,
        presentation: SavePanelPresentation = .live,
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
        let formats = ScreenshotOutputFormat.allCases.filter { $0 == output.format || $0.isAvailable }
        panel.allowedContentTypes = formats.map(\.fileFormat.contentType)
        panel.showsContentTypes = true
        panel.currentContentType = fileFormat.contentType
        panel.canCreateDirectories = true

        presentation.present(panel) { url in
            guard let url else {
                completion(nil)
                return
            }
            // A typed extension can differ from the selection. Match the final filename.
            let format = FileFormat(pathExtension: url.pathExtension).flatMap(ScreenshotOutputFormat.init)
                ?? formats.first { $0.fileFormat.contentType == panel.currentContentType }
                ?? output.format
            let options = ScreenshotOutputOptions(format: format, quality: output.quality)
            completion(write(image, output: options, pixelScale: pixelScale, to: url))
        }
    }

    private static func write(
        _ image: CGImage,
        output: ScreenshotOutputOptions,
        pixelScale: CGFloat,
        to url: URL
    ) -> URL? {
        do {
            guard let data = ImageEncoders.default.encode(
                image, format: output.format, quality: output.quality, pixelScale: pixelScale
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try data.write(to: url)
            return url
        } catch {
            NSAlert(error: error).runModal()
            return nil
        }
    }
}
