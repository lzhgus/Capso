// App/Sources/QuickAccess/QuickAccessWindow.swift
import AppKit
import SwiftUI
import CaptureKit
import SharedKit
import ShareKit

@MainActor
final class QuickAccessWindow: NSPanel, NSMenuDelegate {
    private static let cornerRadius: CGFloat = 14
    private static let dismissalEdgeInset: CGFloat = 8
    /// How much of a collapsed card stays on screen.
    static let collapsedPeekHeight: CGFloat = 22
    private static let swipeTimeoutInterval: TimeInterval = 2

    override var canBecomeKey: Bool { !isCollapsed }

    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onSaveAs: (() -> Void)?
    var onAnnotate: (() -> Void)?
    var onOCR: (() -> Void)?
    var onTranslate: (() -> Void)?
    var onPin: (() -> Void)?
    var onPreview: (() -> Void)?
    var canShowInFinder: () -> Bool = { true }
    var onShowInFinder: (() -> Void)? {
        didSet { rebuildContextMenu() }
    }
    var onClose: (() -> Void)?
    var onDismissedUnused: (() -> Void)?
    /// Asks for all cards to be tucked away (`true`) or brought back (`false`).
    var onCollapseRequested: ((Bool) -> Void)?
    /// Called with the public URL string when a cloud upload succeeds.
    var onUploadSucceeded: ((String) -> Void)?

    private var autoDismissTimer: Timer?
    private var isAutoDismissSuspended = false
    private var isContextMenuOpen = false
    private var isAutoDismissHeld: Bool {
        isAutoDismissSuspended || isContextMenuOpen || swipeTracker != nil || isCollapsed
    }
    private var isPointerInside = false
    /// Screen location after a menu or save panel releases the pointer.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    var popUpContextMenu: (NSMenu, NSEvent, NSView) -> Void = {
        NSMenu.popUpContextMenu($0, with: $1, for: $2)
    }
    private var isHiddenForDrag = false
    private var transitionWindow: QuickAccessTransitionWindow?
    private var isAnimatingEntrance = false
    private var entranceAnimationID = UUID()
    private var closeAnimationID = UUID()
    private var isClosing = false
    private(set) var isCollapsed = false {
        didSet {
            (contentView as? NSHostingView<QuickAccessView>)?.rootView.isCollapsed = isCollapsed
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
    private let transitionImage: NSImage
    private(set) var targetScreen: NSScreen

    var canFollowPointer: Bool {
        isVisible && !isClosing && !isAnimatingEntrance && transitionWindow == nil
            && !isHiddenForDrag && !isAutoDismissHeld
    }

    init(
        result: CaptureResult,
        settings: AppSettings,
        stackCardSize: QuickAccessCardSize? = nil,
        screen: NSScreen?,
        shareCoordinator: ShareCoordinator?,
        autoUpload: Bool
    ) {
        self.settings = settings
        let cardSize = stackCardSize ?? settings.quickAccessCardSize
        self.cardSize = cardSize
        let thumbnailSize = cardSize.thumbnailSize
        self.anchoredPosition = settings.quickAccessPosition
        self.targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first!
        // Keep a Retina-sized display texture; actions still receive the original capture.
        let displayScale = max(2, targetScreen.backingScaleFactor)
        // Match the view's centered aspect-fill crop before downsampling, so
        // panoramic and portrait captures do not get enlarged from a thin strip.
        let imageWidth = CGFloat(result.image.width)
        let imageHeight = CGFloat(result.image.height)
        let cropWidth = min(imageWidth, imageHeight * thumbnailSize.width / thumbnailSize.height)
        let cropHeight = min(imageHeight, imageWidth * thumbnailSize.height / thumbnailSize.width)
        let cropped = result.image.cropping(to: CGRect(
            x: (imageWidth - cropWidth) / 2,
            y: (imageHeight - cropHeight) / 2,
            width: cropWidth,
            height: cropHeight
        )) ?? result.image
        let thumbnail = ImageUtilities.scaled(
            cropped,
            maxWidth: Int(thumbnailSize.width * displayScale),
            maxHeight: Int(thumbnailSize.height * displayScale)
        ) ?? result.image
        self.transitionImage = NSImage(cgImage: thumbnail, size: NSSize(
            width: thumbnail.width,
            height: thumbnail.height
        ))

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
        self.animationBehavior = .utilityWindow
        self.hidesOnDeactivate = false

        let nsImage = transitionImage

        let dimensions = "\(result.image.width)×\(result.image.height)"
        let targetDisplay = Self.targetLanguageDisplay(settings: settings)

        let view = QuickAccessView(
            cardSize: cardSize,
            thumbnail: nsImage,
            captureImage: result.image,
            pixelScale: result.pixelScale,
            dimensions: dimensions,
            capturedAt: result.timestamp,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            targetLanguageDisplay: targetDisplay,
            shareCoordinator: shareCoordinator,
            autoUpload: autoUpload,
            onUploadSucceeded: { [weak self] url in self?.onUploadSucceeded?(url) },
            onCopy:      { [weak self] in self?.onCopy?() },
            onSave:      { [weak self] in self?.onSave?() },
            onSaveAs:    { [weak self] in self?.onSaveAs?() },
            onAnnotate:  { [weak self] in self?.onAnnotate?() },
            onOCR:       { [weak self] in self?.onOCR?() },
            onTranslate: { [weak self] in self?.onTranslate?() },
            onPin:       { [weak self] in self?.onPin?() },
            onPreview:   { [weak self] in self?.onPreview?() },
            onDragStarted: { [weak self] in self?.hideDuringExternalDrag() },
            onDragEnded:   { [weak self] dropped in self?.finishExternalDrag(dropped: dropped) },
            onHoverChanged: { [weak self] hovering in self?.hoverChanged(hovering) },
            onClose:     { [weak self] in self?.onClose?() },
            onExpand:    { [weak self] in self?.onCollapseRequested?(false) }
        )

        let hostingView = NSHostingView(rootView: view)
        // Lets the window shrink to the collapsed strip around a full-size card.
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = Self.cornerRadius
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true

        let menu = NSMenu()
        menu.delegate = self
        hostingView.menu = menu
        self.contentView = hostingView
        rebuildContextMenu()
        self.contentView?.wantsLayer = true
        self.contentView?.layer?.backgroundColor = NSColor.clear.cgColor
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

    private func rebuildContextMenu() {
        guard let menu = contentView?.menu else { return }
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }

        add(String(localized: "Copy"), #selector(menuCopy))
        add(String(localized: "Save"), #selector(menuSave))
        add(String(localized: "Save As…"), #selector(menuSaveAs))
        menu.addItem(.separator())
        add(String(localized: "Annotate"), #selector(menuAnnotate))
        add(String(localized: "Extract Text"), #selector(menuOCR))
        add(String(localized: "Translate"), #selector(menuTranslate))
        add(String(localized: "Pin to Screen"), #selector(menuPin))
        menu.addItem(.separator())
        if onShowInFinder != nil, canShowInFinder() {
            add(String(localized: "Show in Finder"), #selector(menuShowInFinder))
            menu.addItem(.separator())
        }
        add(String(localized: "Close"), #selector(menuClose))
    }

    @objc private func menuCopy() { onCopy?() }
    @objc private func menuSave() { onSave?() }
    @objc private func menuSaveAs() { onSaveAs?() }
    @objc private func menuAnnotate() { onAnnotate?() }
    @objc private func menuOCR() { onOCR?() }
    @objc private func menuTranslate() { onTranslate?() }
    @objc private func menuPin() { onPin?() }
    @objc private func menuShowInFinder() { onShowInFinder?() }
    @objc private func menuClose() { onClose?() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildContextMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isContextMenuOpen = true
        stopAutoDismissTimer()
    }

    func menuDidClose(_ menu: NSMenu) {
        isContextMenuOpen = false
        refreshAutoDismissAfterInteraction()
    }

    // MARK: - Swipe gestures

    /// Returns `false` for mouse-wheel scrolling, which has no gesture phases.
    private func handleSwipe(_ event: NSEvent) -> Bool {
        guard settings.quickAccessSwipeGestures || swipeTracker != nil else { return false }
        guard !event.phase.isEmpty || !event.momentumPhase.isEmpty else { return false }

        if event.phase.contains(.began) {
            abandonSwipe()
            guard !isClosing, !isAnimatingEntrance, transitionWindow == nil,
                  !isHiddenForDrag else { return true }
            swipeOriginFrame = frameAnimationTarget ?? frame
            swipeTracker = QuickAccessSwipeTracker(position: anchoredPosition)
            stopAutoDismissTimer()
            scheduleSwipeTimeout()
            if frameAnimationTarget != nil {
                animateFrame(to: swipeOriginFrame, duration: 0)
            }
        } else if event.phase.contains(.changed), swipeTracker != nil {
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
                swipeTracker = nil
                onCollapseRequested?(!isCollapsed)
            } else {
                applySwipeOffset()
            }
        } else if !event.phase.isDisjoint(with: [.ended, .cancelled]), let tracker = swipeTracker {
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
            swipeDismissDirection = direction
            // Same path as the close button, so history and "reopen" behave alike.
            onClose?()
        case .restore:
            setContentTranslation(0, animatedFor: 0.25)
            animateFrame(to: swipeOriginFrame, duration: 0.25)
            refreshAutoDismissAfterInteraction()
        case .none:
            refreshAutoDismissAfterInteraction()
        }
    }

    /// Tucks the card into a strip at the bottom of its screen.
    func collapse(to collapsedFrame: NSRect) {
        guard !isClosing else { return }
        isCollapsed = true
        swipeTracker = nil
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
        animateFrame(to: collapsedFrame, duration: 0.3)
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

    private static func targetLanguageDisplay(settings: AppSettings) -> String? {
        let target = settings.translationTargetLanguage
        return Locale.current.localizedString(forIdentifier: target) ?? target
    }

    private func hideDuringExternalDrag() {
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

    private func finishExternalDrag(dropped: Bool) {
        guard !isClosing else { return }
        if dropped && settings.quickAccessCloseAfterDrag {
            onClose?()
        } else {
            showAfterExternalDrag()
        }
    }

    /// Auto-close waits while the pointer is over the preview, then starts over.
    private func hoverChanged(_ hovering: Bool) {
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

    private func refreshAutoDismissAfterInteraction() {
        guard !isAutoDismissHeld else { return }
        // A menu or save panel can consume the hover exit event.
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
        let finalFrame = frame
        isClosing = false
        entranceAnimationID = UUID()
        closeAnimationID = UUID()
        ignoresMouseEvents = false
        isHiddenForDrag = false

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

        transitionWindow.animate(to: finalFrame) { [weak self, weak transitionWindow] in
            guard let self, let transitionWindow,
                  self.transitionWindow === transitionWindow else { return }
            self.transitionWindow = nil
            transitionWindow.orderOut(nil)
            self.orderFrontRegardless()
            self.makeKey()
            self.alphaValue = 1
            self.scheduleAutoDismissTimerIfNeeded()
        }
    }

    private func showPanel(from startFrame: NSRect) {
        let finalFrame = frame
        setFrame(startFrame, display: false)
        alphaValue = 0
        orderFrontRegardless()
        makeKey()

        isAnimatingEntrance = true
        let animationID = UUID()
        entranceAnimationID = animationID
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.42
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.8, 0.2, 1)
            self.animator().setFrame(finalFrame, display: true)
            self.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.entranceAnimationID == animationID else { return }
                self.isAnimatingEntrance = false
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

    func show() {
        show(from: nil)
    }

    override func close() {
        guard !isClosing else { return }
        isClosing = true
        ignoresMouseEvents = true
        isHiddenForDrag = false
        swipeTracker = nil
        let animationID = UUID()
        closeAnimationID = animationID
        stopAutoDismissTimer()

        cancelEntranceTransition()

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
        guard isVisible, alphaValue > 0 else {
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
            guard let self, self.closeAnimationID == animationID else { return }
            self.finishCloseAnimation()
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
        entranceAnimationID = UUID()
        isAnimatingEntrance = false
        let transitionWindow = self.transitionWindow
        self.transitionWindow = nil
        transitionWindow?.orderOut(nil)
    }

    /// Evict this preview off-screen to the left with a slide animation.
    func slideOffLeftAndClose() {
        guard !isClosing else { return }
        isClosing = true
        ignoresMouseEvents = true
        isHiddenForDrag = false
        let animationID = UUID()
        closeAnimationID = animationID
        stopAutoDismissTimer()
        cancelEntranceTransition()
        var target = frame
        target.origin.x = -(target.width + 40)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.38
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().setFrame(target, display: true)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.closeAnimationID == animationID else { return }
            self.orderOut(nil)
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

    /// Reposition this window within a stack, centering the group when requested.
    func repositionForStack(index: Int, count: Int, animated: Bool = true) {
        guard !isClosing else { return }
        anchoredPosition = settings.quickAccessPosition
        let newFrame = Self.integralOriginFrame(QuickAccessStackGeometry.frame(
            position: anchoredPosition,
            screenFrame: targetScreen.frame,
            visibleFrame: targetScreen.visibleFrame,
            windowSize: cardSize.panelSize,
            stackIndex: index,
            stackCount: count
        ))

        if isCollapsed {
            isCollapsed = false
            hoverChanged(newFrame.contains(pointerLocation()))
        }

        if transitionWindow != nil {
            setFrame(newFrame, display: false)
            return
        }

        if isAnimatingEntrance {
            let animationID = UUID()
            entranceAnimationID = animationID
            if animated {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.25
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    self.animator().setFrame(newFrame, display: true)
                    self.animator().alphaValue = 1
                }, completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.entranceAnimationID == animationID else { return }
                        self.isAnimatingEntrance = false
                    }
                })
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    self.animator().setFrame(newFrame, display: true)
                    self.animator().alphaValue = 1
                }
                isAnimatingEntrance = false
            }
            return
        }

        if swipeTracker != nil {
            // Mid-swipe, the card keeps following the fingers from its new slot.
            swipeOriginFrame = newFrame
            applySwipeOffset()
        } else if animated {
            animateFrame(to: newFrame, duration: 0.25)
        } else {
            frameAnimationTarget = nil
            setFrame(newFrame, display: true)
        }
    }

    private func scheduleAutoDismissTimerIfNeeded() {
        stopAutoDismissTimer()
        guard !isAutoDismissHeld, !isClosing, !isHiddenForDrag,
              settings.quickAccessAutoClose else { return }

        autoDismissTimer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(settings.quickAccessAutoCloseInterval),
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                // The timer can fire on the same turn as Save As; a close queued
                // before suspendAutoDismiss() must not take the card away.
                guard let self, !self.isClosing, !self.isAutoDismissHeld,
                      !self.isHiddenForDrag else { return }
                self.onClose?()
            }
        }
    }

    private func stopAutoDismissTimer() {
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
    }
}

@MainActor
private final class QuickAccessTransitionWindow: NSPanel {
    private let imageView: NSImageView

    init(image: NSImage, frame: NSRect) {
        imageView = NSImageView(frame: NSRect(origin: .zero, size: frame.size))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.autoresizingMask = [.width, .height]
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 14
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
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hidesOnDeactivate = false
        contentView = imageView
    }

    func show() {
        alphaValue = 1
        orderFrontRegardless()
    }

    func animate(to targetFrame: NSRect, completion: @escaping () -> Void) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.48
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.75, 0.2, 1)
            animator().setFrame(targetFrame, display: true)
        }, completionHandler: completion)
    }
}
