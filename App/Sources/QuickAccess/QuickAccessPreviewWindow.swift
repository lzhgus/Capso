import AppKit
import SharedKit

/// Redirects Quick Access screenshot previews to the unified floating screenshot
/// experience (`PinnedScreenshotController` in unpinned inspection mode) with
/// zoom, Pin toggle, hover quick actions, dark-mode-adaptive chrome, and Esc close.
@MainActor
final class QuickAccessPreviewWindow {
    var onClose: (() -> Void)?
    private var controller: PinnedScreenshotController?

    internal var floatingControllerForTesting: PinnedScreenshotController? {
        controller
    }

    init(
        image: CGImage,
        anchorScreen: NSScreen?,
        onCopy: (() -> Void)? = nil,
        onSave: (() -> Void)? = nil,
        onAnnotate: ((CGImage, NSScreen?) -> Void)? = nil,
        onOCR: ((CGImage, NSScreen?) -> Void)? = nil,
        onTranslate: ((CGImage, NSScreen?) -> Void)? = nil
    ) {
        let defaultCopy: () -> Void = {
            Self.copyImageToPasteboard(image)
            ToastPresenter.shared.show(message: String(localized: "Copied"), screen: anchorScreen)
        }
        let defaultSave: () -> Void = {
            let settings = AppDelegate.shared?.settings ?? AppSettings()
            ScreenshotSavePanel.save(
                image,
                output: settings.screenshotOutputOptions,
                pixelScale: anchorScreen?.backingScaleFactor ?? 2,
                date: Date(),
                sourceAppName: nil,
                sourceWindowTitle: nil,
                template: settings.screenshotFilenameTemplate
            ) { savedURL in
                if savedURL != nil {
                    ToastPresenter.shared.show(message: String(localized: "Saved"), screen: anchorScreen)
                }
            }
        }
        let resolvedOCR: ((CGImage, NSScreen?) -> Void)? = onOCR ?? { img, screen in
            AppDelegate.shared?.ocrCoordinator?.startOCR(image: img, anchorScreen: screen ?? anchorScreen)
        }
        let resolvedTranslate: ((CGImage, NSScreen?) -> Void)? = onTranslate ?? { img, screen in
            AppDelegate.shared?.translationCoordinator?.translate(image: img, anchorScreen: screen ?? anchorScreen)
        }

        controller = PinnedScreenshotController(
            image: image,
            anchorRect: nil,
            anchorScreen: anchorScreen,
            initiallyPinned: false,
            activatesApp: true,
            onCopy: onCopy ?? defaultCopy,
            onSave: onSave ?? defaultSave,
            onAnnotate: onAnnotate,
            onOCR: resolvedOCR,
            onTranslate: resolvedTranslate,
            onDidClose: { [weak self] _ in
                guard let self else { return }
                self.controller = nil
                self.onClose?()
            }
        )
    }

    func show() {
        controller?.show()
    }

    func close() {
        controller?.close()
        controller = nil
    }

    private static func copyImageToPasteboard(_ image: CGImage) {
        let rep = NSBitmapImageRep(cgImage: image)
        let pb = NSPasteboard.general
        pb.clearContents()
        if let png = rep.representation(using: .png, properties: [:]) {
            pb.setData(png, forType: .png)
        }
        if let tiff = rep.tiffRepresentation {
            pb.setData(tiff, forType: .tiff)
        }
    }
}
