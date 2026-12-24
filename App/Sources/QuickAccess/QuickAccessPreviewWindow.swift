import AppKit

/// Redirects Quick Access screenshot previews to the unified floating screenshot
/// experience (`PinnedScreenshotController` in unpinned inspection mode) with
/// zoom, Pin toggle, hover quick actions, dark-mode-adaptive chrome, and Esc close.
/// When pinned, ownership of the controller transfers via `onPromoteToPin` so opening
/// another Quick Access preview never closes the promoted pin.
@MainActor
final class QuickAccessPreviewWindow {
    var onClose: (() -> Void)?
    var onPromoteToPin: ((PinnedScreenshotController) -> Void)?
    private var controller: PinnedScreenshotController?

    internal var floatingControllerForTesting: PinnedScreenshotController? {
        controller
    }

    init(
        image: CGImage,
        anchorScreen: NSScreen?,
        onCopy: @escaping () -> Void = {},
        onSave: @escaping () -> Void = {},
        onAnnotate: ((CGImage, NSScreen?) -> Void)? = nil,
        onOCR: ((CGImage, NSScreen?) -> Void)? = nil,
        onTranslate: ((CGImage, NSScreen?) -> Void)? = nil
    ) {
        let floatingController = PinnedScreenshotController(
            image: image,
            anchorRect: nil,
            anchorScreen: anchorScreen,
            initiallyPinned: false,
            activatesApp: true,
            onCopy: onCopy,
            onSave: onSave,
            onAnnotate: onAnnotate,
            onOCR: onOCR,
            onTranslate: onTranslate,
            onDidClose: { [weak self] _ in
                guard let self else { return }
                self.controller = nil
                self.onClose?()
            }
        )
        floatingController.onPinChanged = { [weak self, weak floatingController] isPinned in
            guard isPinned,
                  let self,
                  let floatingController,
                  self.controller === floatingController,
                  let onPromoteToPin = self.onPromoteToPin else {
                return
            }
            self.controller = nil
            onPromoteToPin(floatingController)
        }
        self.controller = floatingController
    }

    func show() {
        controller?.show()
    }

    func close() {
        controller?.close()
        controller = nil
    }
}
