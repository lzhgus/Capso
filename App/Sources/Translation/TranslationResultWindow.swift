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

    struct CompanionPlacement: Equatable {
        let companionFrame: NSRect
        let panelFrame: NSRect
    }

    let panelState: TranslationPanelState
    private let settings: AppSettings
    private let anchor: NSRect?
    private let anchorScreen: NSScreen?
    /// Optional paired source window (e.g. `OCRWindow` when invoked via `⌘T`).
    /// Exempt from `clickOutside` auto-dismiss and paired side-by-side when space allows.
    weak var companionWindow: NSWindow?
    private var dismissTimer: Timer?
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var isPinned = false
    private var translationCompleted = false
    private var hasUserDragged = false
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
        options: TranslationRequestOptions? = nil,
        companionWindow: NSWindow? = nil
    ) {
        self.settings = settings
        self.anchor = anchor
        self.anchorScreen = anchorScreen
        self.companionWindow = companionWindow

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

        let initialSize = NSSize(width: Self.cardWidth, height: Self.recognizingHeight)
        let (frame, _) = Self.resolvePanelFrame(
            size: initialSize,
            anchor: anchor,
            anchorScreen: anchorScreen,
            position: settings.translationCardPosition,
            rememberedOrigin: Self.lastRememberedOrigin,
            companionWindow: companionWindow,
            fallbackScreen: nil,
            shiftCompanion: true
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

        panelState.onTranslationStarted = { [weak self] in
            self?.translationDidStart()
        }
        panelState.onTranslationCompleted = { [weak self] in
            self?.translationDidComplete()
        }
        panelState.onLanguagePickerPresentedChanged = { [weak self] isPresented in
            self?.languagePickerPresentationDidChange(isPresented)
        }
        panelState.onDismissExternalNotice = { [weak settings] in
            settings?.translationOnboardingShown = true
        }
        panelState.onWindowDragged = { [weak self] origin in
            Self.lastRememberedOrigin = origin
            self?.hasUserDragged = true
        }

        let hostingView = NSHostingView(rootView: TranslationResultView(state: panelState))
        hostingView.sizingOptions = []
        contentView = hostingView
        lastProgrammaticFrame = frame
    }

    func showCompose(initialText: String = "", options: TranslationRequestOptions) {
        translationCompleted = false
        disarmAutoDismiss()
        panelState.sourceImage = nil
        onOpenInOCR = nil
        onRetryOCR = nil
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
        panelState.sourceImage = nil
        onOpenInOCR = nil
        onRetryOCR = nil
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
        preferredFrame: NSRect,
        hasUserDragged: Bool = false
    ) -> NSRect {
        let movedFromProgrammatic = lastProgrammaticFrame.map {
            abs(currentFrame.minX - $0.minX) > 0.5
                || abs(currentFrame.minY - $0.minY) > 0.5
        } ?? false
        guard hasUserDragged || movedFromProgrammatic else {
            return preferredFrame
        }
        return NSRect(
            x: currentFrame.minX,
            y: currentFrame.maxY - preferredFrame.height,
            width: preferredFrame.width,
            height: preferredFrame.height
        )
    }

    func translationDidStart() {
        translationCompleted = false
        disarmAutoDismiss()
    }

    func translationDidComplete() {
        guard !translationCompleted else { return }
        translationCompleted = true
        armAutoDismissIfNeeded()
    }

    private func languagePickerPresentationDidChange(_ isPresented: Bool) {
        guard settings.translationAutoDismiss == .afterDelay else { return }
        if isPresented {
            dismissTimer?.invalidate()
            dismissTimer = nil
        } else {
            armAutoDismissIfNeeded()
        }
    }

    private func armAutoDismissIfNeeded() {
        guard translationCompleted, !isPinned else { return }
        disarmAutoDismiss()
        if settings.translationAutoDismiss == .afterDelay {
            guard !panelState.isLanguagePickerPresented else { return }
            let timer = Timer(
                timeInterval: settings.translationAutoDismissDelay,
                repeats: false
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          self.translationCompleted,
                          !self.isPinned,
                          !self.panelState.isLanguagePickerPresented else { return }
                    self.onClose?()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            dismissTimer = timer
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

    /// Returns `true` for the panel itself, its paired `companionWindow` (e.g. `OCRWindow`),
    /// and any child/popover windows attached to either so clicking inside the language picker
    /// or editing OCR text never dismisses the translation card.
    func ownsEventWindow(_ candidate: NSWindow?) -> Bool {
        guard let candidate else { return false }
        if Self.isWindow(candidate, ownedBy: self) {
            return true
        }
        if let companionWindow, companionWindow.isVisible,
           Self.isWindow(candidate, ownedBy: companionWindow) {
            return true
        }
        if panelState.isLanguagePickerPresented {
            let className = String(describing: type(of: candidate))
            if className.contains("Popover") {
                return true
            }
        }
        return false
    }

    private static func isWindow(_ candidate: NSWindow, ownedBy owner: NSWindow) -> Bool {
        if candidate === owner {
            return true
        }
        if let children = owner.childWindows, children.contains(where: { $0 === candidate }) {
            return true
        }
        var currentParent = candidate.parent
        while let parent = currentParent {
            if parent === owner { return true }
            currentParent = parent.parent
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleEscapeEvent(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if !handleEscapeEvent(event) {
            super.sendEvent(event)
        }
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers.isEmpty && event.keyCode == EscapeKeyPressFilter.escapeKeyCode {
            if (firstResponder as? NSTextInputClient)?.hasMarkedText() == true {
                super.keyDown(with: event)
                return
            }
            if panelState.isLanguagePickerPresented {
                panelState.isLanguagePickerPresented = false
                return
            }
            guard !event.isARepeat else { return }
            EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
            dismissPanel()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if (firstResponder as? NSTextInputClient)?.hasMarkedText() == true {
            // Let the input context discard marked text natively without calling
            // `unmarkText()`, which would commit raw pinyin/kana.
            (firstResponder as? NSTextView)?.inputContext?.discardMarkedText()
            return
        }
        if panelState.isLanguagePickerPresented {
            panelState.isLanguagePickerPresented = false
            return
        }
        if let event = NSApp.currentEvent,
           event.type == .keyDown,
           event.keyCode == EscapeKeyPressFilter.escapeKeyCode {
            guard !event.isARepeat else { return }
            EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
        }
        dismissPanel()
    }

    private func handleEscapeEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.isEmpty && event.keyCode == EscapeKeyPressFilter.escapeKeyCode else {
            return false
        }
        // Let active IME composition handle Escape natively without committing raw pinyin/kana.
        guard (firstResponder as? NSTextInputClient)?.hasMarkedText() != true else {
            return false
        }
        // Let the language picker popover handle Escape without closing the translation panel.
        guard !panelState.isLanguagePickerPresented else {
            return false
        }
        guard !event.isARepeat else { return true }
        EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
        dismissPanel()
        return true
    }

    private func dismissPanel() {
        if let onClose {
            onClose()
        } else {
            close()
        }
    }

    override func close() {
        translationCompleted = false
        disarmAutoDismiss()
        panelState.isLanguagePickerPresented = false
        panelState.sourceImage = nil
        onOpenInOCR = nil
        onRetryOCR = nil
        companionWindow = nil
        super.close()
    }

    private func disarmAutoDismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        removeClickOutsideMonitors()
    }

    private func resize(height: CGFloat) {
        if let lastProgrammaticFrame,
           abs(frame.minX - lastProgrammaticFrame.minX) > 0.5
            || abs(frame.minY - lastProgrammaticFrame.minY) > 0.5 {
            hasUserDragged = true
        }
        let targetSize = NSSize(width: Self.cardWidth, height: height)
        let activeCompanion = (!hasUserDragged && companionWindow?.isVisible == true) ? companionWindow : nil
        let (preferredFrame, resolvedScreen) = Self.resolvePanelFrame(
            size: targetSize,
            anchor: anchor,
            anchorScreen: anchorScreen,
            position: settings.translationCardPosition,
            rememberedOrigin: Self.lastRememberedOrigin,
            companionWindow: activeCompanion,
            fallbackScreen: screen,
            shiftCompanion: true
        )
        let resizedFrame = Self.frameAfterResize(
            currentFrame: frame,
            lastProgrammaticFrame: lastProgrammaticFrame,
            preferredFrame: preferredFrame,
            hasUserDragged: hasUserDragged
        )
        let targetScreen = hasUserDragged ? (screen ?? resolvedScreen) : resolvedScreen
        let constrainedFrame = constrainFrameRect(resizedFrame, to: targetScreen)
        setFrame(constrainedFrame, display: true)
        lastProgrammaticFrame = constrainedFrame
    }

    private static func resolvePanelFrame(
        size: NSSize,
        anchor: NSRect?,
        anchorScreen: NSScreen?,
        position: TranslationCardPosition,
        rememberedOrigin: NSPoint?,
        companionWindow: NSWindow?,
        fallbackScreen: NSScreen?,
        shiftCompanion: Bool
    ) -> (frame: NSRect, screen: NSScreen) {
        if let companionWindow {
            let companionScreen = companionWindow.screen
                ?? anchorScreen
                ?? fallbackScreen
                ?? NSScreen.main
                ?? NSScreen.screens.first!
            let placement = Self.pairedSideBySidePlacement(
                companionFrame: companionWindow.frame,
                panelSize: size,
                visibleFrame: companionScreen.visibleFrame
            )
            if shiftCompanion, placement.companionFrame.origin != companionWindow.frame.origin {
                companionWindow.setFrameOrigin(placement.companionFrame.origin)
            }
            return (placement.panelFrame, companionScreen)
        }

        let targetScreen = anchorScreen ?? fallbackScreen ?? NSScreen.main ?? NSScreen.screens.first!
        let frame = Self.positionedFrame(
            size: size,
            anchor: anchor,
            anchorScreen: targetScreen,
            position: position,
            rememberedOrigin: rememberedOrigin
        )
        return (frame, targetScreen)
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

    /// Computes non-overlapping side-by-side placement for a paired `companionWindow`
    /// (such as `OCRWindow`) and `TranslationResultWindow`. Fits cleanly side-by-side
    /// on 13"/14" displays (`1440pt`/`1512pt` wide) by gently shifting the companion left
    /// when both windows fit together inside `visibleFrame`.
    static func pairedSideBySidePlacement(
        companionFrame: NSRect,
        panelSize: NSSize,
        visibleFrame: NSRect,
        gap: CGFloat = 12,
        edgePadding: CGFloat = 12
    ) -> CompanionPlacement {
        let minY = visibleFrame.minY + edgePadding
        let maxY = max(minY, visibleFrame.maxY - panelSize.height - edgePadding)
        let alignedY = max(minY, min(companionFrame.maxY - panelSize.height, maxY))

        let rightX = companionFrame.maxX + gap
        if rightX + panelSize.width <= visibleFrame.maxX - edgePadding {
            return CompanionPlacement(
                companionFrame: companionFrame,
                panelFrame: NSRect(x: rightX, y: alignedY, width: panelSize.width, height: panelSize.height)
            )
        }

        let leftX = companionFrame.minX - gap - panelSize.width
        if leftX >= visibleFrame.minX + edgePadding {
            return CompanionPlacement(
                companionFrame: companionFrame,
                panelFrame: NSRect(x: leftX, y: alignedY, width: panelSize.width, height: panelSize.height)
            )
        }

        let totalWidth = companionFrame.width + gap + panelSize.width
        if visibleFrame.width >= totalWidth + edgePadding * 2 {
            let centeredX = (visibleFrame.midX - totalWidth / 2).rounded()
            let minCompanionX = visibleFrame.minX + edgePadding
            let maxCompanionX = visibleFrame.maxX - edgePadding - totalWidth
            let shiftedCompanionX = max(minCompanionX, min(centeredX, maxCompanionX))
            let shiftedCompanionFrame = NSRect(
                x: shiftedCompanionX,
                y: companionFrame.origin.y,
                width: companionFrame.width,
                height: companionFrame.height
            )
            let panelX = shiftedCompanionFrame.maxX + gap
            return CompanionPlacement(
                companionFrame: shiftedCompanionFrame,
                panelFrame: NSRect(x: panelX, y: alignedY, width: panelSize.width, height: panelSize.height)
            )
        }

        // Narrow display fallback: leave companion untouched and align panel near the trailing edge.
        let fallbackX = max(visibleFrame.minX + edgePadding, visibleFrame.maxX - panelSize.width - edgePadding)
        return CompanionPlacement(
            companionFrame: companionFrame,
            panelFrame: NSRect(x: fallbackX, y: alignedY, width: panelSize.width, height: panelSize.height)
        )
    }
}
