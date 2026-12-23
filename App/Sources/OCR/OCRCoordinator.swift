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
    var captureArea: (CGRect, CGDirectDisplayID) async throws -> CGImage = {
        try await ScreenCaptureManager.captureArea(rect: $0, displayID: $1).image
    }
    var writeClipboard: (String) -> Bool = { text in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    init(settings: AppSettings) {
        self.settings = settings
    }

    func startAreaOCR() {
        prepare(.area) { [weak self] in
            guard let self else { return }
            // Let the menu or global hotkey settle before making the selection overlay key.
            let request = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == request else { return }
                showOverlay(for: request)
            }
        }
    }

    func startOCR(image: CGImage, anchorScreen: NSScreen? = nil) {
        prepare(.image) { [weak self] in
            guard let self else { return }
            present(image, on: anchorScreen, options: options)
        }
    }

    private var options: Options {
        Options(separator: settings.ocrKeepLineBreaks ? "\n" : " ", detectLinks: settings.ocrDetectLinks)
    }

    private func prepare(_ input: CaptureGuide.RecognitionInput, then action: @escaping () -> Void) {
        cancelSession()
        onboardingWindow?.close()
        guard !settings.ocrOnboardingShown else {
            action()
            return
        }
        let shortcut = KeyboardShortcuts.getShortcut(for: .captureText)?.description
        let guide = CaptureGuideWindow(guide: .recognition(input, shortcut: shortcut)) { [weak self] in
            self?.settings.ocrOnboardingShown = true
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

    private func capture(rect: CGRect, screen: NSScreen) {
        cancelSession()
        let request = generation
        // The selection is already display-local. Only flip Y for ScreenCaptureKit.
        let screenRect = CGRect(x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
        let displayID = screen.displayID
        task = Task { [weak self, captureArea, options] in
            guard !Task.isCancelled else { return }
            do {
                let image = try await captureArea(screenRect, displayID)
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
            message: message, icon: error ? "xmark.circle.fill" : "checkmark.circle.fill",
            iconColor: error ? .systemRed : .systemGreen, screen: screen
        )
        toast.show()
        toastWindow = toast
    }
}
