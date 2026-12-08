// App/Sources/QuickAccess/QuickAccessWindow.swift
import AppKit
import SwiftUI
import CaptureKit
import SharedKit
import ShareKit

@MainActor
final class QuickAccessWindow: NSPanel {
    private static let cornerRadius: CGFloat = 14
    private static let dismissalEdgeInset: CGFloat = 8
    /// How much of a collapsed card stays on screen.
    static let collapsedPeekHeight: CGFloat = 22

    override var canBecomeKey: Bool { true }

    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onSaveAs: (() -> Void)?
    var onAnnotate: (() -> Void)?
    var onOCR: (() -> Void)?
    var onTranslate: (() -> Void)?
    var onPin: (() -> Void)?
    var onPreview: (() -> Void)?
    var onClose: (() -> Void)?
    var onDismissedUnused: (() -> Void)?
    /// Called with the public URL string when a cloud upload succeeds.
    var onUploadSucceeded: ((String) -> Void)?
    /// A swipe down asks for the stack on this screen to be tucked away.
    var onCollapseRequested: (() -> Void)?
    /// A swipe up or a click on a tucked-away card asks for the stack back.
    var onExpandRequested: (() -> Void)?

    /// The card itself; the window's content view only clips it, so a
    /// collapsed card can shrink to a strip while the card keeps its size.
    private(set) var cardHostingView: NSHostingView<QuickAccessView>!
    private let presentation = QuickAccessCardPresentation()
    private(set) var isCollapsed = false
    private var swipeTracker: QuickAccessSwipeTracker?
    private var swipeOriginFrame: NSRect?
    /// Set when a swipe discards the card, so `close()` flies it out that way.
    private var swipeDismissDirection: QuickAccessSwipeDirection?

    private var autoDismissTimer: Timer?
    private var isAutoDismissSuspended = false
    private var isPointerInside = false
    /// Screen location of the pointer; a test seam for `resumeAutoDismiss`.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    private var alphaValueBeforeDrag: CGFloat?
    private var transitionWindow: QuickAccessTransitionWindow?
    private var closeAnimationID = UUID()
    private var isClosing = false
    private var anchoredPosition: QuickAccessPosition
    private let settings: AppSettings
    private let transitionImage: NSImage
    /// The screen this preview is anchored to (where the capture originated).
    let targetScreen: NSScreen

    init(
        result: CaptureResult,
        settings: AppSettings,
        screen: NSScreen?,
        shareCoordinator: ShareCoordinator?,
        autoUpload: Bool
    ) {
        self.settings = settings
        self.anchoredPosition = settings.quickAccessPosition
        self.targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first!
        // Keep a Retina-sized display texture; actions still receive the original capture.
        let displayScale = max(2, targetScreen.backingScaleFactor)
        // Match the view's centered aspect-fill crop before downsampling, so
        // panoramic and portrait captures do not get enlarged from a thin strip.
        let imageWidth = CGFloat(result.image.width)
        let imageHeight = CGFloat(result.image.height)
        let cropWidth = min(imageWidth, imageHeight * 268 / 142)
        let cropHeight = min(imageHeight, imageWidth * 142 / 268)
        let cropped = result.image.cropping(to: CGRect(
            x: (imageWidth - cropWidth) / 2,
            y: (imageHeight - cropHeight) / 2,
            width: cropWidth,
            height: cropHeight
        )) ?? result.image
        let thumbnail = ImageUtilities.scaled(
            cropped,
            maxWidth: Int(268 * displayScale),
            maxHeight: Int(142 * displayScale)
        ) ?? result.image
        self.transitionImage = NSImage(cgImage: thumbnail, size: NSSize(
            width: thumbnail.width,
            height: thumbnail.height
        ))

        let windowWidth: CGFloat = 288
        let windowHeight: CGFloat = 200

        let contentRect = QuickAccessStackGeometry.frame(
            position: settings.quickAccessPosition,
            screenFrame: targetScreen.frame,
            visibleFrame: targetScreen.visibleFrame,
            windowSize: CGSize(width: windowWidth, height: windowHeight),
            stackIndex: 0,
            stackCount: 1
        )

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
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.isMovableByWindowBackground = true
        self.animationBehavior = .utilityWindow
        self.hidesOnDeactivate = false

        let nsImage = transitionImage

        let dimensions = "\(result.image.width)×\(result.image.height)"
        let targetDisplay = Self.targetLanguageDisplay(settings: settings)

        let view = QuickAccessView(
            thumbnail: nsImage,
            captureImage: result.image,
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
            presentation: presentation
        )

        let hostingView = NSHostingView(rootView: view)
        // The card keeps its size while the window shrinks to a peek strip.
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: contentRect.size)
        hostingView.autoresizingMask = [.minYMargin]
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = Self.cornerRadius
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true
        self.cardHostingView = hostingView

        let container = NSView(frame: NSRect(origin: .zero, size: contentRect.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        container.addSubview(hostingView)

        self.contentView = container
    }

    // MARK: - Swipe gestures

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel, handleSwipe(event) { return }
        if isCollapsed, !isClosing {
            switch event.type {
            case .leftMouseDown:
                onExpandRequested?()
                return
            case .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseUp:
                return
            default:
                break
            }
        }
        super.sendEvent(event)
    }

    /// Two-finger trackpad swipes over this card. Scroll events go to the
    /// window under the pointer, so a swipe only ever acts on that card.
    /// Returns `false` for mouse-wheel scrolling, which has no gesture phases.
    private func handleSwipe(_ event: NSEvent) -> Bool {
        guard !event.phase.isEmpty || !event.momentumPhase.isEmpty else { return false }
        // Inertia after the fingers lift must not move the card again.
        guard event.momentumPhase.isEmpty else { return true }
        guard !isClosing, alphaValueBeforeDrag == nil else {
            swipeTracker = nil
            return true
        }

        if event.phase.contains(.began) {
            swipeTracker = QuickAccessSwipeTracker(position: anchoredPosition, isCollapsed: isCollapsed)
            swipeOriginFrame = frame
            stopAutoDismissTimer()
        }
        guard var tracker = swipeTracker else { return true }

        if event.phase.contains(.changed) {
            let delta = QuickAccessSwipeTracker.fingerDelta(
                scrollingDeltaX: event.scrollingDeltaX,
                scrollingDeltaY: event.scrollingDeltaY,
                isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice
            )
            let feedback = tracker.change(fingerDelta: delta, timestamp: event.timestamp)
            swipeTracker = tracker
            switch feedback {
            case .none:
                break
            case .offset(let offset):
                applySwipeOffset(offset, allowedDirections: tracker.allowedDirections)
            case .collapse:
                onCollapseRequested?()
            case .expand:
                onExpandRequested?()
            }
        }

        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            let outcome = event.phase.contains(.ended)
                ? tracker.end(timestamp: event.timestamp)
                : tracker.cancel()
            swipeTracker = nil
            finishSwipe(outcome)
        }
        return true
    }

    /// Moves the card sideways with the fingers. The window itself stays on
    /// its screen; whatever the window cannot travel, the card slides within
    /// it, so the card disappears at the screen edge instead of appearing on
    /// a neighbouring display.
    private func applySwipeOffset(_ offset: CGFloat, allowedDirections: Set<QuickAccessSwipeDirection>) {
        guard let origin = swipeOriginFrame else { return }
        let screenFrame = targetScreen.frame
        let windowShift = min(
            max(offset, min(0, screenFrame.minX - origin.minX)),
            max(0, screenFrame.maxX - origin.maxX)
        )
        setFrame(origin.offsetBy(dx: windowShift, dy: 0), display: true)
        setContentTranslation(offset - windowShift)

        let direction: QuickAccessSwipeDirection = offset < 0 ? .left : .right
        let progress = allowedDirections.contains(direction) ? min(1, abs(offset) / origin.width) : 0
        alphaValue = 1 - 0.6 * progress
    }

    private func finishSwipe(_ outcome: QuickAccessSwipeTracker.Outcome) {
        switch outcome {
        case .dismiss(let direction):
            swipeDismissDirection = direction
            // Same path as the close button, so history and "reopen" behave alike.
            if let onClose {
                onClose()
            } else {
                close()
            }
        case .restore:
            settleAfterSwipe()
        case .none:
            if !isPointerInside { scheduleAutoDismissTimerIfNeeded() }
        }
        swipeOriginFrame = nil
    }

    private func settleAfterSwipe() {
        guard !isClosing, let origin = swipeOriginFrame else { return }
        animateContentTranslation(to: 0, duration: 0.25)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().setFrame(origin, display: true)
            self.animator().alphaValue = 1
        }
        if !isPointerInside { scheduleAutoDismissTimerIfNeeded() }
    }

    private func setContentTranslation(_ x: CGFloat) {
        guard let layer = contentView?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "quickAccessSwipe")
        layer.transform = CATransform3DMakeTranslation(x, 0, 0)
        CATransaction.commit()
    }

    private func animateContentTranslation(to x: CGFloat, duration: TimeInterval) {
        guard let layer = contentView?.layer else { return }
        let finalTransform = CATransform3DMakeTranslation(x, 0, 0)
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = layer.presentation()?.transform ?? layer.transform
        animation.toValue = finalTransform
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.transform = finalTransform
        layer.add(animation, forKey: "quickAccessSwipe")
    }

    // MARK: - Collapse

    /// Tucks the card into a strip at the bottom of the screen. Collapsed
    /// cards stay until they are brought back, so auto-close waits.
    func collapse(to collapsedFrame: NSRect, animated: Bool = true) {
        guard !isClosing else { return }
        isCollapsed = true
        presentation.isCollapsed = true
        isMovableByWindowBackground = false
        stopAutoDismissTimer()
        setContentTranslation(0)
        alphaValue = 1
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.2, 1)
                self.animator().setFrame(collapsedFrame, display: true)
            }
        } else {
            setFrame(collapsedFrame, display: true)
        }
    }

    /// Lets the next `repositionForStack` bring the card back to full size.
    private func markExpanded() {
        guard isCollapsed else { return }
        isCollapsed = false
        presentation.isCollapsed = false
        isMovableByWindowBackground = true
    }

    private static func targetLanguageDisplay(settings: AppSettings) -> String? {
        let target = settings.translationTargetLanguage
        return Locale.current.localizedString(forIdentifier: target) ?? target
    }

    private func hideDuringExternalDrag() {
        guard !isClosing, alphaValueBeforeDrag == nil else { return }
        stopAutoDismissTimer()
        alphaValueBeforeDrag = alphaValue
        alphaValue = 0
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
        guard !isClosing, alphaValueBeforeDrag == nil else { return }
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
        // No hover exit arrives while the modal panel owns the events, so the
        // flag still says "inside" from the click that opened it. Ask where the
        // pointer actually is.
        isPointerInside = frame.contains(pointerLocation())
        guard !isClosing, alphaValueBeforeDrag == nil else { return }
        if isPointerInside {
            stopAutoDismissTimer()
        } else {
            scheduleAutoDismissTimerIfNeeded()
        }
    }

    private func showAfterExternalDrag() {
        guard !isClosing else { return }
        alphaValue = alphaValueBeforeDrag ?? 1
        alphaValueBeforeDrag = nil
        ignoresMouseEvents = false
        scheduleAutoDismissTimerIfNeeded()
    }

    func show(from sourceFrame: NSRect? = nil) {
        resetDismissalContentTransform()
        let finalFrame = frame
        isClosing = false
        closeAnimationID = UUID()
        ignoresMouseEvents = false
        alphaValueBeforeDrag = nil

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

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.42
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.8, 0.2, 1)
            self.animator().setFrame(finalFrame, display: true)
            self.animator().alphaValue = 1
        }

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
        alphaValueBeforeDrag = nil
        let animationID = UUID()
        closeAnimationID = animationID
        stopAutoDismissTimer()

        cancelEntranceTransition()

        if let direction = swipeDismissDirection {
            swipeDismissDirection = nil
            flyOutAfterSwipe(direction, animationID: animationID)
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

    /// Carries a swiped card on past the screen edge in the swipe's direction.
    private func flyOutAfterSwipe(_ direction: QuickAccessSwipeDirection, animationID: UUID) {
        guard isVisible, alphaValue > 0 else {
            finishCloseAnimation()
            return
        }
        let screenFrame = targetScreen.frame
        var endFrame = frame
        switch direction {
        case .left: endFrame.origin.x = max(screenFrame.minX, frame.minX - frame.width)
        case .right: endFrame.origin.x = min(screenFrame.maxX - frame.width, frame.minX + frame.width)
        }
        let currentTranslation = contentView?.layer?.transform.m41 ?? 0
        let travel = frame.width + 24
        let contentEnd = currentTranslation + (direction == .left ? -travel : travel) - (endFrame.minX - frame.minX)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animateContentTranslation(to: contentEnd, duration: ctx.duration)
            self.animator().setFrame(endFrame, display: false)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.closeAnimationID == animationID else { return }
            self.finishCloseAnimation()
        })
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
        let transitionWindow = self.transitionWindow
        self.transitionWindow = nil
        transitionWindow?.orderOut(nil)
    }

    /// Evict this preview off-screen to the left with a slide animation.
    func slideOffLeftAndClose() {
        guard !isClosing else { return }
        isClosing = true
        ignoresMouseEvents = true
        alphaValueBeforeDrag = nil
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

    /// Reposition this window within a stack, centering the group when requested.
    func repositionForStack(index: Int, count: Int, animated: Bool = true) {
        guard !isClosing else { return }
        let wasCollapsed = isCollapsed
        markExpanded()
        anchoredPosition = settings.quickAccessPosition
        let newFrame = QuickAccessStackGeometry.frame(
            position: anchoredPosition,
            screenFrame: targetScreen.frame,
            visibleFrame: targetScreen.visibleFrame,
            windowSize: cardHostingView.frame.size,
            stackIndex: index,
            stackCount: count
        )
        if wasCollapsed, !isPointerInside {
            scheduleAutoDismissTimerIfNeeded()
        }
        // Mid-swipe, the card keeps following the fingers from its new slot.
        if let swipeTracker, swipeTracker.isMovingCard, swipeOriginFrame != nil {
            swipeOriginFrame = newFrame
            applySwipeOffset(swipeTracker.offset, allowedDirections: swipeTracker.allowedDirections)
            return
        }

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().setFrame(newFrame, display: true)
            }
        } else {
            setFrame(newFrame, display: true)
        }
    }

    private func scheduleAutoDismissTimerIfNeeded() {
        stopAutoDismissTimer()
        guard !isAutoDismissSuspended, !isClosing, !isCollapsed, alphaValueBeforeDrag == nil,
              swipeTracker == nil, settings.quickAccessAutoClose else { return }

        autoDismissTimer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(settings.quickAccessAutoCloseInterval),
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                // The timer can fire on the same turn as Save As; a close queued
                // before suspendAutoDismiss() must not take the card away.
                guard let self, !self.isClosing, !self.isAutoDismissSuspended, !self.isCollapsed,
                      self.alphaValueBeforeDrag == nil else { return }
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
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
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
