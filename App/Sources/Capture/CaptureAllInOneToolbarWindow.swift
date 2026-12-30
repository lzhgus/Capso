import AnnotationKit
import AppKit
import CaptureKit
import SharedKit
import SwiftUI

/// What one press of Esc does while All-in-One is open.
enum AllInOneEscapeAction: Equatable {
    case commitText
    case closeColorPanel
    /// Another window has the keyboard: let it handle the key.
    case passThrough
    case clearSelection
    case cancelCapture

    static func resolve(
        isEditingText: Bool,
        isColorPanelVisible: Bool,
        isExternalWindowKey: Bool,
        hasSelectedObject: Bool
    ) -> Self {
        if isEditingText { return .commitText }
        if isColorPanelVisible { return .closeColorPanel }
        if isExternalWindowKey { return .passThrough }
        if hasSelectedObject { return .clearSelection }
        return .cancelCapture
    }
}

/// Arrow keys move the selection by 1 pt, or 10 pt with Shift.
enum AllInOneArrowNudge {
    /// `nil` when the key belongs to something else: an annotation, text, or another window.
    static func delta(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isEditingText: Bool,
        hasSelectedObject: Bool,
        isColorPanelVisible: Bool,
        isExternalWindowKey: Bool
    ) -> CGPoint? {
        let modifiers = modifiers.intersection([.command, .shift, .option, .control])
        guard modifiers.isEmpty || modifiers == .shift,
              !isEditingText, !hasSelectedObject, !isColorPanelVisible, !isExternalWindowKey else {
            return nil
        }
        let step: CGFloat = modifiers == .shift ? 10 : 1
        switch keyCode {
        case 123: return CGPoint(x: -step, y: 0)
        case 124: return CGPoint(x: step, y: 0)
        case 125: return CGPoint(x: 0, y: -step)
        case 126: return CGPoint(x: 0, y: step)
        default: return nil
        }
    }
}

/// Coordinates the All-in-One windows: the selection layer, the annotation
/// canvas (frozen captures only) and the single tool panel.
@MainActor
final class CaptureAllInOneToolbarWindow {
    /// Keeps the system color panel above the All-in-One windows.
    static let colorPanelLevel: NSWindow.Level = .screenSaver + 4

    private static let minimumSelectionSize = CGSize(width: 24, height: 24)
    private static let toolbarCornerRadius: CGFloat = 16
    private static let chromeAnimationDuration: TimeInterval = 0.16

    private var selectionOverlayWindow: NSPanel?
    private weak var selectionOverlayView: AllInOneSelectionOverlayView?
    private(set) var toolbarWindow: NSPanel?
    private(set) var annotationOverlay: CaptureAllInOneAnnotationOverlay?
    private var globalEscMonitor: Any?
    private var localEscMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalSelectionMouseMonitor: Any?
    private var localSelectionMouseMonitor: Any?
    private var screenLocalSelectionRect: CGRect
    private let chromeState: CaptureAllInOneChromeState
    private var activePreset: CapturePreset
    private let frozenImage: CGImage?
    private var lastLiveAnnotationUpdateTime: TimeInterval = 0
    private var chromeEdge: ChromeEdge?
    private var chromeAnimationEndTime: TimeInterval = 0

    let screen: NSScreen

    var onPresetChanged: ((CapturePreset) -> Void)?
    var onArea: ((CGRect) -> Void)?
    var onFullscreen: (() -> Void)?
    var onWindow: (() -> Void)?
    var onScrolling: ((CGRect) -> Void)?
    var onTimer: ((CGRect) -> Void)?
    var onOCR: ((CGRect) -> Void)?
    var onRecording: ((CGRect) -> Void)?
    var onCopy: ((CGRect) -> Void)?
    var includeAnnotations = false
    var onCopyRendered: ((AnnotationExport, CGRect) -> Void)?
    var onSave: ((CGRect) -> Void)?
    var onSaveRendered: ((AnnotationExport, CGRect) -> Void)?
    var onPin: ((CGRect) -> Void)?
    var onPinRendered: ((AnnotationExport, CGRect) -> Void)?
    var onOCRRendered: ((AnnotationExport, CGRect) -> Void)?
    /// Returns whether the image was uploaded. The windows stay open until `onUploadFinished`.
    var onUploadRendered: ((AnnotationExport, CGRect) async -> Bool)?
    var onUploadFinished: (() -> Void)?
    var onCancel: (() -> Void)?

    init(
        selectionRect: CGRect,
        screen: NSScreen,
        presets: [CapturePreset],
        activePreset: CapturePreset,
        frozenImage: CGImage? = nil
    ) {
        self.screenLocalSelectionRect = selectionRect.standardized
        self.activePreset = activePreset
        self.frozenImage = frozenImage
        self.chromeState = CaptureAllInOneChromeState(
            presets: presets.isEmpty ? [.freeform] : presets,
            activePreset: activePreset,
            visibleToolCount: CaptureChromeLayout.visibleToolCount(
                availableWidth: CaptureChromeLayout.availableWidth(visibleFrame: screen.visibleFrame),
                totalTools: AnnotationTool.allCases.count
            )
        )
        self.screen = screen
    }

    func show() {
        screenLocalSelectionRect = CaptureSelectionGeometry.move(
            screenLocalSelectionRect,
            by: .zero,
            in: screenLocalBounds
        )
        showSelectionOverlay()
        showAnnotationOverlayIfPossible()
        showToolbar()
        installKeyboardMonitor()
    }

    func close(forRecapture: Bool = false) {
        removeKeyboardMonitor()
        dismissColorPanel()
        if forRecapture {
            annotationOverlay?.session?.autoRedactor.dismissToastImmediately()
        }
        annotationOverlay?.close()
        annotationOverlay = nil
        removeSelectionMouseMonitor()
        toolbarWindow?.close()
        toolbarWindow = nil
        selectionOverlayWindow?.close()
        selectionOverlayWindow = nil
        selectionOverlayView = nil
    }

    private var screenLocalBounds: CGRect {
        CGRect(origin: .zero, size: screen.frame.size)
    }

    private var globalSelectionRect: CGRect {
        CGRect(
            x: screenLocalSelectionRect.origin.x + screen.frame.origin.x,
            y: screenLocalSelectionRect.origin.y + screen.frame.origin.y,
            width: screenLocalSelectionRect.width,
            height: screenLocalSelectionRect.height
        )
    }

    private func showSelectionOverlay() {
        let panel = AllInOnePanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.animationBehavior = .none
        panel.allowsKey = frozenImage == nil
        panel.level = frozenImage == nil ? .screenSaver : .screenSaver + 2
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let overlayView = AllInOneSelectionOverlayView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            selectionRect: screenLocalSelectionRect,
            minSelectionSize: Self.minimumSelectionSize,
            activePreset: activePreset
        )
        overlayView.passesThroughSelectionBody = frozenImage != nil
        overlayView.squareCenterLockShortcut = AppSettings().squareCenterLockShortcut
        overlayView.onSelectionPreviewChanged = { [weak self] selectionRect in
            self?.updateSelection(selectionRect, phase: .live)
        }
        overlayView.onSelectionChanged = { [weak self] selectionRect in
            self?.updateSelection(selectionRect, phase: .final)
        }
        panel.contentView = overlayView

        selectionOverlayView = overlayView
        selectionOverlayWindow = panel
        panel.orderFrontRegardless()
        panel.makeKey()
        installSelectionMouseMonitorIfNeeded()
    }

    private func showToolbar() {
        let placement = chromePlacement()
        chromeEdge = placement.edge
        chromeState.optionsRowAboveMainBar = placement.optionsRowAboveMainBar

        let panel = AllInOnePanel(
            contentRect: placement.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.animationBehavior = .none
        // Clicking a tool must not take the keyboard from the canvas or from
        // text being edited on it.
        panel.allowsKey = annotationOverlay == nil
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = frozenImage == nil ? .screenSaver + 1 : .screenSaver + 3
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let hostingView = AllInOneToolbarHostingView(rootView: CaptureAllInOneChromeView(
            state: chromeState,
            session: annotationOverlay?.session,
            onAction: { [weak self] in self?.perform($0) },
            onPresetSelected: { [weak self] in self?.applyPreset($0) }
        ))
        // The panel size comes from CaptureChromeLayout, never from the content.
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = Self.toolbarCornerRadius
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true
        panel.contentView = hostingView

        toolbarWindow = panel
        panel.orderFrontRegardless()
    }

    private var chromeSize: CGSize {
        guard annotationOverlay != nil else {
            return CGSize(width: CaptureChromeLayout.actionsOnlyBarWidth, height: CaptureChromeLayout.mainBarHeight)
        }
        return CGSize(
            width: CaptureChromeLayout.mainBarWidth(
                visibleTools: chromeState.visibleToolCount,
                totalTools: AnnotationTool.allCases.count
            ),
            height: CaptureChromeLayout.mainBarHeight + CaptureChromeLayout.optionsRowHeight
        )
    }

    private func chromePlacement() -> ChromePlacement {
        CaptureChromeLayout.chromePlacement(
            selection: globalSelectionRect,
            visibleFrame: screen.visibleFrame,
            chromeSize: chromeSize,
            previousEdge: chromeEdge,
            // Clears the size label drawn above the selection.
            aboveGap: 40
        )
    }

    private func perform(_ action: CaptureAllInOneAction) {
        switch action {
        case .area: onArea?(screenLocalSelectionRect)
        case .fullscreen: onFullscreen?()
        case .window: onWindow?()
        case .scrolling: onScrolling?(screenLocalSelectionRect)
        case .timer: onTimer?(screenLocalSelectionRect)
        case .recording: onRecording?(screenLocalSelectionRect)
        case .ocr: performOutput(.ocr)
        case .pin: performOutput(.pin)
        case .upload: performOutput(.upload)
        case .save: performOutput(.save)
        case .copy: performOutput(.copy)
        case .cancel: onCancel?()
        }
    }

    private enum SelectionUpdatePhase {
        case live
        case final
    }

    private func updateSelection(_ selectionRect: CGRect, phase: SelectionUpdatePhase = .final) {
        screenLocalSelectionRect = CaptureSelectionGeometry.move(
            selectionRect.standardized,
            by: .zero,
            in: screenLocalBounds
        )
        let isLive = phase == .live
        layoutChrome(animated: !isLive)
        if shouldRefreshAnnotationOverlay(isLive: isLive) {
            updateAnnotationOverlayIfPossible()
        }
        updateSelectionMouseHandling()
    }

    private func nudgeSelection(by delta: CGPoint) {
        let nudged = CaptureSelectionGeometry.nudge(screenLocalSelectionRect, delta: delta, in: screenLocalBounds)
        guard nudged != screenLocalSelectionRect else { return }
        selectionOverlayView?.setSelectionRect(nudged)
        // No mouse-up follows to catch up a throttled canvas, so refresh it every time.
        lastLiveAnnotationUpdateTime = 0
        updateSelection(nudged, phase: .live)
    }

    private func applyPreset(_ preset: CapturePreset) {
        activePreset = preset
        chromeState.activePreset = preset
        selectionOverlayView?.setActivePreset(preset)

        let fittedRect = fittedSelectionRect(for: preset)
        screenLocalSelectionRect = fittedRect
        selectionOverlayView?.setSelectionRect(fittedRect)
        layoutChrome(animated: true)
        updateAnnotationOverlayIfPossible()
        onPresetChanged?(preset)
    }

    /// Moves the tool panel with the selection. Its size never depends on the
    /// selection, so following a drag only changes the window origin.
    private func layoutChrome(animated: Bool) {
        guard let toolbarWindow else { return }
        let placement = chromePlacement()
        chromeEdge = placement.edge
        if chromeState.optionsRowAboveMainBar != placement.optionsRowAboveMainBar {
            chromeState.optionsRowAboveMainBar = placement.optionsRowAboveMainBar
        }

        let now = ProcessInfo.processInfo.systemUptime
        let isAnimating = now < chromeAnimationEndTime
        guard isAnimating || toolbarWindow.frame != placement.frame else { return }

        let duration = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? Self.chromeAnimationDuration
            : 0
        guard duration > 0 || isAnimating else {
            toolbarWindow.setFrameOrigin(placement.frame.origin)
            return
        }
        // A zero duration replaces a move that is still running, so a drag
        // started right after a preset change isn't overridden by it.
        chromeAnimationEndTime = duration > 0 ? now + duration : 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            toolbarWindow.animator().setFrame(placement.frame, display: true)
        }
    }

    private func showAnnotationOverlayIfPossible() {
        guard let crop = croppedFrozenImage(for: screenLocalSelectionRect) else { return }
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        annotationOverlay = overlay
        overlay.show(sourceImage: crop.image, cropOrigin: crop.origin, selectionRect: screenLocalSelectionRect)
    }

    private func updateAnnotationOverlayIfPossible() {
        guard let crop = croppedFrozenImage(for: screenLocalSelectionRect) else { return }
        annotationOverlay?.update(sourceImage: crop.image, cropOrigin: crop.origin, selectionRect: screenLocalSelectionRect)
    }

    private func shouldRefreshAnnotationOverlay(isLive: Bool) -> Bool {
        guard isLive else {
            lastLiveAnnotationUpdateTime = 0
            return true
        }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLiveAnnotationUpdateTime >= 1.0 / 30.0 else {
            return false
        }
        lastLiveAnnotationUpdateTime = now
        return true
    }

    private func croppedFrozenImage(for selectionRect: CGRect) -> (image: CGImage, origin: CGPoint)? {
        guard let frozenImage else { return nil }
        let cropRect = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: selectionRect,
            screenSize: screen.frame.size,
            imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
        )
        guard !cropRect.isEmpty, let image = frozenImage.cropping(to: cropRect) else { return nil }
        return (image, cropRect.origin)
    }

    private func fittedSelectionRect(for preset: CapturePreset) -> CGRect {
        if let fixedSize = preset.fixedPixelSize {
            return CaptureSelectionGeometry.fixedSize(
                CGSize(width: fixedSize.width, height: fixedSize.height),
                centeredAt: CGPoint(x: screenLocalSelectionRect.midX, y: screenLocalSelectionRect.midY),
                in: screenLocalBounds
            )
        }

        if let ratio = preset.ratio {
            return CaptureSelectionGeometry.fit(
                screenLocalSelectionRect,
                aspectRatio: ratio,
                in: screenLocalBounds,
                minSize: Self.minimumSelectionSize
            )
        }

        return CaptureSelectionGeometry.move(
            screenLocalSelectionRect,
            by: .zero,
            in: screenLocalBounds
        )
    }

    private func performOutput(_ purpose: AllInOneAnnotationSession.RenderPurpose) {
        let onLive: ((CGRect) -> Void)?
        let onRendered: ((AnnotationExport, CGRect) -> Void)?
        switch purpose {
        case .copy: (onLive, onRendered) = (onCopy, onCopyRendered)
        case .save: (onLive, onRendered) = (onSave, onSaveRendered)
        case .pin: (onLive, onRendered) = (onPin, onPinRendered)
        case .ocr: (onLive, onRendered) = (onOCR, onOCRRendered)
        case .upload: return upload()
        }

        guard let annotationOverlay else {
            onLive?(screenLocalSelectionRect)
            return
        }
        annotationOverlay.renderImage(for: purpose, includeAnnotations: includeAnnotations, afterCommit: { [weak self] image in
            guard let self else { return }
            if let image {
                onRendered?(image, self.screenLocalSelectionRect)
            } else if !self.includeAnnotations {
                onLive?(self.screenLocalSelectionRect)
            }
        })
    }

    /// Keeps the annotations on screen until the upload succeeds.
    private func upload() {
        guard let session = annotationOverlay?.session, !session.isUploading else { return }
        session.isUploading = true
        let rect = screenLocalSelectionRect
        session.renderImage(for: .upload, includeAnnotations: includeAnnotations) { [weak self] rendered in
            guard let rendered, let onUploadRendered = self?.onUploadRendered else {
                session.isUploading = false
                return
            }
            Task {
                let uploaded = await onUploadRendered(rendered, rect)
                session.isUploading = false
                guard uploaded, let self, self.annotationOverlay?.session === session,
                      self.screenLocalSelectionRect == rect, !session.isEditingText,
                      // A shape being drawn joins the document only on mouse up.
                      NSEvent.pressedMouseButtons == 0,
                      session.renderedOutputImage(for: .upload)?.hasSamePixels(as: rendered.renderedImage) == true else { return }
                self.onUploadFinished?()
            }
        }
    }

    /// The key window when it isn't one of the All-in-One windows.
    private var externalKeyWindow: NSWindow? {
        guard let keyWindow = NSApp.keyWindow else { return nil }
        let ownWindows = [annotationOverlay?.canvasWindow, selectionOverlayWindow, toolbarWindow]
        return ownWindows.contains { $0 === keyWindow } ? nil : keyWindow
    }

    /// Whether the system color panel was opened from the tool panel. One left
    /// open by an editor window sits below All-in-One and is not ours to close.
    private var isColorPanelVisible: Bool {
        NSColorPanel.sharedColorPanelExists
            && NSColorPanel.shared.isVisible
            && NSColorPanel.shared.level == Self.colorPanelLevel
    }

    private func dismissColorPanel() {
        guard NSColorPanel.sharedColorPanelExists else { return }
        let panel = NSColorPanel.shared
        guard panel.level == Self.colorPanelLevel else { return }
        panel.setTarget(nil)
        panel.setAction(nil)
        // Other editors use this same panel. Suppress only our dismissal.
        let animation = panel.animationBehavior
        panel.animationBehavior = .none
        panel.close()
        panel.animationBehavior = animation
        panel.level = .floating
    }

    private func installKeyboardMonitor() {
        globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor in _ = self?.handleEscape() }
        }
        localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            self?.handleKeyboardEvent(event)
        }
        // The toolbar panel can be key while the selection is being dragged, so
        // route flags changes to the selection view here too. Double delivery
        // (view + monitor) is a no-op.
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.selectionOverlayView?.handleFlagsChanged(event)
            return event
        }
    }

    private func removeKeyboardMonitor() {
        if let globalEscMonitor {
            NSEvent.removeMonitor(globalEscMonitor)
            self.globalEscMonitor = nil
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

    /// Returns `false` when the key belongs to another window.
    private func handleEscape() -> Bool {
        let action = AllInOneEscapeAction.resolve(
            isEditingText: annotationOverlay?.isEditingText == true,
            // Checked apart from the key window: the color panel may not become
            // key when it opens while another app is active.
            isColorPanelVisible: isColorPanelVisible,
            isExternalWindowKey: externalKeyWindow != nil,
            hasSelectedObject: annotationOverlay?.hasSelectedObject == true
        )
        switch action {
        case .commitText: annotationOverlay?.commitTextEditing()
        case .closeColorPanel:
            dismissColorPanel()
            annotationOverlay?.focusCanvas()
        case .passThrough: return false
        case .clearSelection: annotationOverlay?.clearSelection()
        case .cancelCapture: onCancel?()
        }
        return true
    }

    private func handleKeyboardEvent(_ event: NSEvent) -> NSEvent? {
        if event.keyCode == 53 {
            // The text view commits on Esc itself, after any input-method composition.
            guard event.type == .keyDown, annotationOverlay?.isTextViewFocused != true else { return event }
            // Holding Esc must not run through every step and cancel the capture.
            if event.isARepeat, externalKeyWindow == nil { return nil }
            return handleEscape() ? nil : event
        }
        // Typing in another window, e.g. a HEX value in the color panel.
        if externalKeyWindow?.firstResponder is NSText { return event }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if let selectionOverlayView, annotationOverlay?.isTextViewFocused != true {
            if let canvas = annotationOverlay?.canvasWindow?.firstResponder as? AnnotationCanvasNSView,
               event.keyCode == canvas.squareCenterLockShortcut.keyCode,
               event.type == .keyUp || modifiers == .shift {
                if event.isARepeat { return nil }
                if !selectionOverlayView.isCreateDrag, canvas.handleCenterLockKeyEvent(event) { return nil }
            }
            if selectionOverlayView.handleCenterLockKeyEvent(event) { return nil }
        }
        if event.keyCode == 49, let selectionOverlayView {
            let held = event.type == .keyDown
                && annotationOverlay?.isEditingText != true
                && modifiers.isEmpty
            guard held || selectionOverlayView.isSpaceHeld else { return event }
            selectionOverlayView.isSpaceHeld = held
            updateSelectionMouseHandling()
            return nil
        }
        guard event.type == .keyDown else { return event }

        if let delta = AllInOneArrowNudge.delta(
            keyCode: event.keyCode,
            modifiers: modifiers,
            isEditingText: annotationOverlay?.isEditingText == true || annotationOverlay?.isTextViewFocused == true,
            hasSelectedObject: annotationOverlay?.hasSelectedObject == true,
            isColorPanelVisible: isColorPanelVisible,
            isExternalWindowKey: externalKeyWindow != nil
        ) {
            nudgeSelection(by: delta)
            return nil
        }

        if modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
            guard let annotationOverlay, !annotationOverlay.isEditingText else { return event }
            performOutput(.copy)
            return nil
        }

        if modifiers == [.command, .shift], event.keyCode == 8 {
            if event.isInjectedCopyShortcut { return nil }
            performOutput(.copy)
            return nil
        }

        guard modifiers.contains(.command) else { return event }

        // Prefer annotation-object clipboard when a canvas object is selected.
        // ⌘C returns false when nothing is selected so we can fall back below.
        if annotationOverlay?.performAnnotationClipboardShortcut(with: event) == true {
            return nil
        }

        guard modifiers == .command else { return event }

        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c":
            if event.isInjectedCopyShortcut { return nil }
            // Fall back to copy-image-and-close when no annotation object is
            // selected. While editing text, leave ⌘C to the native text field.
            if annotationOverlay?.isEditingText == true {
                return event
            }
            performOutput(.copy)
            return nil
        case "s":
            performOutput(.save)
            return nil
        case "p":
            performOutput(.pin)
            return nil
        case "u" where annotationOverlay != nil:
            performOutput(.upload)
            return nil
        default:
            return event
        }
    }

    private func installSelectionMouseMonitorIfNeeded() {
        guard frozenImage != nil else { return }

        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        globalSelectionMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            Task { @MainActor in self?.updateSelectionMouseHandling() }
        }
        localSelectionMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.updateSelectionMouseHandling()
            return event
        }
        updateSelectionMouseHandling()
    }

    private func removeSelectionMouseMonitor() {
        if let globalSelectionMouseMonitor {
            NSEvent.removeMonitor(globalSelectionMouseMonitor)
            self.globalSelectionMouseMonitor = nil
        }
        if let localSelectionMouseMonitor {
            NSEvent.removeMonitor(localSelectionMouseMonitor)
            self.localSelectionMouseMonitor = nil
        }
    }

    private func updateSelectionMouseHandling() {
        guard frozenImage != nil,
              let selectionOverlayWindow,
              let selectionOverlayView else {
            return
        }

        let mouseLocation = NSEvent.mouseLocation
        let screenLocalPoint = CGPoint(
            x: mouseLocation.x - screen.frame.minX,
            y: mouseLocation.y - screen.frame.minY
        )
        selectionOverlayWindow.ignoresMouseEvents = !selectionOverlayView.wantsMouseEvents(at: screenLocalPoint)
    }
}

private final class AllInOnePanel: NSPanel {
    /// Off while an annotation canvas is open, which then keeps the keyboard.
    var allowsKey = true

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { allowsKey }
}

private final class AllInOneToolbarHostingView<Content: View>: NSHostingView<Content> {
    // The panel isn't key, so every click is a first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .arrow)
    }

    override func mouseMoved(with event: NSEvent) {
        NSCursor.arrow.set()
        super.mouseMoved(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.arrow.set()
        super.mouseEntered(with: event)
    }
}
