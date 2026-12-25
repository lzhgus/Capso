// App/Sources/Camera/CameraPiPWindow.swift
import AppKit
import QuartzCore
import CameraKit
import SharedKit

@MainActor
final class CameraPiPWindow: NSPanel {
    private let cameraManager: CameraManager
    private let settings: AppSettings
    private var menuBuilder: CameraMenuBuilder?
    /// Invoked when the user switches cameras or picks "None" from the PiP context menu.
    var onCameraSelected: ((String?) -> Void)?
    /// Gate for `CameraPiPWindow`'s own presentation-mode Escape monitor so coordinator-level
    /// Escape routing (e.g. during toolbar/countdown) takes priority without double handling.
    var shouldHandlePresentationEscape: (() -> Bool)?

    private var resizeStartFrame: NSRect?
    private var resizeStartMouse: NSPoint?
    private var pendingResizeShorterDimension: CGFloat?
    private var isResizing = false
    private var containerView: CameraPiPContainerView?
    private var pipView: CameraPiPView?
    private var recordingFrame: CGRect?
    private var isPresentationMode = false
    private var isPresentationTransitioning = false
    private var allowsPresentationFrameOutsideVisibleArea = false
    private var storedPiPFrame: CGRect?
    private var mouseDownPoint: NSPoint?
    private var mouseDownClickCount = 0
    /// The press that may start a window drag once the pointer passes `clickThreshold`.
    private var dragStartEvent: NSEvent?
    private var isWindowDragging = false
    private var isSuppressingCornerSnap = false
    private var isPointerInside = false
    private var isOptionModifierHeld = false
    private var isContextMenuOpen = false
    /// Stored as `nonisolated(unsafe)` so deinit can tear monitors down without MainActor hops.
    nonisolated(unsafe) private var globalMouseMonitor: Any?
    nonisolated(unsafe) private var localMouseMonitor: Any?
    nonisolated(unsafe) private var presentationEscapeGlobalMonitor: Any?
    nonisolated(unsafe) private var presentationEscapeLocalMonitor: Any?
    private var presentationEscapeMonitorActive = false
    private var isHandlingPresentationEscapeCallback = false
    private let clickThreshold: CGFloat = 5
    static let defaultWindowLevel: NSWindow.Level = .floating
    /// Strictly below `RecordingBorderWindow` (`.statusBar`) and `RecordingControlsWindow` /
    /// `TeleprompterWindow` (`.statusBar + 1`) so controls and teleprompter are never buried.
    static let presentationWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
    private let defaultCollectionBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .transient]
    private let presentationCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .transient
    ]

    var presentationModeActive: Bool {
        isPresentationMode
    }

    var isExitFullScreenButtonVisibleForTesting: Bool {
        containerView?.isExitFullScreenButtonVisible ?? false
    }

    var isExpandButtonVisibleForTesting: Bool {
        containerView?.isExpandButtonVisible ?? false
    }

    var isResizeHandleVisibleForTesting: Bool {
        containerView?.isResizeHandleVisible ?? false
    }

    func triggerExitFullScreenButtonForTesting() {
        containerView?.triggerExitFullScreen()
    }

    func triggerExpandButtonForTesting() {
        containerView?.triggerTogglePresentation()
    }

    private var isInteractingWithPiP: Bool {
        isWindowDragging || isResizing || isContextMenuOpen
    }

    /// Returns whether `point` (in window-local coordinates) lies within the visible masked shape.
    /// For circular PiP, transparent corners outside the circular disc are excluded.
    static func isPointInsideVisibleShape(
        _ point: CGPoint,
        in size: CGSize,
        shape: CameraShape,
        isPresentationMode: Bool
    ) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        let bounds = CGRect(origin: .zero, size: size)
        guard bounds.contains(point) else { return false }
        guard !isPresentationMode, shape == .circle else { return true }
        let radius = min(size.width, size.height) / 2
        let dx = point.x - size.width / 2
        let dy = point.y - size.height / 2
        return (dx * dx + dy * dy) <= (radius * radius)
    }

    /// Bottom-right resize handle rect placed inside the visible shape boundary.
    /// For `.circle`, sits on the visible lower-right perimeter rather than the transparent corner.
    static func resizeHandleRect(in size: CGSize, shape: CameraShape) -> CGRect {
        let handleSize: CGFloat = 22
        if shape == .circle {
            let radius = min(size.width, size.height) / 2
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radialOffset = max(0, radius - handleSize * 0.72)
            let offset = radialOffset * (CGFloat(2.0).squareRoot() / 2)
            return CGRect(
                x: center.x + offset - handleSize / 2,
                y: center.y - offset - handleSize / 2,
                width: handleSize,
                height: handleSize
            )
        }
        let inset: CGFloat = 6
        return CGRect(
            x: max(0, size.width - handleSize - inset),
            y: inset,
            width: handleSize,
            height: handleSize
        )
    }

    /// Click-through is temporarily suspended while holding Option (`⌥`) or actively interacting
    /// (dragging, resizing, or using the context menu) so the user can never lock themselves out.
    static func effectiveShouldClickThrough(
        clickThroughEnabled: Bool,
        presentationModeActive: Bool,
        pointerInside: Bool,
        optionHeld: Bool,
        isInteracting: Bool
    ) -> Bool {
        guard !optionHeld, !isInteracting else { return false }
        return CameraPiPPlacement.shouldClickThrough(
            clickThroughEnabled: clickThroughEnabled,
            presentationModeActive: presentationModeActive,
            pointerInside: pointerInside
        )
    }

    static func effectiveFadeAlpha(
        fadeEnabled: Bool,
        presentationModeActive: Bool,
        pointerInside: Bool,
        optionHeld: Bool,
        isInteracting: Bool
    ) -> CGFloat {
        guard !optionHeld, !isInteracting else { return CameraPiPPlacement.fadeFullAlpha }
        return CameraPiPPlacement.fadeAlpha(
            enabled: fadeEnabled,
            presentationModeActive: presentationModeActive,
            pointerInside: pointerInside
        )
    }

    var restartRestorationState: CameraPiPRestorationState {
        CameraPiPPlacement.restorationState(
            currentFrame: frame,
            storedPiPFrame: storedPiPFrame,
            presentationModeActive: isPresentationMode
        )
    }

    init(
        cameraManager: CameraManager,
        settings: AppSettings,
        recordingFrame: CGRect? = nil,
        restorationState: CameraPiPRestorationState? = nil
    ) {
        self.cameraManager = cameraManager
        self.settings = settings
        self.recordingFrame = recordingFrame

        let initialSize = Self.windowSize(shape: settings.cameraShape, settings: settings)

        let screen = Self.placementScreen(for: restorationState?.restoredFrame ?? recordingFrame)
            ?? NSScreen.main
            ?? NSScreen.screens.first!
        let initialFrame = CameraPiPPlacement.initialFrame(
            restorationState: restorationState,
            defaultSize: initialSize,
            recordingFrame: recordingFrame,
            visibleFrame: screen.visibleFrame
        )
        let shouldRestorePresentation = restorationState?.presentationModeActive == true && recordingFrame != nil

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = Self.defaultWindowLevel
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = defaultCollectionBehavior
        self.isMovableByWindowBackground = true
        self.hidesOnDeactivate = false
        if shouldRestorePresentation {
            self.isPresentationMode = true
            self.storedPiPFrame = CameraPiPPlacement.frame(
                restoredFrame: restorationState?.restoredFrame,
                defaultSize: initialSize,
                recordingFrame: recordingFrame,
                visibleFrame: screen.visibleFrame
            )
            applyPresentationWindowMode()
        }

        installContentView()
        // Start fully solid; fade / click-through only kick in once the pointer enters the PiP.
        isPointerInside = false
        updateHoverInteraction(animated: false)

        // Snap to corners when dragged near screen edges
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowMoved),
            name: NSWindow.didMoveNotification,
            object: self
        )

        // Preferences / menu bar can toggle fade mid-session; re-apply only for these keys.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHoverOptionsChanged),
            name: .cameraPiPHoverOptionsChanged,
            object: settings
        )
    }

    func show() {
        orderFrontRegardless()
        updateHoverInteraction(animated: false)
    }

    override func close() {
        stopClickThroughMouseMonitors()
        stopPresentationEscapeMonitors()
        pipView?.detachSession()
        super.close()
    }

    func togglePresentationMode() {
        guard !isPresentationTransitioning else { return }

        if isPresentationMode {
            exitPresentationMode()
            return
        }

        guard let targetFrame = presentationFrame() else { return }

        storedPiPFrame = frame
        isPresentationMode = true
        isPresentationTransitioning = true
        applyPresentationWindowMode()
        // Fullscreen presentation must stay fully opaque and interactive.
        updateHoverInteraction(animated: true)

        // Animate to fill the recording area.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.animator().setFrame(targetFrame, display: false)
        } completionHandler: {
            MainActor.assumeIsolated {
                self.isPresentationTransitioning = false
                if self.isPresentationMode, let latestFrame = self.recordingFrame, self.frame != latestFrame {
                    self.setFrame(latestFrame, display: false, animate: false)
                }
                self.updateContentAppearance()
                self.updateHoverInteraction(animated: false)
            }
        }
    }

    func exitPresentationMode() {
        guard !isPresentationTransitioning else { return }
        guard isPresentationMode else { return }
        stopPresentationEscapeMonitors()
        guard let storedPiPFrame else {
            isPresentationMode = false
            updateContentAppearance()
            restoreDefaultWindowMode()
            updateHoverInteraction(animated: true)
            return
        }

        isPresentationMode = false
        isPresentationTransitioning = true
        // Restore fade / click-through behavior as soon as we leave presentation chrome.
        updateHoverInteraction(animated: true)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.animator().setFrame(storedPiPFrame, display: false)
        } completionHandler: {
            MainActor.assumeIsolated {
                self.updateContentAppearance()
                self.storedPiPFrame = nil
                self.isPresentationTransitioning = false
                self.restoreDefaultWindowMode()
                self.updateHoverInteraction(animated: false)
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let local = event.locationInWindow
        guard Self.isPointInsideVisibleShape(
            local,
            in: frame.size,
            shape: settings.cameraShape,
            isPresentationMode: isPresentationMode
        ) else { return }
        showContextMenu(at: local)
    }

    private func showContextMenu(at point: NSPoint) {
        isContextMenuOpen = true
        updateHoverInteraction(animated: false)
        defer {
            isContextMenuOpen = false
            isOptionModifierHeld = NSEvent.modifierFlags.contains(.option)
            updateHoverInteraction(animated: true)
        }
        let menu = makeContextMenu()
        menu.popUp(positioning: nil, at: point, in: self.contentView)
    }

    func makeContextMenu() -> NSMenu {
        let builder = CameraMenuBuilder(settings: settings)
        builder.selectedCameraID = cameraManager.selectedDeviceID
        builder.onShapeSelected = { [weak self] _ in self?.applySettings() }
        builder.onSizeSelected = { [weak self] _ in self?.applySettings() }
        builder.onMirrorToggled = { [weak self] _ in self?.applySettings() }
        builder.onHoverOptionsChanged = { [weak self] in self?.updateHoverInteraction(animated: true) }
        builder.onCameraSelected = { [weak self] deviceID in
            self?.handleCameraSelection(deviceID)
        }
        builder.onMenuClosed = { [weak self] in self?.menuBuilder = nil }
        self.menuBuilder = builder
        return builder.buildMenu()
    }

    private func handleCameraSelection(_ deviceID: String?) {
        if let onCameraSelected {
            onCameraSelected(deviceID)
            return
        }
        if let deviceID {
            cameraManager.selectedDeviceID = deviceID
            try? cameraManager.start()
        } else {
            cameraManager.stop()
            orderOut(nil)
            close()
        }
    }

    override func mouseDown(with event: NSEvent) {
        isResizing = false
        resizeStartFrame = nil
        resizeStartMouse = nil
        pendingResizeShorterDimension = nil
        dragStartEvent = nil
        isWindowDragging = false
        mouseDownPoint = nil
        mouseDownClickCount = 0

        let local = event.locationInWindow
        guard Self.isPointInsideVisibleShape(
            local,
            in: frame.size,
            shape: settings.cameraShape,
            isPresentationMode: isPresentationMode
        ) else {
            return
        }

        mouseDownPoint = NSEvent.mouseLocation
        mouseDownClickCount = event.clickCount
        let handleZone = Self.resizeHandleRect(in: frame.size, shape: settings.cameraShape)
        if !isPresentationMode && handleZone.contains(local) {
            isResizing = true
            resizeStartFrame = self.frame
            resizeStartMouse = NSEvent.mouseLocation
            updateHoverInteraction(animated: false)
            return
        }
        dragStartEvent = event
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isResizing,
              let startFrame = resizeStartFrame,
              let startMouse = resizeStartMouse else {
            beginWindowDragIfNeeded()
            return
        }

        let currentMouse = NSEvent.mouseLocation
        // Drag right to grow width, drag down to grow height (window y is bottom-up)
        let dx = currentMouse.x - startMouse.x
        let dy = startMouse.y - currentMouse.y

        // Use the larger of dx or dy to determine new shorter dimension
        let aspect = settings.cameraShape.aspectRatio
        let oldShorter: CGFloat
        if aspect >= 1 {
            oldShorter = startFrame.height
        } else {
            oldShorter = startFrame.width
        }

        let delta = max(dx, dy)
        let newShorter = max(80, min(400, oldShorter + delta))

        pendingResizeShorterDimension = newShorter
        let newSize: CGSize = aspect >= 1
            ? CGSize(width: newShorter * aspect, height: newShorter)
            : CGSize(width: newShorter, height: newShorter / aspect)

        var newFrame = self.frame
        // Keep top-left fixed while resizing without view teardown or synchronous redraw.
        newFrame.origin.y += newFrame.size.height - newSize.height
        newFrame.size = newSize

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.setFrame(newFrame, display: false, animate: false)
        CATransaction.commit()
    }

    /// Hand window dragging to the window server once the pointer has moved
    /// past `clickThreshold` so clicks still track cleanly.
    private func beginWindowDragIfNeeded() {
        guard !isPresentationMode, !isWindowDragging,
              let dragStartEvent, let mouseDownPoint else { return }
        let current = NSEvent.mouseLocation
        guard hypot(current.x - mouseDownPoint.x, current.y - mouseDownPoint.y) > clickThreshold else { return }
        isWindowDragging = true
        updateHoverInteraction(animated: false)
        performDrag(with: dragStartEvent)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartEvent = nil
        if isWindowDragging {
            isWindowDragging = false
            mouseDownPoint = nil
            mouseDownClickCount = 0
            // Snap once on release; snapping mid-drag fights the window server.
            handleWindowMoved()
            updateHoverInteraction(animated: true)
            return
        }

        if isResizing {
            isResizing = false
            resizeStartFrame = nil
            resizeStartMouse = nil
            mouseDownPoint = nil
            mouseDownClickCount = 0
            if let finalShorter = pendingResizeShorterDimension {
                pendingResizeShorterDimension = nil
                settings.cameraCustomSizePt = Double(finalShorter)
            }
            updateHoverInteraction(animated: true)
            return
        }

        let clickCount = max(event.clickCount, mouseDownClickCount)
        defer {
            mouseDownPoint = nil
            mouseDownClickCount = 0
        }

        guard let mouseDownPoint else {
            super.mouseUp(with: event)
            return
        }

        let mouseUpPoint = NSEvent.mouseLocation
        let dx = mouseUpPoint.x - mouseDownPoint.x
        let dy = mouseUpPoint.y - mouseDownPoint.y
        let movedDistance = sqrt(dx * dx + dy * dy)

        // Require an intentional double-click (not an accidental single tap) to toggle fullscreen presentation.
        if movedDistance <= clickThreshold, clickCount >= 2 {
            togglePresentationMode()
            return
        }

        super.mouseUp(with: event)
    }

    @objc private func handleWindowMoved() {
        guard !isPresentationMode && !isPresentationTransitioning && !isWindowDragging && !isSuppressingCornerSnap else { return }

        // Skip snap if Cmd is held
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.command) { return }

        guard let screen = self.screen else { return }
        let screenFrame = screen.visibleFrame
        let windowFrame = self.frame
        let snapRadius: CGFloat = 60
        let margin: CGFloat = 16

        // Compute distances from each screen corner
        let topLeft = NSPoint(x: screenFrame.minX, y: screenFrame.maxY)
        let topRight = NSPoint(x: screenFrame.maxX, y: screenFrame.maxY)
        let bottomLeft = NSPoint(x: screenFrame.minX, y: screenFrame.minY)
        let bottomRight = NSPoint(x: screenFrame.maxX, y: screenFrame.minY)

        // The window's matching corner for each screen corner
        let windowTopLeft = NSPoint(x: windowFrame.minX, y: windowFrame.maxY)
        let windowTopRight = NSPoint(x: windowFrame.maxX, y: windowFrame.maxY)
        let windowBottomLeft = NSPoint(x: windowFrame.minX, y: windowFrame.minY)
        let windowBottomRight = NSPoint(x: windowFrame.maxX, y: windowFrame.minY)

        let dTL = distance(windowTopLeft, topLeft)
        let dTR = distance(windowTopRight, topRight)
        let dBL = distance(windowBottomLeft, bottomLeft)
        let dBR = distance(windowBottomRight, bottomRight)

        let minDist = min(dTL, dTR, dBL, dBR)
        guard minDist <= snapRadius else { return }

        var newOrigin = windowFrame.origin
        if minDist == dTL {
            newOrigin = NSPoint(x: screenFrame.minX + margin, y: screenFrame.maxY - windowFrame.height - margin)
        } else if minDist == dTR {
            newOrigin = NSPoint(x: screenFrame.maxX - windowFrame.width - margin, y: screenFrame.maxY - windowFrame.height - margin)
        } else if minDist == dBL {
            newOrigin = NSPoint(x: screenFrame.minX + margin, y: screenFrame.minY + margin)
        } else if minDist == dBR {
            newOrigin = NSPoint(x: screenFrame.maxX - windowFrame.width - margin, y: screenFrame.minY + margin)
        }

        if newOrigin != windowFrame.origin {
            self.setFrameOrigin(newOrigin)
        }
    }

    private func distance(_ a: NSPoint, _ b: NSPoint) -> CGFloat {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return sqrt(dx * dx + dy * dy)
    }

    deinit {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
        }
        if let presentationEscapeGlobalMonitor {
            NSEvent.removeMonitor(presentationEscapeGlobalMonitor)
        }
        if let presentationEscapeLocalMonitor {
            NSEvent.removeMonitor(presentationEscapeLocalMonitor)
        }
        NotificationCenter.default.removeObserver(self)
    }

    /// Posted from `AppSettings` when fade / click-through toggles change. Run synchronously when
    /// already on the main thread so turning off Click-Through restores `ignoresMouseEvents = false`
    /// immediately.
    @objc nonisolated private func handleHoverOptionsChanged() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.updateHoverInteraction(animated: true)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.updateHoverInteraction(animated: true)
            }
        }
    }

    override var canBecomeKey: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if allowsPresentationFrameOutsideVisibleArea {
            return frameRect
        }

        return super.constrainFrameRect(frameRect, to: screen)
    }

    /// Re-read settings and update the window's size + content appearance.
    func applySettings() {
        // Presentation mode fills the recording area — don't shrink to the PiP preset size.
        if !isPresentationMode {
            let newSize = Self.windowSize(shape: settings.cameraShape, settings: settings)
            var newFrame = self.frame
            // Keep top-left fixed when resizing
            newFrame.origin.y += newFrame.size.height - newSize.height
            newFrame.size = newSize
            let targetScreen = self.screen
                ?? Self.placementScreen(for: self.frame)
                ?? Self.placementScreen(for: newFrame)
                ?? NSScreen.main
                ?? NSScreen.screens.first
            if let visibleFrame = targetScreen?.visibleFrame {
                newFrame = CameraPiPPlacement.clampedFrame(newFrame, in: visibleFrame)
            }
            isSuppressingCornerSnap = true
            defer { isSuppressingCornerSnap = false }
            let shouldAnimate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            self.setFrame(newFrame, display: false, animate: shouldAnimate)
        }
        updateContentAppearance()
        updateHoverInteraction(animated: true)
    }

    /// Updates the associated recording area when the user reselects or resizes the recording region
    /// while keeping the Camera PiP live across `Change Area`.
    func updateRecordingFrame(_ newFrame: CGRect?, reposition: Bool = true) {
        guard recordingFrame != newFrame else { return }
        recordingFrame = newFrame

        guard let newFrame else {
            if isPresentationMode {
                exitPresentationMode()
            } else {
                updateContentAppearance()
            }
            return
        }

        let targetScreen = Self.placementScreen(for: newFrame)
            ?? self.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first

        if isPresentationMode {
            if reposition, let visibleFrame = targetScreen?.visibleFrame {
                let pipSize = storedPiPFrame?.size
                    ?? Self.windowSize(shape: settings.cameraShape, settings: settings)
                storedPiPFrame = CameraPiPPlacement.frame(
                    restoredFrame: nil,
                    defaultSize: pipSize,
                    recordingFrame: newFrame,
                    visibleFrame: visibleFrame
                )
            }
            if !isPresentationTransitioning {
                setFrame(newFrame, display: false, animate: false)
            }
            updateContentAppearance()
            return
        }

        if reposition, let visibleFrame = targetScreen?.visibleFrame {
            let targetFrame = CameraPiPPlacement.frame(
                restoredFrame: nil,
                defaultSize: frame.size,
                recordingFrame: newFrame,
                visibleFrame: visibleFrame
            )
            if targetFrame != frame {
                isSuppressingCornerSnap = true
                defer { isSuppressingCornerSnap = false }
                setFrame(targetFrame, display: false, animate: false)
            }
            syncPointerAndModifiers(optionHeld: NSEvent.modifierFlags.contains(.option))
        }
        updateContentAppearance()
    }

    /// Compute the window content size for the given shape, honoring custom size override.
    static func windowSize(shape: CameraShape, settings: AppSettings) -> CGSize {
        let shorter: CGFloat
        if settings.cameraCustomSizePt > 0 {
            shorter = CGFloat(settings.cameraCustomSizePt)
        } else {
            shorter = settings.cameraSize.shorterDimension
        }
        if shape.aspectRatio >= 1 {
            return CGSize(width: shorter * shape.aspectRatio, height: shorter)
        } else {
            return CGSize(width: shorter, height: shorter / shape.aspectRatio)
        }
    }

    private static func placementScreen(for restoredFrame: CGRect?) -> NSScreen? {
        guard let restoredFrame else { return nil }
        return NSScreen.screens
            .compactMap { screen -> (screen: NSScreen, area: CGFloat)? in
                let intersection = restoredFrame.intersection(screen.visibleFrame)
                guard !intersection.isNull, !intersection.isEmpty else { return nil }
                return (screen, intersection.width * intersection.height)
            }
            .max { $0.area < $1.area }?
            .screen
    }

    private func presentationFrame() -> CGRect? {
        recordingFrame
    }

    private func applyPresentationWindowMode() {
        level = Self.presentationWindowLevel
        collectionBehavior = presentationCollectionBehavior
        allowsPresentationFrameOutsideVisibleArea = true
        startPresentationEscapeMonitorsIfNeeded()
        updateOverlayControls()
    }

    private func restoreDefaultWindowMode() {
        level = Self.defaultWindowLevel
        collectionBehavior = defaultCollectionBehavior
        allowsPresentationFrameOutsideVisibleArea = false
        stopPresentationEscapeMonitors()
        updateOverlayControls()
    }

    private func installContentView() {
        let view = CameraPiPView(
            cameraManager: cameraManager,
            shape: isPresentationMode ? .square : settings.cameraShape,
            mirror: settings.cameraMirror,
            usePresentationChrome: isPresentationMode,
            frame: NSRect(origin: .zero, size: frame.size)
        )
        let container = CameraPiPContainerView(
            pipView: view,
            shape: settings.cameraShape,
            isPresentationMode: isPresentationMode,
            canEnterPresentationMode: recordingFrame != nil,
            frame: NSRect(origin: .zero, size: frame.size)
        )
        container.onPointerInsideChange = { [weak self] inside in
            self?.handlePointerInsideChange(inside)
        }
        container.onTogglePresentation = { [weak self] in
            self?.togglePresentationMode()
        }
        container.onExitPresentation = { [weak self] in
            self?.exitPresentationMode()
        }
        self.pipView = view
        self.containerView = container
        self.contentView = container
        updateOverlayControls()
    }

    private func updateContentAppearance() {
        guard let pipView, let containerView else {
            installContentView()
            return
        }
        pipView.configure(
            shape: isPresentationMode ? .square : settings.cameraShape,
            mirror: settings.cameraMirror,
            usePresentationChrome: isPresentationMode
        )
        containerView.configure(
            shape: settings.cameraShape,
            isPresentationMode: isPresentationMode,
            canEnterPresentationMode: recordingFrame != nil
        )
        updateOverlayControls()
    }

    private func updateOverlayControls() {
        let showsPiPHoverControls = isPointerInside && !ignoresMouseEvents && !isPresentationMode
        containerView?.updateOverlayControls(
            isPresentationMode: isPresentationMode,
            canEnterPresentationMode: recordingFrame != nil,
            showsPiPHoverControls: showsPiPHoverControls,
            isPointerInside: isPointerInside
        )
    }

    private func handlePointerInsideChange(_ inside: Bool) {
        if inside {
            isOptionModifierHeld = NSEvent.modifierFlags.contains(.option)
        }
        guard isPointerInside != inside else { return }
        isPointerInside = inside
        updateHoverInteraction(animated: true)
    }

    func setPointerInsideForTesting(_ inside: Bool) {
        isPointerInside = inside
        updateHoverInteraction(animated: false)
    }

    func updateOptionModifierHeld(_ held: Bool) {
        guard isOptionModifierHeld != held else { return }
        isOptionModifierHeld = held
        updateHoverInteraction(animated: true)
    }

    /// Applies fade opacity and optional click-through from current pointer / settings / modifier state.
    private func updateHoverInteraction(animated: Bool) {
        let fadeEnabled = settings.cameraPiPFadeOnHover
        let clickThroughEnabled = settings.cameraPiPClickThrough

        let target = Self.effectiveFadeAlpha(
            fadeEnabled: fadeEnabled,
            presentationModeActive: isPresentationMode,
            pointerInside: isPointerInside,
            optionHeld: isOptionModifierHeld,
            isInteracting: isInteractingWithPiP
        )

        if abs(alphaValue - target) > 0.001 {
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    self.animator().alphaValue = target
                }
            } else {
                alphaValue = target
            }
        }

        let shouldClickThrough = Self.effectiveShouldClickThrough(
            clickThroughEnabled: clickThroughEnabled,
            presentationModeActive: isPresentationMode,
            pointerInside: isPointerInside,
            optionHeld: isOptionModifierHeld,
            isInteracting: isInteractingWithPiP
        )
        let needsMonitor = clickThroughEnabled && !isPresentationMode && (shouldClickThrough || isPointerInside || isOptionModifierHeld)
        applyClickThrough(shouldClickThrough, keepMonitorActive: needsMonitor)
        updateOverlayControls()
    }

    private func applyClickThrough(_ enabled: Bool, keepMonitorActive: Bool) {
        if ignoresMouseEvents != enabled {
            ignoresMouseEvents = enabled
        }
        // Tracking areas stop receiving enter/exit while the window ignores mouse events,
        // and we also monitor Option (`⌥`) presses so users can temporarily override Click-Through
        // to drag, resize, or open the context menu.
        if enabled || keepMonitorActive {
            startClickThroughMouseMonitorsIfNeeded()
        } else {
            stopClickThroughMouseMonitors()
        }
    }

    private func startClickThroughMouseMonitorsIfNeeded() {
        guard globalMouseMonitor == nil, localMouseMonitor == nil else { return }

        let handler: (NSEvent) -> Void = { [weak self] event in
            let optionHeld = event.modifierFlags.contains(.option)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.syncPointerAndModifiers(optionHeld: optionHeld)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.syncPointerAndModifiers(optionHeld: optionHeld)
                }
            }
        }

        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .flagsChanged]
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: mask,
            handler: handler
        )
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: mask
        ) { event in
            handler(event)
            return event
        }
    }

    private func stopClickThroughMouseMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
    }

    private func syncPointerAndModifiers(optionHeld: Bool) {
        let mouseLocation = NSEvent.mouseLocation
        let localPoint = CGPoint(x: mouseLocation.x - frame.minX, y: mouseLocation.y - frame.minY)
        let inside = Self.isPointInsideVisibleShape(
            localPoint,
            in: frame.size,
            shape: settings.cameraShape,
            isPresentationMode: isPresentationMode
        )
        let changed = (isPointerInside != inside) || (isOptionModifierHeld != optionHeld)
        isPointerInside = inside
        isOptionModifierHeld = optionHeld
        if changed {
            updateHoverInteraction(animated: true)
        }
    }

    // MARK: - Fullscreen Presentation Escape Handling

    @discardableResult
    func handlePresentationEscapeEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 53, !event.isARepeat else { return false }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty else { return false }
        guard exitPresentationFromEscapeIfAllowed() else { return false }
        EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
        return true
    }

    @discardableResult
    private func exitPresentationFromEscapeIfAllowed() -> Bool {
        guard isPresentationMode, !isPresentationTransitioning else { return false }
        guard NSApp.modalWindow == nil, !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else {
            return false
        }
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView, textView.isEditable {
            return false
        }
        guard shouldHandlePresentationEscape?() ?? true else { return false }
        exitPresentationMode()
        return true
    }

    private func startPresentationEscapeMonitorsIfNeeded() {
        presentationEscapeMonitorActive = true
        if presentationEscapeGlobalMonitor == nil {
            presentationEscapeGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, !event.isARepeat else { return }
                let modifiers = event.modifierFlags
                    .intersection(.deviceIndependentFlagsMask)
                    .intersection([.command, .option, .control, .shift])
                guard modifiers.isEmpty else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        _ = self?.handlePresentationEscapeEvent(event)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        _ = self?.exitPresentationFromEscapeIfAllowed()
                    }
                }
            }
        }
        if presentationEscapeLocalMonitor == nil {
            presentationEscapeLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.presentationEscapeMonitorActive else { return event }
                self.isHandlingPresentationEscapeCallback = true
                defer { self.isHandlingPresentationEscapeCallback = false }
                return self.handlePresentationEscapeEvent(event) ? nil : event
            }
        }
    }

    private func stopPresentationEscapeMonitors() {
        presentationEscapeMonitorActive = false
        if let presentationEscapeGlobalMonitor {
            NSEvent.removeMonitor(presentationEscapeGlobalMonitor)
            self.presentationEscapeGlobalMonitor = nil
        }
        guard presentationEscapeLocalMonitor != nil else { return }
        if isHandlingPresentationEscapeCallback {
            // Don't remove the local monitor from inside its own callback.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.removePresentationEscapeLocalMonitorIfInactive()
                }
            }
        } else {
            removePresentationEscapeLocalMonitorIfInactive()
        }
    }

    private func removePresentationEscapeLocalMonitorIfInactive() {
        guard !presentationEscapeMonitorActive else { return }
        if let presentationEscapeLocalMonitor {
            NSEvent.removeMonitor(presentationEscapeLocalMonitor)
            self.presentationEscapeLocalMonitor = nil
        }
    }
}

// MARK: - Non-Activating Overlay Controls Container

@MainActor
private final class NonActivatingPiPButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

@MainActor
private final class NonHitTestingPiPBadgeView: NSView {
    private let iconView = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        layer?.borderWidth = 0.75

        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
        iconView.image = NSImage(systemSymbolName: "arrow.down.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        iconView.contentTintColor = .white
        iconView.imageScaling = .scaleNone
        addSubview(iconView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
        iconView.sizeToFit()
        iconView.frame = NSRect(
            x: round((bounds.width - iconView.bounds.width) / 2),
            y: round((bounds.height - iconView.bounds.height) / 2),
            width: iconView.bounds.width,
            height: iconView.bounds.height
        )
    }
}

@MainActor
private final class CameraPiPContainerView: NSView {
    var onPointerInsideChange: ((Bool) -> Void)?
    var onTogglePresentation: (() -> Void)?
    var onExitPresentation: (() -> Void)?

    private let pipView: CameraPiPView
    private var currentShape: CameraShape
    private var isPresentationMode: Bool
    private var canEnterPresentationMode: Bool

    private let expandButton = NonActivatingPiPButton()
    private let resizeHandleBadge = NonHitTestingPiPBadgeView()
    private let exitFullScreenButton = NonActivatingPiPButton()

    var isExitFullScreenButtonVisible: Bool { !exitFullScreenButton.isHidden }
    var isExpandButtonVisible: Bool { !expandButton.isHidden }
    var isResizeHandleVisible: Bool { !resizeHandleBadge.isHidden }

    init(
        pipView: CameraPiPView,
        shape: CameraShape,
        isPresentationMode: Bool,
        canEnterPresentationMode: Bool,
        frame: NSRect
    ) {
        self.pipView = pipView
        self.currentShape = shape
        self.isPresentationMode = isPresentationMode
        self.canEnterPresentationMode = canEnterPresentationMode
        super.init(frame: frame)

        wantsLayer = true
        autoresizingMask = [.width, .height]

        pipView.frame = bounds
        pipView.autoresizingMask = [.width, .height]
        addSubview(pipView)

        setupControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard CameraPiPWindow.isPointInsideVisibleShape(
            local,
            in: bounds.size,
            shape: currentShape,
            isPresentationMode: isPresentationMode
        ) else {
            return nil
        }
        return super.hitTest(point)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        let options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .mouseMoved,
            .activeAlways,
            .inVisibleRect
        ]
        addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        notifyPointerLocation(event)
        super.mouseEntered(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        notifyPointerLocation(event)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        onPointerInsideChange?(false)
        super.mouseExited(with: event)
    }

    private func notifyPointerLocation(_ event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let inside = CameraPiPWindow.isPointInsideVisibleShape(
            local,
            in: bounds.size,
            shape: currentShape,
            isPresentationMode: isPresentationMode
        )
        onPointerInsideChange?(inside)
    }

    func configure(shape: CameraShape, isPresentationMode: Bool, canEnterPresentationMode: Bool) {
        self.currentShape = shape
        self.isPresentationMode = isPresentationMode
        self.canEnterPresentationMode = canEnterPresentationMode
        needsLayout = true
    }

    func updateOverlayControls(
        isPresentationMode: Bool,
        canEnterPresentationMode: Bool,
        showsPiPHoverControls: Bool,
        isPointerInside: Bool
    ) {
        self.isPresentationMode = isPresentationMode
        self.canEnterPresentationMode = canEnterPresentationMode

        exitFullScreenButton.isHidden = !isPresentationMode
        exitFullScreenButton.alphaValue = isPointerInside ? 1.0 : 0.88

        expandButton.isHidden = isPresentationMode || !canEnterPresentationMode || !showsPiPHoverControls
        resizeHandleBadge.isHidden = isPresentationMode || !showsPiPHoverControls
        needsLayout = true
    }

    func triggerTogglePresentation() {
        onTogglePresentation?()
    }

    func triggerExitFullScreen() {
        onExitPresentation?()
    }

    private func setupControls() {
        let expandConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        expandButton.isBordered = false
        expandButton.wantsLayer = true
        expandButton.imagePosition = .imageOnly
        expandButton.image = NSImage(
            systemSymbolName: "arrow.up.left.and.arrow.down.right",
            accessibilityDescription: String(localized: "Enter Full Screen")
        )?.withSymbolConfiguration(expandConfig)
        expandButton.contentTintColor = .white
        expandButton.toolTip = String(localized: "Enter Full Screen")
        expandButton.setAccessibilityLabel(String(localized: "Enter Full Screen"))
        expandButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        expandButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        expandButton.layer?.borderWidth = 0.75
        expandButton.layer?.cornerRadius = 13
        expandButton.target = self
        expandButton.action = #selector(handleExpandClicked)
        expandButton.isHidden = true
        addSubview(expandButton)

        resizeHandleBadge.isHidden = true
        addSubview(resizeHandleBadge)

        let exitConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let exitTitle = String(localized: "Exit Full Screen")
        exitFullScreenButton.isBordered = false
        exitFullScreenButton.wantsLayer = true
        exitFullScreenButton.imagePosition = .imageLeading
        exitFullScreenButton.imageHugsTitle = true
        exitFullScreenButton.image = NSImage(
            systemSymbolName: "arrow.down.right.and.arrow.up.left",
            accessibilityDescription: exitTitle
        )?.withSymbolConfiguration(exitConfig)
        exitFullScreenButton.contentTintColor = .white
        exitFullScreenButton.attributedTitle = NSAttributedString(
            string: " " + exitTitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
        )
        exitFullScreenButton.toolTip = exitTitle
        exitFullScreenButton.setAccessibilityLabel(exitTitle)
        exitFullScreenButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        exitFullScreenButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        exitFullScreenButton.layer?.borderWidth = 0.75
        exitFullScreenButton.target = self
        exitFullScreenButton.action = #selector(handleExitClicked)
        exitFullScreenButton.isHidden = true
        addSubview(exitFullScreenButton)
    }

    override func layout() {
        super.layout()
        pipView.frame = bounds

        let expandSize: CGFloat = 26
        if currentShape == .circle {
            expandButton.frame = NSRect(
                x: round(bounds.midX - expandSize / 2),
                y: max(4, bounds.height - expandSize - 10),
                width: expandSize,
                height: expandSize
            )
        } else {
            expandButton.frame = NSRect(
                x: max(4, bounds.width - expandSize - 8),
                y: max(4, bounds.height - expandSize - 8),
                width: expandSize,
                height: expandSize
            )
        }

        resizeHandleBadge.frame = CameraPiPWindow.resizeHandleRect(in: bounds.size, shape: currentShape)

        let exitFitting = exitFullScreenButton.fittingSize
        let exitHeight: CGFloat = 30
        let exitWidth = max(126, ceil(exitFitting.width) + 24)
        exitFullScreenButton.frame = NSRect(
            x: max(12, bounds.width - exitWidth - 16),
            y: max(12, bounds.height - exitHeight - 16),
            width: exitWidth,
            height: exitHeight
        )
        exitFullScreenButton.layer?.cornerRadius = exitHeight / 2
    }

    @objc private func handleExpandClicked() {
        onTogglePresentation?()
    }

    @objc private func handleExitClicked() {
        onExitPresentation?()
    }
}
