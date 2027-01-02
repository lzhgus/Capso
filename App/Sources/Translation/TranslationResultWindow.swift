// App/Sources/Translation/TranslationResultWindow.swift
import AppKit
import SwiftUI
import SharedKit
import OCRKit
import TranslationKit

@MainActor
final class TranslationResultWindow: NSPanel {
    private static let cardWidth: CGFloat = 420
    private static let recognizingHeight: CGFloat = 160

    private let settings: AppSettings
    private let anchor: NSRect?
    private let anchorScreen: NSScreen?
    private var dismissTimer: Timer?
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    let controls = TranslationImageControls()
    var isPinned: Bool { controls.pinned }
    private var translationCompleted = false
    private var lastProgrammaticFrame: NSRect?

    var onClose: (() -> Void)?
    private var card: TranslationCard?
    private var imageWindow: TranslationImageWindow?
    private var isInteracting = false
    private var draggedTopLeft: NSPoint?

    override var canBecomeKey: Bool { true }

    init(
        settings: AppSettings,
        anchor: NSRect?,
        anchorScreen: NSScreen?
    ) {
        self.settings = settings
        self.anchor = anchor
        self.anchorScreen = anchorScreen

        let frame = Self.positionedFrame(
            size: NSSize(width: Self.cardWidth, height: Self.recognizingHeight),
            anchor: anchor,
            anchorScreen: anchorScreen,
            position: settings.translationCardPosition
        )

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        controls.pinChanged = { [weak self] in self?.updatePinning() }
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .transient]
        // SwiftUI claims every press on the card, so the header drags the window itself.
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    func showRecognizing() {
        translationCompleted = false
        disarmAutoDismiss()
        resize(height: Self.recognizingHeight)
        contentView = NSHostingView(rootView: TranslationRecognizingView(
            onClose: { [weak self] in self?.onClose?() }
        ))
        makeKeyAndOrderFront(nil)
    }

    func showTranslation(
        regions: [TextRegion],
        target: String,
        capture: CGImage?,
        provider: TranslationProviderKind,
        providers: TranslationProviders
    ) {
        translationCompleted = false
        disarmAutoDismiss()
        let lines = regions.map {
            TranslationTextLine(text: $0.text, frame: $0.boundingBox)
        }
        let sourceText = TranslationTextLayout.compose(lines)
        let image = capture.flatMap { bitmap -> ImageTranslation? in
            guard anchor != nil, let anchorScreen else { return nil }
            return ImageTranslation(original: bitmap, scale: anchorScreen.backingScaleFactor, lines: lines)
        }
        let autoCopy = settings.translationAutoCopy
        let card = TranslationCard(
            text: sourceText, target: target, second: settings.translationSecondLanguage,
            provider: provider, image: image,
            updates: providers.updates(for:),
            onCompletion: { [weak self] result in
                if autoCopy {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result, forType: .string)
                }
                self?.translationDidComplete()
            }
        )
        self.card = card
        resize(height: Self.preferredHeight(for: sourceText))
        let view = TranslationResultView(
            card: card,
            providers: providers,
            autoCopy: autoCopy,
            showOriginal: settings.translationShowOriginal,
            onClose: { [weak self] in self?.onClose?() },
            controls: controls,
            onInteraction: { [weak self] in self?.setInteracting($0) },
            onShowImage: { [weak self] in self?.showImage() },
            onHeight: { [weak self] height in
                // Resize outside SwiftUI layout. Never feed the measured window
                // size back into the view's preferred content height.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isVisible else { return }
                    self.resize(height: height)
                }
            }
        )
        // Only the panel sizes the plain host, avoiding recursive layout.
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        contentView = host
        makeKeyAndOrderFront(nil)
        card.start()
    }

    func cancelImageRequest() {
        card?.image?.cancel()
    }

    private func showImage() {
        guard let image = card?.image, image.isPresented, let anchor, let anchorScreen,
              let result = image.result, imageWindow == nil else { return }
        disarmAutoDismiss()
        orderOut(nil)
        let window = TranslationImageWindow(
            image: image, result: result, anchor: anchor, screen: anchorScreen,
            controls: controls, onCard: { [weak self] in self?.returnToCard() },
            onClose: { [weak self] in self?.onClose?() }
        )
        imageWindow = window
        window.show()
    }

    private func returnToCard() {
        imageWindow?.close()
        imageWindow = nil
        card?.image?.returnToCard()
        makeKeyAndOrderFront(nil)
        armAutoDismissIfNeeded()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if let card, modifiers == .command {
            if event.keyCode == 36 || event.keyCode == 76 {
                card.submit()
                return true
            }
            if event.charactersIgnoringModifiers?.lowercased() == "c" {
                if let text = Self.copyContent(responder: firstResponder, translation: card.translation) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                return true
            }
        }
        if card != nil, modifiers.isEmpty, event.keyCode == 53,
           (firstResponder as? OriginalTextView)?.hasMarkedText() != true {
            onClose?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    static func copyContent(responder: NSResponder?, translation: String?) -> String? {
        guard let editor = responder as? OriginalTextView, editor.selectedRange().length > 0 else {
            return translation
        }
        return (editor.string as NSString).substring(with: editor.selectedRange())
    }

    static func editorHeight(for text: String) -> CGFloat {
        min(180, max(60, textHeight(text, fontSize: 13, width: 366) + 22))
    }

    static func preferredHeight(for text: String, original: String? = nil) -> CGFloat {
        let result = max(240, 150 + textHeight(text, fontSize: 15, width: 388))
        return min(520, result + (original.map { editorHeight(for: $0) + 14 } ?? 0))
    }

    private static func textHeight(_ text: String, fontSize: CGFloat, width: CGFloat) -> CGFloat {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        return ceil((String(text.prefix(2500)) as NSString).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: fontSize), .paragraphStyle: paragraph]
        ).height)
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

    func setInteracting(_ value: Bool) {
        isInteracting = value
        if value { disarmAutoDismiss() } else { armAutoDismissIfNeeded() }
    }

    private func armAutoDismissIfNeeded() {
        guard translationCompleted, !isPinned, !isInteracting, imageWindow == nil, card?.image?.isPresented != true else { return }
        disarmAutoDismiss()
        if settings.translationAutoDismiss == .afterDelay {
            dismissTimer = Timer.scheduledTimer(
                withTimeInterval: settings.translationAutoDismissDelay,
                repeats: false
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.translationCompleted, !self.isPinned, !self.isInteracting,
                          self.imageWindow == nil, self.card?.image?.request == nil else { return }
                    self.onClose?()
                }
            }
        }
        if settings.translationAutoDismiss == .clickOutside {
            installClickOutsideMonitors()
        }
    }

    func setPinned(_ pinned: Bool) {
        controls.pinned = pinned
    }

    private func updatePinning() {
        level = isPinned ? .screenSaver : .floating
        imageWindow?.updateLevels()
        if isPinned {
            disarmAutoDismiss()
        } else {
            armAutoDismissIfNeeded()
        }
    }

    override func close() {
        imageWindow?.close()
        imageWindow = nil
        card?.image?.close()
        card?.cancel()
        card = nil
        translationCompleted = false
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
            position: settings.translationCardPosition
        )
        let resized = Self.frameAfterResize(
            currentFrame: frame, lastProgrammaticFrame: lastProgrammaticFrame, preferredFrame: preferredFrame
        )
        if let lastProgrammaticFrame, frame.origin != lastProgrammaticFrame.origin {
            draggedTopLeft = NSPoint(x: resized.minX, y: resized.maxY)
        }
        var desired = preferredFrame
        if let draggedTopLeft {
            desired.origin = NSPoint(x: draggedTopLeft.x, y: draggedTopLeft.y - height)
        }
        let display = draggedTopLeft == nil ? anchorScreen ?? screen : screen
        guard let visible = (display ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        let constrained = Self.clamped(desired, to: visible)
        if frame != constrained { setFrame(constrained, display: true) }
        lastProgrammaticFrame = frame
    }

    static func clamped(_ frame: NSRect, to visible: NSRect) -> NSRect {
        let width = min(frame.width, visible.width)
        let height = min(frame.height, visible.height)
        return NSRect(
            x: min(max(frame.minX, visible.minX), visible.maxX - width),
            y: min(max(frame.minY, visible.minY), visible.maxY - height),
            width: width, height: height
        )
    }

    private func installClickOutsideMonitors() {
        removeClickOutsideMonitors()
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            if !self.isPinned && event.window !== self {
                self.onClose?()
            }
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, !self.isPinned else { return }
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

    private static func positionedFrame(
        size: NSSize,
        anchor: NSRect?,
        anchorScreen: NSScreen?,
        position: TranslationCardPosition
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
        case .centerScreen, .rememberLast:
            return centered()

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

private struct TranslationRecognizingView: View {
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button(action: onClose) {
                    Circle()
                        .fill(Color.red.opacity(0.9))
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color.black.opacity(0.2), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("Close")
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .dragsWindow()

            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text("Recognizing text…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, 24)
        }
        .frame(width: 420, height: 160)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}
