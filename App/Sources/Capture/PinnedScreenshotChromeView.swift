import AppKit

@MainActor
final class PinnedScreenshotChromeView: NSView {
    let closeButton: NSButton = ChromeButton()
    let lockButton: NSButton = ChromeButton()
    let zoomBadge = NSTextField(labelWithString: "100%")

    override var isFlipped: Bool { true }

    var isLocked = false {
        didSet { updateLockButton() }
    }

    private func updateLockButton() {
        let name = isLocked ? "lock.fill" : "lock.open.fill"
        let action = isLocked ? String(localized: "Unlock") : String(localized: "Lock")
        let state = isLocked ? String(localized: "Locked") : String(localized: "Unlocked")
        lockButton.image = Self.symbol(name)
        lockButton.contentTintColor = isLocked ? .systemBlue : ChromeButton.ink
        lockButton.toolTip = action
        lockButton.setAccessibilityLabel(action)
        lockButton.setAccessibilityValue(state)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        updateLockButton()
        lockButton.frame = NSRect(x: 12, y: 12, width: 32, height: 32)
        addSubview(lockButton)

        closeButton.image = Self.symbol("xmark")
        closeButton.setAccessibilityLabel(String(localized: "Close"))
        closeButton.toolTip = String(localized: "Close")
        closeButton.frame = NSRect(x: frameRect.width - 44, y: 12, width: 32, height: 32)
        closeButton.autoresizingMask = [.minXMargin]
        addSubview(closeButton)

        zoomBadge.alignment = .center
        zoomBadge.font = .systemFont(ofSize: 14, weight: .bold)
        zoomBadge.textColor = .white
        zoomBadge.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        zoomBadge.drawsBackground = true
        zoomBadge.isBordered = false
        zoomBadge.isBezeled = false
        zoomBadge.isEditable = false
        zoomBadge.wantsLayer = true
        zoomBadge.layer?.cornerRadius = 14
        zoomBadge.layer?.masksToBounds = true
        zoomBadge.frame = NSRect(x: frameRect.midX - 34, y: 14, width: 68, height: 28)
        zoomBadge.autoresizingMask = [.minXMargin, .maxXMargin]
        zoomBadge.alphaValue = 0
        addSubview(zoomBadge, positioned: .below, relativeTo: lockButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .semibold))
    }

    func showZoom(_ scalePercent: Int) {
        zoomBadge.stringValue = "\(scalePercent)%"
        zoomBadge.alphaValue = 1

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            zoomBadge.animator().alphaValue = 1
        }

        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideZoomBadge), object: nil)
        perform(#selector(hideZoomBadge), with: nil, afterDelay: 0.9)
    }

    @objc private func hideZoomBadge() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            zoomBadge.animator().alphaValue = 0
        }
    }
}

private final class ChromeButton: NSButton {
    static let ink = NSColor(srgbRed: 54/255, green: 60/255, blue: 68/255, alpha: 1)

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && !isHiddenOrHasHiddenAncestor }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(ovalIn: bounds).fill()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .circular
        isBordered = false
        focusRingType = .exterior
        contentTintColor = Self.ink
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.93).cgColor
        layer?.cornerRadius = 16
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.black.withAlphaComponent(0.14).cgColor
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.93).cgColor
    }
}
