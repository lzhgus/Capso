// App/Sources/Capture/PinnedScreenshotController.swift
import AppKit
import CaptureKit

@MainActor
final class PinnedScreenshotController {
    private static let lockedMaxOpacity: CGFloat = 0.72
    private static let lockedHoverOpacity: CGFloat = 0.08

    let id = UUID()
    private let image: CGImage
    private let onCopy: () -> Void
    private let onSave: () -> Void
    private let onAnnotate: ((CGImage, NSScreen?) -> Void)?
    private let onOCR: ((CGImage, NSScreen?) -> Void)?
    private let onTranslate: ((CGImage, NSScreen?) -> Void)?
    var onDidClose: (UUID) -> Void
    var onPinChanged: ((Bool) -> Void)?
    private let activatesApp: Bool

    private let contentWindow: PinnedScreenshotWindow
    private let chromeWindow: PinnedScreenshotChromeWindow

    private(set) var isPinned: Bool
    private var isLocked = false
    private var hoverTimer: Timer?
    private var lastFadeTarget: CGFloat?
    private var isClosing = false

    init(
        image: CGImage,
        anchorRect: CGRect?,
        anchorScreen: NSScreen? = nil,
        initiallyPinned: Bool = true,
        activatesApp: Bool = true,
        onCopy: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onAnnotate: ((CGImage, NSScreen?) -> Void)? = nil,
        onOCR: ((CGImage, NSScreen?) -> Void)? = nil,
        onTranslate: ((CGImage, NSScreen?) -> Void)? = nil,
        onDidClose: @escaping (UUID) -> Void
    ) {
        self.image = image
        self.isPinned = initiallyPinned
        self.onCopy = onCopy
        self.onSave = onSave
        self.onAnnotate = onAnnotate
        self.onOCR = onOCR
        self.onTranslate = onTranslate
        self.onDidClose = onDidClose
        self.activatesApp = activatesApp

        contentWindow = PinnedScreenshotWindow(
            image: image,
            anchorRect: anchorRect,
            anchorScreen: anchorScreen,
            initiallyPinned: initiallyPinned,
            activatesApp: activatesApp,
            onCopy: onCopy,
            onSave: onSave,
            onAnnotate: onAnnotate,
            onOCR: onOCR,
            onTranslate: onTranslate,
            onDidClose: { _ in }
        )
        chromeWindow = PinnedScreenshotChromeWindow(
            frame: contentWindow.frame,
            activatesApp: activatesApp,
            initiallyPinned: initiallyPinned
        )

        contentWindow.onDidClose = { [weak self] _ in
            self?.closeAll(fromContentWindow: true)
        }

        contentWindow.onFrameChanged = { [weak self] frame in
            self?.chromeWindow.sync(to: frame)
        }
        contentWindow.onAnimateFrame = { [weak self] frame in
            self?.chromeWindow.sync(to: frame, animated: true)
        }
        contentWindow.onScaleChanged = { [weak self] percent in
            self?.chromeWindow.chromeView.showZoom(percent)
        }
        contentWindow.onFocusControls = { [weak self] backwards in
            self?.chromeWindow.focusControls(backwards: backwards)
        }
        contentWindow.onPinToggled = { [weak self] in
            self?.togglePin()
        }
        contentWindow.onOpacityChanged = { [weak self] _ in
            self?.applyEffectiveOpacity(animated: false)
        }

        chromeWindow.chromeView.closeButton.target = self
        chromeWindow.chromeView.closeButton.action = #selector(closeOverlay)
        chromeWindow.chromeView.lockButton.target = self
        chromeWindow.chromeView.lockButton.action = #selector(toggleLock)

        chromeWindow.chromeView.configureActions(
            onPinToggle: { [weak self] in self?.togglePin() },
            onCopy: { [weak self] in self?.onCopy() },
            onSave: { [weak self] in self?.onSave() },
            onAnnotate: onAnnotate.map { handler in
                { [weak self] in
                    guard let self else { return }
                    handler(self.image, self.contentWindow.screen)
                }
            },
            onOCR: onOCR.map { handler in
                { [weak self] in
                    guard let self else { return }
                    handler(self.image, self.contentWindow.screen)
                }
            },
            onTranslate: onTranslate.map { handler in
                { [weak self] in
                    guard let self else { return }
                    handler(self.image, self.contentWindow.screen)
                }
            }
        )
    }

    func show() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chromeWindow.sync(to: contentWindow.frame)
        chromeWindow.contentView?.layoutSubtreeIfNeeded()
        chromeWindow.displayIfNeeded()
        contentWindow.show()
        contentWindow.addChildWindow(chromeWindow, ordered: .above)
        if activatesApp {
            chromeWindow.orderFront(nil)
        } else {
            chromeWindow.orderFrontRegardless()
        }
        CATransaction.commit()
        reconcileHoverTimer()
    }

    func close() {
        closeAll()
    }

    func togglePin() {
        setPinned(!isPinned)
    }

    func setPinned(_ pinned: Bool) {
        guard isPinned != pinned else { return }
        if !pinned && isLocked {
            setLocked(false)
        }
        isPinned = pinned
        contentWindow.setPinned(pinned)
        chromeWindow.setPinned(pinned)
        onPinChanged?(pinned)
    }

    var isHidden: Bool { !contentWindow.isVisible }

    /// Exposed for unit tests to verify hover-timer lifecycle without polling internals.
    internal var isHoverTimerActiveForTesting: Bool {
        hoverTimer?.isValid == true
    }

    internal var contentWindowForTesting: PinnedScreenshotWindow {
        contentWindow
    }

    internal var chromeWindowForTesting: PinnedScreenshotChromeWindow {
        chromeWindow
    }

    /// Hides or shows the pin and its controls without closing it.
    func setHidden(_ hidden: Bool) {
        if hidden {
            contentWindow.orderOut(nil)
            reconcileHoverTimer()
        } else {
            contentWindow.orderFrontRegardless()
            chromeWindow.orderFrontRegardless()
            reconcileHoverTimer()
            if isLocked && !isClosing {
                lastFadeTarget = nil
                fadeWhileHovered(animated: false)
            }
        }
    }

    @objc private func closeOverlay() {
        closeAll()
    }

    private func closeAll(fromContentWindow: Bool = false) {
        guard !isClosing else { return }
        isClosing = true

        reconcileHoverTimer()
        contentWindow.removeChildWindow(chromeWindow)
        chromeWindow.close()

        if !fromContentWindow {
            contentWindow.close()
        }

        onDidClose(id)
    }

    @objc private func toggleLock() {
        setLocked(!isLocked)
    }

    private func setLocked(_ locked: Bool) {
        guard isLocked != locked else { return }
        isLocked = locked
        chromeWindow.chromeView.isLocked = isLocked
        contentWindow.ignoresMouseEvents = isLocked
        contentWindow.contentView.map { ($0 as? PinnedScreenshotContentView)?.isResizable = !isLocked }

        applyEffectiveOpacity(animated: false)
        reconcileHoverTimer()
    }

    private var lockedRestingOpacity: CGFloat {
        min(contentWindow.userOpacity, Self.lockedMaxOpacity)
    }

    private var lockedHoveredOpacity: CGFloat {
        min(contentWindow.userOpacity, Self.lockedHoverOpacity)
    }

    private func applyEffectiveOpacity(animated: Bool) {
        if isLocked {
            let target = contentWindow.frame.contains(NSEvent.mouseLocation)
                ? lockedHoveredOpacity
                : lockedRestingOpacity
            lastFadeTarget = target
            if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.15
                    contentWindow.animator().alphaValue = target
                }
            } else {
                contentWindow.alphaValue = target
            }
        } else {
            lastFadeTarget = nil
            contentWindow.alphaValue = contentWindow.userOpacity
        }
    }

    private func reconcileHoverTimer() {
        let shouldRun = isLocked && !isHidden && !isClosing
        guard shouldRun else {
            hoverTimer?.invalidate()
            hoverTimer = nil
            return
        }
        guard hoverTimer == nil else { return }

        // A locked pin lets clicks through, so it gets no hover events; poll the pointer instead.
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            let isAlive = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                self.fadeWhileHovered()
                return true
            }
            if !isAlive {
                timer.invalidate()
            }
        }
        timer.tolerance = 0.05
        hoverTimer = timer
    }

    /// A locked pin fades almost away while the pointer is over it, to show what's underneath.
    private func fadeWhileHovered(animated: Bool = true) {
        guard isLocked, !isHidden, !isClosing else {
            reconcileHoverTimer()
            return
        }
        let target = contentWindow.frame.contains(NSEvent.mouseLocation)
            ? lockedHoveredOpacity
            : lockedRestingOpacity
        guard lastFadeTarget != target else { return }
        lastFadeTarget = target
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                contentWindow.animator().alphaValue = target
            }
        } else {
            contentWindow.alphaValue = target
        }
    }
}
