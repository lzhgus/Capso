// App/Sources/OCR/OCRCoordinator.swift
import AppKit
import Observation
import os.log
import CaptureKit
import OCRKit
import SharedKit

private let logger = Logger(subsystem: "com.awesomemacapps.capso", category: "OCR")

@MainActor
@Observable
final class OCRCoordinator {
    private let settings: AppSettings
    private let ocrPrewarmer: OCRPrewarmer
    private var overlayWindows: [CaptureOverlayWindow] = []
    private var onboardingWindow: OCROnboardingWindow?
    private var ocrOverlayWindow: OCROverlayWindow?
    private var toastWindow: ToastWindow?
    private var captureGeneration = 0
    var onTranslateText: ((String, NSScreen?) -> Void)?

    init(settings: AppSettings, ocrPrewarmer: OCRPrewarmer) {
        self.settings = settings
        self.ocrPrewarmer = ocrPrewarmer
    }

    // MARK: - Instant OCR

    func startInstantOCR() {
        dismissCaptureToast()
        if !settings.ocrOnboardingShown {
            showOnboarding { [weak self] in
                self?.beginInstantOCRFlow()
            }
        } else {
            beginInstantOCRFlow()
        }
    }

    private func beginInstantOCRFlow() {
        // Defer one run loop turn so the triggering event (menu click / global
        // hotkey) fully settles before the overlay becomes key — without the
        // previous fixed 150 ms wait on every invocation.
        DispatchQueue.main.async { [weak self] in
            self?.showOverlayForOCR()
        }
    }

    private func showOverlayForOCR() {
        ocrPrewarmer.prewarmForInteraction()
        dismissOverlay()
        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                presetsDisabled: true
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                self?.dismissOverlay()
                self?.performInstantOCR(rect: rect, screen: screen)
            }
            overlay.onCancelled = { [weak self] in
                self?.dismissOverlay()
            }
            overlay.activate(mode: .area)
            overlayWindows.append(overlay)
        }
    }

    private func performInstantOCR(rect: CGRect, screen: NSScreen) {
        let generation = captureGeneration
        Task {
            do {
                let screenFrame = screen.frame
                // rect is already in view-local coords (0..screenWidth, 0..screenHeight, bottom-left origin)
                // Only flip Y for ScreenCaptureKit (top-left origin)
                let screenRect = CGRect(
                    x: rect.origin.x,
                    y: screenFrame.height - rect.origin.y - rect.height,
                    width: rect.width,
                    height: rect.height
                )
                let displayID = screen.displayID

                let result = try await ScreenCaptureManager.captureArea(
                    rect: screenRect,
                    displayID: displayID
                )

                let regions = try await OCRContent.recognize(image: result.image, detectURLs: false)
                let text = OCRContent.layout(regions, keepLineBreaks: settings.ocrKeepLineBreaks).text
                let showFeedback = generation == captureGeneration
                if text.isEmpty {
                    guard showFeedback else { return }
                    showToast(String(localized: "No text detected"), icon: "info.circle.fill", iconColor: .systemYellow, screen: screen)
                } else {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                    guard showFeedback else { return }
                    showCopiedToast(text: text, image: result.image, regions: regions, screen: screen)
                }
            } catch {
                guard generation == captureGeneration else { return }
                logger.error("Instant OCR failed: \(error.localizedDescription, privacy: .public)")
                showToast(String(localized: "OCR: \(error.localizedDescription)"), icon: "xmark.circle.fill", iconColor: .systemRed, screen: screen)
            }
        }
    }

    @ObservationIgnored var hideTranslationToolbar: (() -> Bool)?

    /// Suppress late feedback from OCR still running when another capture starts.
    @discardableResult
    func dismissCaptureToast() -> Bool {
        captureGeneration &+= 1
        let visible = toastWindow?.isVisible == true
        toastWindow?.closeImmediately()
        toastWindow = nil
        return Self.dismissedCaptureUI(toastVisible: visible, hideToolbar: hideTranslationToolbar)
    }

    static func dismissedCaptureUI(toastVisible: Bool, hideToolbar: (() -> Bool)?) -> Bool {
        hideToolbar?() == true || toastVisible
    }

    static func copyFeedback(text: String, regions: [TextRegion]) -> (message: String, canTranslate: Bool) {
        if regions.allSatisfy(\.isQRCode) {
            return (String(localized: "Copied QR code"), false)
        }
        return (copiedCharacters(text.count), true)
    }

    private func showCopiedToast(text: String, image: CGImage, regions: [TextRegion], screen: NSScreen) {
        toastWindow?.closeImmediately()
        var actions: [(String, @MainActor () -> Void)] = []
        let feedback = Self.copyFeedback(text: text, regions: regions)
        if feedback.canTranslate {
            actions.append((String(localized: "Translate"), { [weak self] in
                self?.dismissCaptureToast()
                self?.onTranslateText?(text, screen)
            }))
        }
        actions.append((String(localized: "Edit"), { [weak self] in
            self?.dismissCaptureToast()
            self?.showOCROverlay(image: image, regions: regions, anchorScreen: screen)
        }))
        let toast = ToastWindow(message: feedback.message, icon: "checkmark",
                                screen: screen, pauseOnHover: true, actions: actions)
        toastWindow = toast
        toast.show(autoDismissAfter: 4, withoutActivation: true)
    }

    static func copiedCharacters(_ count: Int, bundle: Bundle = .main, locale: Locale = .current) -> String {
        String(localized: "Copied \(count) characters", bundle: bundle, locale: locale)
    }

    // MARK: - Visual OCR

    /// - Parameter anchorScreen: The screen where the capture came from /
    ///   where the user was focused. When nil, the overlay falls back to the
    ///   primary display — use the nil form only when we genuinely don't know
    ///   (e.g. menu-bar invocation with no prior anchor).
    func startVisualOCR(image: CGImage, anchorScreen: NSScreen? = nil) {
        if !settings.ocrOnboardingShown {
            showOnboarding { [weak self] in
                self?.beginVisualOCR(image: image, anchorScreen: anchorScreen)
            }
        } else {
            beginVisualOCR(image: image, anchorScreen: anchorScreen)
        }
    }

    private func beginVisualOCR(image: CGImage, anchorScreen: NSScreen?) {
        Task {
            do {
                let regions = try await OCRContent.recognize(
                    image: image,
                    detectURLs: settings.ocrDetectLinks
                )

                if regions.isEmpty {
                    showToast(String(localized: "No text detected"), icon: "info.circle.fill", iconColor: .systemYellow)
                    return
                }

                showOCROverlay(image: image, regions: regions, anchorScreen: anchorScreen)
            } catch {
                logger.error("Visual OCR failed: \(error.localizedDescription, privacy: .public)")
                showToast(String(localized: "OCR: \(error.localizedDescription)"), icon: "xmark.circle.fill", iconColor: .systemRed)
            }
        }
    }

    private func showOCROverlay(image: CGImage, regions: [TextRegion], anchorScreen: NSScreen?) {
        ocrOverlayWindow?.close()
        ocrOverlayWindow = OCROverlayWindow(
            image: image, regions: regions, anchorScreen: anchorScreen, keepLineBreaks: settings.ocrKeepLineBreaks
        )
        ocrOverlayWindow?.onTranslate = onTranslateText
        ocrOverlayWindow?.onClose = { [weak self] in
            self?.ocrOverlayWindow = nil
        }
        ocrOverlayWindow?.show()
    }

    // MARK: - Onboarding

    private func showOnboarding(then action: @escaping () -> Void) {
        ocrPrewarmer.prewarmForInteraction()
        // Tear down any existing panel first (same pattern as showOCROverlay):
        // re-triggering OCR while onboarding is still open would otherwise
        // orphan the old panel with its repeatForever animations running.
        onboardingWindow?.close()
        onboardingWindow = OCROnboardingWindow(onDismiss: { [weak self] in
            self?.settings.ocrOnboardingShown = true
            self?.onboardingWindow?.close()
            action()
        })
        onboardingWindow?.onClose = { [weak self] in
            self?.onboardingWindow = nil
        }
        onboardingWindow?.show()
    }

    // MARK: - Helpers

    private func dismissOverlay() {
        for window in overlayWindows {
            window.deactivate()
        }
        overlayWindows.removeAll()
    }

    private func showToast(_ message: String, icon: String = "checkmark.circle.fill", iconColor: NSColor = .systemGreen, screen: NSScreen? = nil) {
        toastWindow?.closeImmediately()
        toastWindow = ToastWindow(message: message, icon: icon, iconColor: iconColor, screen: screen)
        toastWindow?.show()
    }
}
