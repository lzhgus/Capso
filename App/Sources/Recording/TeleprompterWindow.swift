// App/Sources/Recording/TeleprompterWindow.swift
import AppKit
import Observation
import SharedKit
import SwiftUI

@MainActor
@Observable
final class TeleprompterState {
    private let settings: AppSettings
    @ObservationIgnored private let scriptPersistenceDebounceInterval: TimeInterval
    @ObservationIgnored nonisolated(unsafe) private var persistScriptWorkItem: DispatchWorkItem?
    @ObservationIgnored private var hasPendingScriptPersistence = false

    var scriptText: String {
        didSet {
            guard oldValue != scriptText else { return }
            hasReadableText = Self.computeHasReadableText(scriptText)
            if isEditing {
                scheduleScriptPersistence()
            } else {
                flushScriptPersistence()
            }
        }
    }
    private(set) var hasReadableText: Bool
    var fontSize: Double {
        didSet { settings.teleprompterFontSize = fontSize }
    }
    var scrollSpeed: Double {
        didSet { settings.teleprompterSpeed = scrollSpeed }
    }
    var backgroundOpacity: Double {
        didSet {
            let clamped = min(max(backgroundOpacity, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
            if backgroundOpacity != clamped {
                backgroundOpacity = clamped
                return
            }
            settings.teleprompterOpacity = clamped
        }
    }
    var isEditing: Bool = false {
        didSet {
            if oldValue && !isEditing {
                flushScriptPersistence()
            }
        }
    }
    @ObservationIgnored var onScrollingChanged: ((Bool) -> Void)?
    var isScrolling = false {
        didSet {
            if oldValue != isScrolling { onScrollingChanged?(isScrolling) }
        }
    }
    @ObservationIgnored var onScrollOffsetChanged: ((CGFloat) -> Void)?
    @ObservationIgnored var scrollOffset: CGFloat = 0 {
        didSet {
            if oldValue != scrollOffset {
                onScrollOffsetChanged?(scrollOffset)
            }
        }
    }
    @ObservationIgnored var maxScrollOffset: CGFloat = 0

    static let fontSizeRange: ClosedRange<Double> = 14...48
    static let speedRange: ClosedRange<Double> = 10...150
    static let opacityRange: ClosedRange<Double> = AppSettings.teleprompterOpacityRange
    static let defaultOpacity: Double = AppSettings.defaultTeleprompterOpacity

    private static func computeHasReadableText(_ text: String) -> Bool {
        text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    init(
        settings: AppSettings,
        scriptPersistenceDebounceInterval: TimeInterval = 0.3
    ) {
        self.settings = settings
        self.scriptPersistenceDebounceInterval = scriptPersistenceDebounceInterval
        let initialText = settings.teleprompterText
        self.scriptText = initialText
        let readable = Self.computeHasReadableText(initialText)
        self.hasReadableText = readable
        self.fontSize = min(max(settings.teleprompterFontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        self.scrollSpeed = min(max(settings.teleprompterSpeed, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        self.backgroundOpacity = settings.teleprompterOpacity
        if !readable {
            self.isEditing = true
        }
    }

    deinit {
        persistScriptWorkItem?.cancel()
    }

    private func scheduleScriptPersistence() {
        hasPendingScriptPersistence = true
        persistScriptWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flushScriptPersistence()
            }
        }
        persistScriptWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + scriptPersistenceDebounceInterval, execute: work)
    }

    func flushScriptPersistence() {
        persistScriptWorkItem?.cancel()
        persistScriptWorkItem = nil
        guard hasPendingScriptPersistence || settings.teleprompterText != scriptText else { return }
        hasPendingScriptPersistence = false
        settings.teleprompterText = scriptText
    }

    func toggleScrolling() {
        if isEditing {
            isEditing = false
        }
        if !isScrolling && maxScrollOffset > 0 && scrollOffset >= maxScrollOffset {
            scrollOffset = 0
        }
        isScrolling.toggle()
    }

    func toggleEditing() {
        isEditing.toggle()
        if isEditing {
            isScrolling = false
        }
    }

    func resetScroll() {
        scrollOffset = 0
        isScrolling = false
    }

    func advanceScroll(byDeltaTime dt: TimeInterval) {
        guard isScrolling, !isEditing, dt > 0 else { return }
        guard maxScrollOffset > 0 else {
            isScrolling = false
            scrollOffset = 0
            return
        }
        let next = scrollOffset + CGFloat(scrollSpeed * dt)
        if next >= maxScrollOffset {
            scrollOffset = maxScrollOffset
            isScrolling = false
        } else {
            scrollOffset = next
        }
    }
}

/// Borderless translucent floating teleprompter window.
/// Marked `sharingType = .none` and excluded via `SCContentFilter` so it is never captured.
@MainActor
final class TeleprompterWindow: NSPanel {
    static let defaultSize = NSSize(width: 540, height: 220)
    static let minimumSize = NSSize(width: 380, height: 150)

    let state: TeleprompterState
    var onClose: (() -> Void)?

    @MainActor
    private final class DisplayLinkTargetProxy: NSObject {
        private weak var owner: TeleprompterWindow?

        init(owner: TeleprompterWindow) {
            self.owner = owner
            super.init()
        }

        @objc func tick(_ link: CADisplayLink) {
            guard let owner else {
                link.invalidate()
                return
            }
            owner.handleDisplayLink(link)
        }
    }

    private final class DisplayLinkHolder {
        nonisolated(unsafe) var displayLink: CADisplayLink?

        func invalidate() {
            displayLink?.invalidate()
            displayLink = nil
        }

        deinit {
            displayLink?.invalidate()
        }
    }

    private let displayLinkHolder = DisplayLinkHolder()
    private var lastTickTimestamp: TimeInterval?

    init(screen: NSScreen, settings: AppSettings) {
        self.state = TeleprompterState(settings: settings)
        let frame = Self.topCenterFrame(size: Self.defaultSize, visibleFrame: screen.visibleFrame)

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )

        level = NSWindow.Level.statusBar + 1
        isOpaque = false
        backgroundColor = .clear
        // Disable WindowServer dynamic alpha shadow on the transparent borderless panel so
        // 60Hz scrolling never triggers WindowServer alpha-mask shadow recomputation.
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        // Prevent ScreenCaptureKit / window server capture.
        sharingType = .none

        let view = TeleprompterView(
            state: state,
            onSnapToCamera: { [weak self] in self?.snapToTopCenterNearWebcam() },
            onClose: { [weak self] in self?.closeFromUserAction() }
        )
        installContent(NSHostingView(rootView: view))
        contentMinSize = Self.minimumSize
        state.onScrollingChanged = { [weak self] scrolling in
            self?.setScrollTimer(active: scrolling)
        }
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        var frame = frameRect
        frame.size.width = max(frame.width, Self.minimumSize.width)
        frame.size.height = max(frame.height, Self.minimumSize.height)
        super.setFrame(frame, display: flag)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func show() {
        orderFrontRegardless()
        makeKey()
    }

    /// Computes a frame centered horizontally near the top edge (right below the webcam / notch).
    static func topCenterFrame(
        size: NSSize,
        visibleFrame: CGRect,
        topMargin: CGFloat = 6
    ) -> CGRect {
        let clampedWidth = min(size.width, max(minimumSize.width, visibleFrame.width - 16))
        let clampedHeight = min(size.height, max(minimumSize.height, visibleFrame.height - 16))
        let x = visibleFrame.midX - clampedWidth / 2
        let y = visibleFrame.maxY - clampedHeight - topMargin
        return CGRect(
            x: max(visibleFrame.minX + 8, min(x, visibleFrame.maxX - clampedWidth - 8)),
            y: max(visibleFrame.minY + 8, min(y, visibleFrame.maxY - clampedHeight - topMargin)),
            width: clampedWidth,
            height: clampedHeight
        )
    }

    func snapToTopCenterNearWebcam(animated: Bool = true) {
        guard let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let targetFrame = Self.topCenterFrame(size: frame.size, visibleFrame: targetScreen.visibleFrame)
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().setFrame(targetFrame, display: true)
            }
        } else {
            setFrame(targetFrame, display: true)
        }
    }

    private var hasFocusedTextInput: Bool {
        if let textView = firstResponder as? NSTextView, textView.isEditable {
            return true
        }
        return firstResponder is NSTextField
    }

    func shouldHandleSpaceToggle(for event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 49, !state.isEditing, !hasFocusedTextInput else {
            return false
        }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option, .shift])
        return modifiers.isEmpty
    }

    func shouldHandleEscapeExitEditing(for event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 53, state.isEditing else {
            return false
        }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option, .shift])
        guard modifiers.isEmpty, NSApp.modalWindow == nil, attachedSheet == nil else {
            return false
        }
        if let textView = firstResponder as? NSTextView, textView.hasMarkedText() {
            return false
        }
        return true
    }

    private func exitEditingMode(swallowing event: NSEvent? = nil) {
        state.isEditing = false
        if firstResponder is NSTextView {
            makeFirstResponder(nil)
        }
        EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if state.isEditing {
            exitEditingMode(swallowing: NSApp.currentEvent)
        } else {
            super.cancelOperation(sender)
        }
    }

    override func keyDown(with event: NSEvent) {
        if shouldHandleSpaceToggle(for: event) { // Unmodified Space toggles pause/resume in reading mode
            if !event.isARepeat {
                state.toggleScrolling()
            }
            return
        }
        if shouldHandleEscapeExitEditing(for: event) { // Escape exits editing mode cleanly
            if !event.isARepeat {
                exitEditingMode(swallowing: event)
            }
            return
        }
        super.keyDown(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if shouldHandleSpaceToggle(for: event) {
            if !event.isARepeat {
                state.toggleScrolling()
            }
            return
        }
        if shouldHandleEscapeExitEditing(for: event) {
            if !event.isARepeat {
                exitEditingMode(swallowing: event)
            }
            return
        }
        super.sendEvent(event)
    }

    private func setScrollTimer(active: Bool) {
        displayLinkHolder.invalidate()
        lastTickTimestamp = nil
        guard active else { return }
        let proxy = DisplayLinkTargetProxy(owner: self)
        let link = displayLink(target: proxy, selector: #selector(DisplayLinkTargetProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLinkHolder.displayLink = link
    }

    private func handleDisplayLink(_ link: CADisplayLink) {
        let now = link.timestamp
        defer { lastTickTimestamp = now }
        guard state.isScrolling, !state.isEditing, let last = lastTickTimestamp else { return }
        let dt = min(max(now - last, 0), 0.1)
        state.advanceScroll(byDeltaTime: dt)
    }

    private func closeFromUserAction() {
        close()
        onClose?()
    }

    override func close() {
        state.flushScriptPersistence()
        state.isScrolling = false
        displayLinkHolder.invalidate()
        super.close()
    }
}

private struct TeleprompterView: View {
    @Bindable var state: TeleprompterState
    let onSnapToCamera: () -> Void
    let onClose: () -> Void

    @State private var showsAdjustments = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().background(.white.opacity(0.12))
            scriptArea
        }
        .foregroundStyle(.white)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.black.opacity(state.backgroundOpacity))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(.white.opacity(0.16), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private var headerBar: some View {
        HStack(spacing: 5) {
            CaptureIconButton(
                symbol: state.isScrolling ? "pause.fill" : "play.fill",
                title: state.isScrolling ? String(localized: "Pause Auto-Scroll") : String(localized: "Start Auto-Scroll"),
                shortcut: state.isEditing ? nil : "␣",
                fill: state.isScrolling ? .accentColor : .white.opacity(0.1), action: state.toggleScrolling
            )
            CaptureIconButton(symbol: "arrow.counterclockwise", title: String(localized: "Reset Scroll to Top"),
                              action: state.resetScroll)
            Button(action: state.toggleEditing) {
                Label(state.isEditing ? String(localized: "Done") : String(localized: "Edit"),
                      systemImage: state.isEditing ? "checkmark" : "pencil")
                    .font(.system(size: 12, weight: .medium))
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .frame(height: 32)
                    .background(state.isEditing ? Color.accentColor : .white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .help(state.isEditing ? String(localized: "Finish editing script") : String(localized: "Edit script"))
            Divider().frame(height: 16)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) { adjustments }.fixedSize()
                CaptureIconButton(symbol: "slider.horizontal.3", title: String(localized: "Teleprompter Settings")) {
                    showsAdjustments.toggle()
                }
                .popover(isPresented: $showsAdjustments) {
                    VStack(alignment: .leading, spacing: 10) { adjustments }
                        .padding(14)
                }
            }
            Spacer(minLength: 2)
            CaptureIconButton(symbol: "arrow.up.to.line", title: String(localized: "Snap to Top Center near Webcam"),
                              action: onSnapToCamera)
            FloatingCloseButton(label: String(localized: "Close Teleprompter"), hitSize: 32, action: onClose)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var adjustments: some View {
        Group {
            Slider(value: $state.fontSize, in: TeleprompterState.fontSizeRange, step: 1) {
                Image(systemName: "textformat.size")
                    .accessibilityLabel("Font Size")
            }
            .help("Font size: \(Int(state.fontSize)) pt")
            Slider(value: $state.scrollSpeed, in: TeleprompterState.speedRange, step: 5) {
                Image(systemName: "gauge.with.needle")
                    .accessibilityLabel("Scroll Speed")
            }
            .help("Scroll speed: \(Int(state.scrollSpeed)) pt/s")
            Slider(value: $state.backgroundOpacity, in: TeleprompterState.opacityRange) {
                Image(systemName: "circle.lefthalf.filled")
                    .accessibilityLabel("Background Opacity")
            }
            .help("Background opacity: \(Int(state.backgroundOpacity * 100))%")
        }
        .font(.system(size: 11))
        .controlSize(.small)
        .frame(width: showsAdjustments ? 182 : 82)
    }

    @ViewBuilder
    private var scriptArea: some View {
        if state.isEditing {
            TextEditor(text: $state.scriptText)
                .font(.system(size: CGFloat(state.fontSize), weight: .regular))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geo in
                let hasReadableText = state.hasReadableText
                let displayText = hasReadableText
                    ? state.scriptText
                    : String(localized: "Click Edit to enter your script. Press Space to pause or resume auto-scroll.")
                ZStack(alignment: .topLeading) {
                    // Subtle reading eye-line indicator near the top third (closest to webcam)
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.18))
                        .frame(height: 2)
                        .offset(y: min(44, geo.size.height * 0.28))
                        .allowsHitTesting(false)

                    TeleprompterScrollingTextRepresentable(
                        state: state,
                        displayText: displayText,
                        hasReadableText: hasReadableText,
                        fontSize: CGFloat(state.fontSize)
                    )
                }
                .clipped()
            }
        }
    }
}

/// Layer-backed AppKit scroll container driven directly by `CADisplayLink` mutating
/// `NSClipView.bounds.origin` inside `CATransaction.setDisableActions(true)`,
/// eliminating 60Hz SwiftUI body rebuilds during teleprompter auto-scroll.
private struct TeleprompterScrollingTextRepresentable: NSViewRepresentable {
    let state: TeleprompterState
    let displayText: String
    let hasReadableText: Bool
    let fontSize: CGFloat

    func makeNSView(context: Context) -> TeleprompterScrollNSView {
        let view = TeleprompterScrollNSView(state: state)
        view.updateContent(
            text: displayText,
            hasReadableText: hasReadableText,
            fontSize: fontSize
        )
        return view
    }

    func updateNSView(_ nsView: TeleprompterScrollNSView, context: Context) {
        nsView.bind(state: state)
        nsView.updateContent(
            text: displayText,
            hasReadableText: hasReadableText,
            fontSize: fontSize
        )
    }

    static func dismantleNSView(_ nsView: TeleprompterScrollNSView, coordinator: ()) {
        nsView.unbindState()
    }
}

@MainActor
private final class TeleprompterFlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
}

@MainActor
private final class TeleprompterReadOnlyTextView: NSTextView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
private final class TeleprompterScrollNSView: NSScrollView {
    private static let horizontalPadding: CGFloat = 18
    private static let topPadding: CGFloat = 14

    private weak var state: TeleprompterState?
    private let documentContainer = TeleprompterFlippedDocumentView()
    private let textView = TeleprompterReadOnlyTextView()

    private var lastLayoutSize: CGSize = .zero
    private var lastContentSignature: (text: String, readable: Bool, fontSize: CGFloat)?

    override var mouseDownCanMoveWindow: Bool { true }

    init(state: TeleprompterState) {
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = false
        hasHorizontalScroller = false
        automaticallyAdjustsContentInsets = false
        wantsLayer = true
        contentView.drawsBackground = false
        contentView.wantsLayer = true

        documentContainer.wantsLayer = true
        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = false
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = false
        textView.wantsLayer = true

        documentContainer.addSubview(textView)
        documentView = documentContainer

        let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
        click.numberOfClicksRequired = 1
        addGestureRecognizer(click)

        bind(state: state)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func bind(state: TeleprompterState) {
        if self.state !== state {
            self.state?.onScrollOffsetChanged = nil
            self.state = state
        }
        state.onScrollOffsetChanged = { [weak self] offset in
            self?.applyScrollOffset(offset)
        }
    }

    func unbindState() {
        state?.onScrollOffsetChanged = nil
        state = nil
    }

    func updateContent(text: String, hasReadableText: Bool, fontSize: CGFloat) {
        let changed = lastContentSignature.map {
            $0.text != text || $0.readable != hasReadableText || $0.fontSize != fontSize
        } ?? true
        guard changed else { return }

        lastContentSignature = (text, hasReadableText, fontSize)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 6
        let color: NSColor = hasReadableText ? .white : NSColor.white.withAlphaComponent(0.45)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        relayoutDocument(force: true)
    }

    override func layout() {
        super.layout()
        relayoutDocument(force: false)
    }

    private func relayoutDocument(force: Bool) {
        let viewportSize = bounds.size
        guard viewportSize.width > 1, viewportSize.height > 1 else { return }
        guard force || lastLayoutSize != viewportSize else { return }
        lastLayoutSize = viewportSize

        let textWidth = max(1, viewportSize.width - Self.horizontalPadding * 2)
        let bottomPadding = max(60, viewportSize.height * 0.6)

        if let textContainer = textView.textContainer, let layoutManager = textView.layoutManager {
            textContainer.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)
            let textHeight = ceil(usedRect.height)
            let documentHeight = Self.topPadding + textHeight + bottomPadding
            textView.frame = NSRect(
                x: Self.horizontalPadding,
                y: Self.topPadding,
                width: textWidth,
                height: textHeight
            )
            documentContainer.frame = NSRect(
                x: 0,
                y: 0,
                width: viewportSize.width,
                height: max(viewportSize.height, documentHeight)
            )
            if let state {
                let maxOffset = max(0, documentHeight - viewportSize.height)
                state.maxScrollOffset = maxOffset
                if state.scrollOffset > maxOffset {
                    state.scrollOffset = maxOffset
                }
                applyScrollOffset(state.scrollOffset)
            }
        }
    }

    func applyScrollOffset(_ offset: CGFloat) {
        let maxOriginY = max(0, documentContainer.frame.height - bounds.height)
        let clamped = max(0, min(offset, maxOriginY))
        guard abs(contentView.bounds.origin.y - clamped) > 0.01 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView.setBoundsOrigin(NSPoint(x: 0, y: clamped))
        CATransaction.commit()
    }

    @objc private func handleClick() {
        state?.toggleScrolling()
    }
}
