import AppKit
import SwiftUI
import TranslationKit

struct TranslationImageGeometry {
    let image: CGRect
    let toolbar: CGRect

    init(anchor: CGRect, pixels: CGSize, scale: CGFloat, screen: CGRect, visible: CGRect, bar: CGSize) {
        // The selection is in global AppKit points. Only the capture dimensions
        // and the top-left OCR coordinates are pixels.
        var frame = anchor
        let native = CGSize(width: pixels.width / scale, height: pixels.height / scale)
        if abs(native.width - anchor.width) <= 1, abs(native.height - anchor.height) <= 1 {
            frame.size = native
            frame.origin.y = anchor.maxY - native.height
        }
        image = Self.clamp(frame, to: screen)
        let gap: CGFloat = 8
        var y = image.minY - gap - bar.height
        if y < visible.minY {
            y = image.maxY + gap
            if y + bar.height > visible.maxY { y = image.minY + gap }
        }
        toolbar = Self.clamp(CGRect(x: image.midX - bar.width / 2, y: y, width: bar.width, height: bar.height),
                             to: visible)
    }

    private static func clamp(_ frame: CGRect, to bounds: CGRect) -> CGRect {
        let w = min(frame.width, bounds.width), h = min(frame.height, bounds.height)
        return CGRect(x: min(max(frame.minX, bounds.minX), bounds.maxX - w),
                      y: min(max(frame.minY, bounds.minY), bounds.maxY - h), width: w, height: h)
    }

    static func project(_ box: CGRect, from pixels: CGSize, to points: CGSize) -> CGRect {
        box.applying(CGAffineTransform(scaleX: points.width / pixels.width, y: points.height / pixels.height))
    }
}

@MainActor
final class TranslationImageWindow {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private let panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
    private let toolbar = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
    private let controls = TranslationImageControls()
    private let onClose: () -> Void
    private var monitors: [Any] = []

    init(image: ImageTranslation, result: ImageTranslation.Result, anchor: CGRect, screen: NSScreen,
         onCard: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.onClose = onClose
        for window in [panel, toolbar] {
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllSpaces, .transient]
            window.isOpaque = false
            window.backgroundColor = .clear
            window.animationBehavior = .none
        }
        panel.hasShadow = false
        toolbar.hasShadow = true
        toolbar.sharingType = .none
        let bar = NSHostingView(rootView: TranslationImageToolbar(
            controls: controls, copy: { [text = result.text] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }, pinChanged: { [weak self] in self?.updateLevels() }, card: onCard
        ))
        let host = NSHostingView(rootView: TranslationImageView(
            model: image, controls: controls, onMove: { [weak self] in self?.restoreToolbar() }
        ))
        let frames = TranslationImageGeometry(anchor: anchor, pixels: result.layout.bounds.size, scale: image.scale,
                                              screen: screen.frame, visible: screen.visibleFrame, bar: bar.fittingSize)
        host.sizingOptions = []
        bar.sizingOptions = []
        panel.contentView = host
        toolbar.contentView = bar
        panel.setFrame(frames.image, display: false)
        toolbar.setFrame(frames.toolbar, display: false)
        updateLevels()
    }

    func show() {
        AppDelegate.shared?.ocrCoordinator?.hideTranslationToolbar = { [weak self] in
            guard let self, toolbar.isVisible else { return false }
            toolbar.orderOut(nil)
            return true
        }
        panel.makeKeyAndOrderFront(nil)
        restoreToolbar()
        installMonitors()
    }

    func close() {
        AppDelegate.shared?.ocrCoordinator?.hideTranslationToolbar = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        for window in [toolbar, panel] {
            window.contentView = nil
            window.close()
        }
    }

    private func updateLevels() {
        panel.level = controls.pinned ? .statusBar : .floating
        toolbar.level = panel.level + 1
    }

    private var capturing: Bool {
        AppDelegate.shared?.captureCoordinator?.blocksAgentCapture == true
            || AppDelegate.shared?.recordingCoordinator?.blocksAgentCapture == true
    }

    private func restoreToolbar() {
        guard panel.isVisible, !toolbar.isVisible, TranslationImageControls.mayShowToolbar(
            recording: AppDelegate.shared?.recordingCoordinator?.isRecording == true, capturing: capturing
        ) else { return }
        toolbar.orderFrontRegardless()
    }

    private func installMonitors() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let local = NSEvent.addLocalMonitorForEvents(matching: [clicks, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    let forward = capturing
                    escape()
                    return forward ? event : nil
                }
            } else if let window = event.window, window !== panel, window !== toolbar,
                      window.parent !== panel, window.level < .mainMenu, controls.detailID == nil {
                outsideClick()
            }
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.outsideClick()
        }
        monitors = [local, global].compactMap { $0 }
        // A pinned panel can lose key status. Never request input permissions.
        if AXIsProcessTrusted(), let escape = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: {
            [weak self] event in
            if event.keyCode == 53 { self?.escape() }
        }) {
            monitors.append(escape)
        }
    }

    private func escape() {
        if controls.shouldClose(escape: true, outside: false, capturing: capturing) { onClose() }
    }

    private func outsideClick() {
        guard !capturing else { return }
        // A menu command may start selection in the same event.
        DispatchQueue.main.async { [weak self] in
            guard let self, panel.isVisible,
                  controls.shouldClose(escape: false, outside: true, capturing: capturing) else { return }
            onClose()
        }
    }
}
