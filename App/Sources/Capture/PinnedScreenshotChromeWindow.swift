// App/Sources/Capture/PinnedScreenshotChromeWindow.swift
import AppKit

@MainActor
final class PinnedScreenshotChromeWindow: NSPanel {
    let chromeView: PinnedScreenshotChromeView

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(frame: CGRect, activatesApp: Bool = true) {
        chromeView = PinnedScreenshotChromeView(frame: NSRect(origin: .zero, size: frame.size))

        super.init(
            contentRect: frame,
            styleMask: activatesApp ? [.borderless] : [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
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
        chromeView.closeButton.nextKeyView = chromeView.lockButton
    }

    func focusControls(backwards: Bool) {
        makeKey()
        makeFirstResponder(backwards ? chromeView.closeButton : chromeView.lockButton)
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
