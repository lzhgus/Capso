// App/Sources/Translation/TranslationCoordinator.swift
import AppKit
import KeyboardShortcuts
import SwiftUI
import Foundation
import Observation
import os.log
import Translation
import CaptureKit
import OCRKit
import SharedKit
import TranslationKit

private let logger = Logger(subsystem: "com.awesomemacapps.capso", category: "Translation")

/// An in-flight capture keeps the provider and copy policy accepted before OCR.
struct TranslationRequestOptions {
    let connection: TranslationConnection
    let config: TranslationProviderConfiguration
    let autoCopy: Bool
    var target: String

    @MainActor
    init(settings: AppSettings, networkPolicy: NetworkPolicy = .process) {
        let provider = networkPolicy.isOffline ? .apple : settings.translationProvider
        let endpoint = networkPolicy.isOffline ? "" : settings.translationProviderEndpoint
        connection = TranslationConnection(provider, endpoint: endpoint)
        autoCopy = settings.translationAutoCopy
        target = settings.translationTargetLanguage
        config = TranslationProviderConfiguration(
            apiKey: (!networkPolicy.isOffline && provider.requiresAPIKey) ? settings.translationAPIKey() ?? "" : "",
            endpoint: connection.endpoint,
            model: networkPolicy.isOffline ? "" : settings.translationProviderModel
        )
    }
}

struct TranslationRequestGeneration {
    private var current: UUID?

    mutating func begin() -> UUID {
        let requestID = UUID()
        current = requestID
        return requestID
    }

    func isCurrent(_ requestID: UUID) -> Bool {
        current == requestID
    }

    mutating func invalidate() {
        current = nil
    }
}

@MainActor
@Observable
final class TranslationCoordinator {
    private let settings: AppSettings
    private let networkPolicy: NetworkPolicy
    private var overlayWindows: [CaptureOverlayWindow] = []
    private(set) var onboardingWindow: CaptureGuideWindow?
    private var typedInputWindow: TypedTranslationInputWindow?
    private(set) var resultWindow: TranslationResultWindow?
    @ObservationIgnored var recognizeText: (CGImage) async throws -> [TextRegion] = {
        try await OCRProcessFallback.recognize(image: $0, detectURLs: false)
    }
    private var toastWindow: ToastWindow?
    private var translationTask: Task<Void, Never>?
    private var translationGeneration = TranslationRequestGeneration()

    init(settings: AppSettings, networkPolicy: NetworkPolicy = .process) {
        self.settings = settings
        self.networkPolicy = networkPolicy
    }

    var effectiveTranslationProvider: TranslationProviderKind {
        networkPolicy.isOffline ? .apple : settings.translationProvider
    }

    // MARK: - Entry points

    func startCaptureAndTranslate() {
        prepareTranslation(.capture) { [weak self] in self?.beginCaptureFlow(options: $0) }
    }

    func translateSelectedText() {
        prepareTranslation(.selection) { [weak self] in self?.beginSelectedTextFlow(options: $0) }
    }

    func translateTypedText() {
        typedInputWindow?.close()
        let window = TypedTranslationInputWindow(
            onSubmit: { [weak self] text in
                self?.submitTypedText(text)
            },
            onCancel: { [weak self] in
                self?.typedInputWindow?.close()
                self?.typedInputWindow = nil
            },
            onClose: { [weak self] in
                self?.typedInputWindow = nil
            }
        )
        typedInputWindow = window
        window.show()
    }

    /// - Parameter anchorScreen: The screen where the capture came from.
    ///   Used to place the result card on the correct display — without this,
    ///   translating a screenshot taken on a secondary screen would bounce the
    ///   card back to the primary.
    func translate(image: CGImage, anchorScreen: NSScreen? = nil) {
        prepareTranslation(.image) { [weak self] options in
            guard let self else { return }
            let requestID = beginTranslationRequest()
            performTranslation(
                image: image, anchor: nil, anchorScreen: anchorScreen, requestID: requestID, options: options
            )
        }
    }

    // MARK: - Capture flow

    private func beginCaptureFlow(options: TranslationRequestOptions) {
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
                self?.captureAndPerform(rect: rect, screen: screen, options: options)
            }
            overlay.onCancelled = { [weak self] in self?.dismissOverlay() }
            overlay.activate(mode: .area, makeKey: false)
            overlayWindows.append(overlay)
        }
        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
    }

    private func captureAndPerform(rect: CGRect, screen: NSScreen, options: TranslationRequestOptions) {
        let requestID = beginTranslationRequest()
        translationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let screenFrame = screen.frame
                let screenRect = CGRect(
                    x: rect.origin.x,
                    y: screenFrame.height - rect.origin.y - rect.height,
                    width: rect.width,
                    height: rect.height
                )
                let result = try await ScreenCaptureManager.captureArea(
                    rect: screenRect,
                    displayID: screen.displayID
                )
                // Convert the overlay-local rect to screen-absolute coordinates
                // so the card can be positioned on the correct screen.
                let screenAnchor = NSRect(
                    x: screen.frame.origin.x + rect.origin.x,
                    y: screen.frame.origin.y + rect.origin.y,
                    width: rect.width,
                    height: rect.height
                )
                guard translationGeneration.isCurrent(requestID), !Task.isCancelled else { return }
                performTranslation(
                    image: result.image,
                    anchor: screenAnchor,
                    anchorScreen: screen,
                    requestID: requestID,
                    options: options
                )
            } catch {
                guard translationGeneration.isCurrent(requestID), !Task.isCancelled else { return }
                translationTask = nil
                translationGeneration.invalidate()
                showToast(String(localized: "Translation: \(error.localizedDescription)"), icon: "exclamationmark.triangle", iconColor: .recoveryWarning, screen: screen)
            }
        }
    }

    // MARK: - Translation (OCR only; actual translation runs in the card)

    private func performTranslation(
        image: CGImage,
        anchor: NSRect?,
        anchorScreen: NSScreen?,
        requestID: UUID,
        options: TranslationRequestOptions
    ) {
        guard translationGeneration.isCurrent(requestID) else { return }
        let window = makeResultWindow(anchor: anchor, anchorScreen: anchorScreen)
        window.showRecognizing()

        translationTask = Task { [weak self, weak window] in
            guard let self else { return }
            do {
                let regions = try await recognizeText(image)
                guard let window,
                      translationGeneration.isCurrent(requestID),
                      resultWindow === window else { return }
                if regions.isEmpty {
                    closeResultWindow(window)
                    showToast(
                        String(localized: "No text detected"),
                        icon: "info.circle.fill",
                        iconColor: .systemYellow,
                        screen: anchorScreen
                    )
                    return
                }
                showTranslation(
                    in: window,
                    regions: regions,
                    options: options,
                    anchor: anchor,
                    anchorScreen: anchorScreen
                )
                translationTask = nil
            } catch {
                guard let window,
                      translationGeneration.isCurrent(requestID),
                      resultWindow === window,
                      !Task.isCancelled else { return }
                closeResultWindow(window)
                showToast(
                    String(localized: "OCR failed: \(error.localizedDescription)"),
                    icon: "exclamationmark.triangle",
                    iconColor: .recoveryWarning,
                    screen: anchorScreen
                )
                logger.error("OCR error: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func makeResultWindow(anchor: NSRect?, anchorScreen: NSScreen?) -> TranslationResultWindow {
        resultWindow?.close()
        let window = TranslationResultWindow(
            settings: settings,
            anchor: anchor,
            anchorScreen: anchorScreen
        )
        window.onClose = { [weak self, weak window] in
            guard let self, let window, self.resultWindow === window else { return }
            self.closeResultWindow(window)
        }
        window.onPinChanged = { [weak self, weak window] isPinned in
            guard let self, let window, self.resultWindow === window else { return }
            // `.screenSaver` floats above everything — including other apps'
            // windows — making the translation card genuinely always-on-top
            // when pinned. Unpinning returns to regular floating level.
            window.setPinned(isPinned)
            window.level = isPinned ? .screenSaver : .floating
        }
        resultWindow = window
        return window
    }

    private func showTranslation(
        in existingWindow: TranslationResultWindow? = nil,
        regions: [TextRegion],
        options: TranslationRequestOptions,
        anchor: NSRect?,
        anchorScreen: NSScreen?
    ) {
        let window = existingWindow ?? makeResultWindow(anchor: anchor, anchorScreen: anchorScreen)
        window.onChangeLanguage = { [weak self, weak window] in
            guard let self, let window, self.resultWindow === window else { return }
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.resultWindow === window else { return }
                let supportedCodes = await LanguagePreference.loadSupportedLanguageCodes()
                guard self.resultWindow === window else { return }
                let popover = NSPopover()
                let picker = TranslationLanguagePickerPopover(
                    current: options.target,
                    available: supportedCodes
                ) { [weak self, weak window] newCode in
                    popover.performClose(nil)
                    guard let self, let window, self.resultWindow === window else { return }
                    _ = self.beginTranslationRequest()
                    var updated = options
                    updated.target = newCode
                    self.showTranslation(regions: regions, options: updated, anchor: anchor, anchorScreen: anchorScreen)
                }
                popover.contentViewController = NSHostingController(rootView: picker)
                popover.behavior = .transient
                if let contentView = window.contentView {
                    popover.show(
                        relativeTo: contentView.bounds,
                        of: contentView,
                        preferredEdge: .maxY
                    )
                }
            }
        }
        window.showTranslation(regions: regions, options: options)
    }

    private func closeResultWindow(_ window: TranslationResultWindow) {
        guard resultWindow === window else { return }
        translationTask?.cancel()
        translationTask = nil
        translationGeneration.invalidate()
        window.close()
        resultWindow = nil
    }

    private func beginSelectedTextFlow(options: TranslationRequestOptions) {
        let requestID = beginTranslationRequest()
        translationTask = Task { [weak self] in
            guard let self else { return }
            guard AXIsProcessTrusted() else {
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
                NotificationCenter.default.post(name: .openPreferencesTab, object: PreferencesTab.permissions)
                NSWorkspace.shared.open(PermissionKind.accessibility.settingsURL)
                showToast(String(localized: "Allow Accessibility to translate selected text"), icon: "lock.fill", iconColor: .systemYellow)
                finishTranslationRequest(requestID)
                return
            }

            guard let text = await SelectedTextReader.readSelectedText(),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                guard translationGeneration.isCurrent(requestID), !Task.isCancelled else { return }
                showToast(String(localized: "No selected text found"), icon: "text.cursor", iconColor: .systemYellow)
                finishTranslationRequest(requestID)
                return
            }

            guard translationGeneration.isCurrent(requestID), !Task.isCancelled else { return }
            let region = TextRegion(text: text, boundingBox: .zero, confidence: 1)
            let (anchor, screen) = Self.mouseAnchor()
            showTranslation(
                regions: [region],
                options: options,
                anchor: anchor,
                anchorScreen: screen
            )
            translationTask = nil
        }
    }

    private func submitTypedText(_ text: String) {
        do {
            let region = try TypedTranslationInput(rawText: text).makeTextRegion()
            typedInputWindow?.close()
            typedInputWindow = nil
            _ = beginTranslationRequest()
            showTranslation(
                regions: [region],
                options: TranslationRequestOptions(settings: settings, networkPolicy: networkPolicy),
                anchor: nil,
                anchorScreen: NSScreen.main
            )
        } catch {
            showToast(error.localizedDescription, icon: "text.cursor", iconColor: .systemYellow)
        }
    }

    @discardableResult
    private func beginTranslationRequest() -> UUID {
        translationTask?.cancel()
        translationTask = nil
        resultWindow?.close()
        resultWindow = nil
        return translationGeneration.begin()
    }

    private func finishTranslationRequest(_ requestID: UUID) {
        guard translationGeneration.isCurrent(requestID) else { return }
        translationTask = nil
        translationGeneration.invalidate()
    }

    private static func mouseAnchor() -> (NSRect, NSScreen?) {
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) }
        return (NSRect(x: point.x, y: point.y, width: 1, height: 1), screen)
    }

    // MARK: - Onboarding

    private func guide(
        for input: CaptureGuide.TextInput
    ) -> (connection: TranslationConnection, guide: CaptureGuide) {
        let shortcut: KeyboardShortcuts.Name? = switch input {
        case .capture: .captureAndTranslate
        case .selection: .translateSelectedText
        case .image: nil
        }
        let connection = TranslationConnection(
            effectiveTranslationProvider,
            endpoint: networkPolicy.isOffline ? "" : settings.translationProviderEndpoint
        )
        return (connection, .translation(
            input, connection: connection, autoCopy: settings.translationAutoCopy,
            shortcut: shortcut.flatMap { KeyboardShortcuts.getShortcut(for: $0)?.description }
        ))
    }

    private func prepareTranslation(
        _ input: CaptureGuide.TextInput, then action: @escaping @MainActor (TranslationRequestOptions) -> Void
    ) {
        onboardingWindow?.close()
        if settings.translationOnboardingShown {
            action(TranslationRequestOptions(settings: settings, networkPolicy: networkPolicy))
            return
        }
        let current = guide(for: input)
        let window = CaptureGuideWindow(guide: current.guide) { [weak self] in
            guard let self else { return }
            guard current == guide(for: input) else {
                prepareTranslation(input, then: action)
                return
            }
            let options = TranslationRequestOptions(settings: settings, networkPolicy: networkPolicy)
            settings.translationOnboardingShown = true
            DispatchQueue.main.async { action(options) }
        }
        window.onClose = { [weak self] in self?.onboardingWindow = nil }
        onboardingWindow = window
        window.show()
    }

    // MARK: - Helpers

    private func dismissOverlay() {
        for w in overlayWindows { w.deactivate() }
        overlayWindows.removeAll()
    }

    private func showToast(
        _ message: String,
        icon: String = "checkmark.circle.fill",
        iconColor: NSColor = .systemGreen,
        screen: NSScreen? = nil
    ) {
        toastWindow?.orderOut(nil)
        toastWindow = ToastWindow(message: message, icon: icon, iconColor: iconColor, screen: screen)
        toastWindow?.show()
    }
}
