// App/Sources/Translation/TranslationCoordinator.swift
import AppKit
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

    init(
        connection: TranslationConnection,
        config: TranslationProviderConfiguration,
        autoCopy: Bool,
        target: String
    ) {
        self.connection = connection
        self.config = config
        self.autoCopy = autoCopy
        self.target = target
    }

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
    private weak var captureCoordinator: CaptureCoordinator?
    let frozenAreaSelector = FrozenAreaSelector()
    private(set) var resultWindow: TranslationPanel?
    weak var overlaySessionArbiter: OverlaySessionArbiter?
    private var arbiterHandle: OverlaySessionHandle?
    weak var ocrCoordinator: OCRCoordinator?

    @ObservationIgnored var recognizeText: (CGImage) async throws -> [TextRegion] = {
        try await OCRProcessFallback.recognize(image: $0, detectURLs: false)
    }
    @ObservationIgnored var isAccessibilityTrusted: () -> Bool = { AXIsProcessTrusted() }
    @ObservationIgnored var readSelectedText: () async -> String? = { await SelectedTextReader.readSelectedText() }
    @ObservationIgnored var openAccessibilitySettings: () -> Void = {
        NSWorkspace.shared.open(PermissionKind.accessibility.settingsURL)
    }
    @ObservationIgnored var onOpenInOCR: ((CGImage, NSScreen?) -> Void)?

    private var translationTask: Task<Void, Never>?
    private var translationGeneration = TranslationRequestGeneration()

    init(
        settings: AppSettings,
        networkPolicy: NetworkPolicy = .process,
        captureCoordinator: CaptureCoordinator? = nil
    ) {
        self.settings = settings
        self.networkPolicy = networkPolicy
        self.captureCoordinator = captureCoordinator
    }

    var effectiveTranslationProvider: TranslationProviderKind {
        networkPolicy.isOffline ? .apple : settings.translationProvider
    }

    // MARK: - Entry points

    func startCaptureAndTranslate() {
        let options = TranslationRequestOptions(settings: settings, networkPolicy: networkPolicy)
        beginCaptureFlow(options: options)
    }

    func translateSelectedText() {
        let options = TranslationRequestOptions(settings: settings, networkPolicy: networkPolicy)
        beginSelectedTextFlow(options: options)
    }

    func translateTypedText() {
        let options = TranslationRequestOptions(settings: settings, networkPolicy: networkPolicy)
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        _ = beginTranslationRequest()
        let panel = makeResultWindow(anchor: nil, anchorScreen: screen, options: options)
        panel.onSubmitCompose = { [weak self, weak panel] text in
            guard let self, let panel, self.resultWindow === panel else { return }
            self.submitTypedText(text, in: panel, options: options)
        }
        panel.showCompose(initialText: "", options: options)
    }

    /// Direct text handoff (e.g. from `OCRWindow` via `Translate (⌘T)`).
    /// When `sourceWindow` is provided, reuses any visible companion panel already paired
    /// with `sourceWindow` (preserving pin/target/drag state) or opens side-by-side.
    func translate(text: String, anchorScreen: NSScreen? = nil, sourceWindow: NSWindow? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var options = TranslationRequestOptions(settings: settings, networkPolicy: networkPolicy)
        let region = TextRegion(text: text, boundingBox: .zero, confidence: 1)
        let targetScreen = sourceWindow?.screen ?? anchorScreen ?? NSScreen.main

        let reusablePanel: TranslationPanel?
        if let sourceWindow,
           let existing = resultWindow,
           existing.companionWindow === sourceWindow,
           existing.isVisible {
            reusablePanel = existing
            options.target = existing.panelState.target
            existing.panelState.sourceImage = nil
            existing.onOpenInOCR = nil
            existing.onRetryOCR = nil
        } else {
            reusablePanel = nil
        }

        _ = beginTranslationRequest(closingResultWindow: reusablePanel == nil)
        showTranslation(
            in: reusablePanel,
            regions: [region],
            options: options,
            anchor: nil,
            anchorScreen: targetScreen,
            companionWindow: sourceWindow
        )
    }

    /// - Parameter anchorScreen: The screen where the capture came from.
    ///   Used to place the result card on the correct display — without this,
    ///   translating a screenshot taken on a secondary screen would bounce the
    ///   card back to the primary.
    func translate(image: CGImage, anchorScreen: NSScreen? = nil) {
        let options = TranslationRequestOptions(settings: settings, networkPolicy: networkPolicy)
        let requestID = beginTranslationRequest()
        performTranslation(
            image: image,
            anchor: nil,
            anchorScreen: anchorScreen,
            requestID: requestID,
            options: options
        )
    }

    // MARK: - Capture flow

    private func beginCaptureFlow(options: TranslationRequestOptions) {
        guard acquireTranslationSelectionArbiterSlot() else { return }
        dismissOverlay(releaseArbiter: false)

        if let captureCoordinator {
            frozenAreaSelector.start(
                settings: settings,
                captureCoordinator: captureCoordinator,
                onSelected: { [weak self] croppedImage, rect, screen in
                    guard let self else { return }
                    self.releaseTranslationSelectionArbiterSlot()
                    if let croppedImage {
                        let screenAnchor = NSRect(
                            x: screen.frame.origin.x + rect.origin.x,
                            y: screen.frame.origin.y + rect.origin.y,
                            width: rect.width,
                            height: rect.height
                        )
                        let requestID = self.beginTranslationRequest()
                        self.performTranslation(
                            image: croppedImage,
                            anchor: screenAnchor,
                            anchorScreen: screen,
                            requestID: requestID,
                            options: options
                        )
                    } else {
                        self.captureAndPerform(rect: rect, screen: screen, options: options)
                    }
                },
                onCancelled: { [weak self] in
                    self?.dismissOverlay()
                }
            )
            return
        }

        frozenAreaSelector.startLive(
            settings: settings,
            onSelected: { [weak self] rect, screen in
                self?.dismissOverlay()
                self?.captureAndPerform(rect: rect, screen: screen, options: options)
            },
            onCancelled: { [weak self] in self?.dismissOverlay() }
        )
    }

    @discardableResult
    private func acquireTranslationSelectionArbiterSlot() -> Bool {
        guard let overlaySessionArbiter else { return true }
        guard let handle = overlaySessionArbiter.acquire(
            keeping: arbiterHandle,
            kind: .translationSelection,
            canYield: { true },
            onPreempt: { [weak self] in self?.dismissOverlayForPreemption() }
        ) else {
            return false
        }
        arbiterHandle = handle
        return true
    }

    private func dismissOverlayForPreemption() {
        arbiterHandle = nil
        dismissOverlay(releaseArbiter: false)
    }

    private func releaseTranslationSelectionArbiterSlot() {
        guard let handle = arbiterHandle else { return }
        arbiterHandle = nil
        overlaySessionArbiter?.release(handle)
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
                let captureImage: @MainActor () async throws -> CGImage = {
                    try await ScreenCaptureManager.captureArea(
                        rect: screenRect,
                        displayID: screen.displayID
                    ).image
                }
                let capturedImage: CGImage
                if let captureCoordinator = self.captureCoordinator {
                    capturedImage = try await captureCoordinator.withQuickAccessHidden(captureImage)
                } else {
                    capturedImage = try await captureImage()
                }
                let screenAnchor = NSRect(
                    x: screen.frame.origin.x + rect.origin.x,
                    y: screen.frame.origin.y + rect.origin.y,
                    width: rect.width,
                    height: rect.height
                )
                guard translationGeneration.isCurrent(requestID), !Task.isCancelled else { return }
                performTranslation(
                    image: capturedImage,
                    anchor: screenAnchor,
                    anchorScreen: screen,
                    requestID: requestID,
                    options: options
                )
            } catch {
                guard translationGeneration.isCurrent(requestID), !Task.isCancelled else { return }
                translationTask = nil
                translationGeneration.invalidate()
                showToast(
                    String(localized: "Translation: \(error.localizedDescription)"),
                    icon: "exclamationmark.triangle",
                    iconColor: .recoveryWarning,
                    screen: screen
                )
            }
        }
    }

    // MARK: - Translation (OCR only; actual translation runs in the unified panel)

    private func performTranslation(
        image: CGImage,
        anchor: NSRect?,
        anchorScreen: NSScreen?,
        requestID: UUID,
        options: TranslationRequestOptions,
        reusing existingWindow: TranslationPanel? = nil
    ) {
        guard translationGeneration.isCurrent(requestID) else { return }
        let window = existingWindow ?? makeResultWindow(anchor: anchor, anchorScreen: anchorScreen, options: options)
        window.panelState.sourceImage = image
        window.onRetryOCR = { [weak self, weak window] in
            guard let self, let window, self.resultWindow === window,
                  let sourceImage = window.panelState.sourceImage else { return }
            let retryID = self.translationGeneration.begin()
            self.translationTask?.cancel()
            var latestOptions = options
            latestOptions.target = window.panelState.target
            self.performTranslation(
                image: sourceImage,
                anchor: anchor,
                anchorScreen: anchorScreen,
                requestID: retryID,
                options: latestOptions,
                reusing: window
            )
        }
        window.onOpenInOCR = { [weak self, weak window] in
            guard let self, let window, self.resultWindow === window,
                  let sourceImage = window.panelState.sourceImage else { return }
            let screen = window.screen ?? anchorScreen
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.closeResultWindow(window)
            if let onOpenInOCR = self.onOpenInOCR {
                onOpenInOCR(sourceImage, screen)
            } else if let ocr = self.ocrCoordinator ?? AppDelegate.shared?.ocrCoordinator {
                ocr.startOCR(image: sourceImage, anchorScreen: screen)
            }
            CATransaction.commit()
        }
        window.showRecognizing()

        translationTask = Task { [weak self, weak window] in
            guard let self else { return }
            do {
                let regions = try await recognizeText(image)
                guard let window,
                      translationGeneration.isCurrent(requestID),
                      resultWindow === window else { return }
                translationTask = nil
                if regions.isEmpty {
                    // Keep the panel open with inline Retry + Open in OCR instead of closing to a toast.
                    window.showOCREmpty()
                    return
                }
                var currentOptions = options
                currentOptions.target = window.panelState.target
                showTranslation(
                    in: window,
                    regions: regions,
                    options: currentOptions,
                    anchor: anchor,
                    anchorScreen: anchorScreen
                )
            } catch {
                guard let window,
                      translationGeneration.isCurrent(requestID),
                      resultWindow === window,
                      !Task.isCancelled else { return }
                translationTask = nil
                // Keep OCR failures inside the panel with inline Retry + Open in OCR.
                window.showOCRFailed(message: String(localized: "OCR failed: \(error.localizedDescription)"))
                logger.error("OCR error: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func makeResultWindow(
        anchor: NSRect?,
        anchorScreen: NSScreen?,
        options: TranslationRequestOptions? = nil,
        companionWindow: NSWindow? = nil
    ) -> TranslationPanel {
        resultWindow?.close()
        let window = TranslationPanel(
            settings: settings,
            anchor: anchor,
            anchorScreen: anchorScreen,
            options: options,
            companionWindow: companionWindow
        )
        window.onClose = { [weak self, weak window] in
            guard let self, let window, self.resultWindow === window else { return }
            self.closeResultWindow(window)
        }
        window.onPinChanged = { [weak self, weak window] isPinned in
            guard let self, let window, self.resultWindow === window else { return }
            window.setPinned(isPinned)
        }
        resultWindow = window
        return window
    }

    private func showTranslation(
        in existingWindow: TranslationPanel? = nil,
        regions: [TextRegion],
        options: TranslationRequestOptions,
        anchor: NSRect?,
        anchorScreen: NSScreen?,
        companionWindow: NSWindow? = nil
    ) {
        let window = existingWindow ?? makeResultWindow(
            anchor: anchor,
            anchorScreen: anchorScreen,
            options: options,
            companionWindow: companionWindow
        )
        window.showTranslation(regions: regions, options: options)
    }

    private func closeResultWindow(_ window: TranslationPanel) {
        guard resultWindow === window else { return }
        translationTask?.cancel()
        translationTask = nil
        translationGeneration.invalidate()
        window.close()
        resultWindow = nil
    }

    private func beginSelectedTextFlow(
        options: TranslationRequestOptions,
        reusing existingWindow: TranslationPanel? = nil
    ) {
        let requestID = existingWindow == nil ? beginTranslationRequest() : translationGeneration.begin()
        translationTask?.cancel()
        translationTask = Task { [weak self, weak existingWindow] in
            guard let self else { return }
            guard isAccessibilityTrusted() else {
                // Single calm inline recovery inside the panel — eliminates the 4-window permission storm.
                let (anchor, screen) = Self.mouseAnchor()
                let panel = existingWindow ?? makeResultWindow(anchor: anchor, anchorScreen: screen, options: options)
                panel.onOpenAccessibilitySettings = { [weak self] in
                    self?.openAccessibilitySettings()
                }
                panel.onRetryPermission = { [weak self, weak panel] in
                    guard let self, let panel, self.resultWindow === panel else { return }
                    var updated = options
                    updated.target = panel.panelState.target
                    self.beginSelectedTextFlow(options: updated, reusing: panel)
                }
                panel.showPermissionRequired(
                    message: String(localized: "Allow Accessibility to translate selected text")
                )
                finishTranslationRequest(requestID)
                return
            }

            guard let text = await readSelectedText(),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                guard translationGeneration.isCurrent(requestID), !Task.isCancelled else { return }
                if let existingWindow {
                    closeResultWindow(existingWindow)
                }
                showToast(
                    String(localized: "No selected text found"),
                    icon: "text.cursor",
                    iconColor: .recoveryWarning
                )
                finishTranslationRequest(requestID)
                return
            }

            guard translationGeneration.isCurrent(requestID), !Task.isCancelled else { return }
            let region = TextRegion(text: text, boundingBox: .zero, confidence: 1)
            let (anchor, screen) = Self.mouseAnchor()
            var updated = options
            if let existingWindow {
                updated.target = existingWindow.panelState.target
            }
            showTranslation(
                in: existingWindow,
                regions: [region],
                options: updated,
                anchor: anchor,
                anchorScreen: screen
            )
            translationTask = nil
        }
    }

    private func submitTypedText(
        _ text: String,
        in panel: TranslationPanel,
        options: TranslationRequestOptions
    ) {
        do {
            let region = try TypedTranslationInput(rawText: text).makeTextRegion()
            var updated = options
            updated.target = panel.panelState.target
            showTranslation(
                in: panel,
                regions: [region],
                options: updated,
                anchor: nil,
                anchorScreen: panel.screen ?? NSScreen.main
            )
        } catch {
            showToast(error.localizedDescription, icon: "text.cursor", iconColor: .recoveryWarning)
        }
    }

    @discardableResult
    private func beginTranslationRequest(closingResultWindow: Bool = true) -> UUID {
        dismissOverlay()
        translationTask?.cancel()
        translationTask = nil
        if closingResultWindow {
            resultWindow?.close()
            resultWindow = nil
        }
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

    // MARK: - Helpers

    private func dismissOverlay(releaseArbiter: Bool = true) {
        frozenAreaSelector.dismiss()
        if releaseArbiter {
            releaseTranslationSelectionArbiterSlot()
        }
    }

    private func showToast(
        _ message: String,
        icon: String = "checkmark.circle.fill",
        iconColor: NSColor = .systemGreen,
        screen: NSScreen? = nil
    ) {
        ToastPresenter.shared.show(
            message: message,
            icon: icon,
            iconColor: iconColor,
            screen: screen
        )
    }
}
