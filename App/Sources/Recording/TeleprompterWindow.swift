// App/Sources/Recording/TeleprompterWindow.swift
import AppKit
import Observation
import SharedKit
import SwiftUI

@MainActor
@Observable
final class TeleprompterState {
    private let settings: AppSettings

    var scriptText: String {
        didSet { settings.teleprompterText = scriptText }
    }
    var fontSize: Double {
        didSet { settings.teleprompterFontSize = fontSize }
    }
    var scrollSpeed: Double {
        didSet { settings.teleprompterSpeed = scrollSpeed }
    }
    var backgroundOpacity: Double = 0.78
    var isEditing: Bool = false
    var isScrolling: Bool = false
    var scrollOffset: CGFloat = 0
    var maxScrollOffset: CGFloat = 0

    static let fontSizeRange: ClosedRange<Double> = 14...48
    static let speedRange: ClosedRange<Double> = 10...150
    static let opacityRange: ClosedRange<Double> = 0.30...0.95

    init(settings: AppSettings) {
        self.settings = settings
        self.scriptText = settings.teleprompterText
        self.fontSize = min(max(settings.teleprompterFontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        self.scrollSpeed = min(max(settings.teleprompterSpeed, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        if self.scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.isEditing = true
        }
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
        let next = scrollOffset + CGFloat(scrollSpeed * dt)
        if maxScrollOffset > 0, next >= maxScrollOffset {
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

    private var scrollTimer: Timer?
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
        minSize = Self.minimumSize

        let view = TeleprompterView(
            state: state,
            onSnapToCamera: { [weak self] in self?.snapToTopCenterNearWebcam() },
            onClose: { [weak self] in self?.closeFromUserAction() }
        )
        contentView = NSHostingView(rootView: view)
        startScrollTimer()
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
        if animated {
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

    private func startScrollTimer() {
        scrollTimer?.invalidate()
        lastTickTimestamp = nil
        scrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickScroll()
            }
        }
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
        scrollTimer?.invalidate()
        scrollTimer = nil
        state.isScrolling = false
        super.close()
    }
}

private struct TeleprompterView: View {
    @Bindable var state: TeleprompterState
    let onSnapToCamera: () -> Void
    let onClose: () -> Void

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
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black.opacity(state.backgroundOpacity))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.white.opacity(0.16), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Button {
                state.toggleScrolling()
            } label: {
                Image(systemName: state.isScrolling ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .background(state.isScrolling ? Color.accentColor : Color.white.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .help(state.isScrolling ? "Pause Auto-Scroll (Space)" : "Start Auto-Scroll (Space)")

            Button {
                state.resetScroll()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help("Reset Scroll to Top")

            Button {
                state.toggleEditing()
            } label: {
                Label(state.isEditing ? "Done" : "Edit", systemImage: state.isEditing ? "checkmark" : "pencil")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(state.isEditing ? Color.accentColor.opacity(0.85) : Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(state.isEditing ? "Finish editing script" : "Edit script")

            Divider().frame(height: 14)

            HStack(spacing: 4) {
                Image(systemName: "textformat.size")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Slider(value: $state.fontSize, in: TeleprompterState.fontSizeRange, step: 1)
                    .frame(width: 56)
                    .controlSize(.mini)
            }
            .help("Font size: \(Int(state.fontSize)) pt")

            HStack(spacing: 4) {
                Image(systemName: "gauge.with.needle")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Slider(value: $state.scrollSpeed, in: TeleprompterState.speedRange, step: 5)
                    .frame(width: 56)
                    .controlSize(.mini)
            }
            .help("Scroll speed: \(Int(state.scrollSpeed)) pt/s")

            HStack(spacing: 4) {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Slider(value: $state.backgroundOpacity, in: TeleprompterState.opacityRange)
                    .frame(width: 48)
                    .controlSize(.mini)
            }
            .help("Background opacity: \(Int(state.backgroundOpacity * 100))%")

            Spacer(minLength: 4)

            Button(action: onSnapToCamera) {
                Image(systemName: "arrow.up.to.line")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 22)
                    .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Snap to Top Center near Webcam")

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help("Close Teleprompter")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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
                let displayText = state.scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? String(localized: "Click Edit to enter your script. Press Space to pause or resume auto-scroll.")
                    : state.scriptText
                ZStack(alignment: .topLeading) {
                    // Subtle reading eye-line indicator near the top third (closest to webcam)
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.18))
                        .frame(height: 2)
                        .offset(y: min(44, geo.size.height * 0.28))

                    Text(displayText)
                        .font(.system(size: CGFloat(state.fontSize), weight: .medium))
                        .lineSpacing(6)
                        .foregroundStyle(
                            state.scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? .white.opacity(0.45)
                                : .white
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.top, 14)
                        .padding(.bottom, max(60, geo.size.height * 0.6))
                        .background(
                            GeometryReader { textGeo in
                                Color.clear
                                    .onAppear {
                                        contentHeight = textGeo.size.height
                                        updateMaxScrollOffset()
                                    }
                                    .onChange(of: textGeo.size.height) { _, newHeight in
                                        contentHeight = newHeight
                                        updateMaxScrollOffset()
                                    }
                            }
                        )
                        .offset(y: -state.scrollOffset)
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
