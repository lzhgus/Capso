import AppKit
import CaptureKit
import KeyboardShortcuts
import SharedKit
import SwiftUI

/// Nonactivating panels shared by scrolling and live subtitle captures.
@MainActor
final class LongCaptureOverlay {
    let model: LongCaptureModel
    private var borderWindow: NSPanel?
    private var controlsWindow: NSPanel?
    private var previewWindow: NSPanel?
    private var bandWindow: NSPanel?
    private var selection = CGRect.zero
    private var visibleFrame = CGRect.zero
    private var appendShortcutInstalled = false
    nonisolated(unsafe) private var localKeyMonitor: Any?
    nonisolated(unsafe) private var globalKeyMonitor: Any?
    nonisolated(unsafe) private var keyEventTap: CFMachPort?
    nonisolated(unsafe) private var keyEventTapRunLoopSource: CFRunLoopSource?

    var controlsFrameForTesting: CGRect? { controlsWindow?.frame }
    var borderFrameForTesting: CGRect? { borderWindow?.frame }
    var borderStrokeRectForTesting: CGRect? {
        (borderWindow?.contentView as? LongCaptureBorderView)?.strokeRectForTesting
    }
    var previewFrameForTesting: CGRect? { previewWindow?.isVisible == true ? previewWindow?.frame : nil }
    var bandIsInteractive: Bool { bandWindow?.isVisible == true }

    init(subtitles: SubtitleCaptureWindow? = nil) {
        model = LongCaptureModel(subtitles: subtitles)
    }

    deinit {
        tearDownKeyHandlers()
    }

    func show(selectionRect: CGRect, screen: NSScreen) {
        selection = selectionRect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        visibleFrame = screen.visibleFrame
        model.previewVisible = ScrollCaptureOverlayPlacement.previewFrame(
            selectionRect: selection, visibleFrame: visibleFrame
        ) != nil

        let border = ScrollCaptureGeometry.borderLayout(
            selectionRect: selection, lineWidth: LongCaptureBorderView.strokeLineWidth,
            outerMargin: LongCaptureBorderView.outerMargin
        )
        let outline = makePanel(frame: border.windowFrame, interactive: false, shadow: false)
        outline.contentView = LongCaptureBorderView(frame: CGRect(origin: .zero, size: border.windowFrame.size))
        outline.displayIfNeeded()
        borderWindow = outline

        if let subtitles = model.subtitles {
            @Bindable var session = subtitles.session
            let band = makePanel(frame: selection, interactive: true, shadow: false)
            band.contentView = CaptureHostingView(rootView: SubtitleBandOverlay(band: $session.band))
            bandWindow = band
        }

        let controls = makePanel(frame: .zero, interactive: true)
        let host = CaptureHostingView(rootView: LongCaptureControls(
            model: model, availableWidth: visibleFrame.width - 2 * ScrollCaptureOverlayPlacement.defaultMargin
        ) { [weak self] size in
            self?.positionControls(size)
            self?.updatePreviewPanel()
        })
        host.sizingOptions = [.intrinsicContentSize]
        controls.contentView = host
        controlsWindow = controls
        model.onPresentationChange = { [weak self] in self?.updatePresentation() }
        updatePresentation()
        installKeyHandlers()
    }

    private func makePanel(frame: CGRect, interactive: Bool, shadow: Bool = true) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = shadow
        panel.ignoresMouseEvents = !interactive
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        return panel
    }

    private func updatePresentation() {
        guard let controlsWindow, let host = controlsWindow.contentView else { return }
        updateShortcut()
        guard model.subtitles?.activity != .choosingFile else {
            hidePanels()
            return
        }
        borderWindow?.orderFrontRegardless()
        if model.editingBand {
            bandWindow?.orderFrontRegardless()
        } else {
            // Remove the entire hit surface so clicks, dragging and scrolling reach the player.
            bandWindow?.orderOut(nil)
        }
        host.layoutSubtreeIfNeeded()
        positionControls(host.fittingSize)
        updatePreviewPanel()
        controlsWindow.orderFrontRegardless()
    }

    private func positionControls(_ size: CGSize) {
        guard let controlsWindow, size.width > 0, size.height > 0 else { return }
        let frame = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selection, visibleFrame: visibleFrame,
            controlsSize: CGSize(width: ceil(size.width), height: ceil(size.height)),
            preferTopInside: model.subtitles != nil
        )
        guard controlsWindow.frame != frame else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        controlsWindow.setFrame(frame, display: true)
        controlsWindow.invalidateShadow()
        CATransaction.commit()
    }

    private func updatePreviewPanel() {
        guard model.previewVisible, model.subtitles?.activity != .choosingFile, let controlsWindow,
              let frame = ScrollCaptureOverlayPlacement.previewFrame(
                  selectionRect: selection, visibleFrame: visibleFrame,
                  avoiding: controlsWindow.frame, allowInset: true, minimumHeight: model.subtitles == nil ? 100 : 216
              ) else {
            previewWindow?.orderOut(nil)
            return
        }
        if previewWindow == nil {
            let panel = makePanel(frame: frame, interactive: model.subtitles != nil)
            let host = CaptureHostingView(rootView: LongCapturePreview(model: model))
            host.sizingOptions = []
            panel.contentView = host
            previewWindow = panel
        }
        if previewWindow?.frame != frame { previewWindow?.setFrame(frame, display: true) }
        previewWindow?.orderFrontRegardless()
    }

    private func hidePanels() {
        [borderWindow, controlsWindow, previewWindow, bandWindow].forEach { $0?.orderOut(nil) }
    }

    func close() {
        model.close()
        tearDownKeyHandlers()
        updateShortcut()
        hidePanels()
        borderWindow = nil
        controlsWindow = nil
        previewWindow = nil
        bandWindow = nil
    }

    private func updateShortcut() {
        guard model.subtitles != nil else { return }
        let enable = model.phase == .capturing && model.subtitles?.mode == .manual
            && model.subtitles?.activity != .choosingFile
        guard enable != appendShortcutInstalled else { return }
        appendShortcutInstalled = enable
        if enable {
            KeyboardShortcuts.onKeyDown(for: .appendSubtitle) { [weak model] in
                guard let model, model.canUseAppendShortcut else { return }
                model.subtitles?.capture()
            }
        } else {
            KeyboardShortcuts.removeHandler(for: .appendSubtitle)
        }
    }

    nonisolated private func tearDownKeyHandlers() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let source = keyEventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            keyEventTapRunLoopSource = nil
        }
        if let tap = keyEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            keyEventTap = nil
        }
    }

    private func installKeyHandlers() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  self.handlesKey(event.keyCode) else { return event }
            if !event.isARepeat { self.pressKey(event.keyCode) }
            return nil
        }
        // If a swallowing tap is unavailable, Escape can still dismiss a capture in another app.
        guard !installKeyEventTap() else { return }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, !event.isARepeat,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return }
            Task { @MainActor in self?.pressKey(53) }
        }
    }

    func handlesKey(_ code: UInt16) -> Bool {
        guard model.phase != .closed, RunLoop.current.currentMode != .eventTracking,
              !SavePanelPresentation.isPresenting, NSApp.modalWindow == nil,
              model.subtitles?.activity != .exporting else { return false }
        if code == 53 { return true }
        guard code == 36 || code == 76 else { return false }
        return model.phase == .ready || model.editingBand || model.phase == .confirmingDiscard
    }

    func pressKey(_ code: UInt16) {
        guard handlesKey(code) else { return }
        if code == 53 || model.phase == .confirmingDiscard {
            model.cancel()
        } else if model.phase == .ready {
            model.start()
        } else {
            model.applyBand()
        }
    }

    private func installKeyEventTap() -> Bool {
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
                guard type == .keyDown, code == 53 || code == 36 || code == 76, let refcon,
                      event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
                else { return Unmanaged.passUnretained(event) }
                // The source runs only on the main loop. Check the live phase before swallowing Return.
                let overlay = Unmanaged<LongCaptureOverlay>.fromOpaque(refcon).takeUnretainedValue()
                let handled = MainActor.assumeIsolated { overlay.handlesKey(code) }
                guard handled else { return Unmanaged.passUnretained(event) }
                if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    Task { @MainActor [weak overlay] in overlay?.pressKey(code) }
                }
                return nil
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        keyEventTap = tap
        keyEventTapRunLoopSource = source
        return true
    }
}

private final class CaptureHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Border View

final class LongCaptureBorderView: NSView {
    static let strokeLineWidth: CGFloat = 2.5
    static let outerMargin: CGFloat = 0.5

    private let borderLayer = CAShapeLayer()
    private(set) var strokeRectForTesting: CGRect = .zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.systemBlue.withAlphaComponent(0.8).cgColor
        borderLayer.lineWidth = Self.strokeLineWidth
        borderLayer.lineDashPattern = [6, 4]
        layer?.addSublayer(borderLayer)

        updateBorderPath()

        let dashAnimation = CABasicAnimation(keyPath: "lineDashPhase")
        dashAnimation.fromValue = 0
        dashAnimation.toValue = -10
        dashAnimation.duration = 0.75
        dashAnimation.repeatCount = .infinity
        dashAnimation.isRemovedOnCompletion = false
        borderLayer.add(dashAnimation, forKey: "marchingAnts")
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateBorderPath()
    }

    private func updateBorderPath() {
        let strokeRect = ScrollCaptureGeometry.borderStrokeRect(
            in: bounds,
            lineWidth: Self.strokeLineWidth,
            outerMargin: Self.outerMargin
        )
        strokeRectForTesting = strokeRect
        borderLayer.frame = bounds
        borderLayer.path = CGPath(rect: strokeRect, transform: nil)
    }
}
