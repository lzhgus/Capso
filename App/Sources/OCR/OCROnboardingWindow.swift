// App/Sources/OCR/OCROnboardingWindow.swift
import AppKit
import SwiftUI

@MainActor
final class OCROnboardingWindow: NSPanel {
    private var onDismissAction: (() -> Void)?

    var onClose: (() -> Void)?

    init(onDismiss: @escaping () -> Void) {
        self.onDismissAction = onDismiss

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        self.title = ""
        self.titlebarAppearsTransparent = true
        self.titleVisibility = .hidden
        self.isMovableByWindowBackground = true
        self.hidesOnDeactivate = false
        self.center()

        let view = OCROnboardingView(onDismiss: { [weak self] in
            self?.onDismissAction?()
        })
        self.contentView = NSHostingView(rootView: view)
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    override func close() {
        onClose?()
        super.close()
    }
}
