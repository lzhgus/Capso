// App/Sources/Capture/CaptureOverlayWindow.swift
import AppKit
import CaptureKit
import SharedKit

enum CaptureOverlayShortcutAction: Equatable {
    case selectArea
    case selectWindow
    case selectFullScreen
    case reuseLastArea

    init?(keyCode: UInt16) {
        switch keyCode {
        case 0: self = .selectArea
        case 13: self = .selectWindow
        case 3: self = .selectFullScreen
        case 15: self = .reuseLastArea
        default: return nil
        }
    }

    init?(event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !event.isARepeat,
              modifiers.intersection([.command, .option, .control]).isEmpty else {
            return nil
        }
        self.init(keyCode: event.keyCode)
    }
}

@MainActor
final class CaptureOverlayWindow: NSPanel {
    var onAreaSelected: ((CGRect, NSScreen) -> Void)?
    var onWindowSelected: ((CGWindowID) -> Void)?
    var onWindowsSelected: (([CGWindowID]) -> Void)?
    var onCancelled: (() -> Void)?
    var onSpaceToggle: (() -> Void)?
    var onShortcutAction: ((CaptureOverlayShortcutAction) -> Void)?
    var onColorPicked: ((String, NSColor) -> Void)?

    private let settings: AppSettings
    private let handlesGlobalKeyEvents: Bool
    private let allowsMultiWindowSelection: Bool
    private var overlayView: CaptureOverlayView!
    private var globalEscMonitor: Any?
    private var globalFlagsMonitor: Any?
    private var localEscMonitor: Any?
    private var localFlagsMonitor: Any?

    init(
        screen: NSScreen,
        settings: AppSettings,
        handlesGlobalKeyEvents: Bool,
        dimAreaSelection: Bool = true,
        presetsDisabled: Bool = false,
        allowsMultiWindowSelection: Bool = true
    ) {
        self.settings = settings
        self.handlesGlobalKeyEvents = handlesGlobalKeyEvents
        self.allowsMultiWindowSelection = allowsMultiWindowSelection
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .screenSaver
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.isMovable = false
        self.acceptsMouseMovedEvents = true
        self.hidesOnDeactivate = false

        // Prevent this window from causing app activation changes
        let preventsActivationSel = NSSelectorFromString("_setPreventsActivation:")
        if responds(to: preventsActivationSel) {
            perform(preventsActivationSel, with: NSNumber(value: true))
        }

        overlayView = CaptureOverlayView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            settings: settings,
            safeAreaTopInset: screen.safeAreaInsets.top,
            presetsDisabled: presetsDisabled,
            allowsMultiWindowSelection: allowsMultiWindowSelection
        )
        overlayView.dimAreaSelection = dimAreaSelection
        overlayView.onSelectionComplete = { [weak self] rect in
            guard let self, let screen = self.screen else { return }
            self.onAreaSelected?(rect, screen)
        }
        overlayView.onWindowSelected = { [weak self] windowID in
            self?.onWindowSelected?(windowID)
        }
        overlayView.onWindowsSelected = { [weak self] windowIDs in
            self?.onWindowsSelected?(windowIDs)
        }
        overlayView.onCancel = { [weak self] in
            // Escape can also reach the view directly when the local
            // monitor leaves the event alone.
            EscapeKeyPressSwallower.shared.swallowRemainder(of: NSApp.currentEvent)
            self?.onCancelled?()
        }
        overlayView.onSpaceToggle = { [weak self] in
            self?.onSpaceToggle?()
        }
        overlayView.onColorPicked = { [weak self] value, color in
            self?.onColorPicked?(value, color)
        }

        self.contentView = overlayView
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func activate(mode: CaptureOverlayMode = .area) {
        AppDelegate.shared?.ocrCoordinator?.dismissCaptureToast()
        overlayView.setMode(mode)
        overlayView.resetSelection()

        // Show the window. Non-activating panel won't activate our app.
        orderFrontRegardless()

        // Make this window key so it receives keyboard events (ESC).
        // On a .nonactivatingPanel, makeKey() does NOT activate the app.
        makeKey()
        makeFirstResponder(overlayView)

        // Prime the reticle/cursor only after the window is visible and key.
        // Doing this earlier can leave the first frame using a stale or zero
        // cursor position until the user moves the mouse.
        overlayView.prepareForPresentation()

        // Also install global ESC monitor as fallback
        // (in case the window doesn't receive key events)
        installKeyMonitor()
    }

    var selectionMode: CaptureOverlayMode { overlayView.mode }
    var isDraggingSelection: Bool { overlayView.isDragging }

    func switchSelectionMode(to mode: CaptureOverlayMode) {
        overlayView.resetSelection()
        overlayView.setMode(mode)
        overlayView.prepareForPresentation()
    }

    func setFrozenBackground(_ image: CGImage) {
        overlayView.frozenBackground = image
        overlayView.needsDisplay = true
    }

    /// Feed the area overlay the windows it can hover and click to snap to.
    /// Populated asynchronously after the overlay is on screen.
    func setWindowSnapCandidates(_ windows: [WindowInfo]) {
        overlayView.setWindowSnapCandidates(windows)
    }

    func setPointerOverPanel(_ isOver: Bool) {
        overlayView.setPointerOverPanel(isOver)
    }

    func deactivate() {
        overlayView.restoreCursorIfNeeded()
        removeKeyMonitor()
        // The default fade-out would leave the overlay's edges in the capture that follows.
        animationBehavior = .none
        orderOut(nil)
    }

    private func installKeyMonitor() {
        // A single display overlay owns the global monitor so app-wide events
        // are handled once, including when another app is frontmost and no
        // capture overlay is key.
        if handlesGlobalKeyEvents {
            globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                DispatchQueue.main.async {
                    self?.handleGlobalKeyEvent(event)
                }
            }
            if allowsMultiWindowSelection {
                globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                    DispatchQueue.main.async {
                        self?.handleGlobalFlagsChanged(event)
                    }
                }
            }
        }
        // Local monitor: catches ESC/Space when our window is key.
        localEscMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp],
            handler: makeLocalKeyMonitorHandler()
        )
        // Ensure Shift-driven behavior still runs when the view is not first
        // responder (e.g. after clicking across screens): multi-window
        // confirmation on release, and the live 1:1 square lock during a drag.
        // Installed for every overlay since the square lock is not gated on
        // multi-window selection. Double delivery (view + monitor) is a no-op.
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.overlayView.handleFlagsChanged(event)
            return event
        }
    }

    func handleGlobalFlagsChanged(_ event: NSEvent) {
        let isShiftKey = event.keyCode == 56 || event.keyCode == 60
        guard handlesGlobalKeyEvents,
              allowsMultiWindowSelection,
              isShiftKey,
              !event.modifierFlags.contains(.shift) else { return }
        overlayView.handleFlagsChanged(event, allowsNonKeyConfirmation: true)
    }

    func handleGlobalKeyEvent(_ event: NSEvent) {
        guard handlesGlobalKeyEvents else { return }
        switch event.keyCode {
        case 53:
            if overlayView.handleEscapeKey() { return }
            onCancelled?()
        case 49:
            if !event.isARepeat { overlayView.requestSpaceToggle() }
        default:
            if let action = CaptureOverlayShortcutAction(event: event) {
                onShortcutAction?(action)
            }
        }
    }

    /// The handler installed as the local key monitor.
    func makeLocalKeyMonitorHandler() -> (NSEvent) -> NSEvent? {
        { [weak self] event in
            guard let self else { return event }
            // Not `self?.handleLocalKeyEvent(event) ?? event`: a nil result
            // means "consumed", and `??` turns it back into the event. Escape
            // then reached AppKit after the overlay had closed, and with no
            // key window left it played the error sound (#356).
            return self.handleLocalKeyEvent(event)
        }
    }

    /// Local monitors are app-wide. Leave events for other display overlays
    /// untouched so one key press is handled exactly once.
    func handleLocalKeyEvent(_ event: NSEvent) -> NSEvent? {
        // The key overlay may be on another display than the pointer, so color
        // keys go to the overlay that shows the magnifier.
        if event.windowNumber == windowNumber || event.window is CaptureOverlayWindow,
           overlayView.handleMagnifierKeyEvent(event) {
            return nil
        }
        guard event.windowNumber == windowNumber else { return event }
        if overlayView.handleCenterLockKeyEvent(event) {
            return nil
        }
        guard event.type == .keyDown else { return event }
        switch event.keyCode {
        case 53:
            if overlayView.handleEscapeKey() {
                return nil
            }
            EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
            onCancelled?()
            return nil
        case 49:
            if !event.isARepeat { overlayView.requestSpaceToggle() }
            return nil
        default:
            guard let action = CaptureOverlayShortcutAction(event: event),
                  onShortcutAction != nil else {
                return event
            }
            onShortcutAction?(action)
            return nil
        }
    }

    private func removeKeyMonitor() {
        if let globalEscMonitor {
            NSEvent.removeMonitor(globalEscMonitor)
            self.globalEscMonitor = nil
        }
        if let globalFlagsMonitor {
            NSEvent.removeMonitor(globalFlagsMonitor)
            self.globalFlagsMonitor = nil
        }
        if let localEscMonitor {
            NSEvent.removeMonitor(localEscMonitor)
            self.localEscMonitor = nil
        }
        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
            self.localFlagsMonitor = nil
        }
    }
}
