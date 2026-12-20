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

    /// Snapshots the highest-priority file URL / encoded pasteboard image payload
    /// together with `changeCount` on `@MainActor` before crossing any `await`,
    /// decodes via ImageIO on a background task, and only consults lower-priority
    /// or AppKit fallbacks if the pasteboard `changeCount` is still unchanged.
    @MainActor
    public static func imageAsync(
        from pasteboard: NSPasteboard = .general,
        priority: TaskPriority = .userInitiated
    ) async -> CGImage? {
        await imageAsync(from: pasteboard, priority: priority, decodeOverride: nil)
    }

    @MainActor
    static func imageAsync(
        from pasteboard: NSPasteboard = .general,
        priority: TaskPriority = .userInitiated,
        decodeOverride: (@Sendable (URL?, Data?) async -> CGImage?)?
    ) async -> CGImage? {
        let initialChangeCount = pasteboard.changeCount
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        let fileURL = (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL])?
            .first(where: { $0.isFileURL })

        guard pasteboard.changeCount == initialChangeCount else { return nil }

        let available = Set(pasteboard.types ?? [])
        let matchingTypes = supportedDataTypes.filter { available.isEmpty || available.contains($0) }

        var primaryData: Data?
        var remainingTypeRawValues: [String] = []

        if fileURL != nil {
            remainingTypeRawValues = matchingTypes.map(\.rawValue)
        } else {
            for (index, type) in matchingTypes.enumerated() {
                guard pasteboard.changeCount == initialChangeCount else { return nil }
                if let data = pasteboard.data(forType: type) {
                    primaryData = data
                    remainingTypeRawValues = matchingTypes.dropFirst(index + 1).map(\.rawValue)
                    break
                }
            }
        }

        guard pasteboard.changeCount == initialChangeCount else { return nil }

        if fileURL != nil || primaryData != nil {
            let decoded: CGImage?
            if let decodeOverride {
                decoded = await decodeOverride(fileURL, primaryData)
            } else {
                decoded = await decodeInBackground(
                    fileURL: fileURL,
                    data: primaryData,
                    priority: priority
                )
            }
            if let decoded {
                return decoded
            }
            guard pasteboard.changeCount == initialChangeCount else { return nil }
        }

        for rawType in remainingTypeRawValues {
            guard pasteboard.changeCount == initialChangeCount else { return nil }
            let type = NSPasteboard.PasteboardType(rawType)
            guard let data = pasteboard.data(forType: type) else { continue }
            guard pasteboard.changeCount == initialChangeCount else { return nil }
            let decoded: CGImage?
            if let decodeOverride {
                decoded = await decodeOverride(nil, data)
            } else {
                decoded = await decodeInBackground(fileURL: nil, data: data, priority: priority)
            }
            if let decoded {
                return decoded
            }
            guard pasteboard.changeCount == initialChangeCount else { return nil }
        }

        guard pasteboard.changeCount == initialChangeCount else { return nil }
        return objectImage(from: pasteboard)
    }

    nonisolated private static func decodeInBackground(
        fileURL: URL?,
        data: Data?,
        priority: TaskPriority
    ) async -> CGImage? {
        await Task.detached(priority: priority) {
            if let fileURL, let image = ImageFileReader.image(at: fileURL) {
                return image
            }
            if let data,
               let source = CGImageSourceCreateWithData(data as CFData, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                return image
            }
            return nil
        }.value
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
