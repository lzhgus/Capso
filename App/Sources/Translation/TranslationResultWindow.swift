// App/Sources/Translation/TranslationResultWindow.swift
import AppKit
import SwiftUI
import SharedKit
import OCRKit
import TranslationKit

/// Unified floating panel name for Translation (`.compose` + `.recognizing` +
/// inline OCR/permission recovery + `.translating` with in-place language switching).
typealias TranslationPanel = TranslationResultWindow

@MainActor
final class TranslationResultWindow: NSPanel {
    private static let cardWidth: CGFloat = 420
    private static let recognizingHeight: CGFloat = 160
    private static let composeHeight: CGFloat = 300
    private static let recoveryHeight: CGFloat = 190

    /// Last user-dragged panel origin for `TranslationCardPosition.rememberLast`.
    static var lastRememberedOrigin: NSPoint?

    let panelState: TranslationPanelState
    private let settings: AppSettings
    private let anchor: NSRect?
    private let anchorScreen: NSScreen?
    private var dismissTimer: Timer?
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var isPinned = false
    private var translationCompleted = false
    private var lastProgrammaticFrame: NSRect?

    var onClose: (() -> Void)? {
        didSet { panelState.onClose = onClose }
    }
    var onPinChanged: ((Bool) -> Void)? {
        didSet { panelState.onPinChanged = onPinChanged }
    }
    var onTargetLanguageChanged: ((String) -> Void)? {
        didSet { panelState.onTargetLanguageChanged = onTargetLanguageChanged }
    }
    var onSubmitCompose: ((String) -> Void)? {
        didSet { panelState.onSubmitCompose = onSubmitCompose }
    }
    var onRetryOCR: (() -> Void)? {
        didSet { panelState.onRetryOCR = onRetryOCR }
    }
    var onOpenInOCR: (() -> Void)? {
        didSet { panelState.onOpenInOCR = onOpenInOCR }
    }
    var onOpenAccessibilitySettings: (() -> Void)? {
        didSet { panelState.onOpenAccessibilitySettings = onOpenAccessibilitySettings }
    }
    var onRetryPermission: (() -> Void)? {
        didSet { panelState.onRetryPermission = onRetryPermission }
    }

    override var canBecomeKey: Bool { true }

    init(
        settings: AppSettings,
        anchor: NSRect?,
        anchorScreen: NSScreen?,
        options: TranslationRequestOptions? = nil
    ) {
        self.settings = settings
        self.anchor = anchor
        self.anchorScreen = anchorScreen

        let initialOptions = options ?? TranslationRequestOptions(settings: settings)
        let showNotice = initialOptions.connection.provider != .apple && !settings.translationOnboardingShown
        self.panelState = TranslationPanelState(
            target: initialOptions.target,
            provider: initialOptions.connection.provider,
            providerConfig: initialOptions.config,
            autoCopy: initialOptions.autoCopy,
            showOriginal: settings.translationShowOriginal,
            showExternalProviderNotice: showNotice
        )

        let frame = Self.positionedFrame(
            size: NSSize(width: Self.cardWidth, height: Self.recognizingHeight),
            anchor: anchor,
            anchorScreen: anchorScreen,
            position: settings.translationCardPosition,
            rememberedOrigin: Self.lastRememberedOrigin
        )

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .transient]
        // SwiftUI claims every press on the card, so the header drags the window itself.
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        panelState.onTranslationCompleted = { [weak self] in
            self?.translationDidComplete()
        }
        panelState.onDismissExternalNotice = { [weak settings] in
            settings?.translationOnboardingShown = true
        }
        panelState.onWindowDragged = { [weak self] origin in
            Self.lastRememberedOrigin = origin
            self?.lastProgrammaticFrame = nil
        }

        let hostingView = NSHostingView(rootView: TranslationResultView(state: panelState))
        hostingView.sizingOptions = []
        contentView = hostingView
        lastProgrammaticFrame = frame
    }

    func showCompose(initialText: String = "", options: TranslationRequestOptions) {
        translationCompleted = false
        disarmAutoDismiss()
        panelState.composeText = initialText
        panelState.target = options.target
        panelState.provider = options.connection.provider
        panelState.providerConfig = options.config
        panelState.autoCopy = options.autoCopy
        panelState.mode = .compose
        panelState.height = Self.composeHeight
        resize(height: Self.composeHeight)
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        focusComposeEditor()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible, self.panelState.mode == .compose else { return }
            self.focusComposeEditor()
        }
    }

    func showRecognizing() {
        translationCompleted = false
        disarmAutoDismiss()
        panelState.mode = .recognizing
        panelState.height = Self.recognizingHeight
        resize(height: Self.recognizingHeight)
        orderFrontRegardless()
    }

    func showOCREmpty() {
        translationCompleted = false
        disarmAutoDismiss()
        panelState.mode = .ocrEmpty
        panelState.height = Self.recoveryHeight
        resize(height: Self.recoveryHeight)
        orderFrontRegardless()
    }

    func showOCRFailed(message: String) {
        translationCompleted = false
        disarmAutoDismiss()
        panelState.mode = .ocrFailed(message)
        panelState.height = Self.recoveryHeight
        resize(height: Self.recoveryHeight)
        orderFrontRegardless()
    }

    func showPermissionRequired(message: String) {
        translationCompleted = false
        disarmAutoDismiss()
        panelState.mode = .permissionRequired(message)
        panelState.height = Self.recoveryHeight
        resize(height: Self.recoveryHeight)
        orderFrontRegardless()
    }

    func showTranslation(
        regions: [TextRegion],
        options: TranslationRequestOptions
    ) {
        translationCompleted = false
        disarmAutoDismiss()
        let sourceText = TranslationTextLayout.compose(regions.map {
            TranslationTextLine(text: $0.text, frame: $0.boundingBox)
        })
        let height = Self.preferredHeight(for: sourceText)
        panelState.setTranslation(
            regions: regions,
            options: options,
            precomposedSourceText: sourceText,
            height: height
        )
        resize(height: height)
        orderFrontRegardless()
    }

    private func focusComposeEditor() {
        guard isVisible else { return }
        contentView?.layoutSubtreeIfNeeded()
        guard let textView = contentView?.firstSubview(of: NSTextView.self),
              firstResponder !== textView else {
            return
        }
        makeFirstResponder(textView)
    }

    static func preferredHeight(for text: String) -> CGFloat {
        let estimatedLineCount = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { count, line in
                count + max(1, Int(ceil(Double(line.count) / 48)))
            }
        let estimatedHeight = 130 + CGFloat(estimatedLineCount) * 22
        return min(520, max(240, estimatedHeight))
    }

    static func frameAfterResize(
        currentFrame: NSRect,
        lastProgrammaticFrame: NSRect?,
        preferredFrame: NSRect
    ) -> NSRect {
        guard let lastProgrammaticFrame,
              abs(currentFrame.minX - lastProgrammaticFrame.minX) > 0.5
                || abs(currentFrame.minY - lastProgrammaticFrame.minY) > 0.5 else {
            return preferredFrame
        }
        return NSRect(
            x: currentFrame.minX,
            y: currentFrame.maxY - preferredFrame.height,
            width: preferredFrame.width,
            height: preferredFrame.height
        )
    }

    func translationDidComplete() {
        guard !translationCompleted else { return }
        translationCompleted = true
        armAutoDismissIfNeeded()
    }

    private func armAutoDismissIfNeeded() {
        guard translationCompleted, !isPinned else { return }
        disarmAutoDismiss()
        if settings.translationAutoDismiss == .afterDelay {
            dismissTimer = Timer.scheduledTimer(
                withTimeInterval: settings.translationAutoDismissDelay,
                repeats: false
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.translationCompleted, !self.isPinned else { return }
                    self.onClose?()
                }
            }
        }
        if settings.translationAutoDismiss == .clickOutside {
            installClickOutsideMonitors()
        }
    }

    func setPinned(_ pinned: Bool) {
        isPinned = pinned
        panelState.isPinned = pinned
        level = pinned ? .screenSaver : .floating
        if pinned {
            disarmAutoDismiss()
        } else {
            armAutoDismissIfNeeded()
        }
    }

    /// Returns `true` for the panel itself and any child/popover windows attached
    /// to it so clicking inside the language picker popover never dismisses the card.
    func ownsEventWindow(_ candidate: NSWindow?) -> Bool {
        guard let candidate else { return false }
        if candidate === self {
            return true
        }
        if let children = childWindows, children.contains(where: { $0 === candidate }) {
            return true
        }
        var currentParent = candidate.parent
        while let parent = currentParent {
            if parent === self { return true }
            currentParent = parent.parent
        }
        if panelState.isLanguagePickerPresented {
            let className = String(describing: type(of: candidate))
            if className.contains("Popover") {
                return true
            }
        }
        return false
    }

    override func close() {
        panelState.isLanguagePickerPresented = false
        disarmAutoDismiss()
        super.close()
    }

    private func disarmAutoDismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        removeClickOutsideMonitors()
    }

    private func resize(height: CGFloat) {
        let preferredFrame = Self.positionedFrame(
            size: NSSize(width: Self.cardWidth, height: height),
            anchor: anchor,
            anchorScreen: anchorScreen,
            position: settings.translationCardPosition,
            rememberedOrigin: Self.lastRememberedOrigin
        )
        let resizedFrame = Self.frameAfterResize(
            currentFrame: frame,
            lastProgrammaticFrame: lastProgrammaticFrame,
            preferredFrame: preferredFrame
        )
        let targetScreen = anchorScreen ?? screen ?? NSScreen.main ?? NSScreen.screens.first!
        let constrainedFrame = constrainFrameRect(resizedFrame, to: targetScreen)
        setFrame(constrainedFrame, display: true)
        lastProgrammaticFrame = constrainedFrame
    }

    private func installClickOutsideMonitors() {
        removeClickOutsideMonitors()
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            if !self.isPinned && !self.ownsEventWindow(event.window) {
                self.onClose?()
            }
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, !self.isPinned, !self.panelState.isLanguagePickerPresented else { return }
            self.onClose?()
        }
    }

    private func removeClickOutsideMonitors() {
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
    }

    static func positionedFrame(
        size: NSSize,
        anchor: NSRect?,
        anchorScreen: NSScreen?,
        position: TranslationCardPosition,
        rememberedOrigin: NSPoint? = nil
    ) -> NSRect {
        let screen = anchorScreen ?? NSScreen.main ?? NSScreen.screens.first!
        let visible = screen.visibleFrame
        let padding: CGFloat = 12

        func centered() -> NSRect {
            NSRect(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
        }

        switch position {
        case .centerScreen:
            return centered()

        case .rememberLast:
            guard let origin = rememberedOrigin else { return centered() }
            let clampedX = max(visible.minX + padding, min(visible.maxX - size.width - padding, origin.x))
            let clampedY = max(visible.minY + padding, min(visible.maxY - size.height - padding, origin.y))
            return NSRect(x: clampedX, y: clampedY, width: size.width, height: size.height)

        case .belowSelection:
            guard let anchor else { return centered() }
            let rawX = anchor.midX - size.width / 2
            let x = max(visible.minX + padding, min(visible.maxX - size.width - padding, rawX))
            let belowY = anchor.minY - size.height - padding
            if belowY >= visible.minY + padding {
                return NSRect(x: x, y: belowY, width: size.width, height: size.height)
            }
            let aboveY = anchor.maxY + padding
            if aboveY + size.height <= visible.maxY - padding {
                return NSRect(x: x, y: aboveY, width: size.width, height: size.height)
            }
            return centered()
        }
    }
}
