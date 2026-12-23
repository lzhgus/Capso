import AppKit
import SwiftUI

@MainActor
final class OCRWindow: NSPanel {
    let session = OCRSession()
    var onClose: (() -> Void)?

    init(image: CGImage, anchorScreen: NSScreen?) {
        let screen = anchorScreen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 900, height: 550)
        let size = NSSize(width: min(900, visible.width), height: min(550, visible.height))
        let frame = NSRect(
            x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
            width: size.width, height: size.height
        )
        let style: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
        super.init(
            contentRect: Self.contentRect(forFrameRect: frame, styleMask: style),
            styleMask: style, backing: .buffered, defer: false
        )

        title = String(localized: "OCR — Text Recognition")
        level = .floating
        minSize = NSSize(width: 600, height: 400)
        isReleasedWhenClosed = false
        isRestorable = false
        hidesOnDeactivate = false
        installContent(NSHostingView(rootView: OCRWindowView(image: image, session: session)))
        setFrame(frame, display: false)
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleShortcut(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if !handleShortcut(event) { super.sendEvent(event) }
    }

    private func handleShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let escape = modifiers.isEmpty && event.keyCode == 53
        let copy = modifiers == .command && (event.keyCode == 36 || event.keyCode == 76)
        guard escape || copy else { return false }
        guard !event.isARepeat else { return true }
        EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
        if escape { close() } else { session.copy() }
        return true
    }

    override func close() {
        onClose?()
        onClose = nil
        super.close()
    }
}
