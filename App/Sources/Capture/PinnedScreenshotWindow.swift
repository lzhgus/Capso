// App/Sources/Capture/PinnedScreenshotWindow.swift
import AppKit
import CaptureKit

@MainActor
final class PinnedScreenshotWindow: NSPanel, NSMenuDelegate {
    struct InitialLayout: Equatable {
        let frame: CGRect
        let minWidth: CGFloat
        let maxWidth: CGFloat
        let baseDisplayWidth: CGFloat
    }

    static let maxInitialLongSide: CGFloat = 800
    static let defaultMinWidth: CGFloat = 100
    static let maxDisplayWidth: CGFloat = 1400
    static let opacityPresets: [Double] = [1.0, 0.75, 0.5, 0.25]

    let windowID = UUID()
    private let image: CGImage
    private let onCopy: () -> Void
    private let onSave: () -> Void
    private let onAnnotate: ((CGImage, NSScreen?) -> Void)?
    private let onOCR: ((CGImage, NSScreen?) -> Void)?
    private let onTranslate: ((CGImage, NSScreen?) -> Void)?
    let activatesAppWhenShown: Bool
    var onDidClose: (UUID) -> Void
    private var screenshotView: PinnedScreenshotContentView!

    private let minDisplayWidth: CGFloat
    private let maxDisplayWidth: CGFloat
    let baseDisplayWidth: CGFloat
    private var currentScale: CGFloat = 1.0
    private var pendingAnimatedFrame: NSRect?
    private var animationGeneration: UInt64 = 0
    private(set) var userOpacity: CGFloat = 1.0
    private(set) var isPinned: Bool
    var onFrameChanged: ((CGRect) -> Void)?
    var onAnimateFrame: ((CGRect) -> Void)?
    var onScaleChanged: ((Int) -> Void)?
    var onFocusControls: ((_ backwards: Bool) -> Void)?
    var onOpacityChanged: ((CGFloat) -> Void)?
    var onPinToggled: (() -> Void)?
    private var dragStartWindowOrigin: NSPoint?
    private var dragStartMouse: NSPoint?
    private var resizeStartFrame: NSRect?
    private var resizeStartMouse: NSPoint?
    private var isResizing = false
    private weak var pinMenuItem: NSMenuItem?
    private var opacityMenuItems: [NSMenuItem] = []

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static func computeInitialLayout(
        imagePixelSize: CGSize,
        backingScaleFactor: CGFloat,
        anchorRect: CGRect?,
        visibleFrame: CGRect
    ) -> InitialLayout {
        let scaleFactor = max(backingScaleFactor, 1.0)
        let pixelWidth = max(1, imagePixelSize.width)
        let pixelHeight = max(1, imagePixelSize.height)
        let naturalWidth = max(1, pixelWidth / scaleFactor)
        let naturalHeight = max(1, pixelHeight / scaleFactor)
        let aspect = naturalHeight / naturalWidth

        let minWidth = max(1, min(defaultMinWidth, maxDisplayWidth / max(aspect, 1)))
        let maxWidth = max(minWidth, maxDisplayWidth)
        let maxInitialWidth = min(maxWidth, maxInitialLongSide / max(1, aspect))
        let initialWidth = min(max(minWidth, min(naturalWidth, maxInitialWidth)), maxWidth)
        let initialHeight = initialWidth * aspect

        let targetX: CGFloat
        let targetY: CGFloat
        if let anchor = anchorRect {
            targetX = anchor.midX - initialWidth / 2
            targetY = anchor.midY - initialHeight / 2
        } else {
            targetX = visibleFrame.midX - initialWidth / 2
            targetY = visibleFrame.midY - initialHeight / 2
        }

        let x = clampOrigin(
            targetX,
            length: initialWidth,
            lowerBound: visibleFrame.minX,
            upperBound: visibleFrame.maxX
        )
        let y = clampOrigin(
            targetY,
            length: initialHeight,
            lowerBound: visibleFrame.minY,
            upperBound: visibleFrame.maxY
        )

        return InitialLayout(
            frame: CGRect(x: x, y: y, width: initialWidth, height: initialHeight),
            minWidth: minWidth,
            maxWidth: maxWidth,
            baseDisplayWidth: initialWidth
        )
    }

    private static func clampOrigin(
        _ proposed: CGFloat,
        length: CGFloat,
        lowerBound: CGFloat,
        upperBound: CGFloat
    ) -> CGFloat {
        let available = upperBound - lowerBound
        guard length < available else {
            return lowerBound + (available - length) / 2
        }
        return min(max(proposed, lowerBound), upperBound - length)
    }

    private static func targetScreen(for anchorRect: CGRect?, preferredScreen: NSScreen?) -> NSScreen? {
        if let preferredScreen {
            return preferredScreen
        }
        if let anchor = anchorRect {
            if let visibleMatch = NSScreen.screens.first(where: { $0.visibleFrame.intersects(anchor) }) {
                return visibleMatch
            }
            if let frameMatch = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) {
                return frameMatch
            }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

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
        activatesAppWhenShown = activatesApp
        self.onDidClose = onDidClose

        let screen = Self.targetScreen(for: anchorRect, preferredScreen: anchorScreen)
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let backingScale = screen?.backingScaleFactor ?? 1.0
        let layout = Self.computeInitialLayout(
            imagePixelSize: CGSize(width: image.width, height: image.height),
            backingScaleFactor: backingScale,
            anchorRect: anchorRect,
            visibleFrame: visible
        )

        self.minDisplayWidth = layout.minWidth
        self.maxDisplayWidth = layout.maxWidth
        self.baseDisplayWidth = layout.baseDisplayWidth

        super.init(
            contentRect: layout.frame,
            styleMask: activatesApp ? [.borderless] : [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = initiallyPinned ? .floating : .normal
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces]
        contentAspectRatio = NSSize(width: image.width, height: image.height)

        let aspect = CGFloat(max(1, image.height)) / CGFloat(max(1, image.width))
        minSize = NSSize(width: minDisplayWidth, height: minDisplayWidth * aspect)
        maxSize = NSSize(width: maxDisplayWidth, height: maxDisplayWidth * aspect)

        screenshotView = PinnedScreenshotContentView(
            image: image,
            frame: NSRect(origin: .zero, size: layout.frame.size)
        )
        screenshotView.autoresizingMask = [.width, .height]
        contentView = screenshotView
        contentView?.menu = makeContextMenu()
        refreshMenuStates()
    }

    func setPinned(_ pinned: Bool) {
        isPinned = pinned
        level = pinned ? .floating : .normal
        refreshMenuStates()
    }

    func setUserOpacity(_ value: CGFloat) {
        let clamped = min(1.0, max(0.1, value))
        userOpacity = clamped
        alphaValue = clamped
        refreshMenuStates()
        onOpacityChanged?(clamped)
    }

    func show() {
        contentView?.layoutSubtreeIfNeeded()
        displayIfNeeded()
        if activatesAppWhenShown {
            makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            orderFrontRegardless()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 48, flags.isDisjoint(with: [.command, .option, .control]),
           let onFocusControls {
            onFocusControls(event.modifierFlags.contains(.shift))
        } else if event.keyCode == 53 {
            close()
        } else if flags == .command, event.keyCode == 13 {
            close()
        } else if flags == .command, event.charactersIgnoringModifiers == "c" {
            onCopy()
        } else if flags == .command, event.charactersIgnoringModifiers == "s" {
            onSave()
        } else if flags == .command, event.charactersIgnoringModifiers == "p" {
            onPinToggled?()
        } else if flags.contains(.command), event.charactersIgnoringModifiers == "=" || event.charactersIgnoringModifiers == "+" {
            adjustScale(by: 1.1)
        } else if flags.contains(.command), event.charactersIgnoringModifiers == "-" {
            adjustScale(by: 1 / 1.1)
        } else if flags == .command, event.charactersIgnoringModifiers == "0" {
            resetScale()
        } else {
            super.keyDown(with: event)
        }
    }

    override func close() {
        super.close()
        onDidClose(windowID)
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        let pinItem = NSMenuItem(
            title: isPinned ? String(localized: "Unpin") : String(localized: "Pin to Screen"),
            action: #selector(togglePinFromMenu),
            keyEquivalent: "p"
        )
        pinItem.keyEquivalentModifierMask = [.command]
        pinItem.target = self
        menu.addItem(pinItem)
        pinMenuItem = pinItem

        menu.addItem(.separator())

        let copyItem = NSMenuItem(title: String(localized: "Copy"), action: #selector(copyImage), keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = [.command]
        copyItem.target = self
        menu.addItem(copyItem)

        if onAnnotate != nil {
            let annotateItem = NSMenuItem(title: String(localized: "Annotate"), action: #selector(annotateImage), keyEquivalent: "")
            annotateItem.target = self
            menu.addItem(annotateItem)
        }

        if onOCR != nil {
            let extract = NSMenuItem(title: String(localized: "Extract Text"), action: #selector(extractText), keyEquivalent: "")
            extract.target = self
            menu.addItem(extract)
        }

        if onTranslate != nil {
            let translateItem = NSMenuItem(title: String(localized: "Translate"), action: #selector(translateImage), keyEquivalent: "")
            translateItem.target = self
            menu.addItem(translateItem)
        }

        let saveItem = NSMenuItem(title: String(localized: "Save"), action: #selector(saveImage), keyEquivalent: "s")
        saveItem.keyEquivalentModifierMask = [.command]
        saveItem.target = self
        menu.addItem(saveItem)

        menu.addItem(.separator())

        let opacityMenu = NSMenu()
        opacityMenu.delegate = self
        opacityMenuItems = Self.opacityPresets.map { value in
            let title = "\(Int(value * 100))%"
            let item = NSMenuItem(title: title, action: #selector(setOpacity(_:)), keyEquivalent: "")
            item.representedObject = value
            item.target = self
            opacityMenu.addItem(item)
            return item
        }

        let opacityItem = NSMenuItem(title: String(localized: "Opacity"), action: nil, keyEquivalent: "")
        menu.addItem(opacityItem)
        menu.setSubmenu(opacityMenu, for: opacityItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: String(localized: "Close"), action: #selector(closeWindow), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMenuStates()
    }

    private func refreshMenuStates() {
        pinMenuItem?.title = isPinned ? String(localized: "Unpin") : String(localized: "Pin to Screen")
        for item in opacityMenuItems {
            guard let preset = item.representedObject as? Double else { continue }
            item.state = abs(Double(userOpacity) - preset) < 0.01 ? .on : .off
        }
    }

    @objc private func togglePinFromMenu() { onPinToggled?() }
    @objc private func copyImage() { onCopy() }
    @objc private func annotateImage() { onAnnotate?(image, screen) }
    @objc private func extractText() { onOCR?(image, screen) }
    @objc private func translateImage() { onTranslate?(image, screen) }
    @objc private func saveImage() { onSave() }
    @objc private func closeWindow() { close() }

    @objc private func setOpacity(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double else { return }
        setUserOpacity(CGFloat(value))
    }

    func resetScale(animate: Bool = true) {
        guard frame.width > 0 else { return }
        adjustScale(by: baseDisplayWidth / frame.width, animate: animate)
    }

    func adjustScale(by factor: CGFloat, animate: Bool = true) {
        let oldFrame = pendingAnimatedFrame ?? frame
        let newWidth = min(max(minDisplayWidth, oldFrame.width * factor), maxDisplayWidth)
        let aspect = CGFloat(max(1, image.height)) / CGFloat(max(1, image.width))
        let newHeight = newWidth * aspect

        let newOrigin = NSPoint(
            x: oldFrame.midX - newWidth / 2,
            y: oldFrame.midY - newHeight / 2
        )
        let targetFrame = NSRect(origin: newOrigin, size: NSSize(width: newWidth, height: newHeight))

        animationGeneration &+= 1
        let generation = animationGeneration

        if animate {
            pendingAnimatedFrame = targetFrame
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().setFrame(targetFrame, display: true)
                if let onAnimateFrame = self.onAnimateFrame {
                    onAnimateFrame(targetFrame)
                } else {
                    self.onFrameChanged?(targetFrame)
                }
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.animationGeneration == generation else { return }
                    self.pendingAnimatedFrame = nil
                    self.onFrameChanged?(self.frame)
                }
            })
        } else {
            pendingAnimatedFrame = nil
            setFrame(targetFrame, display: true)
            onFrameChanged?(frame)
        }

        currentScale = newWidth / baseDisplayWidth
        onScaleChanged?(Int((currentScale * 100).rounded()))
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase == [] else { return }
        guard let factor = ScrollZoomBehavior.scaleFactor(
            verticalDelta: event.scrollingDeltaY,
            horizontalDelta: event.scrollingDeltaX,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas
        ) else {
            super.scrollWheel(with: event)
            return
        }

        adjustScale(by: factor, animate: false)
    }

    override func mouseDown(with event: NSEvent) {
        pendingAnimatedFrame = nil
        animationGeneration &+= 1
        let localInWindow = event.locationInWindow
        let localInScreenshot = screenshotView.convert(localInWindow, from: nil)

        if screenshotView.isPointInResizeHandle(localInScreenshot) {
            isResizing = true
            resizeStartFrame = frame
            resizeStartMouse = NSEvent.mouseLocation
            return
        }

        dragStartWindowOrigin = frame.origin
        dragStartMouse = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        if isResizing,
           let startFrame = resizeStartFrame,
           let startMouse = resizeStartMouse {
            let currentMouse = NSEvent.mouseLocation
            let dx = currentMouse.x - startMouse.x
            let dy = startMouse.y - currentMouse.y
            let delta = max(dx, dy)

            let aspect = CGFloat(max(1, image.height)) / CGFloat(max(1, image.width))
            let newWidth = min(max(minDisplayWidth, startFrame.width + delta), maxDisplayWidth)
            let newHeight = newWidth * aspect
            let newFrame = NSRect(
                x: startFrame.minX,
                y: startFrame.maxY - newHeight,
                width: newWidth,
                height: newHeight
            )
            setFrame(newFrame, display: true)
            currentScale = newWidth / baseDisplayWidth
            onFrameChanged?(frame)
            onScaleChanged?(Int((currentScale * 100).rounded()))
            return
        }

        if let startOrigin = dragStartWindowOrigin,
           let startMouse = dragStartMouse {
            let currentMouse = NSEvent.mouseLocation
            let dx = currentMouse.x - startMouse.x
            let dy = currentMouse.y - startMouse.y
            setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
            onFrameChanged?(frame)
        }
    }

    override func mouseUp(with event: NSEvent) {
        isResizing = false
        resizeStartFrame = nil
        resizeStartMouse = nil
        dragStartWindowOrigin = nil
        dragStartMouse = nil
        super.mouseUp(with: event)
    }
}
