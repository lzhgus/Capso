// App/Sources/QuickAccess/QuickAccessWindow.swift
import AppKit
import Observation
import SwiftUI
import CaptureKit
import SharedKit
import ShareKit

@MainActor
@Observable
final class QuickAccessPreferredFileState {
    var url: URL?
    var isAutoSavePending: Bool
    var dragPreparationRequestCount: UInt64 = 0

    init(url: URL?, isAutoSavePending: Bool) {
        self.url = url
        self.isAutoSavePending = isAutoSavePending
    }
}

@MainActor
final class QuickAccessWindow: NSPanel {
    private static let cornerRadius: CGFloat = 14
    private static let dismissalEdgeInset: CGFloat = 8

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

    private var autoDismissTimer: Timer?
    private var isAutoDismissSuspended = false
    private var isPointerInside = false
    /// Screen location of the pointer; a test seam for `resumeAutoDismiss`.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    private var alphaValueBeforeDrag: CGFloat?
    private var transitionWindow: QuickAccessTransitionWindow?
    private var isAnimatingEntrance = false
    private var isHiddenForCapture = false
    private var pendingPanelTargetFrame: NSRect?
    private var closeAnimationID = UUID()
    private var isClosing = false
    private var anchoredPosition: QuickAccessPosition
    private let settings: AppSettings
    private let transitionImage: NSImage
    private(set) var targetScreen: NSScreen

    private let preferredFileState: QuickAccessPreferredFileState

    var preferredFileURL: URL? {
        get { preferredFileState.url }
        set { preferredFileState.url = newValue }
    }

    var isAutoSavePending: Bool {
        get { preferredFileState.isAutoSavePending }
        set { preferredFileState.isAutoSavePending = newValue }
    }

    /// Clears the pending auto-save flag after a background auto-save failure
    /// and notifies `QuickAccessView` to start background drag-file preparation
    /// while the card is still open.
    func handleAutoSaveFailure() {
        preferredFileState.isAutoSavePending = false
        guard !isClosing else { return }
        preferredFileState.dragPreparationRequestCount &+= 1
    }

    var canFollowPointer: Bool {
        isVisible && !isClosing && !isAnimatingEntrance && !isHiddenForCapture
            && transitionWindow == nil && alphaValueBeforeDrag == nil && !isAutoDismissSuspended
    }

    /// Exposed so capture exclusion and hiding logic can account for an
    /// in-flight entrance transition window before the main card lands.
    var activeTransitionWindow: NSWindow? {
        transitionWindow
    }

    var isVisibleOrTransitioning: Bool {
        isVisible || (transitionWindow?.isVisible ?? false)
    }

    /// Immediately hide both the panel and any in-flight entrance transition
    /// window before screen sampling so neither can leak into the capture.
    func hideImmediatelyForCapture() {
        isHiddenForCapture = true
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
    func restoreAfterCapture() {
        guard isHiddenForCapture else { return }
        isHiddenForCapture = false
        guard !isClosing else { return }
        animationBehavior = .none
        alphaValue = alphaValueBeforeDrag != nil ? 0 : 1
        orderFrontRegardless()
        if alphaValueBeforeDrag == nil {
            scheduleAutoDismissTimerIfNeeded()
        }
    }

    /// Generate the aspect-fill cropped, Retina-bounded thumbnail used by Quick
    /// Access. Safe to invoke from any background thread.
    nonisolated static func makeThumbnail(
        from image: CGImage,
        displayScale: CGFloat,
        interpolationQuality: CGInterpolationQuality = .high
    ) -> CGImage {
        let clampedScale = max(2, displayScale)
        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        guard imageWidth > 0, imageHeight > 0 else { return image }

        // Match the view's centered aspect-fill crop before downsampling, so
        // panoramic and portrait captures do not get enlarged from a thin strip.
        let cropWidth = min(imageWidth, imageHeight * 268 / 142)
        let cropHeight = min(imageHeight, imageWidth * 142 / 268)
        let cropped = image.cropping(to: CGRect(
            x: (imageWidth - cropWidth) / 2,
            y: (imageHeight - cropHeight) / 2,
            width: cropWidth,
            height: cropHeight
        )) ?? image

        let maxWidth = Int(268 * clampedScale)
        let maxHeight = Int(142 * clampedScale)
        return ImageUtilities.scaled(
            cropped,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            interpolationQuality: interpolationQuality
        ) ?? cropped
    }

    init(
        result: CaptureResult,
        settings: AppSettings,
        screen: NSScreen?,
        shareCoordinator: ShareCoordinator?,
        autoUpload: Bool,
        precomputedThumbnail: CGImage? = nil,
        preferredFileURL: URL? = nil,
        isAutoSavePending: Bool = false,
        dragFileStore: QuickAccessDragFileStore = .shared
    ) {
        self.settings = settings
        self.anchoredPosition = settings.quickAccessPosition
        self.targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first!
        self.preferredFileState = QuickAccessPreferredFileState(
            url: preferredFileURL,
            isAutoSavePending: isAutoSavePending
        )
        // Prefer a background-generated thumbnail so init never blocks the main
        // thread with full-resolution `.high` downsampling. When callers omit a
        // precomputed thumbnail (e.g. direct construction in tests), fall back
        // to lightweight low-interpolation downsampling.
        let displayScale = max(2, targetScreen.backingScaleFactor)
        let thumbnail = precomputedThumbnail ?? Self.makeThumbnail(
            from: result.image,
            displayScale: displayScale,
            interpolationQuality: .low
        )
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
        self.animationBehavior = .none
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
            dragFileStore: dragFileStore,
            preferredFileState: preferredFileState,
            preferredFileURLProvider: { [preferredFileState] in preferredFileState.url },
            isAutoSavePendingProvider: { [preferredFileState] in preferredFileState.isAutoSavePending }
        )

        let hostingView = NSHostingView(rootView: view)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = Self.cornerRadius
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true

        self.contentView = hostingView
        self.contentView?.wantsLayer = true
        self.contentView?.layer?.backgroundColor = NSColor.clear.cgColor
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
        cancelEntranceTransition()
        let finalFrame = frame
        isClosing = false
        isHiddenForCapture = false
        pendingPanelTargetFrame = nil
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
            if !self.isClosing && !self.isHiddenForCapture {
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

    func show() {
        show(from: nil)
    }

    override func close() {
        guard !isClosing else { return }
        isClosing = true
        isHiddenForCapture = false
        pendingPanelTargetFrame = nil
        ignoresMouseEvents = true
        alphaValueBeforeDrag = nil
        let animationID = UUID()
        closeAnimationID = animationID
        stopAutoDismissTimer()

        cancelEntranceTransition()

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
        guard !isClosing else { return }
        isClosing = true
        isHiddenForCapture = false
        pendingPanelTargetFrame = nil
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
        anchoredPosition = settings.quickAccessPosition
        let newFrame = QuickAccessStackGeometry.frame(
            position: anchoredPosition,
            screenFrame: targetScreen.frame,
            visibleFrame: targetScreen.visibleFrame,
            windowSize: frame.size,
            stackIndex: index,
            stackCount: count
        )

        if let activeTransition = transitionWindow {
            setFrame(newFrame, display: false)
            if activeTransition.targetFrame != newFrame {
                if animated {
                    animateEntranceTransition(activeTransition, to: newFrame, duration: 0.25)
                } else {
                    cancelEntranceTransition()
                    if !isHiddenForCapture {
                        animationBehavior = .none
                        alphaValue = 1
                        orderFrontRegardless()
                        scheduleAutoDismissTimerIfNeeded()
                    }
                }
            }
            return
        }

        if isAnimatingEntrance {
            pendingPanelTargetFrame = newFrame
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
        guard !isAutoDismissSuspended, !isClosing, alphaValueBeforeDrag == nil,
              settings.quickAccessAutoClose else { return }

        autoDismissTimer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(settings.quickAccessAutoCloseInterval),
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                // The timer can fire on the same turn as Save As; a close queued
                // before suspendAutoDismiss() must not take the card away.
                guard let self, !self.isClosing, !self.isAutoDismissSuspended,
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
        hasShadow = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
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
