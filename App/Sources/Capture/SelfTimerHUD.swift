// App/Sources/Capture/SelfTimerHUD.swift
import AppKit
import SwiftUI
import SharedKit

/// Floating countdown overlay shown during a Self-Timer capture.
@MainActor
final class SelfTimerHUD {
    private var panel: SelfTimerPanel?
    private var borderPanel: NSPanel?
    private let viewModel = SelfTimerViewModel()
    nonisolated(unsafe) private var localKeyMonitor: Any?
    nonisolated(unsafe) private var globalKeyMonitor: Any?
    nonisolated(unsafe) private var countdownTask: Task<Void, Never>?
    private var isDismissing: Bool = false
    private var positionPersist: ((CGPoint) -> Void)?
    private var onCancel: (() -> Void)?
    private var playTickSound: Bool = false

    var isShowing: Bool { panel != nil }
    var hasLocalKeyMonitor: Bool { localKeyMonitor != nil }
    var hasGlobalKeyMonitor: Bool { globalKeyMonitor != nil }
    var panelCanBecomeKey: Bool? { panel?.canBecomeKey }
    var panelAnimationBehaviorForTesting: NSWindow.AnimationBehavior? { panel?.animationBehavior }
    var borderPanelAnimationBehaviorForTesting: NSWindow.AnimationBehavior? { borderPanel?.animationBehavior }

    deinit {
        countdownTask?.cancel()
        if let mon = localKeyMonitor {
            NSEvent.removeMonitor(mon)
        }
        if let mon = globalKeyMonitor {
            NSEvent.removeMonitor(mon)
        }
    }

    /// Reusable system "Tink" sound for per-second countdown ticks. Loaded
    /// once and stopped/restarted on each tick so consecutive ticks don't
    /// drop. The shutter sound at t=0 is fired by `CaptureCoordinator`, not
    /// here — we never tick on the final beat.
    private static let tickSound: NSSound? = NSSound(named: "Tink")

    /// Show the HUD on `screen` for `duration` seconds. Draws a thin
    /// monochrome border around `selectionRect` for the lifetime of the
    /// countdown so the user can see what's about to be captured. Calls
    /// `onComplete` once the countdown finishes — the caller is expected
    /// to immediately fire the capture. Calls `onCancel` on Esc / click.
    /// Both the HUD and the border are guaranteed to be off-screen
    /// *before* `onComplete` returns.
    func show(
        on screen: NSScreen,
        selectionRect: CGRect,
        duration: Int,
        playTickSound: Bool,
        savedPosition: CGPoint?,
        persistPosition: @escaping (CGPoint) -> Void,
        onComplete: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        dismiss()  // guard against re-entrant show

        self.positionPersist = persistPosition
        self.onCancel = onCancel
        self.playTickSound = playTickSound
        viewModel.totalDuration = TimeInterval(duration)
        viewModel.startDate = Date()
        viewModel.remaining = duration

        showSelectionBorder(rect: selectionRect, screen: screen)

        let size = CountdownView.size
        let origin = Self.resolveOrigin(savedPosition: savedPosition, screen: screen, hudSize: size)

        let panel = SelfTimerPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // SwiftUI draws its own
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true

        let host = NSHostingView(rootView: SelfTimerHUDView(
            viewModel: viewModel,
            onCancel: { [weak self] in self?.cancelByUser() },
            onDragEnded: { [weak self] newOrigin in
                self?.positionPersist?(newOrigin)
            }
        ))
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        self.panel = panel

        installKeyMonitors()

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1.0
        }

        // Drive the visible digit on a 1Hz tick. The progress ring is driven
        // by TimelineView in SwiftUI for sub-second smoothness.
        countdownTask = Task { [weak self] in
            guard let self else { return }
            for tick in 1...duration {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled || self.panel == nil { return }
                let next = duration - tick
                self.viewModel.remaining = next
                // Tick on every beat *except* the final one — at t=0 the
                // shutter sound from CaptureCoordinator takes over.
                if next > 0 && self.playTickSound {
                    Self.tickSound?.stop()
                    Self.tickSound?.play()
                }
            }
            if Task.isCancelled || self.panel == nil { return }
            // Tear down both panels synchronously, give the window server
            // two frames to ensure they're fully off-screen, then fire.
            self.dismissImmediate()
            try? await Task.sleep(for: .milliseconds(33))
            guard !Task.isCancelled else { return }
            self.countdownTask = nil
            onComplete()
        }
    }

    /// Draw a 2pt white border around `rect` on `screen`, with a soft black
    /// outer shadow so the border stays visible on any wallpaper. Sits at
    /// `.floating` level just below the HUD; ignores mouse events so the
    /// user can keep interacting with whatever they're capturing.
    private func showSelectionBorder(rect: CGRect, screen: NSScreen) {
        let inset: CGFloat = 4  // padding around the rect for the stroke + shadow
        let screenOrigin = screen.frame.origin
        let panelRect = NSRect(
            x: screenOrigin.x + rect.origin.x - inset,
            y: screenOrigin.y + rect.origin.y - inset,
            width: rect.width + inset * 2,
            height: rect.height + inset * 2
        )
        let panel = NSPanel(
            contentRect: panelRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false

        let view = SelfTimerBorderView(
            frame: NSRect(origin: .zero, size: panelRect.size),
            inset: inset
        )
        panel.contentView = view
        panel.displayIfNeeded()
        self.borderPanel = panel
        panel.orderFrontRegardless()
    }

    /// User-driven cancel (Esc / click). Animates out then calls onCancel.
    private func cancelByUser() {
        guard panel != nil, !isDismissing else { return }
        isDismissing = true
        countdownTask?.cancel()
        countdownTask = nil
        let cb = onCancel
        onCancel = nil
        animatedDismiss { cb?() }
    }

    /// Pull both panels down with no animation. Used when the timer fires —
    /// the screenshot must not see either panel, so this is synchronous.
    private func dismissImmediate() {
        isDismissing = false
        removeKeyMonitors()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel?.orderOut(nil)
        panel = nil
        borderPanel?.orderOut(nil)
        borderPanel = nil
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Animate then tear down. Used for cancel paths. Uses a delayed
    /// `asyncAfter` for clean-up rather than `runAnimationGroup`'s
    /// completion handler — that closure is `@Sendable`, which doesn't play
    /// nicely with main-actor-isolated state. The pattern matches
    /// `CaptureCoordinator.dismissOverlay`.
    private func animatedDismiss(then completion: (() -> Void)? = nil) {
        removeKeyMonitors()
        guard let panel else {
            isDismissing = false
            completion?()
            return
        }
        let border = borderPanel
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
            border?.animator().alphaValue = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            panel.orderOut(nil)
            border?.orderOut(nil)
            if let self, self.borderPanel === border {
                self.borderPanel = nil
            }
            if let self, self.panel === panel {
                self.panel = nil
                self.isDismissing = false
                completion?()
            }
        }
    }

    /// External cancel (e.g., another capture flow starts). No callback fires.
    func dismiss() {
        countdownTask?.cancel()
        countdownTask = nil
        dismissImmediate()
        onCancel = nil
        positionPersist = nil
    }

    private func installKeyMonitors() {
        removeKeyMonitors()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalKeyEvent(event)
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            DispatchQueue.main.async {
                self?.handleGlobalKeyEvent(event)
            }
        }
    }

    private func removeKeyMonitors() {
        if let mon = localKeyMonitor {
            NSEvent.removeMonitor(mon)
            localKeyMonitor = nil
        }
        if let mon = globalKeyMonitor {
            NSEvent.removeMonitor(mon)
            globalKeyMonitor = nil
        }
    }

    func handleLocalKeyEvent(_ event: NSEvent) -> NSEvent? {
        guard panel != nil, !isDismissing, event.keyCode == 53 else { return event }
        cancelByUser()
        return nil
    }

    func handleGlobalKeyEvent(_ event: NSEvent) {
        guard panel != nil, !isDismissing, event.keyCode == 53 else { return }
        cancelByUser()
    }

    /// Default placement: top-center of `screen`, 80pt below the menu bar /
    /// top edge. If the user has dragged before, restore that position
    /// clamped into the visible frame so a disconnected display can't trap
    /// the HUD off-screen.
    private static func resolveOrigin(savedPosition: CGPoint?, screen: NSScreen, hudSize: NSSize) -> NSPoint {
        if let saved = savedPosition {
            let visible = screensVisibleBounds()
            let x = max(visible.minX, min(saved.x, visible.maxX - hudSize.width))
            let y = max(visible.minY, min(saved.y, visible.maxY - hudSize.height))
            return NSPoint(x: x, y: y)
        }
        let frame = screen.visibleFrame
        let x = frame.midX - hudSize.width / 2
        let y = frame.maxY - hudSize.height - 80
        return NSPoint(x: x, y: y)
    }

    private static func screensVisibleBounds() -> NSRect {
        var union = NSRect.zero
        for s in NSScreen.screens {
            union = union.isEmpty ? s.visibleFrame : union.union(s.visibleFrame)
        }
        return union
    }
}

// MARK: - Panel (non-key so clicking/dragging never steals focus; Esc uses local+global monitors)

private final class SelfTimerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Selection border view

/// Draws a 2pt white border with a soft black outer shadow using GPU CALayers
/// (zero backing-store allocation vs. a screen-sized CPU bitmap).
private final class SelfTimerBorderView: NSView {
    private static let disabledActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "shadowPath": NSNull(),
        "contentsScale": NSNull(),
    ]
    private let inset: CGFloat
    private let borderLayer = CALayer()
    private var lastLayoutSize: CGSize = .zero

    init(frame: NSRect, inset: CGFloat) {
        self.inset = inset
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        setupBorderLayer()
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        syncBorderLayer()
    }

    override func layout() {
        super.layout()
        syncBorderLayer()
    }

    private func setupBorderLayer() {
        guard let rootLayer = layer else { return }
        rootLayer.actions = Self.disabledActions
        borderLayer.actions = Self.disabledActions
        borderLayer.backgroundColor = nil
        borderLayer.borderColor = NSColor.white.cgColor
        borderLayer.borderWidth = 2
        borderLayer.shadowColor = NSColor.black.cgColor
        borderLayer.shadowOpacity = 0.5
        borderLayer.shadowOffset = .zero
        borderLayer.shadowRadius = 4
        rootLayer.addSublayer(borderLayer)
        syncBorderLayer()
    }

    private func syncBorderLayer() {
        let scale = max(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, 1.0)
        guard bounds.size != lastLayoutSize || borderLayer.contentsScale != scale else { return }
        lastLayoutSize = bounds.size
        // Match previous stroke(bounds.insetBy(dx: inset, dy: inset)) with lineWidth 2:
        // outer edge sits at inset - 1pt from view bounds.
        let frameRect = bounds.insetBy(dx: max(0, inset - 1), dy: max(0, inset - 1))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.contentsScale = scale
        borderLayer.frame = frameRect
        borderLayer.shadowPath = CaptureOverlayView.hollowFrameShadowPath(
            for: CGRect(origin: .zero, size: frameRect.size),
            borderWidth: 2
        )
        CATransaction.commit()
    }
}

// MARK: - View model

@MainActor
@Observable
final class SelfTimerViewModel {
    var totalDuration: TimeInterval = 5
    var startDate: Date = Date()
    var remaining: Int = 5
}

// MARK: - SwiftUI view

private struct SelfTimerHUDView: View {
    let viewModel: SelfTimerViewModel
    let onCancel: () -> Void
    /// Called when a drag finishes, with the new bottom-left origin in screen
    /// coordinates (matching NSWindow.frame.origin convention).
    let onDragEnded: (CGPoint) -> Void

    @State private var isHovering = false

    var body: some View {
        CountdownView(
            value: viewModel.remaining, duration: viewModel.totalDuration,
            startDate: viewModel.startDate, isRecording: false, showCancel: isHovering
        )
        .overlay(WindowDragHandle(onTap: onCancel, onDragEnded: onDragEnded))
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Click to cancel")
        .accessibilityAction { onCancel() }
    }
}
