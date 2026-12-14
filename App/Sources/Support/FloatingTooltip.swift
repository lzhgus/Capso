// App/Sources/Support/FloatingTooltip.swift
import AppKit
import SwiftUI

extension View {
    /// A hover tooltip shown in a small panel of its own, so it looks and
    /// behaves the same in every window, including the All-in-One capture
    /// chrome: its panels sit at the screen-saver level, where a system `.help`
    /// tooltip ends up partly or fully covered by the panels.
    func floatingHelp(
        _ resource: LocalizedStringResource,
        placement: FloatingTooltipPlacement = .below
    ) -> some View {
        floatingHelp(verbatim: String(localized: resource), placement: placement)
    }

    /// Same as `floatingHelp(_:)` for text that is already localized.
    func floatingHelp(
        verbatim text: String,
        placement: FloatingTooltipPlacement = .below
    ) -> some View {
        modifier(FloatingHelpModifier(text: text, placement: placement))
    }

    /// How long the pointer has to rest on a control before its floating
    /// tooltip appears, for every `floatingHelp` in this view.
    func floatingHelpDelay(_ delay: Duration) -> some View {
        environment(\.floatingTooltipDelay, delay)
    }
}

extension EnvironmentValues {
    /// Hover delay before a floating tooltip appears. The All-in-One chrome
    /// uses a much shorter one, since its controls are icon-only.
    @Entry var floatingTooltipDelay: Duration = .milliseconds(600)
}

/// Where a floating tooltip goes relative to its control.
enum FloatingTooltipPlacement: Sendable {
    /// Centered below the control, or above it when there is no room below.
    case below
    /// Vertically centered beside the control's window, outside it: to the
    /// right, or to the left when there is no room. Used for vertical rails,
    /// where a tooltip below would cover the next button.
    case besideWindow
}

/// Uses SwiftUI's own hover tracking, the same that drives the buttons' hover
/// highlight, so the tooltip appears whenever the button reacts to the pointer.
/// No `.help` here: it would show a second, system tooltip in normal windows.
/// The text is still given to VoiceOver as a hint.
private struct FloatingHelpModifier: ViewModifier {
    let text: String
    let placement: FloatingTooltipPlacement
    @Environment(\.floatingTooltipDelay) private var delay
    @State private var anchor = FloatingTooltipAnchorReference()

    func body(content: Content) -> some View {
        content
            .accessibilityHint(Text(verbatim: text))
            .background(FloatingTooltipAnchor(reference: anchor))
            .onHover { hovering in
                guard let view = anchor.view else { return }
                if hovering {
                    FloatingTooltipController.shared.schedule(
                        text: text,
                        placement: placement,
                        delay: delay,
                        for: view
                    )
                } else {
                    FloatingTooltipController.shared.cancel(for: view)
                }
            }
            .onChange(of: text) { _, newText in
                guard let view = anchor.view else { return }
                FloatingTooltipController.shared.update(text: newText, for: view)
            }
            .onDisappear {
                guard let view = anchor.view else { return }
                FloatingTooltipController.shared.cancel(for: view)
            }
    }
}

/// Holds the anchor view so the hover handler can position the tooltip.
private final class FloatingTooltipAnchorReference {
    weak var view: NSView?
}

/// Invisible view behind the control, used only to find where it is on
/// screen. It never takes clicks.
private struct FloatingTooltipAnchor: NSViewRepresentable {
    let reference: FloatingTooltipAnchorReference

    func makeNSView(context: Context) -> FloatingTooltipAnchorView {
        let view = FloatingTooltipAnchorView()
        reference.view = view
        return view
    }

    func updateNSView(_ view: FloatingTooltipAnchorView, context: Context) {
        reference.view = view
    }

    static func dismantleNSView(_ view: FloatingTooltipAnchorView, coordinator: ()) {
        FloatingTooltipController.shared.cancel(for: view)
    }
}

final class FloatingTooltipAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            FloatingTooltipController.shared.cancel(for: self)
        }
    }
}

/// Shows one floating tooltip at a time, after a short hover delay, placed as
/// the control asks. Moving from one control to the next while a tooltip is
/// up shows the next one right away, like system tooltips.
@MainActor
final class FloatingTooltipController {
    static let shared = FloatingTooltipController()

    private static let gap: CGFloat = 6
    /// A tooltip that hid less than this long ago, because the pointer left
    /// its control, makes the next one appear without a delay.
    private static let warmInterval: TimeInterval = 0.5

    private weak var anchor: NSView?
    private var placement: FloatingTooltipPlacement = .below
    private var pendingShow: Task<Void, Never>?
    private var panel: NSPanel?
    private var hostingView: NSHostingView<FloatingTooltipLabel>?
    private var eventMonitor: Any?
    private var lastHoverHide: Date?

    func schedule(text: String, placement: FloatingTooltipPlacement, delay: Duration, for anchor: NSView) {
        let wasShowing = panel?.isVisible == true
        hide()
        let isWarm = wasShowing || lastHoverHide.map { Date().timeIntervalSince($0) < Self.warmInterval } == true
        self.anchor = anchor
        self.placement = placement
        // Watch for clicks from the start, so a click while the tooltip is
        // still pending cancels it too.
        installEventMonitor()
        pendingShow = Task { @MainActor [weak self, weak anchor] in
            if !isWarm {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, let anchor, self.anchor === anchor else { return }
            self.show(text: text, for: anchor)
        }
    }

    func update(text: String, for anchor: NSView) {
        guard self.anchor === anchor, let panel, panel.isVisible else { return }
        show(text: text, for: anchor)
    }

    /// Called when the pointer leaves the control or it goes away.
    func cancel(for anchor: NSView) {
        guard self.anchor === anchor else { return }
        if panel?.isVisible == true {
            lastHoverHide = Date()
        }
        hide()
    }

    private func hide() {
        pendingShow?.cancel()
        pendingShow = nil
        anchor = nil
        panel?.orderOut(nil)
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    /// A click, key press or scroll hides the tooltip and stops the warm-up,
    /// so the next control waits for the full delay again.
    private func dismiss() {
        lastHoverHide = nil
        hide()
    }

    private func show(text: String, for anchor: NSView) {
        // The window may have been ordered out while the tooltip was pending.
        guard let window = anchor.window, window.isVisible, !text.isEmpty else {
            hide()
            return
        }
        let (panel, hostingView) = makePanelIfNeeded()
        hostingView.rootView = FloatingTooltipLabel(text: text)
        let size = hostingView.fittingSize

        let anchorRect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screenFrame = (window.screen ?? NSScreen.main)?.visibleFrame ?? anchorRect.insetBy(dx: -1000, dy: -1000)
        var origin: NSPoint
        switch placement {
        case .below:
            origin = NSPoint(
                x: anchorRect.midX - size.width / 2,
                y: anchorRect.minY - size.height - Self.gap
            )
            if origin.y < screenFrame.minY {
                origin.y = anchorRect.maxY + Self.gap
            }
        case .besideWindow:
            let windowFrame = window.frame
            origin = NSPoint(
                x: windowFrame.maxX + Self.gap,
                y: anchorRect.midY - size.height / 2
            )
            if origin.x + size.width > screenFrame.maxX {
                origin.x = windowFrame.minX - Self.gap - size.width
            }
        }
        origin.x = min(max(origin.x, screenFrame.minX + 4), screenFrame.maxX - size.width - 4)
        origin.y = min(max(origin.y, screenFrame.minY + 4), screenFrame.maxY - size.height - 4)

        panel.level = NSWindow.Level(rawValue: window.level.rawValue + 10)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
    }

    private func makePanelIfNeeded() -> (NSPanel, NSHostingView<FloatingTooltipLabel>) {
        if let panel, let hostingView {
            return (panel, hostingView)
        }
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        // Keep tooltips out of screenshots and recordings, including Capso's own.
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let hostingView = NSHostingView(rootView: FloatingTooltipLabel(text: ""))
        panel.contentView = hostingView
        self.panel = panel
        self.hostingView = hostingView
        return (panel, hostingView)
    }

    /// Any click, key press or scroll hides the tooltip or cancels a pending
    /// one, like the system tooltip.
    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.dismiss()
            }
            return event
        }
    }
}

private struct FloatingTooltipLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.primary)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
            )
            .padding(1)
    }
}
