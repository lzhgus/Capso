// App/Sources/Capture/CaptureOverlayWindow.swift
import AppKit
import CaptureKit
import SharedKit
import Synchronization

enum SmartSelection {
    case screenshot
    case recording
}

enum CaptureOverlayShortcutAction: Equatable {
    case selectArea
    case selectWindow
    case selectFullScreen
    case reuseLastArea
    case selectCameraOnly

    init?(keyCode: UInt16) {
        switch keyCode {
        case 0: self = .selectArea
        case 13: self = .selectWindow
        case 3: self = .selectFullScreen
        case 15: self = .reuseLastArea
        case 8: self = .selectCameraOnly
        default: return nil
        }
    }

    init?(event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !event.isARepeat,
              modifiers.intersection([.command, .option, .control]).isEmpty else {
            return nil
        }
        guard let action = Self(keyCode: event.keyCode) else { return nil }
        // Shift+C is reserved for center-lock during area selection; require unmodified C for Camera Only.
        if action == .selectCameraOnly, modifiers.contains(.shift) {
            return nil
        }
        self = action
    }
}

@MainActor
struct EventMonitorRegistrar {
    var addGlobal: (NSEvent.EventTypeMask, @escaping (NSEvent) -> Void) -> Any?
    var addLocal: (NSEvent.EventTypeMask, @escaping (NSEvent) -> NSEvent?) -> Any?
    var remove: (Any) -> Void

    static let live = EventMonitorRegistrar(
        addGlobal: { mask, handler in
            NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler)
        },
        addLocal: { mask, handler in
            NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler)
        },
        remove: { monitor in
            NSEvent.removeMonitor(monitor)
        }
    )
}

/// Owns an `NSEvent` monitor token and guarantees `remove` is invoked at most once.
/// If dropped without explicit `invalidate()`, `deinit` removes the residual monitor
/// on the main thread while preserving single ownership.
final class OwnedEventMonitor: @unchecked Sendable {
    private struct RemovalPayload: @unchecked Sendable {
        let token: Any
        let remove: (Any) -> Void
    }

    private let payload: Mutex<RemovalPayload?>

    init(token: Any?, remove: @escaping (Any) -> Void) {
        self.payload = Mutex(token.map { RemovalPayload(token: $0, remove: remove) })
    }

    var isActive: Bool {
        payload.withLock { $0 != nil }
    }

    @MainActor
    func invalidate() {
        guard let taken = payload.withLock({ state -> RemovalPayload? in
            defer { state = nil }
            return state
        }) else { return }
        taken.remove(taken.token)
    }

    deinit {
        guard let taken = payload.withLock({ state -> RemovalPayload? in
            defer { state = nil }
            return state
        }) else { return }
        if Thread.isMainThread {
            taken.remove(taken.token)
        } else {
            DispatchQueue.main.async {
                taken.remove(taken.token)
            }
        }
    }
}

@MainActor
final class CaptureOverlayWindow: NSPanel {
    var onAreaSelected: ((CGRect, NSScreen) -> Void)?
    var onWindowSelected: ((WindowInfo) -> Void)?
    var onWindowsSelected: (([CGWindowID]) -> Void)?
    var onCancelled: (() -> Void)?
    var onSpaceToggle: (() -> Void)?
    var onShortcutAction: ((CaptureOverlayShortcutAction) -> Void)?
    var eventMonitorRegistrar = EventMonitorRegistrar.live
    var onColorPicked: ((String, NSColor) -> Void)?

    let displayID: CGDirectDisplayID
    private let settings: AppSettings
    private let handlesGlobalKeyEvents: Bool
    private let allowsMultiWindowSelection: Bool
    private var overlayView: CaptureOverlayView!
    private var globalEscMonitor: OwnedEventMonitor?
    private var globalFlagsMonitor: OwnedEventMonitor?
    private var localEscMonitor: OwnedEventMonitor?
    private var localFlagsMonitor: OwnedEventMonitor?
    private var monitorSessionToken: UInt64 = 0
    private var isMonitorSessionActive = false

    init(
        screen: NSScreen,
        settings: AppSettings,
        handlesGlobalKeyEvents: Bool,
        dimAreaSelection: Bool = true,
        presetsDisabled: Bool = false,
        allowsMultiWindowSelection: Bool = true,
        smartSelection: SmartSelection? = nil,
        displayID: CGDirectDisplayID? = nil
    ) {
        self.displayID = displayID ?? screen.displayID
        self.settings = settings
        self.handlesGlobalKeyEvents = handlesGlobalKeyEvents
        self.allowsMultiWindowSelection = allowsMultiWindowSelection
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = OverlayWindowLevel.selectionOverlay
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.animationBehavior = .none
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
            allowsMultiWindowSelection: allowsMultiWindowSelection,
            smartSelection: smartSelection
        )
        overlayView.dimAreaSelection = dimAreaSelection
        overlayView.onSelectionComplete = { [weak self] rect in
            guard let self, let screen = self.screen else { return }
            self.onAreaSelected?(rect, screen)
        }
        overlayView.onWindowSelected = { [weak self] windowID in
            guard let self, let window = self.overlayView.windowInfo(for: windowID) else { return }
            self.onWindowSelected?(window)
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

    func activate(
        mode: CaptureOverlayMode = .area,
        makeKey shouldMakeKey: Bool = true,
        flush: Bool = true
    ) {
        ignoresMouseEvents = false
        overlayView.setMode(mode)
        overlayView.resetSelection()

        // Prime the cursor, reticle, fixed-size preview, and any pre-fetched
        // window hover BEFORE ordering front so frame 1 is fully composed
        // (eliminating the transparent first-frame flash in fixed-size mode).
        overlayView.prepareForPresentation(flush: flush)

        // Show the window. Non-activating panel won't activate our app.
        orderFrontRegardless()

        if shouldMakeKey {
            // Make this window key so it receives keyboard events (ESC).
            // On a .nonactivatingPanel, makeKey() does NOT activate the app.
            focusForKeyEvents()
        }

        invalidateCursorRects(for: overlayView)

        monitorSessionToken &+= 1
        isMonitorSessionActive = true
        // Also install global ESC monitor as fallback
        // (in case the window doesn't receive key events)
        installKeyMonitor(sessionToken: monitorSessionToken)
    }

    var selectionMode: CaptureOverlayMode { overlayView.mode }
    var isDraggingSelection: Bool { overlayView.isDragging }

    func switchSelectionMode(to mode: CaptureOverlayMode) {
        overlayView.resetSelection()
        overlayView.setMode(mode)
        overlayView.prepareForPresentation()
    }

    func focusForKeyEvents() {
        makeKey()
        makeFirstResponder(overlayView)
    }

    static func overlayToFocus(
        in overlays: [CaptureOverlayWindow],
        preferredDisplayID: CGDirectDisplayID?
    ) -> CaptureOverlayWindow? {
        if let preferredDisplayID,
           let match = overlays.first(where: { $0.displayID == preferredDisplayID }) {
            return match
        }
        return overlays.first
    }

    /// Focus the overlay on the display currently under the pointer so key
    /// events land on the active screen instead of whichever display was
    /// activated last in a multi-screen loop.
    @discardableResult
    static func focusOverlayUnderPointer(
        _ overlays: [CaptureOverlayWindow],
        preferredDisplayID: CGDirectDisplayID? = CaptureOverlayWindow.screenUnderPointer?.displayID
    ) -> CaptureOverlayWindow? {
        guard let target = overlayToFocus(in: overlays, preferredDisplayID: preferredDisplayID) else {
            return nil
        }
        target.focusForKeyEvents()
        return target
    }

    /// Attach window snap candidates to overlays. When using the default
    /// `CGWindowListCopyWindowInfo` snapshot (~1-3ms), candidates attach
    /// immediately on the current frame with zero hover lag. Custom async
    /// enumerators still run asynchronously without retaining overlays.
    static func attachWindowSnapCandidates(
        to overlays: [CaptureOverlayWindow],
        excluding panels: [NSWindow],
        excludingWindowIDs: Set<CGWindowID> = [],
        enumerateWindows: (@Sendable () async throws -> [WindowInfo])? = nil
    ) {
        guard !overlays.isEmpty else { return }
        let excluded = excludingWindowIDs.union((panels + overlays).map { CGWindowID($0.windowNumber) })

        if let enumerateWindows {
            let targets = NSHashTable<CaptureOverlayWindow>.weakObjects()
            overlays.forEach(targets.add)
            let startTime = CFAbsoluteTimeGetCurrent()
            Task {
                guard let windows = try? await enumerateWindows() else { return }
                let candidates = windows.filter { !excluded.contains($0.id) }
                let shouldAnimate = (CFAbsoluteTimeGetCurrent() - startTime) >= 0.05
                for overlay in targets.allObjects where overlay.isVisible {
                    overlay.setWindowSnapCandidates(candidates, animated: shouldAnimate)
                }
            }
            return
        }

        let candidates = ContentEnumerator.windowsSnapshot().filter { !excluded.contains($0.id) }
        for overlay in overlays where overlay.isVisible {
            overlay.setWindowSnapCandidates(candidates, animated: false)
        }
    }

    func setFrozenBackground(_ image: CGImage) {
        overlayView.frozenBackground = image
    }

    /// Feed the area overlay the windows it can hover and click to snap to.
    func setWindowSnapCandidates(_ windows: [WindowInfo], animated: Bool = false) {
        overlayView.setWindowSnapCandidates(windows, animated: animated)
    }

    func setPointerOverPanel(_ isOver: Bool) {
        overlayView.setPointerOverPanel(isOver)
    }

    var isPointerOverPanelForTesting: Bool { overlayView.isPointerOverPanelForTesting }
    var isCursorHiddenForTesting: Bool { overlayView.isCursorHiddenForTesting }
    var windowSnapCandidatesForTesting: [WindowInfo] { overlayView.windowSnapCandidatesForTesting }

    /// Freeze interaction on outgoing overlays while an async destination
    /// handoff runs so duplicate clicks or shortcuts cannot fire a second capture.
    func lockForHandoff() {
        ignoresMouseEvents = true
        isMonitorSessionActive = false
        monitorSessionToken &+= 1
        removeKeyMonitor()
        overlayView.restoreCursorIfNeeded()
    }

    func deactivate() {
        isMonitorSessionActive = false
        monitorSessionToken &+= 1
        overlayView.restoreCursorIfNeeded()
        removeKeyMonitor()
        orderOut(nil)
    }

    private func installKeyMonitor(sessionToken: UInt64) {
        // Ensure repeated activate() calls never overwrite or leak existing monitors.
        removeKeyMonitor()

        let registrar = eventMonitorRegistrar
        // A single display overlay owns the global monitor so app-wide events
        // are handled once, including when another app is frontmost and no
        // capture overlay is key.
        if handlesGlobalKeyEvents {
            let token = registrar.addGlobal(.keyDown) { [weak self] event in
                DispatchQueue.main.async {
                    guard let self,
                          self.isMonitorSessionActive,
                          self.monitorSessionToken == sessionToken else { return }
                    self.handleGlobalKeyEvent(event)
                }
            }
            globalEscMonitor = OwnedEventMonitor(token: token, remove: registrar.remove)
            if allowsMultiWindowSelection {
                let flagsToken = registrar.addGlobal(.flagsChanged) { [weak self] event in
                    DispatchQueue.main.async {
                        guard let self,
                              self.isMonitorSessionActive,
                              self.monitorSessionToken == sessionToken else { return }
                        self.handleGlobalFlagsChanged(event)
                    }
                }
                globalFlagsMonitor = OwnedEventMonitor(token: flagsToken, remove: registrar.remove)
            }
        }
        // Local monitor: catches ESC/Space when our window is key.
        let localKeyHandler = makeLocalKeyMonitorHandler()
        let localKeyToken = registrar.addLocal([.keyDown, .keyUp]) { [weak self] event in
            guard let self,
                  self.isMonitorSessionActive,
                  self.monitorSessionToken == sessionToken else { return event }
            return localKeyHandler(event)
        }
        localEscMonitor = OwnedEventMonitor(token: localKeyToken, remove: registrar.remove)
        // Ensure Shift-driven behavior still runs when the view is not first
        // responder (e.g. after clicking across screens): multi-window
        // confirmation on release, and the live 1:1 square lock during a drag.
        // Installed for every overlay since the square lock is not gated on
        // multi-window selection. Double delivery (view + monitor) is a no-op.
        let localFlagsToken = registrar.addLocal(.flagsChanged) { [weak self] event in
            guard let self,
                  self.isMonitorSessionActive,
                  self.monitorSessionToken == sessionToken else { return event }
            self.overlayView.handleFlagsChanged(event)
            return event
        }
        localFlagsMonitor = OwnedEventMonitor(token: localFlagsToken, remove: registrar.remove)
    }

    func handleGlobalFlagsChanged(_ event: NSEvent) {
        let isShiftKey = event.keyCode == 56 || event.keyCode == 60
        guard handlesGlobalKeyEvents,
              allowsMultiWindowSelection,
              isShiftKey,
              !event.modifierFlags.contains(.shift) else { return }
        overlayView.handleFlagsChanged(event, allowsNonKeyConfirmation: true)
    }

    static var screenUnderPointer: NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(location) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func handleSelectionShortcut(_ event: NSEvent) -> Bool {
        guard let action = CaptureOverlayShortcutAction(event: event) else { return false }
        if overlayView.smartSelection == .screenshot, action == .selectFullScreen,
           let target = Self.screenUnderPointer {
            onAreaSelected?(CGRect(origin: .zero, size: target.frame.size), target)
            return true
        }
        guard let onShortcutAction else { return false }
        onShortcutAction(action)
        return true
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
            _ = handleSelectionShortcut(event)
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
            return handleSelectionShortcut(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        globalEscMonitor?.invalidate()
        globalEscMonitor = nil
        globalFlagsMonitor?.invalidate()
        globalFlagsMonitor = nil
        localEscMonitor?.invalidate()
        localEscMonitor = nil
        localFlagsMonitor?.invalidate()
        localFlagsMonitor = nil
    }
}
