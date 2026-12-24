import AppKit
import SharedKit
import SwiftUI

/// Both kinds of result share a non-activating panel. Only screenshots time out.
@MainActor
class CaptureResultPanel: NSPanel {
    private static let dismissalEdgeInset: CGFloat = 8
    /// How much of a collapsed card stays on screen.
    static let collapsedPeekHeight: CGFloat = 22
    private static let swipeTimeoutInterval: TimeInterval = 2

    override var canBecomeKey: Bool { !isCollapsed }

    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onClose: (() -> Void)?
    /// Asks for all cards to be tucked away (`true`) or brought back (`false`).
    var onCollapseRequested: ((Bool) -> Void)?
    var onResize: (() -> Void)?
    var stackSlot: CGSize?
    private(set) var expandedSize: CGSize

    private var autoDismissTimer: Timer?
    private var isAutoDismissSuspended = false
    private var isUploadAutoDismissHeld = false
    var isContextMenuOpen = false
    private var isAutoDismissHeld: Bool {
        isAutoDismissSuspended || isUploadAutoDismissHeld || isContextMenuOpen || swipeTracker != nil || isCollapsed
    }
    private var isPointerInside = false
    /// Screen location of the pointer; a test seam for `resumeAutoDismiss`.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    var popUpContextMenu: (NSMenu, NSEvent, NSView) -> Void = {
        NSMenu.popUpContextMenu($0, with: $1, for: $2)
    }
    /// Whether system Reduce Motion is enabled; injectable so motion tests run
    /// deterministically on hosts (such as CI runners) where Reduce Motion is on.
    var shouldReduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var isHiddenForDrag = false
    private var transitionWindow: QuickAccessTransitionWindow?
    private var isAnimatingEntrance = false
    private var isTemporarilyHidden = false
    let page = CapturePreviewPage()
    private var pendingPanelTargetFrame: NSRect?
    private var closeAnimationID = UUID()
    private(set) var isClosing = false
    private(set) var isCollapsed = false {
        didSet {
            page.isCollapsed = isCollapsed
            isMovableByWindowBackground = !isCollapsed
        }
    }
    private var swipeTracker: QuickAccessSwipeTracker?
    private var swipeOriginFrame = NSRect.zero
    private var swipeTimeout: Timer?
    /// Set when a swipe discards the card, so `close()` flies it out that way.
    private var swipeDismissDirection: QuickAccessSwipeDirection?
    /// Where a running move ends. `frame` is only an in-between value until then.
    private var frameAnimationTarget: NSRect?
    private var frameAnimationID = UUID()
    private var anchoredPosition: QuickAccessPosition
    private let settings: AppSettings
    let cardSize: QuickAccessCardSize
    private let allowsAutoDismiss: Bool
    private(set) var targetScreen: NSScreen

    var canDismissBySwipe: Bool { true }

    var canFollowPointer: Bool {
        isVisible && !isClosing && !isAnimatingEntrance && !isTemporarilyHidden
            && transitionWindow == nil && !isHiddenForDrag && !isAutoDismissHeld
    }

    /// Exposed so capture exclusion and hiding logic can account for an
    /// in-flight entrance transition window before the main card lands.
    var activeTransitionWindow: NSWindow? {
        transitionWindow
    }

    var isVisibleOrTransitioning: Bool {
        isVisible || (transitionWindow?.isVisible ?? false)
    }

    func moveOffPage(on screen: NSScreen) {
        targetScreen = screen
        hideTemporarily()
    }

    /// Hide both windows for screen sampling and when switching preview pages.
    func hideTemporarily() {
        guard !isTemporarilyHidden else { return }
        isTemporarilyHidden = true
        stopAutoDismissTimer()
        abandonSwipe()
        if transitionWindow != nil {
            cancelEntranceTransition()
            alphaValue = 1
        }
        if isAnimatingEntrance {
            isAnimatingEntrance = false
            closeAnimationID = UUID()
            if let target = pendingPanelTargetFrame {
                setFrame(target, display: false)
                pendingPanelTargetFrame = nil
            }
            alphaValue = 1
        }
        animationBehavior = .none
        orderOut(nil)
    }

    /// Restore the panel after screen sampling finishes, without any system
    /// pop-in animation.
    func restoreIfHidden() {
        guard isTemporarilyHidden else { return }
        isTemporarilyHidden = false
        guard !isClosing else { return }
        animationBehavior = .none
        alphaValue = isHiddenForDrag ? 0 : 1
        orderFrontRegardless()
        if !isHiddenForDrag {
            scheduleAutoDismissTimerIfNeeded()
        }
    }

    /// Rounds frame origin to whole points while keeping the exact panel size,
    /// avoiding 1pt expansion on 1x displays when AppKit aligns fractional rects.
    static func integralOriginFrame(_ rect: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x.rounded(),
            y: rect.origin.y.rounded(),
            width: rect.width,
            height: rect.height
        )
    }

    init(
        settings: AppSettings,
        screen: NSScreen?,
        allowsAutoDismiss: Bool,
        cardSize: QuickAccessCardSize = .default
    ) {
        self.settings = settings
        self.cardSize = cardSize
        self.expandedSize = cardSize.panelSize
        self.anchoredPosition = settings.quickAccessPosition
        self.targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first!
        self.allowsAutoDismiss = allowsAutoDismiss
        let contentRect = Self.integralOriginFrame(QuickAccessStackGeometry.frame(
            position: settings.quickAccessPosition,
            screenFrame: targetScreen.frame,
            visibleFrame: targetScreen.visibleFrame,
            windowSize: cardSize.panelSize,
            stackIndex: 0,
            stackCount: 1
        ))

        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.isMovableByWindowBackground = true
        self.animationBehavior = .none
        self.hidesOnDeactivate = false
        page.onHeightChange = { [weak self] height in
            guard let self, height >= self.cardSize.panelSize.height, height != self.expandedSize.height else { return }
            self.expandedSize.height = height
            if let onResize = self.onResize {
                onResize()
            } else if !self.isCollapsed {
                self.repositionForStack(index: 0, count: 1, animated: false)
            }
        }
        self.page.onExpand = { [weak self] in
            self?.onCollapseRequested?(false)
        }
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel, handleSwipe(event) { return }
        if isCollapsed, !isClosing {
            switch event.type {
            case .leftMouseDown:
                onCollapseRequested?(false)
                makeKey()
                return
            case .rightMouseDown:
                return
            default:
                break
            }
        }
        // SwiftUI does not show the hosting view's menu, so open it here.
        let isContextClick = event.type == .rightMouseDown
            || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        if isContextClick, let contentView, let menu = contentView.menu {
            popUpContextMenu(menu, event, contentView)
            return
        }
        super.sendEvent(event)
    }

    // MARK: - Swipe gestures

    /// Returns `false` for mouse-wheel scrolling, which has no gesture phases.
    private func handleSwipe(_ event: NSEvent) -> Bool {
        guard settings.quickAccessSwipeGestures || swipeTracker != nil else { return false }
        guard !event.phase.isEmpty || !event.momentumPhase.isEmpty else { return false }

        if event.phase.contains(.began) {
            abandonSwipe()
            // SwiftUI hit-testing returns the host over a scrolling failure reason.
            // Let the native scroll view own the entire gesture that starts there.
            if !isCollapsed, let scroll = contentView?.firstSubview(of: NSScrollView.self),
               scroll.visibleRect.contains(scroll.convert(event.locationInWindow, from: nil)) {
                return false
            }
            guard !isClosing, !isAnimatingEntrance, transitionWindow == nil,
                  !isHiddenForDrag else { return true }
            swipeOriginFrame = frameAnimationTarget ?? frame
            swipeTracker = QuickAccessSwipeTracker(position: anchoredPosition)
            stopAutoDismissTimer()
            scheduleSwipeTimeout()
            if frameAnimationTarget != nil {
                animateFrame(to: swipeOriginFrame, duration: 0)
            }
        } else if swipeTracker == nil {
            return false
        } else if event.phase.contains(.changed) {
            scheduleSwipeTimeout()
            swipeTracker?.change(
                fingerDelta: QuickAccessSwipeTracker.fingerDelta(
                    scrollingDeltaX: event.scrollingDeltaX,
                    scrollingDeltaY: event.scrollingDeltaY,
                    isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice
                ),
                timestamp: event.timestamp
            )
            if swipeTracker?.verticalSwipe == (isCollapsed ? .up : .down) {
                swipeTimeout?.invalidate()
                swipeTimeout = nil
                swipeTracker = nil
                onCollapseRequested?(!isCollapsed)
            } else {
                applySwipeOffset()
            }
        } else if !event.phase.isDisjoint(with: [.ended, .cancelled]), let tracker = swipeTracker {
            swipeTimeout?.invalidate()
            swipeTimeout = nil
            swipeTracker = nil
            finishSwipe(event.phase.contains(.ended) ? tracker.end(timestamp: event.timestamp) : tracker.cancel())
        }
        return true
    }

    /// The window stays on its screen; whatever it cannot travel, the card
    /// slides within it. The card then disappears at the screen edge instead
    /// of appearing on a neighbouring display.
    private func applySwipeOffset() {
        guard let swipeTracker, !isCollapsed else { return }
        let offset = swipeTracker.offset
        let screenFrame = targetScreen.frame
        let windowShift = min(
            max(offset, min(0, screenFrame.minX - swipeOriginFrame.minX)),
            max(0, screenFrame.maxX - swipeOriginFrame.maxX)
        )
        setFrame(swipeOriginFrame.offsetBy(dx: windowShift, dy: 0), display: true)
        setContentTranslation(offset - windowShift)

        let leaves = swipeTracker.canLeave(offset < 0 ? .left : .right)
        alphaValue = leaves ? 1 - 0.6 * min(1, abs(offset) / swipeOriginFrame.width) : 1
    }

    /// Puts the card back when a swipe ends without telling us, for example
    /// because the card was hidden for a capture.
    private func abandonSwipe() {
        swipeTimeout?.invalidate()
        swipeTimeout = nil
        guard let tracker = swipeTracker else { return }
        swipeTracker = nil
        finishSwipe(tracker.cancel())
    }

    private func scheduleSwipeTimeout() {
        swipeTimeout?.invalidate()
        swipeTimeout = Timer.scheduledTimer(withTimeInterval: Self.swipeTimeoutInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.abandonSwipe() }
        }
    }

    private func finishSwipe(_ outcome: QuickAccessSwipeTracker.Outcome) {
        guard !isClosing, !isCollapsed else { return }
        switch outcome {
        case .dismiss(let direction):
            guard canDismissBySwipe else {
                restoreSwipePosition()
                return
            }
            swipeDismissDirection = direction
            // Same path as the close button, so "reopen" behaves alike.
            onClose?()
            // If the callback declined dismissal (e.g. unsaved recording confirmation
            // or an in-flight copy/save), snap the card back instead of leaving it
            // displaced and faded out.
            if !isClosing {
                swipeDismissDirection = nil
                restoreSwipePosition()
            }
        case .restore:
            restoreSwipePosition()
        case .none:
            refreshAutoDismissAfterInteraction()
        }
    }

    private func restoreSwipePosition() {
        setContentTranslation(0, animatedFor: shouldReduceMotion() ? 0 : 0.25)
        animateFrame(to: swipeOriginFrame, duration: shouldReduceMotion() ? 0 : 0.25)
        refreshAutoDismissAfterInteraction()
    }

    /// Tucks the card into a strip at the bottom of its screen.
    func collapse(to collapsedFrame: NSRect) {
        guard !isClosing else { return }
        isCollapsed = true
        swipeTimeout?.invalidate()
        swipeTimeout = nil
        swipeTracker = nil
        setContentTranslation(0)
        stopAutoDismissTimer()
        if isVisible {
            if isKeyWindow {
                // Ordering out is what hands the keyboard back, so Escape and
                // the shortcuts cannot reach a card that is tucked away.
                let behavior = animationBehavior
                animationBehavior = .none
                orderOut(nil)
                animationBehavior = behavior
            }
            orderFrontRegardless()
        }
        animateFrame(to: collapsedFrame, duration: shouldReduceMotion() ? 0 : 0.3)
    }

    private func animateFrame(to target: NSRect, duration: TimeInterval) {
        let animationID = UUID()
        frameAnimationID = animationID
        frameAnimationTarget = target
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().setFrame(target, display: true)
            // A card hidden during an external drag stays hidden.
            if !self.isHiddenForDrag {
                self.animator().alphaValue = 1
            }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.frameAnimationID == animationID else { return }
                self.frameAnimationTarget = nil
            }
        })
    }

    private func setContentTranslation(_ x: CGFloat, animatedFor duration: TimeInterval = 0) {
        guard let layer = contentView?.layer else { return }
        let transform = CATransform3DMakeTranslation(x, 0, 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "quickAccessSwipe")
        if duration > 0 {
            let animation = CABasicAnimation(keyPath: "transform")
            animation.fromValue = layer.transform
            animation.toValue = transform
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(animation, forKey: "quickAccessSwipe")
        }
        layer.transform = transform
        CATransaction.commit()
    }

    /// Carries a swiped card on past the screen edge.
    private func flyOutAfterSwipe(_ direction: QuickAccessSwipeDirection, animationID: UUID) {
        let screenFrame = targetScreen.frame
        let travel = direction == .left ? -frame.width : frame.width
        var endFrame = frame
        endFrame.origin.x = min(max(frame.minX + travel, screenFrame.minX), screenFrame.maxX - frame.width)
        guard isVisible, alphaValue > 0, !shouldReduceMotion() else {
            setFrame(endFrame, display: false)
            finishCloseAnimation()
            return
        }
        let duration = 0.22

        setContentTranslation(travel - (endFrame.minX - frame.minX), animatedFor: duration)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().setFrame(endFrame, display: false)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.closeAnimationID == animationID else { return }
                self.finishCloseAnimation()
            }
        })
    }

    func host<Content: View>(_ view: Content) {
        let hostingView = NSHostingView(rootView: view)
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = CaptureResultMetrics.radius
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true

        self.contentView = hostingView
        self.contentView?.wantsLayer = true
        self.contentView?.layer?.backgroundColor = NSColor.clear.cgColor
    }

    func hideDuringExternalDrag() {
        guard !isClosing, !isHiddenForDrag else { return }
        stopAutoDismissTimer()
        abandonSwipe()
        isHiddenForDrag = true
        // Replaces a fade that may still be running.
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            self.animator().alphaValue = 0
        }
        ignoresMouseEvents = true
    }

    func finishExternalDrag(dropped: Bool) {
        guard !isClosing else { return }
        if dropped && settings.quickAccessCloseAfterDrag {
            onClose?()
        } else {
            showAfterExternalDrag()
        }
    }

    /// Auto-close waits while the pointer is over the preview, then starts over.
    func hoverChanged(_ hovering: Bool) {
        isPointerInside = hovering
        guard !isClosing, !isHiddenForDrag else { return }
        if hovering {
            stopAutoDismissTimer()
        } else {
            scheduleAutoDismissTimerIfNeeded()
        }
    }

    /// Keeps the card on screen while a save panel is open. The panel takes
    /// the pointer, which would otherwise arm auto-dismiss; that timer does
    /// not run in the modal loop and then fires as soon as the panel closes.
    func suspendAutoDismiss() {
        isAutoDismissSuspended = true
        stopAutoDismissTimer()
    }

    func resumeAutoDismiss() {
        isAutoDismissSuspended = false
        refreshAutoDismissAfterInteraction()
    }

    /// Holds auto-dismiss across cloud upload activity and failure states without
    /// clobbering concurrent Save As or auto-save suspension.
    func setUploadAutoDismissHeld(_ held: Bool) {
        isUploadAutoDismissHeld = held
        if held {
            stopAutoDismissTimer()
        } else {
            refreshAutoDismissAfterInteraction()
        }
    }

    func refreshAutoDismissAfterInteraction() {
        // No hover exit arrives while a modal panel or context menu owns events,
        // so ask where the pointer actually is.
        hoverChanged(frame.contains(pointerLocation()))
    }

    private func showAfterExternalDrag() {
        guard !isClosing else { return }
        alphaValue = 1
        isHiddenForDrag = false
        ignoresMouseEvents = false
        scheduleAutoDismissTimerIfNeeded()
    }

    func show(from sourceFrame: NSRect? = nil) {
        resetDismissalContentTransform()
        cancelEntranceTransition()
        let finalFrame = frame
        isClosing = false
        isTemporarilyHidden = false
        pendingPanelTargetFrame = nil
        closeAnimationID = UUID()
        ignoresMouseEvents = false
        isHiddenForDrag = false

        if shouldReduceMotion() {
            alphaValue = 1
            orderFrontRegardless()
            scheduleAutoDismissTimerIfNeeded()
            return
        }
        guard let sourceFrame, !sourceFrame.isEmpty,
              let cardImage = panelSnapshot() else {
            showPanel(from: finalFrame.insetBy(dx: min(120, finalFrame.width * 0.42), dy: min(80, finalFrame.height * 0.42)))
            return
        }

        // Animate one complete card surface. Fitting the card's aspect ratio
        // into the capture rect keeps the card and its thumbnail in a stable
        // proportion even when the captured image is extremely wide or tall.
        let sourceCardFrame = Self.aspectFitFrame(
            size: finalFrame.size,
            inside: sourceFrame
        )
        let transitionWindow = QuickAccessTransitionWindow(
            image: cardImage,
            frame: sourceCardFrame
        )
        self.transitionWindow = transitionWindow
        transitionWindow.show()

        animateEntranceTransition(transitionWindow, to: finalFrame, duration: 0.48)
    }

    private func animateEntranceTransition(
        _ transitionWindow: QuickAccessTransitionWindow,
        to targetFrame: NSRect,
        duration: TimeInterval
    ) {
        transitionWindow.animate(to: targetFrame, duration: duration) { [weak self, weak transitionWindow] in
            guard let self, let transitionWindow,
                  self.transitionWindow === transitionWindow else { return }
            self.transitionWindow = nil
            if !self.isClosing && !self.isTemporarilyHidden {
                // Order the real card front with animationBehavior == .none
                // and flush BEFORE removing the transition snapshot so there
                // is never a 1-frame blank gap or utility-window double-pop.
                self.animationBehavior = .none
                self.alphaValue = 1
                self.orderFrontRegardless()
                CATransaction.flush()
                self.scheduleAutoDismissTimerIfNeeded()
            }
            transitionWindow.orderOut(nil)
        }
    }

    private func showPanel(from startFrame: NSRect) {
        let finalFrame = frame
        pendingPanelTargetFrame = finalFrame
        setFrame(startFrame, display: false)
        alphaValue = 0
        animationBehavior = .none
        orderFrontRegardless()

        isAnimatingEntrance = true
        let animationID = closeAnimationID
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.42
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.8, 0.2, 1)
            self.animator().setFrame(finalFrame, display: true)
            self.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.closeAnimationID == animationID else { return }
                self.isAnimatingEntrance = false
                self.pendingPanelTargetFrame = nil
            }
        })

        scheduleAutoDismissTimerIfNeeded()
    }

    private func panelSnapshot() -> NSImage? {
        guard let contentView else { return nil }
        contentView.layoutSubtreeIfNeeded()
        contentView.displayIfNeeded()
        guard let bitmap = contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds) else {
            return nil
        }
        bitmap.size = contentView.bounds.size
        contentView.cacheDisplay(in: contentView.bounds, to: bitmap)
        let image = NSImage(size: contentView.bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    private static func aspectFitFrame(size: CGSize, inside rect: NSRect) -> NSRect {
        guard size.width > 0, size.height > 0, rect.width > 0, rect.height > 0 else {
            return rect
        }
        let scale = min(rect.width / size.width, rect.height / size.height)
        let fittedSize = CGSize(width: size.width * scale, height: size.height * scale)
        return NSRect(
            x: rect.midX - fittedSize.width / 2,
            y: rect.midY - fittedSize.height / 2,
            width: fittedSize.width,
            height: fittedSize.height
        )
    }

    private func beginClosing() -> UUID? {
        guard !isClosing else { return nil }
        isClosing = true
        isTemporarilyHidden = false
        pendingPanelTargetFrame = nil
        ignoresMouseEvents = true
        isHiddenForDrag = false
        swipeTimeout?.invalidate()
        swipeTimeout = nil
        swipeTracker = nil
        let animationID = UUID()
        closeAnimationID = animationID
        stopAutoDismissTimer()
        cancelEntranceTransition()
        return animationID
    }

    override func close() {
        guard let animationID = beginClosing() else { return }
        if let swipeDismissDirection {
            flyOutAfterSwipe(swipeDismissDirection, animationID: animationID)
            return
        }
        let currentFrame = frame
        var endFrame = currentFrame
        let screenFrame = targetScreen.frame
        switch anchoredPosition {
        case .bottomLeft:
            let distance = min(120, currentFrame.width * 0.42)
            let availableDistance = max(0, currentFrame.minX - screenFrame.minX - Self.dismissalEdgeInset)
            endFrame.origin.x -= min(distance, availableDistance)
        case .bottomRight:
            let distance = min(120, currentFrame.width * 0.42)
            let availableDistance = max(0, screenFrame.maxX - Self.dismissalEdgeInset - currentFrame.maxX)
            endFrame.origin.x += min(distance, availableDistance)
        case .centerScreen:
            let distance = min(80, currentFrame.height * 0.42)
            let availableDistance = max(0, currentFrame.minY - screenFrame.minY - Self.dismissalEdgeInset)
            endFrame.origin.y -= min(distance, availableDistance)
        }
        endFrame = Self.frameFitted(endFrame, within: screenFrame)
        guard isVisible, alphaValue > 0, !shouldReduceMotion() else {
            finishCloseAnimation()
            return
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animateDismissalContent(for: self.anchoredPosition, duration: ctx.duration)
            self.animator().setFrame(endFrame, display: false)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.closeAnimationID == animationID else { return }
                self.finishCloseAnimation()
            }
        })
    }

    private func finishCloseAnimation() {
        super.close()
    }

    private static func frameFitted(_ frame: NSRect, within bounds: NSRect) -> NSRect {
        let size = NSSize(
            width: min(frame.width, bounds.width),
            height: min(frame.height, bounds.height)
        )
        return NSRect(
            x: min(max(frame.minX, bounds.minX), bounds.maxX - size.width),
            y: min(max(frame.minY, bounds.minY), bounds.maxY - size.height),
            width: size.width,
            height: size.height
        )
    }

    private func animateDismissalContent(for position: QuickAccessPosition, duration: TimeInterval) {
        guard let layer = contentView?.layer else { return }

        let transform: CGAffineTransform
        switch position {
        case .bottomLeft:
            transform = CGAffineTransform(translationX: -32, y: 0).scaledBy(x: 0.78, y: 1)
        case .bottomRight:
            transform = CGAffineTransform(translationX: 32, y: 0).scaledBy(x: 0.78, y: 1)
        case .centerScreen:
            transform = CGAffineTransform(translationX: 0, y: -24).scaledBy(x: 1, y: 0.75)
        }

        let finalTransform = CATransform3DMakeAffineTransform(transform)
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = layer.presentation()?.transform ?? layer.transform
        animation.toValue = finalTransform
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeIn)
        layer.transform = finalTransform
        layer.add(animation, forKey: "quickAccessDismissal")
    }

    private func resetDismissalContentTransform() {
        guard let layer = contentView?.layer else { return }
        layer.removeAnimation(forKey: "quickAccessDismissal")
        layer.removeAnimation(forKey: "quickAccessSwipe")
        layer.transform = CATransform3DIdentity
    }

    private func cancelEntranceTransition() {
        isAnimatingEntrance = false
        let transitionWindow = self.transitionWindow
        self.transitionWindow = nil
        transitionWindow?.cancelAndOrderOut()
    }

    /// Evict this preview off-screen to the left with a slide animation.
    func slideOffLeftAndClose() {
        if shouldReduceMotion() {
            close()
            return
        }
        guard let animationID = beginClosing() else { return }
        var target = frame
        target.origin.x = targetScreen.frame.minX - target.width - 40
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.38
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().setFrame(target, display: true)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.closeAnimationID == animationID else { return }
                self.orderOut(nil)
            }
        })
    }

    func moveToDisplay(_ screen: NSScreen, index: Int, count: Int) {
        targetScreen = screen
        repositionForStack(index: index, count: count, animated: false)
        let pointerIsInside = frame.contains(pointerLocation())
        if pointerIsInside != isPointerInside {
            hoverChanged(pointerIsInside)
        }
    }

    /// Reposition this window within a stack, centering the group when requested.
    func repositionForStack(index: Int, count: Int, animated: Bool = true) {
        guard !isClosing else { return }
        let animated = animated && !shouldReduceMotion()
        anchoredPosition = settings.quickAccessPosition
        let slot = QuickAccessStackGeometry.frame(
            position: anchoredPosition,
            screenFrame: targetScreen.frame,
            visibleFrame: targetScreen.visibleFrame,
            windowSize: stackSlot ?? expandedSize,
            stackIndex: index,
            stackCount: count
        )
        let x = switch anchoredPosition {
        case .bottomLeft: slot.minX
        case .bottomRight: slot.maxX - expandedSize.width
        case .centerScreen: slot.midX - expandedSize.width / 2
        }
        let newFrame = Self.integralOriginFrame(NSRect(origin: NSPoint(x: x, y: slot.minY), size: expandedSize))

        if isCollapsed {
            isCollapsed = false
            hoverChanged(newFrame.contains(pointerLocation()))
        }

        if let activeTransition = transitionWindow {
            setFrame(newFrame, display: false)
            if activeTransition.targetFrame != newFrame {
                if animated {
                    animateEntranceTransition(activeTransition, to: newFrame, duration: 0.25)
                } else {
                    cancelEntranceTransition()
                    if !isTemporarilyHidden {
                        animationBehavior = .none
                        alphaValue = 1
                        orderFrontRegardless()
                        scheduleAutoDismissTimerIfNeeded()
                    }
                }
            }
            return
        }

        if swipeTracker != nil {
            // Mid-swipe, the card keeps following the fingers from its new slot.
            swipeOriginFrame = newFrame
            applySwipeOffset()
        } else if animated {
            if isAnimatingEntrance {
                pendingPanelTargetFrame = newFrame
            }
            guard frame != newFrame else { return }
            animateFrame(to: newFrame, duration: 0.25)
        } else {
            if isAnimatingEntrance {
                isAnimatingEntrance = false
                pendingPanelTargetFrame = nil
            }
            frameAnimationTarget = nil
            // Cancel any in-flight AppKit `animator()` frame animation so it
            // cannot snap the panel back to its previous display on completion.
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                self.animator().setFrame(newFrame, display: true)
            }
            if frame != newFrame {
                setFrame(newFrame, display: true)
            }
        }
    }

    func scheduleAutoDismissTimerIfNeeded() {
        stopAutoDismissTimer()
        guard allowsAutoDismiss, !isTemporarilyHidden, !isAutoDismissHeld, !isClosing, !isHiddenForDrag,
              settings.quickAccessAutoClose else { return }

        autoDismissTimer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(settings.quickAccessAutoCloseInterval),
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                // The timer can fire on the same turn as Save As; a close queued
                // before suspendAutoDismiss() must not take the card away.
                guard let self, !self.isClosing, !self.isTemporarilyHidden, !self.isAutoDismissHeld,
                      !self.isHiddenForDrag else { return }
                self.onClose?()
            }
        }
    }

    func stopAutoDismissTimer() {
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
    }
}

@MainActor
private final class QuickAccessTransitionWindow: NSPanel {
    private let imageView: NSImageView
    private(set) var targetFrame: NSRect
    private var animationGeneration: UInt64 = 0

    init(image: NSImage, frame: NSRect) {
        self.targetFrame = frame
        imageView = NSImageView(frame: NSRect(origin: .zero, size: frame.size))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.autoresizingMask = [.width, .height]
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = CaptureResultMetrics.radius
        imageView.layer?.cornerCurve = .continuous
        imageView.layer?.masksToBounds = true

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hidesOnDeactivate = false
        contentView = imageView
    }

    func show() {
        alphaValue = 1
        orderFrontRegardless()
    }

    func cancelAndOrderOut() {
        animationGeneration &+= 1
        orderOut(nil)
    }

    func animate(
        to targetFrame: NSRect,
        duration: TimeInterval = 0.48,
        completion: @escaping @MainActor () -> Void
    ) {
        animationGeneration &+= 1
        let generation = animationGeneration
        self.targetFrame = targetFrame
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.75, 0.2, 1)
            animator().setFrame(targetFrame, display: false)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationGeneration == generation else { return }
                completion()
            }
        })
    }
}
