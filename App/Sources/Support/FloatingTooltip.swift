// App/Sources/Support/FloatingTooltip.swift
import AppKit
import SwiftUI

extension View {
    /// A hover tooltip that also shows over the All-in-One capture chrome.
    ///
    /// It sets the regular `.help` tooltip, which is all a normal window needs.
    /// The All-in-One panels sit at the screen-saver level, above the system
    /// tooltip window, so the system tooltip is hidden behind them; for views
    /// in such windows the text is shown in a small panel of its own instead.
    func floatingHelp(_ resource: LocalizedStringResource) -> some View {
        floatingHelp(verbatim: String(localized: resource))
    }

    /// Same as `floatingHelp(_:)` for text that is already localized.
    func floatingHelp(verbatim text: String) -> some View {
        help(text)
            .background(FloatingTooltipAnchor(text: text))
    }
}

/// Invisible view behind the control that tracks the pointer and asks the
/// shared controller to show or hide the tooltip. It never takes clicks.
private struct FloatingTooltipAnchor: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> FloatingTooltipAnchorView {
        let view = FloatingTooltipAnchorView()
        view.text = text
        return view
    }

    func updateNSView(_ view: FloatingTooltipAnchorView, context: Context) {
        view.text = text
    }

    static func dismantleNSView(_ view: FloatingTooltipAnchorView, coordinator: ()) {
        FloatingTooltipController.shared.cancel(for: view)
    }
}

final class FloatingTooltipAnchorView: NSView {
    var text = "" {
        didSet {
            guard text != oldValue else { return }
            FloatingTooltipController.shared.update(text: text, for: self)
        }
    }

    private var trackingArea: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard let window, Self.hidesSystemTooltips(window), !text.isEmpty else { return }
        FloatingTooltipController.shared.schedule(text: text, for: self)
    }

    override func mouseExited(with event: NSEvent) {
        FloatingTooltipController.shared.cancel(for: self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            FloatingTooltipController.shared.cancel(for: self)
        }
    }

    /// Windows at or above the screen-saver level cover the system tooltip.
    private static func hidesSystemTooltips(_ window: NSWindow) -> Bool {
        window.level.rawValue >= NSWindow.Level.screenSaver.rawValue
    }
}

/// Shows one floating tooltip at a time, after a short hover delay, below the
/// hovered control (above it when there is no room below).
@MainActor
final class FloatingTooltipController {
    static let shared = FloatingTooltipController()

    private static let showDelay: Duration = .milliseconds(600)
    private static let gap: CGFloat = 6

    private weak var anchor: NSView?
    private var pendingShow: Task<Void, Never>?
    private var panel: NSPanel?
    private var hostingView: NSHostingView<FloatingTooltipLabel>?
    private var eventMonitor: Any?

    func schedule(text: String, for anchor: NSView) {
        hide()
        self.anchor = anchor
        pendingShow = Task { @MainActor [weak self, weak anchor] in
            try? await Task.sleep(for: Self.showDelay)
            guard !Task.isCancelled, let self, let anchor, self.anchor === anchor else { return }
            self.show(text: text, for: anchor)
        }
    }

    func update(text: String, for anchor: NSView) {
        guard self.anchor === anchor, let panel, panel.isVisible else { return }
        show(text: text, for: anchor)
    }

    func cancel(for anchor: NSView) {
        guard self.anchor === anchor else { return }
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

    private func show(text: String, for anchor: NSView) {
        guard let window = anchor.window, !text.isEmpty else { return }
        let (panel, hostingView) = makePanelIfNeeded()
        hostingView.rootView = FloatingTooltipLabel(text: text)
        let size = hostingView.fittingSize

        let anchorRect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screenFrame = (window.screen ?? NSScreen.main)?.visibleFrame ?? anchorRect.insetBy(dx: -1000, dy: -1000)
        var origin = NSPoint(
            x: anchorRect.midX - size.width / 2,
            y: anchorRect.minY - size.height - Self.gap
        )
        if origin.y < screenFrame.minY {
            origin.y = anchorRect.maxY + Self.gap
        }
        origin.x = min(max(origin.x, screenFrame.minX + 4), screenFrame.maxX - size.width - 4)

        panel.level = NSWindow.Level(rawValue: window.level.rawValue + 10)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
        installEventMonitor()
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
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let hostingView = NSHostingView(rootView: FloatingTooltipLabel(text: ""))
        panel.contentView = hostingView
        self.panel = panel
        self.hostingView = hostingView
        return (panel, hostingView)
    }

    /// Any click, key press or scroll hides the tooltip, like the system one.
    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.hide()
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
