import AppKit
import CaptureKit
import SharedKit
import SwiftUI

/// Thin window shell hosting `SubtitleCaptureView` for local video subtitle stitching.
/// Live screen subtitle capture uses `SubtitleCaptureController` directly via `LongCaptureOverlay`.
@MainActor
final class SubtitleCaptureWindow: NSObject, NSWindowDelegate {
    let controller: SubtitleCaptureController
    private var panel: NSPanel?
    private var isForceClosing = false

    init(controller: SubtitleCaptureController) {
        self.controller = controller
        super.init()
        controller.onRequestCloseWindow = { [weak self] in
            self?.forceClose()
        }
    }

    convenience init(session: SubtitleSession) {
        self.init(controller: SubtitleCaptureController(session: session))
    }

    func show(on screen: NSScreen) {
        guard controller.player != nil else { return }
        if let panel {
            panel.makeKeyAndOrderFront(nil)
        } else {
            let bounds = screen.visibleFrame
            let size = CGSize(width: min(940, bounds.width - 32), height: min(570, bounds.height - 64))
            let rect = CGRect(
                x: bounds.midX - size.width / 2,
                y: bounds.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
            let panel = NSPanel(
                contentRect: rect,
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            panel.title = String(localized: "Subtitle Capture")
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.identifier = DockPresenceController.windowIdentifier
            panel.delegate = self
            panel.contentMinSize = CGSize(width: 760, height: 440)
            panel.installContent(NSHostingView(rootView: SubtitleCaptureView(controller: controller)))
            self.panel = panel
            panel.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func forceClose() {
        isForceClosing = true
        defer { isForceClosing = false }
        if let panel {
            panel.close()
        } else {
            controller.endSession()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isForceClosing { return true }
        guard controller.activity != .exporting, controller.activity != .choosingFile else { return false }
        if controller.activity == .scanning { controller.stopCapture() }
        guard !controller.session.stack.strips.isEmpty else { return true }
        controller.requestCancel()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
        controller.onRequestCloseWindow = nil
        controller.endSession()
    }
}
