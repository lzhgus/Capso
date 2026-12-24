import AppKit
import CaptureKit
import KeyboardShortcuts
import OCRKit
import SharedKit
import os.log

private let logger = Logger(subsystem: "com.awesomemacapps.capso", category: "OCR")

@MainActor
final class OCRCoordinator {
    private struct Options {
        let separator: String
        let detectLinks: Bool
    }

    private let settings: AppSettings
    private var overlayWindows: [CaptureOverlayWindow] = []
    private var onboardingWindow: CaptureGuideWindow?
    private(set) var window: OCRWindow?
    private(set) var toastWindow: ToastWindow?
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    var recognize: (CGImage, Bool) async throws -> [TextRegion] = {
        try await OCRContent.recognize(image: $0, detectURLs: $1)
    }
    var captureArea: (CGRect, CGDirectDisplayID, Bool) async throws -> CGImage
    var writeClipboard: (String) -> Bool = { text in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    init(settings: AppSettings, captureCoordinator: CaptureCoordinator? = nil) {
        self.settings = settings
        captureArea = { [weak captureCoordinator] rect, displayID, showsCursor in
            @MainActor func capture() async throws -> CGImage {
                try Task.checkCancellation()
                return try await ScreenCaptureManager.captureArea(
                    rect: rect, displayID: displayID, showsCursor: showsCursor
                ).image
            }
            guard let captureCoordinator else { return try await capture() }
            return try await captureCoordinator.withQuickAccessHidden(capture)
        }
    }

    func startAreaOCR() {
        cancelSession()
        showGuideIfNeeded(.area) { [weak self] in
            guard let self else { return }
            // Let the menu or global hotkey settle before making the selection overlay key.
            let request = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == request else { return }
                showOverlay(for: request)
            }
        }
    }

    func startOCR(in rect: CGRect, on screen: NSScreen) {
        cancelSession()
        let showsCursor = settings.screenshotShowsCursor
        showGuideIfNeeded(.area) { [weak self] in
            self?.capture(rect: rect, screen: screen, showsCursor: showsCursor)
        }
    }

    func startOCR(image: CGImage, anchorScreen: NSScreen? = nil) {
        let receive = beginImageOCR(anchorScreen: anchorScreen)
        receive(image)
    }

    /// Reserve the session at the user's click, before an editor or toolbar starts rendering.
    func beginImageOCR(anchorScreen: NSScreen?) -> (CGImage) -> Void {
        cancelSession()
        let request = generation
        let options = self.options
        return { [weak self] image in
            guard let self, generation == request else { return }
            showGuideIfNeeded(.image) { [weak self] in
                self?.present(image, on: anchorScreen, options: options)
            }
        }
    }

    private var options: Options {
        Options(separator: settings.ocrKeepLineBreaks ? "\n" : " ", detectLinks: settings.ocrDetectLinks)
    }

    private func showGuideIfNeeded(_ input: CaptureGuide.RecognitionInput, then action: @escaping () -> Void) {
        guard !settings.ocrOnboardingShown else {
            action()
            return
        }
        let shortcut = KeyboardShortcuts.getShortcut(for: .captureText)?.description
        let request = generation
        let guide = CaptureGuideWindow(guide: .recognition(input, shortcut: shortcut)) { [weak self] in
            guard let self, generation == request else { return }
            settings.ocrOnboardingShown = true
            action()
        }
        guide.onClose = { [weak self] in self?.onboardingWindow = nil }
        onboardingWindow = guide
        guide.show()
    }

    private func cancelSession() {
        generation &+= 1
        task?.cancel()
        task = nil
        onboardingWindow?.close()
        for overlay in overlayWindows { overlay.deactivate() }
        overlayWindows.removeAll()
        window?.onClose = nil
        window?.close()
        window = nil
    }

    private func showOverlay(for request: UInt64) {
        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen, settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty, presetsDisabled: true
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                guard let self, generation == request else { return }
                capture(rect: rect, screen: screen)
            }
            overlay.onCancelled = { [weak self] in
                guard let self, generation == request else { return }
                cancelSession()
            }
            overlay.activate(mode: .area, makeKey: false)
            overlayWindows.append(overlay)
        }
        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
    }

    private func capture(rect: CGRect, screen: NSScreen, showsCursor: Bool = false) {
        cancelSession()
        let request = generation
        // The selection is already display-local. Only flip Y for ScreenCaptureKit.
        let screenRect = CGRect(x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
        let displayID = screen.displayID
        task = Task { [weak self, captureArea, options] in
            guard !Task.isCancelled else { return }
            do {
                let image = try await captureArea(screenRect, displayID, showsCursor)
                guard let self, generation == request, !Task.isCancelled else { return }
                present(image, on: screen, options: options)
            } catch {
                guard let self, generation == request, !Task.isCancelled else { return }
                task = nil
                logger.error("OCR capture failed: \(error.localizedDescription, privacy: .public)")
                showToast(String(localized: "Capture failed: \(error.localizedDescription)"), error: true, screen: screen)
            }
        }
    }

    private func present(_ image: CGImage, on screen: NSScreen?, options: Options) {
        let window = OCRWindow(image: image, anchorScreen: screen)
        self.window = window
        window.session.onOpen = { [weak self, weak window] url in
            guard let self, let window, self.window === window else { return }
            openURL(url)
        }
        window.session.onRetry = { [weak self, weak window] in
            guard let self, let window, self.window === window else { return }
            recognize(image, in: window, options: options)
        }
        window.session.onCopy = { [weak self, weak window] text in
            guard let self, let window, self.window === window else { return }
            let screen = window.screen
            guard writeClipboard(text) else {
                showToast(String(localized: "Copy failed"), error: true, screen: screen)
                return
            }
            window.close()
            showToast(String(localized: "Copied \(text.count) characters"), screen: screen)
        }
        window.onClose = { [weak self] in
            self?.window = nil
            self?.cancelSession()
        }
        window.show()
        recognize(image, in: window, options: options)
    }

    private func recognize(_ image: CGImage, in window: OCRWindow, options: Options) {
        let request = generation
        task = Task { [weak self, weak window, recognize] in
            guard !Task.isCancelled else { return }
            do {
                let regions = try await recognize(image, options.detectLinks)
                guard let self, generation == request, !Task.isCancelled else { return }
                task = nil
                window?.session.display(regions, separator: options.separator, detectLinks: options.detectLinks)
            } catch {
                guard let self, generation == request, !Task.isCancelled else { return }
                task = nil
                logger.error("OCR failed: \(error.localizedDescription, privacy: .public)")
                window?.session.state = .failed(String(localized: "OCR failed: \(error.localizedDescription)"))
            }
        }
    }

    private func showToast(_ message: String, error: Bool = false, screen: NSScreen?) {
        toastWindow?.orderOut(nil)
        let toast = ToastWindow(
            message: message, icon: error ? "exclamationmark.triangle" : "checkmark.circle.fill",
            iconColor: error ? .recoveryWarning : .systemGreen, screen: screen
        )
        toast.show()
        toastWindow = toast
    }
}
