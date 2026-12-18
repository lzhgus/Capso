import AppKit
import CaptureKit
import Observation
import SharedKit
import SwiftUI

@MainActor
final class CaptureAllInOneToolbarWindow {
    private static let minimumSelectionSize = CGSize(width: 24, height: 24)
    private static let toolbarCornerRadius: CGFloat = 16

    private(set) var selectionOverlayWindow: NSPanel?
    private weak var selectionOverlayView: AllInOneSelectionOverlayView?
    private(set) var toolbarWindow: NSPanel?
    private(set) var annotationOverlay: CaptureAllInOneAnnotationOverlay?
    private var globalEscMonitor: Any?
    private var localEscMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalSelectionMouseMonitor: Any?
    private var localSelectionMouseMonitor: Any?
    private var screenLocalSelectionRect: CGRect
    private let toolbarState: CaptureAllInOneToolbarState
    private let presets: [CapturePreset]
    private var activePreset: CapturePreset
    private let frozenImage: CGImage?
    private var lastLiveAnnotationUpdateTime: TimeInterval = 0

    let screen: NSScreen

    var onPresetChanged: ((CapturePreset) -> Void)?
    var onArea: ((CGRect) -> Void)?
    enum LongCapture { case scrolling, subtitles }
    enum ImageAction { case translate, share }
    var onImageAction: ((ImageAction, CGImage?, CGRect) -> Void)?
    var canShareToCloud = false
    var onWindow: (() -> Void)?
    var onScrolling: ((CGRect) -> Void)?
    var onSubtitles: ((CGRect) -> Void)?
    var onTimer: ((CGRect) -> Void)?
    var onOCR: ((CGRect) -> Void)?
    var onRecording: ((CGRect) -> Void)?
    var onAnnotate: ((CGRect) -> Void)?
    var onCopy: ((CGRect) -> Void)?
    var onCopyRendered: ((CGImage, CGRect) -> Void)?
    var onSave: ((CGRect) -> Void)?
    var onSaveRendered: ((CGImage, CGRect) -> Void)?
    var onPin: ((CGRect) -> Void)?
    var onPinRendered: ((CGImage, CGRect) -> Void)?
    var onOCRRendered: ((CGImage, CGRect) -> Void)?
    var onCancel: (() -> Void)?

    init(
        selectionRect: CGRect,
        screen: NSScreen,
        presets: [CapturePreset],
        activePreset: CapturePreset,
        frozenImage: CGImage? = nil
    ) {
        let visiblePresets = presets.isEmpty ? [.freeform] : presets
        self.screenLocalSelectionRect = selectionRect.standardized
        self.presets = visiblePresets
        self.activePreset = activePreset
        self.frozenImage = frozenImage
        self.toolbarState = CaptureAllInOneToolbarState(
            selectionRect: selectionRect.standardized,
            presets: visiblePresets,
            activePreset: activePreset
        )
        self.screen = screen
    }

    func show() {
        screenLocalSelectionRect = CaptureSelectionGeometry.move(
            screenLocalSelectionRect,
            by: .zero,
            in: screenLocalBounds
        )
        updateToolbarState()

        showSelectionOverlay()
        if frozenImage == nil {
            showToolbar()
        }
        showAnnotationOverlayIfPossible()
        installKeyboardMonitor()
    }

    func close() {
        removeKeyboardMonitor()
        annotationOverlay?.close()
        annotationOverlay = nil
        removeSelectionMouseMonitor()
        toolbarWindow?.close()
        // Clear hosted SwiftUI views immediately so view-owned monitors tear down before panel deallocation.
        toolbarWindow?.contentView = nil
        toolbarWindow = nil
        selectionOverlayWindow?.close()
        selectionOverlayWindow?.contentView = nil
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
        panel.onEscape = { [weak self] in self?.onCancel?() }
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
        // Start idle (no tool selected): dragging inside moves the selection directly.
        // Switches to pass-through once the user activates any annotation tool.
        overlayView.passesThroughSelectionBody = false
        overlayView.squareCenterLockShortcut = AppSettings().squareCenterLockShortcut
        overlayView.onSelectionPreviewChanged = { [weak self] selectionRect in
            self?.updateSelection(selectionRect, phase: .live)
        }
        overlayView.onSelectionChanged = { [weak self] selectionRect in
            self?.updateSelection(selectionRect, phase: .final)
        }
        overlayView.onDoubleClickSelection = { [weak self] in
            guard let self, self.frozenImage != nil else { return }
            self.performCopyAction()
        }
        overlayView.onCancel = { [weak self] in
            self?.onCancel?()
        }
        panel.contentView = overlayView

        selectionOverlayView = overlayView
        selectionOverlayWindow = panel
        panel.orderFrontRegardless()
        panel.makeKey()
        installSelectionMouseMonitorIfNeeded()
    }

    private func showToolbar() {
        let panel = AllInOnePanel(
            contentRect: toolbarFrame(for: globalSelectionRect),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.onEscape = { [weak self] in self?.onCancel?() }
        panel.level = frozenImage == nil ? .screenSaver + 1 : .screenSaver + 3
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        panel.acceptsMouseMovedEvents = true

        let hostingView = AllInOneToolbarHostingView(rootView: CaptureAllInOneToolbarView(
            state: toolbarState,
            isSideRail: frozenImage != nil,
            onArea: { [weak self] in
                guard let self else { return }
                self.onArea?(self.screenLocalSelectionRect)
            },
            onFullscreen: { [weak self] in self?.selectFullScreen() },
            onWindow: { [weak self] in self?.onWindow?() },
            canCaptureSubtitles: onSubtitles != nil,
            canShareToCloud: canShareToCloud,
            canRecordSelection: onRecording != nil,
            onLongCapture: { [weak self] mode in self?.startLongCapture(mode) },
            onImageAction: { [weak self] action in self?.performImageAction(action) },
            onTimer: { [weak self] in
                guard let self else { return }
                self.onTimer?(self.screenLocalSelectionRect)
            },
            onOCR: { [weak self] in
                guard let self else { return }
                if let annotationOverlay = self.annotationOverlay {
                    annotationOverlay.renderImage(afterCommit: { [weak self] rendered in
                        guard let self else { return }
                        if let rendered {
                            self.onOCRRendered?(rendered, self.screenLocalSelectionRect)
                        } else {
                            self.onOCR?(self.screenLocalSelectionRect)
                        }
                    })
                } else {
                    self.onOCR?(self.screenLocalSelectionRect)
                }
            },
            onRecording: { [weak self] in
                guard let self else { return }
                self.onRecording?(self.screenLocalSelectionRect)
            },
            onAnnotate: { [weak self] in
                guard let self else { return }
                self.onAnnotate?(self.screenLocalSelectionRect)
            },
            onCopy: { [weak self] in self?.performCopyAction() },
            onSave: { [weak self] in self?.performSaveAction() },
            onPin: { [weak self] in self?.performPinAction() },
            onPresetSelected: { [weak self] preset in
                self?.applyPreset(preset)
            },
            onCancel: { [weak self] in self?.onCancel?() }
        ))
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = Self.toolbarCornerRadius
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true
        panel.contentView = hostingView

        toolbarWindow = panel
        panel.orderFrontRegardless()
    }

    private func toolbarFrame(for selectionRect: CGRect) -> CGRect {
        if frozenImage != nil {
            return sideRailFrame(for: selectionRect)
        }

        let margin: CGFloat = 12
        let gap: CGFloat = 12
        let toolbarWidth = min(660, screen.visibleFrame.width - margin * 2)
        let toolbarHeight: CGFloat = 78

        let minX = screen.visibleFrame.minX + margin
        let maxX = screen.visibleFrame.maxX - toolbarWidth - margin
        let x = min(max(selectionRect.midX - toolbarWidth / 2, minX), maxX)

        let belowY = selectionRect.minY - toolbarHeight - gap
        let aboveY = selectionRect.maxY + gap
        let y: CGFloat
        if belowY >= screen.visibleFrame.minY + margin {
            y = belowY
        } else if aboveY + toolbarHeight <= screen.visibleFrame.maxY - margin {
            y = aboveY
        } else {
            y = max(screen.visibleFrame.minY + margin, selectionRect.minY + margin)
        }

        return CGRect(x: x, y: y, width: toolbarWidth, height: toolbarHeight)
    }

    private func sideRailFrame(for selectionRect: CGRect) -> CGRect {
        let margin: CGFloat = 12
        let gap: CGFloat = 10
        let toolbarWidth: CGFloat = 84
        let toolbarHeight = min(toolbarState.preferredRailHeight, screen.visibleFrame.height - margin * 2)

        let preferredRightX = selectionRect.maxX + gap
        let preferredLeftX = selectionRect.minX - toolbarWidth - gap
        let x: CGFloat
        if preferredRightX + toolbarWidth <= screen.visibleFrame.maxX - margin {
            x = preferredRightX
        } else if preferredLeftX >= screen.visibleFrame.minX + margin {
            x = preferredLeftX
        } else {
            x = screen.visibleFrame.maxX - toolbarWidth - margin
        }

        let y = min(
            max(selectionRect.midY - toolbarHeight / 2, screen.visibleFrame.minY + margin),
            screen.visibleFrame.maxY - toolbarHeight - margin
        )

        return CGRect(x: x, y: y, width: toolbarWidth, height: toolbarHeight)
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
        updateToolbarState()
        let isLive = phase == .live
        layoutChrome(animated: !isLive)
        if shouldRefreshAnnotationOverlay(isLive: isLive) {
            updateAnnotationOverlayIfPossible(isLive: isLive)
        }
        updateSelectionMouseHandling()
    }

    private func updateToolbarState() {
        toolbarState.width = max(1, Int(screenLocalSelectionRect.width.rounded()))
        toolbarState.height = max(1, Int(screenLocalSelectionRect.height.rounded()))
    }

    func selectFullScreen() {
        activePreset = .freeform
        toolbarState.activePreset = .freeform
        selectionOverlayView?.setActivePreset(.freeform)
        selectionOverlayView?.setSelectionRect(screenLocalBounds)
        updateSelection(screenLocalBounds)
    }

    func startLongCapture(_ mode: LongCapture) {
        switch mode {
        case .scrolling: onScrolling?(screenLocalSelectionRect)
        case .subtitles: onSubtitles?(screenLocalSelectionRect)
        }
    }

    private func performImageAction(_ action: ImageAction) {
        let rect = screenLocalSelectionRect
        guard let annotationOverlay else {
            onImageAction?(action, nil, rect)
            return
        }
        annotationOverlay.renderImage { [weak self] image in
            // Never share the unredacted original if rendering annotations failed.
            guard let image else { NSSound.beep(); return }
            self?.onImageAction?(action, image, rect)
        }
    }

    private func applyPreset(_ preset: CapturePreset) {
        activePreset = preset
        toolbarState.activePreset = preset
        selectionOverlayView?.setActivePreset(preset)

        let fittedRect = fittedSelectionRect(for: preset)
        screenLocalSelectionRect = fittedRect
        selectionOverlayView?.setSelectionRect(fittedRect)
        updateToolbarState()
        annotationOverlay?.updateActions(makeUnifiedToolbarActions())
        layoutChrome(animated: true)
        updateAnnotationOverlayIfPossible(isLive: false)
        onPresetChanged?(preset)
    }

    private func layoutChrome(animated: Bool) {
        let frame = toolbarFrame(for: globalSelectionRect)
        if animated {
            toolbarWindow?.setFrame(frame, display: true, animate: true)
        } else {
            toolbarWindow?.setFrame(frame, display: true)
        }
        annotationOverlay?.repositionToolbar(
            selectionRect: screenLocalSelectionRect,
            avoidingFrame: toolbarWindow?.frame,
            animated: animated
        )
    }

    func owns(window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window === selectionOverlayWindow
            || window === toolbarWindow
            || annotationOverlay?.owns(window: window) == true
    }

    private func makeUnifiedToolbarActions() -> CaptureAllInOneToolbarActions {
        CaptureAllInOneToolbarActions(
            presets: presets,
            activePreset: activePreset,
            canCaptureSubtitles: onSubtitles != nil,
            canShareToCloud: canShareToCloud,
            canRecordSelection: onRecording != nil,
            onLongCapture: { [weak self] mode in self?.startLongCapture(mode) },
            onOCR: { [weak self] in
                guard let self else { return }
                if let annotationOverlay = self.annotationOverlay {
                    annotationOverlay.renderImage(afterCommit: { [weak self] rendered in
                        guard let self else { return }
                        if let rendered {
                            self.onOCRRendered?(rendered, self.screenLocalSelectionRect)
                        } else {
                            self.onOCR?(self.screenLocalSelectionRect)
                        }
                    })
                } else {
                    self.onOCR?(self.screenLocalSelectionRect)
                }
            },
            onImageAction: { [weak self] action in self?.performImageAction(action) },
            onTimer: { [weak self] in
                guard let self else { return }
                self.onTimer?(self.screenLocalSelectionRect)
            },
            onRecording: { [weak self] in
                guard let self else { return }
                self.onRecording?(self.screenLocalSelectionRect)
            },
            onFullscreen: { [weak self] in self?.selectFullScreen() },
            onWindow: { [weak self] in self?.onWindow?() },
            onArea: { [weak self] in
                guard let self else { return }
                self.onArea?(self.screenLocalSelectionRect)
            },
            onPresetSelected: { [weak self] preset in
                self?.applyPreset(preset)
            },
            onPin: { [weak self] in self?.performPinAction() },
            onSave: { [weak self] in self?.performSaveAction() },
            onCopy: { [weak self] in self?.performCopyAction() },
            onCancel: { [weak self] in self?.onCancel?() }
        )
    }

    private func makeAnnotationOverlay() -> CaptureAllInOneAnnotationOverlay {
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        overlay.additionalShortcutWindowCheck = { [weak self] window in
            guard let self else { return false }
            return window === self.selectionOverlayWindow || window === self.toolbarWindow
        }
        overlay.onActiveToolChanged = { [weak self] activeTool in
            guard let self else { return }
            self.selectionOverlayView?.passesThroughSelectionBody = (activeTool != nil)
            self.updateSelectionMouseHandling()
        }
        return overlay
    }

    private func showAnnotationOverlayIfPossible() {
        guard let sourceImage = croppedFrozenImage(for: screenLocalSelectionRect) else { return }
        let overlay = makeAnnotationOverlay()
        annotationOverlay = overlay
        overlay.show(
            sourceImage: sourceImage,
            selectionRect: screenLocalSelectionRect,
            avoidingFrame: toolbarWindow?.frame,
            actions: makeUnifiedToolbarActions()
        )
        selectionOverlayView?.passesThroughSelectionBody = overlay.isAnnotationActive
        updateSelectionMouseHandling()
    }

    private func updateAnnotationOverlayIfPossible(isLive: Bool) {
        guard let sourceImage = croppedFrozenImage(for: screenLocalSelectionRect) else { return }
        if annotationOverlay == nil {
            let overlay = makeAnnotationOverlay()
            annotationOverlay = overlay
            overlay.show(
                sourceImage: sourceImage,
                selectionRect: screenLocalSelectionRect,
                avoidingFrame: toolbarWindow?.frame,
                actions: makeUnifiedToolbarActions()
            )
            selectionOverlayView?.passesThroughSelectionBody = overlay.isAnnotationActive
            updateSelectionMouseHandling()
        } else {
            annotationOverlay?.update(
                sourceImage: sourceImage,
                selectionRect: screenLocalSelectionRect,
                avoidingFrame: toolbarWindow?.frame,
                isLive: isLive,
                actions: makeUnifiedToolbarActions()
            )
        }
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

    private func croppedFrozenImage(for selectionRect: CGRect) -> CGImage? {
        guard let frozenImage else { return nil }
        let cropRect = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: selectionRect,
            screenSize: screen.frame.size,
            imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
        )
        guard !cropRect.isEmpty else { return nil }
        return frozenImage.cropping(to: cropRect)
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

    private func performRenderedAction(
        rendered: ((CGImage, CGRect) -> Void)?,
        fallback: ((CGRect) -> Void)?
    ) {
        if let annotationOverlay {
            annotationOverlay.renderImage(afterCommit: { [weak self] image in
                guard let self else { return }
                if let image {
                    rendered?(image, self.screenLocalSelectionRect)
                } else {
                    fallback?(self.screenLocalSelectionRect)
                }
            })
        } else {
            fallback?(screenLocalSelectionRect)
        }
    }

    private func performCopyAction() {
        performRenderedAction(rendered: onCopyRendered, fallback: onCopy)
    }

    private func performSaveAction() {
        performRenderedAction(rendered: onSaveRendered, fallback: onSave)
    }

    private func performPinAction() {
        performRenderedAction(rendered: onPinRendered, fallback: onPin)
    }

    private func installKeyboardMonitor() {
        globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor in self?.onCancel?() }
        }
        localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyboardEvent(event)
        }
        // The toolbar panel can be key while the selection is being dragged, so
        // route flags changes to the selection view here too. Double delivery
        // (view + monitor) is a no-op.
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self, self.owns(window: event.window) else { return event }
            self.selectionOverlayView?.handleFlagsChanged(event)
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

    private func handleKeyboardEvent(_ event: NSEvent) -> NSEvent? {
        guard owns(window: event.window) else { return event }
        if selectionOverlayView?.handleCenterLockKeyEvent(event) == true {
            return nil
        }
        if event.keyCode == 49, let selectionOverlayView {
            let held = event.type == .keyDown
                && annotationOverlay?.isEditingText != true
                && event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty
            guard held || selectionOverlayView.isSpaceHeld else { return event }
            selectionOverlayView.isSpaceHeld = held
            updateSelectionMouseHandling()
            return nil
        }
        guard event.type == .keyDown else { return event }
        if event.keyCode == 53 {
            if annotationOverlay?.isEditingText == true {
                if NSApp.keyWindow?.firstResponder is NSTextView {
                    return event
                }
                annotationOverlay?.commitTextEditing()
                return nil
            }
            onCancel?()
            return nil
        }

        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])

        if modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
            guard let annotationOverlay, !annotationOverlay.isEditingText else { return event }
            performCopyAction()
            return nil
        }

        if modifiers == [.command, .shift], event.keyCode == 8 {
            if event.isInjectedCopyShortcut { return nil }
            performCopyAction()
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
            performCopyAction()
            return nil
        case "s":
            performSaveAction()
            return nil
        case "p":
            performPinAction()
            return nil
        default:
            return event
        }
    }

    private func installSelectionMouseMonitorIfNeeded() {
        guard frozenImage != nil else { return }

        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        globalSelectionMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.updateSelectionMouseHandling()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.updateSelectionMouseHandling()
                }
            }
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
        let shouldIgnore = !selectionOverlayView.wantsMouseEvents(at: screenLocalPoint)
        if selectionOverlayWindow.ignoresMouseEvents != shouldIgnore {
            selectionOverlayWindow.ignoresMouseEvents = shouldIgnore
        }
    }
}

private final class AllInOnePanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 53 else {
            super.keyDown(with: event)
            return
        }

        onEscape?()
    }
}

private final class AllInOneToolbarHostingView<Content: View>: NSHostingView<Content> {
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

@MainActor
@Observable
private final class CaptureAllInOneToolbarState {
    var width: Int
    var height: Int
    let presets: [CapturePreset]
    var activePreset: CapturePreset
    private static let railVerticalPadding: CGFloat = 20
    private static let railButtonCount: CGFloat = 7
    private static let railButtonHeight: CGFloat = 38
    private static let railDividerHeight: CGFloat = 5
    private static let railGapCount: CGFloat = 7
    private static let railGapSpacing: CGFloat = 7

    var preferredRailHeight: CGFloat {
        // Long capture, OCR, More, four utility buttons and one divider.
        Self.railVerticalPadding
            + Self.railButtonCount * Self.railButtonHeight
            + Self.railDividerHeight
            + Self.railGapCount * Self.railGapSpacing
    }

    init(selectionRect: CGRect, presets: [CapturePreset], activePreset: CapturePreset) {
        self.width = max(1, Int(selectionRect.width.rounded()))
        self.height = max(1, Int(selectionRect.height.rounded()))
        self.presets = presets
        self.activePreset = activePreset
    }
}

private struct CaptureAllInOneToolbarView: View {
    private enum ModeAction { case ocr, longCapture, more }

    private enum UtilityAction: Hashable {
        case annotate, copy, save, pin, cancel
    }

    let state: CaptureAllInOneToolbarState
    let isSideRail: Bool
    let onArea: () -> Void
    let onFullscreen: () -> Void
    let onWindow: () -> Void
    let canCaptureSubtitles: Bool
    let canShareToCloud: Bool
    let canRecordSelection: Bool
    let onLongCapture: (CaptureAllInOneToolbarWindow.LongCapture) -> Void
    let onImageAction: (CaptureAllInOneToolbarWindow.ImageAction) -> Void
    let onTimer: () -> Void
    let onOCR: () -> Void
    let onRecording: () -> Void
    let onAnnotate: () -> Void
    let onCopy: () -> Void
    let onSave: () -> Void
    let onPin: () -> Void
    let onPresetSelected: (CapturePreset) -> Void
    let onCancel: () -> Void

    @State private var hoveredMode: ModeAction?
    @State private var hoveredUtility: UtilityAction?

    var body: some View {
        if isSideRail {
            sideRail
        } else {
            horizontalBar
        }
    }

    private var horizontalBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 3) {
                iconButton("pencil.tip", kind: .annotate, help: "Annotate", action: onAnnotate)
                selectionActions
            }

            divider

            HStack(spacing: 8) {
                dimensionPill
                presetMenu
                iconButton("doc.on.doc", kind: .copy, help: "Copy Image and Close", action: onCopy)
                iconButton("square.and.arrow.down", kind: .save, help: "Save selected area", action: onSave)
                iconButton("pin", kind: .pin, help: "Pin selected area", action: onPin)
                iconButton("xmark", kind: .cancel, help: "Cancel", action: onCancel)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(toolbarBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 0.5)
        )
        .environment(\.colorScheme, .dark)
        .focusEffectDisabled()
        .onHover { hovering in
            if hovering {
                NSCursor.arrow.set()
            }
        }
    }

    private var sideRail: some View {
        VStack(spacing: 7) {
            selectionActions
            railDivider
            railIconButton("doc.on.doc", kind: .copy, help: "Copy Image and Close", label: String(localized: "Copy"), action: onCopy)
            railIconButton("square.and.arrow.down", kind: .save, help: "Save selected area", label: String(localized: "Save"), action: onSave)
            railIconButton("pin", kind: .pin, help: "Pin selected area", label: String(localized: "Pin"), action: onPin)
            railIconButton("xmark", kind: .cancel, help: "Cancel", label: String(localized: "Close"), action: onCancel)

        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(toolbarBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 0.5)
        )
        .environment(\.colorScheme, .dark)
        .focusEffectDisabled()
        .onHover { hovering in
            if hovering {
                NSCursor.arrow.set()
            }
        }
    }

    private var toolbarBackground: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(.thinMaterial)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.13))
            .frame(width: 1, height: 44)
    }

    private var railDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.13))
            .frame(width: 42, height: 1)
            .padding(.vertical, 2)
    }

    private var presetMenu: some View {
        Menu {
            ForEach(state.presets) { preset in
                Button {
                    onPresetSelected(preset)
                } label: {
                    if preset == state.activePreset {
                        Label {
                            Text(localizedPresetDisplayName(preset))
                        } icon: {
                            Image(systemName: "checkmark")
                        }
                    } else {
                        Text(localizedPresetDisplayName(preset))
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(presetLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.white)
            .frame(width: 74, height: 36)
            .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
            )
        }
        .menuStyle(.borderlessButton)
        .help("Capture preset")
    }

    private var presetLabel: String {
        switch state.activePreset {
        case .freeform:
            return String(localized: "Free")
        case .aspectRatio(let width, let height, _):
            return "\(width):\(height)"
        case .fixedSize(let width, let height, let name):
            return name ?? "\(width)x\(height)"
        }
    }

    private func localizedPresetDisplayName(_ preset: CapturePreset) -> String {
        switch preset {
        case .freeform:
            return String(localized: "Free")
        case .aspectRatio(let width, let height, let name):
            let ratio = "\(width):\(height)"
            if let name {
                return "\(ratio) (\(localizedPresetName(name)))"
            }
            return ratio
        case .fixedSize(let width, let height, let name):
            let size = "\(width) x \(height)"
            if let name {
                return "\(size) (\(localizedPresetName(name)))"
            }
            return size
        }
    }

    private func localizedPresetName(_ name: String) -> String {
        switch name {
        case "Square":
            return String(localized: "Square")
        default:
            return name
        }
    }

    private var dimensionPill: some View {
        Text("\(state.width) x \(state.height)")
        .font(.system(size: 14, weight: .semibold, design: .monospaced))
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.82)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 12)
        .frame(minWidth: 116, minHeight: 36)
        .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
        )
        .help("Selected area size")
    }

    @ViewBuilder
    private var selectionActions: some View {
        Menu {
            Button("Scrolling Capture", systemImage: "arrow.down.to.line.compact") { onLongCapture(.scrolling) }
            Button("Subtitle Capture", systemImage: "captions.bubble") { onLongCapture(.subtitles) }
                .disabled(!canCaptureSubtitles)
        } label: {
            actionLabel(.longCapture, icon: "arrow.up.and.down.square", title: "Long Capture")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hoveredMode = $0 ? .longCapture : nil }
        .help("Long Capture")

        Button(action: onOCR) {
            actionLabel(.ocr, icon: "text.viewfinder", title: "OCR")
        }
        .buttonStyle(.plain)
        .onHover { hoveredMode = $0 ? .ocr : nil }
        .help("Capture Text (OCR)")

        Menu {
            Button("Translate", systemImage: "character.bubble") { onImageAction(.translate) }
            Button("Share to Cloud", systemImage: "icloud.and.arrow.up") { onImageAction(.share) }
                .disabled(!canShareToCloud)
                .help(canShareToCloud ? "Share to Cloud" : "Cloud Share is not configured.")
            Button("Self-Timer", systemImage: "timer", action: onTimer)
            Button("Record Selection", systemImage: "video", action: onRecording)
                .disabled(!canRecordSelection)
            Divider()
            Button("Select Full Screen", systemImage: "display", action: onFullscreen)
            Button("Capture Window", systemImage: "macwindow", action: onWindow)
            Button("Change Area", systemImage: "viewfinder", action: onArea)
            if isSideRail, state.presets.count > 1 {
                Menu("Capture preset") {
                    ForEach(state.presets) { preset in
                        Button { onPresetSelected(preset) } label: {
                            if preset == state.activePreset {
                                Label(localizedPresetDisplayName(preset), systemImage: "checkmark")
                            } else {
                                Text(localizedPresetDisplayName(preset))
                            }
                        }
                    }
                }
            }
        } label: {
            actionLabel(.more, icon: "ellipsis", title: "More")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hoveredMode = $0 ? .more : nil }
        .help("More actions")
    }

    private func actionLabel(_ kind: ModeAction, icon: String, title: LocalizedStringKey) -> some View {
        VStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .frame(height: 17)
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .allowsTightening(true)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(.white)
        .frame(width: isSideRail ? 68 : 72, height: isSideRail ? 38 : 50)
        .background(hoveredMode == kind ? Color.white.opacity(0.16) : .clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
    }

    private func iconButton(
        _ systemName: String,
        kind: UtilityAction,
        help: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(utilityBackground(kind), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
                )
                .overlay(alignment: .topTrailing) {
                    if hoveredUtility == kind, let shortcut = utilityShortcut(for: kind) {
                        UtilityShortcutBadge(text: shortcut)
                            .offset(x: 5, y: -5)
                            .transition(.opacity)
                    }
                }
        }
        .buttonStyle(.plain)
        .onHover { hoveredUtility = $0 ? kind : nil }
        .help(utilityHelp(for: kind, fallback: help))
    }

    private func railIconButton(
        _ systemName: String,
        kind: UtilityAction,
        help: LocalizedStringKey,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: hoveredUtility == kind ? 1 : 0) {
                Image(systemName: systemName)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(height: hoveredUtility == kind ? 17 : 38)

                if hoveredUtility == kind {
                    Text(label)
                        .font(.system(size: 8.5, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.68)
                        .transition(.opacity)
                }
            }
            .foregroundStyle(.white)
            .frame(width: 60, height: 38)
            .background(utilityBackground(kind), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
            )
            .overlay(alignment: .topTrailing) {
                if hoveredUtility == kind, let shortcut = utilityShortcut(for: kind) {
                    UtilityShortcutBadge(text: shortcut)
                        .offset(x: 5, y: -5)
                        .transition(.opacity)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hoveredUtility = $0 ? kind : nil }
        .help(utilityHelp(for: kind, fallback: help))
    }

    private func utilityBackground(_ kind: UtilityAction) -> Color {
        hoveredUtility == kind ? Color.white.opacity(0.18) : Color.white.opacity(0.11)
    }

    private func utilityShortcut(for kind: UtilityAction) -> String? {
        switch kind {
        case .copy:
            return "⌘C"
        case .save:
            return "⌘S"
        case .pin:
            return "⌘P"
        case .cancel:
            return "Esc"
        case .annotate:
            return nil
        }
    }

    /// Shortcut string used inside the hover tooltip. Copy advertises every
    /// binding that maps to copy-and-close — ⌘C (falls back when no annotation
    /// object is selected), Return, and ⌘⇧C — so users can discover the
    /// alternatives without having to guess (issue #237).
    private func utilityHelpShortcut(for kind: UtilityAction) -> String? {
        switch kind {
        case .copy:
            return "⌘C · ⏎ · ⌘⇧C"
        case .save, .pin, .cancel, .annotate:
            return utilityShortcut(for: kind)
        }
    }

    private func utilityHelp(for kind: UtilityAction, fallback: LocalizedStringKey) -> Text {
        guard let shortcut = utilityHelpShortcut(for: kind) else {
            return Text(fallback)
        }

        switch kind {
        case .copy:
            return Text(String(localized: "Copy selected area (\(shortcut))"))
        case .save:
            return Text(String(localized: "Save selected area (\(shortcut))"))
        case .pin:
            return Text(String(localized: "Pin selected area (\(shortcut))"))
        case .cancel:
            return Text(String(localized: "Cancel (\(shortcut))"))
        case .annotate:
            return Text(fallback)
        }
    }

}

private struct UtilityShortcutBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .frame(height: 14)
            .background(Color.black.opacity(0.62), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.5))
            .allowsHitTesting(false)
    }
}

/// Internal rather than file-private so interaction tests can drive its
/// mouse/flags handling directly.
final class AllInOneSelectionOverlayView: NSView {
    var onSelectionPreviewChanged: ((CGRect) -> Void)?
    var onSelectionChanged: ((CGRect) -> Void)?
    var onDoubleClickSelection: (() -> Void)?
    var onCancel: (() -> Void)?
    var passesThroughSelectionBody = false {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    private enum DragOperation {
        case none
        case move(startRect: CGRect, startPoint: CGPoint)
        case resize(handle: CaptureSelectionResizeHandle, startRect: CGRect)
        case create(startPoint: CGPoint)
    }

    private var selectionRect: CGRect {
        didSet {
            needsDisplay = true
            if case .none = dragOperation {
                window?.invalidateCursorRects(for: self)
                updateAccessibilityValue(postNotification: true)
            }
        }
    }
    private let minSelectionSize: CGSize
    private var activePreset: CapturePreset
    private let hitSlop: CGFloat = 26
    /// Resize hot-zone reach while annotating (`passesThroughSelectionBody`).
    /// The inner reach stays thin so a drag starting near—but inside—the edge
    /// begins an annotation instead of a resize; it still covers the 3.5pt
    /// inner radius of the drawn handle dots so clicking a visible handle
    /// always resizes. The outer reach stays generous because nothing outside
    /// the selection competes for those points.
    private let annotationInnerHitSlop: CGFloat = 4
    private let annotationOuterHitSlop: CGFloat = 12
    private var dragOperation: DragOperation = .none
    /// Holding Space lets a drag inside the selection move it, even while annotating.
    var isSpaceHeld = false {
        didSet {
            guard isSpaceHeld != oldValue else { return }
            window?.invalidateCursorRects(for: self)
            if let window {
                updateCursor(for: convert(window.mouseLocationOutsideOfEventStream, from: nil))
            }
        }
    }
    private var trackingArea: NSTrackingArea?
    /// Whether Shift is currently held, locking the drag to a 1:1 square.
    private var squareLock = false
    /// Whether the configurable extra key (default C) is held.
    private var centerLockTracker = CenterLockKeyTracker()
    /// Extra key that, with Shift, grows a create-drag from the click center.
    var squareCenterLockShortcut = SquareCenterLockShortcut.default
    /// Last pointer location during a drag, so a live Shift toggle can recompute.
    private var lastDragPoint: CGPoint = .zero

    init(
        frame: CGRect,
        selectionRect: CGRect,
        minSelectionSize: CGSize,
        activePreset: CapturePreset
    ) {
        self.selectionRect = selectionRect.standardized
        self.minSelectionSize = minSelectionSize
        self.activePreset = activePreset
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Selection size")
        updateAccessibilityValue(postNotification: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if passesThroughSelectionBody,
           !wantsMouseEvents(at: point) {
            return nil
        }

        return super.hitTest(point)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    func setSelectionRect(_ selectionRect: CGRect) {
        self.selectionRect = selectionRect.standardized
    }

    private func updateAccessibilityValue(postNotification: Bool) {
        setAccessibilityValue(CaptureSelectionChromeLayout.dimensionText(for: selectionRect.size))
        if postNotification {
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }

    func setActivePreset(_ preset: CapturePreset) {
        activePreset = preset
        window?.invalidateCursorRects(for: self)
    }

    override func updateTrackingAreas() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }

        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        self.trackingArea = trackingArea

        super.updateTrackingAreas()
    }

    override func resetCursorRects() {
        super.resetCursorRects()

        let rect = selectionRect.standardized
        guard rect.width > 0, rect.height > 0 else { return }

        if activePreset.isFixedSize {
            addCursorRect(rect, cursor: .openHand)
            return
        }

        // Match `hitTarget(at:)`: while annotating, the resize zones stay thin
        // inside the selection so they don't overlap the annotation area.
        let innerSlop = passesThroughSelectionBody ? annotationInnerHitSlop : hitSlop
        let outerSlop = passesThroughSelectionBody ? annotationOuterHitSlop : hitSlop
        let bandWidth = innerSlop + outerSlop
        let horizontalEdgeWidth = max(0, rect.width - innerSlop * 2)
        let verticalEdgeHeight = max(0, rect.height - innerSlop * 2)

        addCursorRect(
            CGRect(x: rect.minX - outerSlop, y: rect.maxY - innerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.topLeft
        )
        addCursorRect(
            CGRect(x: rect.maxX - innerSlop, y: rect.maxY - innerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.topRight
        )
        addCursorRect(
            CGRect(x: rect.maxX - innerSlop, y: rect.minY - outerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.bottomRight
        )
        addCursorRect(
            CGRect(x: rect.minX - outerSlop, y: rect.minY - outerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.bottomLeft
        )

        if horizontalEdgeWidth > 0 {
            addCursorRect(
                CGRect(x: rect.minX + innerSlop, y: rect.maxY - innerSlop, width: horizontalEdgeWidth, height: bandWidth),
                cursor: AllInOneResizeCursor.vertical
            )
            addCursorRect(
                CGRect(x: rect.minX + innerSlop, y: rect.minY - outerSlop, width: horizontalEdgeWidth, height: bandWidth),
                cursor: AllInOneResizeCursor.vertical
            )
        }

        if verticalEdgeHeight > 0 {
            addCursorRect(
                CGRect(x: rect.minX - outerSlop, y: rect.minY + innerSlop, width: bandWidth, height: verticalEdgeHeight),
                cursor: AllInOneResizeCursor.horizontal
            )
            addCursorRect(
                CGRect(x: rect.maxX - innerSlop, y: rect.minY + innerSlop, width: bandWidth, height: verticalEdgeHeight),
                cursor: AllInOneResizeCursor.horizontal
            )
        }

        if !passesThroughSelectionBody || isSpaceHeld {
            let bodyRect = rect.insetBy(dx: innerSlop, dy: innerSlop)
            if bodyRect.width > 0, bodyRect.height > 0 {
                addCursorRect(bodyRect, cursor: .openHand)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)

        let point = convert(event.locationInWindow, from: nil)
        // Seed the pointer and Shift state before any early return (including
        // the fixed-size move path) so a Shift press that lands before the first
        // mouseDragged recomputes from this press point instead of `.zero` or the
        // previous drag's endpoint.
        lastDragPoint = point
        squareLock = event.modifierFlags.contains(.shift)
        centerLockTracker.syncOnMouseDown(
            modifiers: event.modifierFlags,
            shortcut: squareCenterLockShortcut
        )

        if let fixedSize = activePreset.fixedPixelSize {
            if hitTarget(at: point) != nil {
                dragOperation = .move(startRect: selectionRect, startPoint: point)
                NSCursor.closedHand.set()
                return
            }

            let fixedRect = CaptureSelectionGeometry.fixedSize(
                CGSize(width: fixedSize.width, height: fixedSize.height),
                centeredAt: point,
                in: bounds
            )
            selectionRect = fixedRect
            dragOperation = .move(startRect: fixedRect, startPoint: point)
            onSelectionPreviewChanged?(selectionRect)
            NSCursor.closedHand.set()
            return
        }

        switch hitTarget(at: point) {
        case .resize(let handle):
            dragOperation = .resize(handle: handle, startRect: selectionRect)
            cursor(for: .resize(handle), at: point).set()
        case .move:
            if !passesThroughSelectionBody, event.clickCount == 2 {
                dragOperation = .none
                onDoubleClickSelection?()
                return
            }
            dragOperation = .move(startRect: selectionRect, startPoint: point)
            NSCursor.closedHand.set()
        case nil:
            dragOperation = .create(startPoint: point)
            NSCursor.crosshair.set()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        lastDragPoint = point
        squareLock = event.modifierFlags.contains(.shift)
        updateSelectionForDrag(to: point)
    }

    override func flagsChanged(with event: NSEvent) {
        handleFlagsChanged(event)
        super.flagsChanged(with: event)
    }

    /// Holding or releasing Shift mid-drag re-runs the current drag against the
    /// last pointer location so the square lock engages/releases live. Shared
    /// entry for the view's `flagsChanged` and the window's local flags monitor,
    /// so the toggle lands even when this view is not first responder.
    func handleFlagsChanged(_ event: NSEvent) {
        let nextSquareLock = event.modifierFlags.contains(.shift)
        guard nextSquareLock != squareLock else { return }
        squareLock = nextSquareLock
        if case .none = dragOperation { return }
        updateSelectionForDrag(to: lastDragPoint)
    }

    /// Shared entry for key-down/up from the view and the window's local
    /// monitor. Returns `true` when the extra key was handled and should not
    /// propagate (so ⌘⇧C can still copy).
    @discardableResult
    func handleCenterLockKeyEvent(_ event: NSEvent) -> Bool {
        let result = centerLockTracker.handle(
            event,
            shortcut: squareCenterLockShortcut,
            requireShiftOrDrag: true,
            isActiveDrag: isCreateDrag
        )
        if result.shouldUpdateGeometry, case .create = dragOperation {
            updateSelectionForDrag(to: lastDragPoint)
        }
        return result.consumed
    }

    private var isCreateDrag: Bool {
        if case .create = dragOperation { return true }
        return false
    }

    private var isCenterLocked: Bool {
        squareLock && centerLockTracker.isHeld
    }

    /// Applies the active drag operation for a pointer location, honoring the
    /// resolved aspect ratio (Shift locks to 1:1, otherwise the preset ratio).
    private func updateSelectionForDrag(to point: CGPoint) {
        let ratio = CaptureSelectionGeometry.selectionAspectRatio(
            presetRatio: activePreset.isFixedSize ? nil : activePreset.ratio,
            squareLock: squareLock
        )

        switch dragOperation {
        case .none:
            return
        case let .move(startRect, startPoint):
            selectionRect = CaptureSelectionGeometry.move(
                startRect,
                by: CGVector(dx: point.x - startPoint.x, dy: point.y - startPoint.y),
                in: bounds
            )
        case let .resize(handle, startRect):
            if let ratio {
                selectionRect = CaptureSelectionGeometry.resize(
                    startRect,
                    handle: handle,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize,
                    aspectRatio: ratio
                )
            } else {
                selectionRect = CaptureSelectionGeometry.resize(
                    startRect,
                    handle: handle,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize
                )
            }
        case let .create(startPoint):
            if let ratio {
                selectionRect = CaptureSelectionGeometry.rect(
                    from: startPoint,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize,
                    aspectRatio: ratio,
                    centered: isCenterLocked
                )
            } else {
                selectionRect = CaptureSelectionGeometry.rect(
                    from: startPoint,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize
                )
            }
        }

        onSelectionPreviewChanged?(selectionRect)
    }

    override func mouseUp(with event: NSEvent) {
        guard case .none = dragOperation else {
            dragOperation = .none
            window?.invalidateCursorRects(for: self)
            updateAccessibilityValue(postNotification: true)
            onSelectionChanged?(selectionRect)
            updateCursor(for: convert(event.locationInWindow, from: nil))
            return
        }
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(for: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func keyDown(with event: NSEvent) {
        if handleCenterLockKeyEvent(event) {
            return
        }
        guard event.keyCode == 53 else {
            super.keyDown(with: event)
            return
        }

        onCancel?()
    }

    override func keyUp(with event: NSEvent) {
        if handleCenterLockKeyEvent(event) {
            return
        }
        super.keyUp(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = selectionRect.standardized

        context.saveGState()
        context.setFillColor(NSColor.black.withAlphaComponent(0.32).cgColor)
        context.fill(bounds)
        context.setBlendMode(.clear)
        context.fill(rect)
        context.restoreGState()

        drawSelectionBorder(in: context, rect: rect)
        drawDimensionHUD(in: context, selectionRect: rect)
        drawSelectionHandles(in: context, rect: rect)
    }

    private func updateCursor(for point: CGPoint) {
        guard wantsMouseEvents(at: point) else { return }

        if activePreset.isFixedSize {
            if selectionRect.contains(point) {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
            return
        }

        cursor(
            for: hitTarget(at: point),
            at: point,
        ).set()
    }

    /// Hit test used by mouse handling, cursor feedback, and event pass-through.
    /// While annotating (`passesThroughSelectionBody`), the resize hot zone
    /// reaches only a few points inside the selection so near-edge drags can
    /// start an annotation; during initial selection the full `hitSlop` applies.
    private func hitTarget(at point: CGPoint) -> CaptureSelectionHitTarget? {
        if passesThroughSelectionBody {
            return CaptureSelectionGeometry.hitTarget(
                at: point,
                selectionRect: selectionRect,
                innerSlop: annotationInnerHitSlop,
                outerSlop: annotationOuterHitSlop
            )
        }
        return CaptureSelectionGeometry.hitTarget(
            at: point,
            selectionRect: selectionRect,
            hitSlop: hitSlop
        )
    }

    func wantsMouseEvents(at point: CGPoint) -> Bool {
        guard passesThroughSelectionBody else { return true }
        // Keep capturing for the whole gesture once a drag starts: the window's
        // ignoresMouseEvents is re-evaluated on every event, so without this a
        // pointer that strays from the edge mid-resize (min-size clamping,
        // aspect ratio, fast movement) would flip the window to click-through
        // and the drag would lose its mouseUp.
        if case .none = dragOperation {} else { return true }

        switch hitTarget(at: point) {
        case .resize:
            return true
        case .move:
            return isSpaceHeld
        case nil:
            return true
        }
    }

    private func cursor(for target: CaptureSelectionHitTarget?, at point: CGPoint) -> NSCursor {
        switch target {
        case .move:
            return .openHand
        case .resize(.left), .resize(.right):
            return AllInOneResizeCursor.horizontal
        case .resize(.top), .resize(.bottom):
            return AllInOneResizeCursor.vertical
        case .resize(.topLeft):
            return AllInOneResizeCursor.topLeft
        case .resize(.topRight):
            return AllInOneResizeCursor.topRight
        case .resize(.bottomRight):
            return AllInOneResizeCursor.bottomRight
        case .resize(.bottomLeft):
            return AllInOneResizeCursor.bottomLeft
        case nil:
            return .arrow
        }
    }

    private func drawSelectionBorder(in context: CGContext, rect: CGRect) {
        context.saveGState()
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.55).cgColor)
        context.setLineWidth(3)
        context.stroke(rect)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.5)
        context.stroke(rect)
        context.restoreGState()
    }

    private func drawSelectionHandles(in context: CGContext, rect: CGRect) {
        let handles = CaptureSelectionChromeLayout.visibleHandles(
            for: rect.size,
            isFixedSize: activePreset.isFixedSize
        )
        for handle in handles {
            let center = point(for: handle, in: rect)
            let handleRect = CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7)

            context.saveGState()
            context.setShadow(
                offset: .zero,
                blur: 4,
                color: NSColor.black.withAlphaComponent(0.55).cgColor
            )
            context.setFillColor(NSColor.white.cgColor)
            context.setStrokeColor(NSColor.black.withAlphaComponent(0.65).cgColor)
            context.setLineWidth(1)
            context.addEllipse(in: handleRect)
            context.drawPath(using: .fillStroke)
            context.restoreGState()
        }
    }

    private func point(for handle: CaptureSelectionResizeHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft:
            return CGPoint(x: rect.minX, y: rect.maxY)
        case .top:
            return CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight:
            return CGPoint(x: rect.maxX, y: rect.maxY)
        case .right:
            return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight:
            return CGPoint(x: rect.maxX, y: rect.minY)
        case .bottom:
            return CGPoint(x: rect.midX, y: rect.minY)
        case .bottomLeft:
            return CGPoint(x: rect.minX, y: rect.minY)
        case .left:
            return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func drawDimensionHUD(in context: CGContext, selectionRect: CGRect) {
        let text = CaptureSelectionChromeLayout.dimensionText(for: selectionRect.size) as NSString
        let font = NSFont.safeMonospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let textSize = text.size(withAttributes: attributes)
        let horizontalPadding: CGFloat = 8
        let verticalPadding: CGFloat = 5
        let hudSize = CGSize(
            width: textSize.width + horizontalPadding * 2,
            height: textSize.height + verticalPadding * 2
        )
        let origin = CaptureSelectionChromeLayout.dimensionHUDOrigin(
            selectionRect: selectionRect,
            hudSize: hudSize,
            in: bounds
        )
        let hudRect = CGRect(origin: origin, size: hudSize)
        let hudPath = CGPath(
            roundedRect: hudRect,
            cornerWidth: 6,
            cornerHeight: 6,
            transform: nil
        )

        context.saveGState()
        context.setFillColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        context.addPath(hudPath)
        context.fillPath()
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        context.setLineWidth(0.5)
        context.addPath(hudPath)
        context.strokePath()
        context.restoreGState()

        text.draw(
            at: CGPoint(x: origin.x + horizontalPadding, y: origin.y + verticalPadding),
            withAttributes: attributes
        )
    }
}

@MainActor
private enum AllInOneResizeCursor {
    static let vertical = makeCursor(axis: CGVector(dx: 0, dy: 1))
    static let horizontal = makeCursor(axis: CGVector(dx: 1, dy: 0))
    static let topLeft = makeCursor(axis: CGVector(dx: -1, dy: 1))
    static let topRight = makeCursor(axis: CGVector(dx: 1, dy: 1))
    static let bottomRight = makeCursor(axis: CGVector(dx: 1, dy: -1))
    static let bottomLeft = makeCursor(axis: CGVector(dx: -1, dy: -1))

    private static func makeCursor(axis: CGVector) -> NSCursor {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()

        drawCursorTriangles(
            center: CGPoint(x: size.width / 2, y: size.height / 2),
            axis: axis,
            color: NSColor.black.withAlphaComponent(0.70),
            lineWidth: 2.8
        )
        drawCursorTriangles(
            center: CGPoint(x: size.width / 2, y: size.height / 2),
            axis: axis,
            color: .white,
            lineWidth: 1.25
        )

        image.unlockFocus()
        return NSCursor(image: image, hotSpot: CGPoint(x: size.width / 2, y: size.height / 2))
    }

    private static func drawCursorTriangles(
        center: CGPoint,
        axis: CGVector,
        color: NSColor,
        lineWidth: CGFloat
    ) {
        let length = max(1, hypot(axis.dx, axis.dy))
        let ux = axis.dx / length
        let uy = axis.dy / length
        let px = -uy
        let py = ux
        let tipOffset: CGFloat = 6.2
        let baseOffset: CGFloat = 2.2
        let halfBase: CGFloat = 3.1
        let forward = CGPoint(x: center.x + ux * tipOffset, y: center.y + uy * tipOffset)
        let forwardBase = CGPoint(x: center.x + ux * baseOffset, y: center.y + uy * baseOffset)
        let backward = CGPoint(x: center.x - ux * tipOffset, y: center.y - uy * tipOffset)
        let backwardBase = CGPoint(x: center.x - ux * baseOffset, y: center.y - uy * baseOffset)

        color.setStroke()

        let path = NSBezierPath()
        path.lineJoinStyle = .round
        path.lineWidth = lineWidth

        path.move(to: forward)
        path.line(to: CGPoint(x: forwardBase.x + px * halfBase, y: forwardBase.y + py * halfBase))
        path.move(to: forward)
        path.line(to: CGPoint(x: forwardBase.x - px * halfBase, y: forwardBase.y - py * halfBase))
        path.move(to: backward)
        path.line(to: CGPoint(x: backwardBase.x + px * halfBase, y: backwardBase.y + py * halfBase))
        path.move(to: backward)
        path.line(to: CGPoint(x: backwardBase.x - px * halfBase, y: backwardBase.y - py * halfBase))
        path.stroke()
    }
}
