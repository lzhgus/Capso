// App/Sources/Capture/PinnedScreenshotChromeWindow.swift
import AppKit

@MainActor
final class PinnedScreenshotChromeWindow: NSPanel {
    let chromeView: PinnedScreenshotChromeView

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(frame: CGRect, activatesApp: Bool = true, initiallyPinned: Bool = true) {
        chromeView = PinnedScreenshotChromeView(frame: NSRect(origin: .zero, size: frame.size))
        chromeView.isPinned = initiallyPinned

        super.init(
            contentRect: frame,
            styleMask: activatesApp ? [.borderless] : [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = initiallyPinned ? .floating : .normal
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces]

        chromeView.autoresizingMask = [.width, .height]
        contentView = chromeView
        chromeView.lockButton.nextKeyView = chromeView.closeButton
        chromeView.closeButton.nextKeyView = chromeView.actionBarHost
        chromeView.actionBarHost.nextKeyView = chromeView.lockButton
    }

    func setPinned(_ pinned: Bool) {
        chromeView.isPinned = pinned
        level = pinned ? .floating : .normal
    }

    func focusControls(backwards: Bool) {
        makeKey()
        chromeView.setKeyboardFocused(true)
        if backwards {
            makeFirstResponder(chromeView.isActionBarVisible ? chromeView.actionBarHost : chromeView.closeButton)
        } else {
            makeFirstResponder(chromeView.lockButton.isHidden ? chromeView.closeButton : chromeView.lockButton)
        }
    }

    override func resignKey() {
        super.resignKey()
        chromeView.setKeyboardFocused(false)
    }

    override func cancelOperation(_ sender: Any?) {
        parent?.cancelOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        if let parent, event.keyCode == 53 || event.modifierFlags.contains(.command) {
            parent.keyDown(with: event)
        } else {
            super.keyDown(with: event)
        }
    }

    func sync(to frame: CGRect, animated: Bool = false) {
        guard frame != self.frame else { return }
        if animated {
            animator().setFrame(frame, display: true)
        } else if frame.size == self.frame.size {
            setFrameOrigin(frame.origin)
        } else {
            setFrame(frame, display: true)
        }
    }
}
