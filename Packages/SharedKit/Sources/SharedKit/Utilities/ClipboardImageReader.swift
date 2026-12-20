import AppKit
import CoreGraphics
import ImageIO

public enum ClipboardImageReader {
    private static let supportedDataTypes: [NSPasteboard.PasteboardType] = [
        .png,
        NSPasteboard.PasteboardType("public.jpeg"),
        NSPasteboard.PasteboardType("public.heic"),
        .tiff,
    ]

    public static func image(from pasteboard: NSPasteboard = .general) -> CGImage? {
        fileURLImage(from: pasteboard)
            ?? objectImage(from: pasteboard)
            ?? dataImage(from: pasteboard)
    }

    /// Snapshots file URLs / encoded pasteboard image data on `@MainActor` and
    /// decodes via ImageIO on a background task to avoid blocking the main thread.
    @MainActor
    public static func imageAsync(
        from pasteboard: NSPasteboard = .general,
        priority: TaskPriority = .userInitiated
    ) async -> CGImage? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        let fileURL = (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL])?
            .first(where: { $0.isFileURL })

        let available = Set(pasteboard.types ?? [])
        var payloads: [Data] = []
        for type in supportedDataTypes where available.isEmpty || available.contains(type) {
            if let data = pasteboard.data(forType: type) {
                payloads.append(data)
            }
        }

        if fileURL != nil || !payloads.isEmpty {
            let decoded: CGImage? = await Task.detached(priority: priority) {
                if let fileURL, let image = ImageFileReader.image(at: fileURL) {
                    return image
                }
                for data in payloads {
                    if let source = CGImageSourceCreateWithData(data as CFData, nil),
                       let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                        return image
                    }
                }
                return nil
            }.value
            if let decoded {
                return decoded
            }
        }

        return objectImage(from: pasteboard)
    }

    private static func fileURLImage(from pasteboard: NSPasteboard) -> CGImage? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
        guard let url = urls?.first(where: { $0.isFileURL }) else {
            return nil
        }
        return ImageFileReader.image(at: url)
    }

    private static func objectImage(from pasteboard: NSPasteboard) -> CGImage? {
        let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage]
        guard let image = images?.first else { return nil }
        return ImageUtilities.cgImage(from: image)
    }

    private static func dataImage(from pasteboard: NSPasteboard) -> CGImage? {
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            guard let data = pasteboard.data(forType: type),
                  let image = NSImage(data: data),
                  let cgImage = ImageUtilities.cgImage(from: image) else {
                continue
            }
            return cgImage
        }
        return nil
    }
}
