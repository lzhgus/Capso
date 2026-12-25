// App/Sources/Capture/SelfTimerHUD.swift
import AppKit
import SwiftUI
import SharedKit

/// Floating countdown overlay shown during a Self-Timer capture.
@MainActor
final class SelfTimerHUD {
    private var panel: SelfTimerPanel?
    private var borderWindow: StageSelectionFrameWindow?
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
    var panelSharingTypeForTesting: NSWindow.SharingType? { panel?.sharingType }
    var panelLevelForTesting: NSWindow.Level? { panel?.level }
    var panelAnimationBehaviorForTesting: NSWindow.AnimationBehavior? { panel?.animationBehavior }
    var borderPanelAnimationBehaviorForTesting: NSWindow.AnimationBehavior? { borderWindow?.animationBehavior }
    var borderPresentationForTesting: StageSelectionFrameWindow.Presentation? { borderWindow?.presentation }
    var borderWindowForTesting: StageSelectionFrameWindow? { borderWindow }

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
        panel.level = OverlayWindowLevel.countdownHUD
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // SwiftUI draws its own
        panel.sharingType = .none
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
        panel.installContent(host)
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

    /// Draw a clean 2pt white border strictly outside `rect` on `screen` using
    /// the shared `StageSelectionFrameWindow(.countdownPassive)` container so
    /// Self-Timer and Recording countdowns share identical border chrome and
    /// `sharingType = .none` protection.
    private func showSelectionBorder(rect: CGRect, screen: NSScreen) {
        let globalRect = CGRect(
            x: screen.frame.origin.x + rect.origin.x,
            y: screen.frame.origin.y + rect.origin.y,
            width: rect.width,
            height: rect.height
        )
        let border = StageSelectionFrameWindow(
            screen: screen,
            dragBounds: screen.frame,
            level: OverlayWindowLevel.recordingBorder
        )
        border.apply(.countdownPassive(selectionRect: globalRect), dragBounds: screen.frame)
        self.borderWindow = border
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
        borderWindow?.apply(.hidden)
        borderWindow?.close()
        borderWindow = nil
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
        let border = borderWindow
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
            border?.animator().alphaValue = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            panel.orderOut(nil)
            border?.apply(.hidden)
            border?.close()
            if let self, self.borderWindow === border {
                self.borderWindow = nil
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
