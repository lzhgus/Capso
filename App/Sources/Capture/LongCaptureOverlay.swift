import AppKit
import CaptureKit
import KeyboardShortcuts
import SharedKit
import SwiftUI

/// Nonactivating panels shared by scrolling and live subtitle captures inside
/// the unified screenshot stage. Uses `StageSelectionFrameWindow` so users can
/// resize/move the selection during `.ready` staging and transition in place to
/// passive marching ants during `.capturing` without destroying windows.
@MainActor
final class LongCaptureOverlay {
    let model: LongCaptureModel
    private var stageFrameWindow: StageSelectionFrameWindow?
    private var controlsWindow: NSPanel?
    private var previewWindow: NSPanel?
    private var bandWindow: NSPanel?
    private var hostScreen: NSScreen?
    private var selection = CGRect.zero
    private var visibleFrame = CGRect.zero
    private let appendShortcutEvents: () -> AsyncStream<KeyboardShortcuts.EventType>
    private(set) var appendShortcutTask: Task<Void, Never>?
    private var consumedKeys = Set<UInt16>()
    var enableKeyTap: (CFMachPort?) -> Bool = { tap in
        guard let tap else { return false }
        CGEvent.tapEnable(tap: tap, enable: true)
        return CGEvent.tapIsEnabled(tap: tap)
    }
    nonisolated(unsafe) private var localKeyMonitor: Any?
    nonisolated(unsafe) private var globalKeyMonitor: Any?
    nonisolated(unsafe) private var keyEventTap: CFMachPort?
    nonisolated(unsafe) private var keyEventTapRunLoopSource: CFRunLoopSource?

    var controlsFrameForTesting: CGRect? { controlsWindow?.frame }
    var borderFrameForTesting: CGRect? { stageFrameWindow?.frame }
    var borderStrokeRectForTesting: CGRect? { stageFrameWindow?.strokeRectForTesting }
    var previewFrameForTesting: CGRect? { previewWindow?.isVisible == true ? previewWindow?.frame : nil }
    var panelLevelsForTesting: (band: Int, controls: Int, preview: Int)? {
        guard let bandWindow, let controlsWindow, let previewWindow else { return nil }
        return (bandWindow.level.rawValue, controlsWindow.level.rawValue, previewWindow.level.rawValue)
    }
    var globalEscapeMonitorForTesting: AnyObject? { globalKeyMonitor as AnyObject? }
    var bandIsInteractive: Bool { bandWindow?.isVisible == true }
    var isSelectionInteractiveForTesting: Bool {
        if case .liveInteractive = stageFrameWindow?.presentation { return true }
        return false
    }
    var screenLocalSelectionRect: CGRect {
        guard let hostScreen else { return selection }
        return selection.offsetBy(dx: -hostScreen.frame.minX, dy: -hostScreen.frame.minY)
    }
    var panelSharingTypesForTesting: [NSWindow.SharingType] {
        [stageFrameWindow, controlsWindow, previewWindow, bandWindow]
            .compactMap { $0?.sharingType }
    }

    private let transitionFromMode: CaptureStageMode?
    private static var isRunningUnderTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    init(
        subtitles: SubtitleCaptureController? = nil,
        transitionFromMode: CaptureStageMode? = nil,
        appendShortcutEvents: @escaping () -> AsyncStream<KeyboardShortcuts.EventType> = {
            KeyboardShortcuts.events(for: .appendSubtitle)
        }
    ) {
        model = LongCaptureModel(subtitles: subtitles)
        self.transitionFromMode = transitionFromMode
        self.appendShortcutEvents = appendShortcutEvents
    }

    deinit {
        appendShortcutTask?.cancel()
        tearDownKeyHandlers()
    }

    func show(selectionRect: CGRect, screen: NSScreen) {
        guard controlsWindow == nil, model.phase != .closed else { return }
        hostScreen = screen
        selection = selectionRect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        visibleFrame = screen.visibleFrame
        model.previewVisible = ScrollCaptureOverlayPlacement.previewFrame(
            selectionRect: selection, visibleFrame: visibleFrame
        ) != nil

        let isSubtitles = model.subtitles != nil
        let frameWindow = StageSelectionFrameWindow(
            screen: screen,
            dragBounds: isSubtitles ? screen.frame : screen.visibleFrame,
            inwardHitSlop: isSubtitles ? 0 : SelectionBorderGeometry.rimHitSlop,
            level: OverlayWindowLevel.stageFrame
        )
        frameWindow.onSelectionRectChanged = { [weak self] updatedGlobalRect in
            self?.handleInteractiveSelectionChange(updatedGlobalRect, isFinal: false)
        }
        frameWindow.onSelectionRectChangeEnded = { [weak self] finalGlobalRect in
            self?.handleInteractiveSelectionChange(finalGlobalRect, isFinal: true)
        }
        stageFrameWindow = frameWindow

        if let subtitles = model.subtitles {
            @Bindable var session = subtitles.session
            let band = makePanel(
                frame: selection,
                level: OverlayWindowLevel.stageCanvas,
                interactive: true,
                shadow: false
            )
            let bandHost = CaptureHostingView(rootView: SubtitleBandOverlay(band: $session.band, showsDragHint: true))
            band.installContent(bandHost)
            bandWindow = band
        }

        let controls = makePanel(
            frame: .zero,
            level: OverlayWindowLevel.stageControls,
            interactive: true
        )
        let host = CaptureHostingView(rootView: LongCaptureControls(
            model: model,
            availableWidth: visibleFrame.width - 2 * ScrollCaptureOverlayPlacement.unifiedDockMargin,
            transitionFromMode: transitionFromMode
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

    /// Programmatically updates the selection rect in tests.
    func applySelectionRectForTesting(_ screenLocalRect: CGRect, isFinal: Bool = true) {
        guard let hostScreen, model.canResizeSelection else { return }
        let globalRect = screenLocalRect.offsetBy(dx: hostScreen.frame.minX, dy: hostScreen.frame.minY)
        handleInteractiveSelectionChange(globalRect, isFinal: isFinal)
    }

    private func handleInteractiveSelectionChange(_ updatedGlobalRect: CGRect, isFinal: Bool) {
        guard model.canResizeSelection, hostScreen != nil else { return }
        selection = updatedGlobalRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stageFrameWindow?.updateSelectionRect(selection)
        if let bandWindow, bandWindow.frame != selection {
            bandWindow.setFrame(selection, display: true)
        }
        if let host = controlsWindow?.contentView {
            host.layoutSubtreeIfNeeded()
            positionControls(host.fittingSize)
        }
        updatePreviewPanel()
        CATransaction.commit()
        model.onSelectionChanged?(screenLocalSelectionRect, isFinal)
    }

    private func makePanel(
        frame: CGRect,
        level: NSWindow.Level,
        interactive: Bool,
        shadow: Bool = true
    ) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.level = level
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = shadow
        panel.ignoresMouseEvents = !interactive
        panel.sharingType = .none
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
        if model.canResizeSelection {
            let bounds = model.subtitles != nil ? (hostScreen?.frame ?? visibleFrame) : visibleFrame
            stageFrameWindow?.apply(.liveInteractive(selectionRect: selection), dragBounds: bounds)
        } else {
            stageFrameWindow?.apply(.marchingAntsPassive(selectionRect: selection))
        }
        if model.editingBand {
            if let bandWindow, bandWindow.frame != selection {
                bandWindow.setFrame(selection, display: false)
            }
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
            preferTopInside: model.subtitles != nil,
            margin: ScrollCaptureOverlayPlacement.unifiedDockMargin,
            horizontalAlignment: .leading
        )
        guard controlsWindow.frame != frame else { return }
        let isPureRightEdgeMorph = controlsWindow.isVisible
            && stageFrameWindow?.isDragging != true
            && !Self.isRunningUnderTests
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && abs(controlsWindow.frame.minX - frame.minX) < 0.5
            && abs(controlsWindow.frame.maxY - frame.maxY) < 0.5
            && abs(controlsWindow.frame.height - frame.height) < 0.5

        if isPureRightEdgeMorph {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.24
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                controlsWindow.animator().setFrame(frame, display: true)
            } completionHandler: { [weak controlsWindow] in
                Task { @MainActor in
                    controlsWindow?.invalidateShadow()
                }
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            controlsWindow.setFrame(frame, display: true)
            controlsWindow.invalidateShadow()
            CATransaction.commit()
        }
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
            let panel = makePanel(frame: frame, level: controlsWindow.level, interactive: true)
            let host = CaptureHostingView(rootView: LongCapturePreview(model: model))
            panel.installContent(host)
            previewWindow = panel
        }
        if previewWindow?.frame != frame { previewWindow?.setFrame(frame, display: true) }
        previewWindow?.orderFrontRegardless()
    }

    private func hidePanels() {
        stageFrameWindow?.apply(.hidden)
        [controlsWindow, previewWindow, bandWindow].forEach { $0?.orderOut(nil) }
    }

    func close() {
        model.close()
        consumedKeys.removeAll()
        tearDownKeyHandlers()
        updateShortcut()
        hidePanels()
        stageFrameWindow?.close()
        stageFrameWindow = nil
        controlsWindow = nil
        previewWindow = nil
        bandWindow = nil
        hostScreen = nil
    }

    private func updateShortcut() {
        guard model.phase == .capturing, model.subtitles?.mode == .manual,
              model.subtitles?.activity != .choosingFile else {
            appendShortcutTask?.cancel()
            appendShortcutTask = nil
            return
        }
        guard appendShortcutTask == nil else { return }
        let events = appendShortcutEvents()
        appendShortcutTask = Task { @MainActor [weak model] in
            for await event in events {
                guard !Task.isCancelled, let model else { return }
                if event == .keyDown, model.canUseAppendShortcut { model.captureSubtitle() }
            }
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
            CFMachPortInvalidate(tap)
            keyEventTap = nil
        }
    }

    private func installKeyHandlers() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalKeyEvent(event)
        }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let overlay = Unmanaged<LongCaptureOverlay>.fromOpaque(refcon).takeUnretainedValue()
                // The tap source is installed only on the main run loop.
                let consumed = MainActor.assumeIsolated { overlay.handleKeyTapEvent(type, event: event) }
                return consumed ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) {
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            keyEventTap = tap
            keyEventTapRunLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        enableTapOrMonitorEscape()
    }

    private func enableTapOrMonitorEscape() {
        guard model.phase != .closed else { return }
        if enableKeyTap(keyEventTap) {
            if let globalKeyMonitor {
                NSEvent.removeMonitor(globalKeyMonitor)
                self.globalKeyMonitor = nil
            }
            return
        }
        guard globalKeyMonitor == nil else { return }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleGlobalKeyEvent(event)
        }
    }

    func handleGlobalKeyEvent(_ event: NSEvent) {
        guard globalKeyMonitor != nil, event.keyCode == 53, !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              handlesKey(53) else { return }
        Task { @MainActor [weak self] in self?.pressKey(53) }
    }

    func handleLocalKeyEvent(_ event: NSEvent) -> NSEvent? {
        let down = event.type == .keyDown
        let consumed = consumeKey(
            event.keyCode, down: down, isRepeat: down && event.isARepeat,
            modified: !event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        )
        return consumed ? nil : event
    }

    func handleKeyTapEvent(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            enableTapOrMonitorEscape()
            return false
        }
        guard type == .keyDown || type == .keyUp else { return false }
        return consumeKey(
            UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
            down: type == .keyDown, isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            modified: !event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
        )
    }

    private func consumeKey(_ code: UInt16, down: Bool, isRepeat: Bool, modified: Bool) -> Bool {
        guard code == 53 || code == 36 || code == 76 else { return false }
        // Starting capture changes which keys we handle before the physical press ends.
        if !down { return consumedKeys.remove(code) != nil }
        if isRepeat { return consumedKeys.contains(code) }
        consumedKeys.remove(code) // A fresh press also recovers from a missed keyUp.
        guard !modified, handlesKey(code) else { return false }
        consumedKeys.insert(code)
        Task { @MainActor [weak self] in self?.pressKey(code) }
        return true
    }

    func handlesKey(_ code: UInt16) -> Bool {
        guard model.phase != .closed, RunLoop.current.currentMode != .eventTracking,
              !SavePanelPresentation.isPresenting, NSApp.modalWindow == nil,
              model.subtitles?.activity != .exporting else { return false }
        if code == 53 { return true }
        guard code == 36 || code == 76, !model.isBusy, stageFrameWindow?.isDragging != true else { return false }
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
}

private final class CaptureHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
