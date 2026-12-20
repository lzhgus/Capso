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
    var backgroundOpacity: Double = 0.78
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
    var scrollOffset: CGFloat = 0
    var maxScrollOffset: CGFloat = 0

    static let fontSizeRange: ClosedRange<Double> = 14...48
    static let speedRange: ClosedRange<Double> = 10...150
    static let opacityRange: ClosedRange<Double> = 0.30...0.95

    private static func computeHasReadableText(_ text: String) -> Bool {
        text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    init(settings: AppSettings, scriptPersistenceDebounceInterval: TimeInterval = 0.3) {
        self.settings = settings
        self.scriptPersistenceDebounceInterval = scriptPersistenceDebounceInterval
        let initialText = settings.teleprompterText
        self.scriptText = initialText
        let readable = Self.computeHasReadableText(initialText)
        self.hasReadableText = readable
        self.fontSize = min(max(settings.teleprompterFontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        self.scrollSpeed = min(max(settings.teleprompterSpeed, Self.speedRange.lowerBound), Self.speedRange.upperBound)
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

    private final class ScrollTimerHolder {
        nonisolated(unsafe) var timer: Timer?

        func invalidate() {
            timer?.invalidate()
            timer = nil
        }

        deinit {
            timer?.invalidate()
        }
    }

    private let scrollTimerHolder = ScrollTimerHolder()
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

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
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

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49, !state.isEditing { // Space toggles pause/resume in reading mode
            if !event.isARepeat {
                state.toggleScrolling()
            }
            return
        }
        if event.keyCode == 53, state.isEditing { // Escape exits editing mode
            state.isEditing = false
            return
        }
        super.keyDown(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 49, !state.isEditing {
            if !event.isARepeat {
                state.toggleScrolling()
            }
            return
        }
        super.sendEvent(event)
    }

    private func setScrollTimer(active: Bool) {
        scrollTimerHolder.invalidate()
        lastTickTimestamp = nil
        guard active else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                self.tickScroll()
            }
        }
        timer.tolerance = 0.002
        scrollTimerHolder.timer = timer
    }

    private func tickScroll() {
        let now = ProcessInfo.processInfo.systemUptime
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
        scrollTimerHolder.invalidate()
        super.close()
    }
}

private struct TeleprompterView: View {
    @Bindable var state: TeleprompterState
    let onSnapToCamera: () -> Void
    let onClose: () -> Void

    @State private var showsAdjustments = false
    @State private var viewportHeight: CGFloat = 140
    @State private var contentHeight: CGFloat = 0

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
            CaptureIconButton(symbol: "xmark", title: String(localized: "Close Teleprompter"), action: onClose)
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

                    TeleprompterScrollingTextView(
                        state: state,
                        displayText: displayText,
                        hasReadableText: hasReadableText,
                        fontSize: CGFloat(state.fontSize),
                        bottomPadding: max(60, geo.size.height * 0.6),
                        onContentHeightChanged: { newHeight in
                            contentHeight = newHeight
                            updateMaxScrollOffset()
                        }
                    )
                }
                .clipped()
                .contentShape(Rectangle())
                .onTapGesture {
                    state.toggleScrolling()
                }
                .onAppear {
                    viewportHeight = geo.size.height
                    updateMaxScrollOffset()
                }
                .onChange(of: geo.size.height) { _, newHeight in
                    viewportHeight = newHeight
                    updateMaxScrollOffset()
                }
            }
        }
    }

    private func updateMaxScrollOffset() {
        state.maxScrollOffset = max(0, contentHeight - viewportHeight)
        if state.scrollOffset > state.maxScrollOffset {
            state.scrollOffset = state.maxScrollOffset
        }
    }
}

/// Isolated leaf view that observes `state.scrollOffset` so 60Hz auto-scroll
/// does not invalidate the header bar or rebuild unrelated teleprompter controls.
private struct TeleprompterScrollingTextView: View {
    let state: TeleprompterState
    let displayText: String
    let hasReadableText: Bool
    let fontSize: CGFloat
    let bottomPadding: CGFloat
    let onContentHeightChanged: (CGFloat) -> Void

    var body: some View {
        Text(displayText)
            .font(.system(size: fontSize, weight: .medium))
            .lineSpacing(6)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(hasReadableText ? .white : .white.opacity(0.45))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, bottomPadding)
            .background(
                GeometryReader { textGeo in
                    Color.clear
                        .onAppear {
                            onContentHeightChanged(textGeo.size.height)
                        }
                        .onChange(of: textGeo.size.height) { _, newHeight in
                            onContentHeightChanged(newHeight)
                        }
                }
            )
            .offset(y: -state.scrollOffset)
    }
}
