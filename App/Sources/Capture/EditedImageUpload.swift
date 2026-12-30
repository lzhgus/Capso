import AppKit
import SharedKit
import ShareKit

/// Cloud upload for images rendered outside the capture flow's own file handling.
@MainActor
enum EditedImageUpload {
    private static var toastWindow: ToastWindow?

    /// Encodes `image` to a temporary file and uploads it. The coordinator copies the link.
    static func upload(
        _ image: CGImage,
        pixelScale: CGFloat,
        output: ScreenshotOutputOptions,
        using coordinator: ShareCoordinator,
        progress: @escaping @MainActor (UploadProgress) -> Void = { _ in },
        commit: @MainActor (URL) -> Void = { _ in }
    ) async throws -> URL {
        // Encode directly from the rendered pixels instead of taking a lossy round trip.
        let output = coordinator.destination is CloudDestination && output.format == .heic
            ? ScreenshotOutputOptions(format: .png, quality: 1) : output
        // Encode + write off the main actor so large images don't block the UI.
        try Task.checkCancellation()
        let staging = try UploadStaging()
        defer { withExtendedLifetime(staging) {} }
        let tempURL: URL? = await Task.detached(priority: .userInitiated) { () -> URL? in
            let url = staging.directory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(output.format.fileFormat.rawValue)
            guard let data = ImageEncoders.default.encode(
                image, format: output.format, quality: output.quality, pixelScale: pixelScale
            ) else { return nil }
            do {
                try data.write(to: url)
                return url
            } catch {
                return nil
            }
        }.value

        guard let tempURL else {
            throw ShareError.unknown(String(localized: "Couldn't encode capture for upload."))
        }
        try Task.checkCancellation()
        return try await coordinator.upload(file: tempURL, contentType: output.format.mimeType, progress: progress, commit: commit)
    }

    /// Uploads from an annotation editor and reports the outcome in a toast above it.
    /// Notifications would be hidden by All-in-One, which covers the screen.
    /// Returns nil when nothing was uploaded, so the editor stays open with its edits.
    static func uploadFromEditor(
        _ image: CGImage,
        pixelScale: CGFloat,
        output: ScreenshotOutputOptions,
        using coordinator: ShareCoordinator?,
        networkPolicy: NetworkPolicy,
        editor: NSWindow?,
        handle: UploadRegistry.Handle = .init()
    ) async -> URL? {
        guard !networkPolicy.isOffline else {
            showFailure(.offline, editor: editor)
            return nil
        }
        guard let coordinator else {
            showFailure(.notConfigured, editor: editor)
            // Settings would open underneath All-in-One.
            if (editor?.level ?? .normal) == .normal {
                NotificationCenter.default.post(
                    name: .openScreenshotSettings,
                    object: PreferencesTab.cloudShare
                )
            }
            return nil
        }

        let activity = handle.start { activity in
            try await upload(image, pixelScale: pixelScale, output: output, using: coordinator, progress: activity.report)
        }
        do {
            let url = try await activity.value()
            guard !activity.publishedAfterCancel else { return url }
            showToast(
                String(localized: "Link copied to clipboard."),
                icon: "checkmark.circle.fill",
                color: .systemGreen,
                duration: 1.5,
                editor: editor
            )
            return url
        } catch {
            if let message = CaptureCoordinator.uploadFailureMessage(error, activity: activity) {
                showFailure(message, editor: editor)
            }
            return nil
        }
    }

    private static func showFailure(_ error: ShareError, editor: NSWindow?) {
        showFailure(CaptureCoordinator.humanizeShareError(error), editor: editor)
    }

    static func showFailure(_ message: String, editor: NSWindow?) {
        showToast(
            // The toast is a single line; server errors can be arbitrarily long.
            String(message.prefix(120)),
            icon: "exclamationmark.triangle.fill",
            color: .systemOrange,
            duration: 4,
            editor: editor
        )
    }

    private static func showToast(
        _ message: String,
        icon: String,
        color: NSColor,
        duration: TimeInterval,
        editor: NSWindow?
    ) {
        toastWindow?.close()
        let toast = ToastWindow(message: message, icon: icon, iconColor: color, screen: editor?.screen)
        toast.level = NSWindow.Level(rawValue: max(toast.level.rawValue, (editor?.level.rawValue ?? 0) + 1))
        toastWindow = toast
        toast.show(autoDismissAfter: duration)
    }
}

extension CGImage {
    /// Whether both images hold the same pixels.
    func hasSamePixels(as other: CGImage) -> Bool {
        guard width == other.width, height == other.height, bytesPerRow == other.bytesPerRow,
              let data = dataProvider?.data, let otherData = other.dataProvider?.data else { return false }
        return CFEqual(data, otherData)
    }
}
