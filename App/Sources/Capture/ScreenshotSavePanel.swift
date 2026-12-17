import AppKit
import SharedKit

/// "Save As…" for screenshots: the user picks the name and folder each time.
@MainActor
enum ScreenshotSavePanel {
    /// Calls `completion` with the written file, or nil when the user cancels
    /// or the write fails. Returns before the panel is shown; encoding and
    /// atomic disk write run on a background thread.
    static func save(
        _ image: CGImage,
        output: ScreenshotOutputOptions,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String,
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        save(
            image,
            output: output,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: template,
            presentation: .live,
            writesAsynchronously: true,
            completion: completion
        )
    }

    static func save(
        _ image: CGImage,
        output: ScreenshotOutputOptions,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String,
        presentation: SavePanelPresentation,
        writesAsynchronously: Bool = false,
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

        presentation.present(panel) { url in
            guard let url else {
                completion(nil)
                return
            }

            if writesAsynchronously {
                Task { @MainActor in
                    let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                        do {
                            return .success(try encodeAndWrite(image, output: output, to: url))
                        } catch {
                            return .failure(error)
                        }
                    }.value
                    switch result {
                    case .success(let writtenURL):
                        completion(writtenURL)
                    case .failure(let error):
                        NSAlert(error: error).runModal()
                        completion(nil)
                    }
                }
            } else {
                do {
                    completion(try encodeAndWrite(image, output: output, to: url))
                } catch {
                    NSAlert(error: error).runModal()
                    completion(nil)
                }
            }
        }
    }

    nonisolated private static func encodeAndWrite(
        _ image: CGImage,
        output: ScreenshotOutputOptions,
        to url: URL
    ) throws -> URL {
        guard let data = ImageEncoders.default.encode(
            image, format: output.format, quality: output.quality
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url, options: .atomic)
        return url
    }
}
