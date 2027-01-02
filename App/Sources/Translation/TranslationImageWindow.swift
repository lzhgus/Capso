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
    private let controls: TranslationImageControls
    private let onClose: () -> Void
    private var monitors: [Any] = []
    private var recovery = ToolbarRecovery()
    private var recoveryTask: Task<Void, Never>?

    init(image: ImageTranslation, result: ImageTranslation.Result, anchor: CGRect, screen: NSScreen,
         controls: TranslationImageControls, onCard: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.controls = controls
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
            }, card: onCard
        ))
        let host = NSHostingView(rootView: TranslationImageView(
            model: image, controls: controls, onMove: { [weak self] in self?.restoreToolbar(hovering: true) }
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
            guard let self else { return false }
            let visible = toolbar.isVisible
            if visible { toolbar.orderOut(nil) }
            scheduleToolbarRecovery()
            return visible
        }
        panel.makeKeyAndOrderFront(nil)
        if mayShowToolbar { restoreToolbar() } else { scheduleToolbarRecovery() }
        installMonitors()
    }

    func close() {
        stopToolbarRecovery()
        controls.showsOriginal = false
        AppDelegate.shared?.ocrCoordinator?.hideTranslationToolbar = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        for window in [toolbar, panel] {
            window.contentView = nil
            window.close()
        }
    }

    func updateLevels() {
        panel.level = controls.pinned ? .statusBar : .floating
        toolbar.level = panel.level + 1
    }

    private var capturing: Bool {
        AppDelegate.shared?.captureCoordinator?.blocksAgentCapture == true
            || AppDelegate.shared?.recordingCoordinator?.blocksAgentCapture == true
    }

    private var mayShowToolbar: Bool {
        TranslationImageControls.mayShowToolbar(
            recording: AppDelegate.shared?.recordingCoordinator?.isRecording == true, capturing: capturing
        )
    }

    // A selection can end before its asynchronous capture has sampled the screen.
    // Wait for uninterrupted idle time, even if another capture hid an already
    // hidden toolbar. Hover shortens the wait but shares the same idle clock.
    private func scheduleToolbarRecovery() {
        recovery.hide(at: .now, idle: mayShowToolbar)
        guard recoveryTask == nil else { return }
        recoveryTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                restoreToolbar()
            }
        }
    }

    private func stopToolbarRecovery() {
        recoveryTask?.cancel()
        recoveryTask = nil
    }

    private func restoreToolbar(hovering: Bool = false) {
        guard panel.isVisible, !toolbar.isVisible else { return }
        if recoveryTask != nil {
            guard recovery.shouldRestore(at: .now, idle: mayShowToolbar, hovering: hovering) else { return }
        } else {
            guard mayShowToolbar else { return }
        }
        stopToolbarRecovery()
        toolbar.orderFrontRegardless()
    }

    struct ToolbarRecovery {
        private var idleSince: ContinuousClock.Instant?

        mutating func hide(at now: ContinuousClock.Instant, idle: Bool) {
            idleSince = idle ? now : nil
        }

        mutating func shouldRestore(at now: ContinuousClock.Instant, idle: Bool, hovering: Bool = false) -> Bool {
            guard idle, let idleSince else {
                hide(at: now, idle: idle)
                return false
            }
            return now - idleSince >= (hovering ? .milliseconds(300) : .seconds(1))
        }
    }

    static func dismissForEscape(controls: TranslationImageControls, close: () -> Void) {
        if controls.detailID != nil {
            controls.dismissDetail()
        } else {
            close()
        }
    }

    static func handlesEscape(keyCode: UInt16, keyWindow: NSWindow?, panel: NSWindow,
                              toolbar: NSWindow, detail: NSWindow?) -> Bool {
        guard keyCode == 53, let keyWindow else { return false }
        return keyWindow === panel || keyWindow === toolbar || keyWindow === detail
    }

    private func installMonitors() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let local = NSEvent.addLocalMonitorForEvents(matching: [clicks, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if Self.handlesEscape(keyCode: event.keyCode, keyWindow: NSApp.keyWindow,
                                      panel: panel, toolbar: toolbar, detail: controls.detailWindow) {
                    if !event.isARepeat {
                        Self.dismissForEscape(controls: controls, close: onClose)
                    }
                    return nil
                }
            } else if let window = event.window, window !== panel, window !== toolbar,
                      window.parent !== panel, window !== controls.detailWindow, window.level < .mainMenu {
                outsideClick()
            }
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.outsideClick()
        }
        monitors = [local, global].compactMap { $0 }
    }

    private func outsideClick() {
        guard !capturing else { return }
        // A menu command may start selection in the same event.
        DispatchQueue.main.async { [weak self] in
            guard let self, panel.isVisible,
                  controls.shouldDismissOnOutsideClick(capturing: capturing) else { return }
            onClose()
        }
    }
}
