import AnnotationKit
import AppKit
import CaptureKit
import Observation
import QuartzCore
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
    private static let toolbarCornerRadius: CGFloat = 13

    private(set) var selectionOverlayWindow: NSPanel?
    private(set) weak var selectionOverlayView: AllInOneSelectionOverlayView?
    private(set) var toolbarWindow: NSPanel?
    private(set) var annotationOverlay: CaptureAllInOneAnnotationOverlay?
    private var globalEscMonitor: OwnedEventMonitor?
    private var localEscMonitor: OwnedEventMonitor?
    private var localFlagsMonitor: OwnedEventMonitor?
    private var globalSelectionMouseMonitor: OwnedEventMonitor?
    private var localSelectionMouseMonitor: OwnedEventMonitor?
    private var monitorSessionToken: UInt64 = 0
    private var isMonitorSessionActive = false
    private var consumedPhaseKeys: Set<UInt16> = []
    var eventMonitorRegistrar = EventMonitorRegistrar.live
    private var screenLocalSelectionRect: CGRect
    private let toolbarState: CaptureAllInOneToolbarState
    private let presets: [CapturePreset.Choice]
    private var activePreset: CapturePreset.Choice
    private let frozenImage: CGImage?
    private var fallbackToolbarEdge: CaptureToolbarEdge?

    let screen: NSScreen

    var onPresetChanged: ((CapturePreset.Choice) -> Void)?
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
    /// Returns whether the image was uploaded. The windows stay open until `onUploadFinished`.
    var onUploadRendered: ((CGImage, CGRect) async -> Bool)?
    var onUploadFinished: (() -> Void)?
    var onCancel: (() -> Void)?

    init(
        selectionRect: CGRect,
        screen: NSScreen,
        presets: [CapturePreset.Choice],
        activePreset: CapturePreset.Choice,
        frozenImage: CGImage? = nil
    ) {
        self.screenLocalSelectionRect = selectionRect.standardized
        let resolvedPresets = presets.isEmpty ? [CapturePreset.Choice.freeform] : presets
        self.presets = resolvedPresets
        self.activePreset = activePreset
        self.frozenImage = frozenImage
        self.toolbarState = CaptureAllInOneToolbarState(
            selectionRect: selectionRect.standardized,
            presets: resolvedPresets,
            activePreset: activePreset
        )
        self.screen = screen
    }

    func show(flush: Bool = true) {
        if selectionOverlayWindow != nil || toolbarWindow != nil || annotationOverlay != nil {
            close()
        }

        let clamped = CaptureSelectionGeometry.move(
            screenLocalSelectionRect,
            by: .zero,
            in: screenLocalBounds
        )
        screenLocalSelectionRect = alignedSelectionRect(clamped)
        fallbackToolbarEdge = nil
        updateToolbarState()

        monitorSessionToken &+= 1
        isMonitorSessionActive = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        showSelectionOverlay()
        if frozenImage == nil {
            showToolbar()
        }
        showAnnotationOverlayIfPossible()
        CATransaction.commit()
        if flush {
            CATransaction.flush()
        }

        installKeyboardMonitor()
    }

    /// Freeze pointer & keyboard interaction on All-in-One panels while an async
    /// destination handoff runs so repeated clicks cannot fire duplicate actions.
    func setInteractionEnabled(_ enabled: Bool) {
        selectionOverlayWindow?.ignoresMouseEvents = !enabled
        toolbarWindow?.ignoresMouseEvents = !enabled
        annotationOverlay?.setInteractionEnabled(enabled)
        if !enabled {
            isMonitorSessionActive = false
            monitorSessionToken &+= 1
            removeKeyboardMonitor()
            removeSelectionMouseMonitor()
        } else if selectionOverlayWindow != nil {
            monitorSessionToken &+= 1
            isMonitorSessionActive = true
            installKeyboardMonitor()
            syncSelectionMouseMonitorForPassThrough()
        }
    }

    func close() {
        isMonitorSessionActive = false
        monitorSessionToken &+= 1
        removeKeyboardMonitor()
        dismissColorPanel()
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
        fallbackToolbarEdge = nil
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
        panel.allowsKey = frozenImage == nil
        panel.level = frozenImage == nil ? .screenSaver : .screenSaver + 2
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let overlayView = AllInOneSelectionOverlayView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            selectionRect: screenLocalSelectionRect,
            minSelectionSize: Self.minimumSelectionSize,
            activePreset: activePreset.preset
        )
        // Start idle (no tool selected): dragging inside moves the selection directly.
        // Switches to pass-through once the user activates any annotation tool.
        overlayView.passesThroughSelectionBody = false
        overlayView.squareCenterLockShortcut = AppSettings().squareCenterLockShortcut
        overlayView.alignSelectionRect = { [weak self] rect in
            self?.alignedSelectionRect(rect) ?? rect
        }
        overlayView.onSelectionPreviewChanged = { [weak self] selectionRect in
            self?.updateSelection(selectionRect, phase: .live)
        }
        overlayView.onSelectionChanged = { [weak self] selectionRect in
            self?.updateSelection(selectionRect, phase: .final)
        }
        panel.contentView = overlayView
        overlayView.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()

        selectionOverlayView = overlayView
        selectionOverlayWindow = panel
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func showToolbar() {
        let hostingView = AllInOneToolbarHostingView(rootView: CaptureAllInOneToolbarView(
            state: toolbarState,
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
            onOCR: { [weak self] in self?.performOutput(.ocr) },
            onRecording: { [weak self] in
                guard let self else { return }
                self.onRecording?(self.screenLocalSelectionRect)
            },
            onAnnotate: { [weak self] in
                guard let self else { return }
                self.onAnnotate?(self.screenLocalSelectionRect)
            },
            onCopy: { [weak self] in self?.performOutput(.copy) },
            onSave: { [weak self] in self?.performOutput(.save) },
            onPin: { [weak self] in self?.performOutput(.pin) },
            onPresetSelected: { [weak self] preset in
                self?.applyPreset(preset)
            },
            onCancel: { [weak self] in self?.onCancel?() }
        ))
        let initialFrame = toolbarFrame(
            for: globalSelectionRect, isLiveDrag: false, contentWidth: ceil(hostingView.fittingSize.width)
        )
        let panel = AllInOnePanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.allowsKey = annotationOverlay == nil
        panel.onEscape = { [weak self] in self?.onCancel?() }
        panel.level = .screenSaver + 1
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        panel.acceptsMouseMovedEvents = true

        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = Self.toolbarCornerRadius
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true
        hostingView.frame = CGRect(origin: .zero, size: initialFrame.size)
        panel.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()

        toolbarWindow = panel
        panel.orderFrontRegardless()
    }

    private func toolbarFrame(for selectionRect: CGRect, isLiveDrag: Bool, contentWidth: CGFloat) -> CGRect {
        let margin: CGFloat = 12
        let toolbarWidth = min(max(620, contentWidth), screen.visibleFrame.width - margin * 2)
        let toolbarHeight: CGFloat = 44

        let placement = CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: selectionRect,
            visibleFrame: screen.visibleFrame,
            contentSize: CGSize(width: toolbarWidth, height: toolbarHeight),
            shadowPadding: .zero,
            selectionGap: 12,
            margin: margin,
            preferredEdge: fallbackToolbarEdge,
            edgeHysteresis: isLiveDrag ? 20 : 0,
            lockEdge: false
        )
        fallbackToolbarEdge = placement.edge
        return placement.panelFrame
    }

    private enum SelectionUpdatePhase {
        case live
        case final
    }

    private func updateSelection(_ selectionRect: CGRect, phase: SelectionUpdatePhase = .final) {
        let clamped = CaptureSelectionGeometry.move(
            selectionRect.standardized,
            by: .zero,
            in: screenLocalBounds
        )
        let aligned = alignedSelectionRect(clamped)
        let rectChanged = aligned != screenLocalSelectionRect
        if phase == .live && !rectChanged && annotationOverlay != nil {
            return
        }

        screenLocalSelectionRect = aligned
        if selectionOverlayView?.currentSelectionRect != aligned {
            selectionOverlayView?.setSelectionRect(aligned)
        }
        updateToolbarState()

        let isLive = phase == .live
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !rectChanged, let annotationOverlay {
            annotationOverlay.repositionToolbar(
                selectionRect: screenLocalSelectionRect,
                isLiveDrag: isLive
            )
            if !isLive {
                annotationOverlay.finishSelectionInteraction()
            }
        } else if !updateAnnotationOverlayIfPossible(isLiveDrag: isLive) {
            layoutFallbackToolbar(isLiveDrag: isLive)
        }
        CATransaction.commit()
        updateSelectionMouseHandling()
    }

    private func updateToolbarState() {
        let nextWidth = max(1, Int(screenLocalSelectionRect.width.rounded()))
        let nextHeight = max(1, Int(screenLocalSelectionRect.height.rounded()))
        if toolbarState.width != nextWidth {
            toolbarState.width = nextWidth
        }
        if toolbarState.height != nextHeight {
            toolbarState.height = nextHeight
        }
    }

    private func nudgeSelection(by delta: CGPoint) {
        let nudged = CaptureSelectionGeometry.nudge(screenLocalSelectionRect, delta: delta, in: screenLocalBounds)
        guard nudged != screenLocalSelectionRect else { return }
        selectionOverlayView?.setSelectionRect(nudged)
        updateSelection(nudged, phase: .final)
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

    private func applyPreset(_ preset: CapturePreset.Choice) {
        activePreset = preset
        toolbarState.activePreset = preset
        selectionOverlayView?.setActivePreset(preset.preset)

        let fittedRect = alignedSelectionRect(fittedSelectionRect(for: preset.preset))
        screenLocalSelectionRect = fittedRect
        selectionOverlayView?.setSelectionRect(fittedRect)
        updateToolbarState()
        annotationOverlay?.updateActions(makeUnifiedToolbarActions())

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !updateAnnotationOverlayIfPossible(isLiveDrag: false) {
            layoutFallbackToolbar(isLiveDrag: false)
        }
        CATransaction.commit()
        onPresetChanged?(preset)
    }

    private func layoutFallbackToolbar(isLiveDrag: Bool) {
        if let toolbarWindow {
            let frame = toolbarFrame(
                for: globalSelectionRect, isLiveDrag: isLiveDrag, contentWidth: toolbarWindow.frame.width
            )
            let originChanged = abs(toolbarWindow.frame.origin.x - frame.origin.x) > 0.5
                || abs(toolbarWindow.frame.origin.y - frame.origin.y) > 0.5
            let sizeChanged = abs(toolbarWindow.frame.size.width - frame.size.width) > 0.5
                || abs(toolbarWindow.frame.size.height - frame.size.height) > 0.5
            if sizeChanged {
                toolbarWindow.setFrame(frame, display: !isLiveDrag)
            } else if originChanged {
                toolbarWindow.setFrameOrigin(frame.origin)
            }
        }
        annotationOverlay?.repositionToolbar(
            selectionRect: screenLocalSelectionRect,
            isLiveDrag: isLiveDrag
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
            onOCR: { [weak self] in self?.performOutput(.ocr) },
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
            onPin: { [weak self] in self?.performOutput(.pin) },
            onUpload: { [weak self] in self?.performOutput(.upload) },
            onSave: { [weak self] in self?.performOutput(.save) },
            onCopy: { [weak self] in self?.performOutput(.copy) },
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
            self.setSelectionBodyPassThrough(activeTool != nil)
        }
        return overlay
    }

    private func setSelectionBodyPassThrough(_ passesThrough: Bool) {
        selectionOverlayView?.passesThroughSelectionBody = passesThrough
        syncSelectionMouseMonitorForPassThrough()
        updateSelectionMouseHandling()
    }

    private func syncSelectionMouseMonitorForPassThrough() {
        if frozenImage != nil,
           isMonitorSessionActive,
           selectionOverlayView?.passesThroughSelectionBody == true {
            installSelectionMouseMonitorIfNeeded()
        } else {
            removeSelectionMouseMonitor()
            if selectionOverlayWindow?.ignoresMouseEvents == true {
                selectionOverlayWindow?.ignoresMouseEvents = false
            }
        }
    }

    private func showAnnotationOverlayIfPossible() {
        guard let cropped = croppedFrozenImage(for: screenLocalSelectionRect) else { return }
        let overlay = makeAnnotationOverlay()
        annotationOverlay = overlay
        overlay.show(
            sourceImage: cropped.image,
            selectionRect: screenLocalSelectionRect,
            actions: makeUnifiedToolbarActions(),
            cropOrigin: cropped.cropOrigin
        )
        setSelectionBodyPassThrough(overlay.isAnnotationActive)
    }

    @discardableResult
    private func updateAnnotationOverlayIfPossible(isLiveDrag: Bool) -> Bool {
        guard let cropped = croppedFrozenImage(for: screenLocalSelectionRect) else { return false }
        if annotationOverlay == nil {
            let overlay = makeAnnotationOverlay()
            annotationOverlay = overlay
            overlay.show(
                sourceImage: cropped.image,
                selectionRect: screenLocalSelectionRect,
                actions: makeUnifiedToolbarActions(),
                cropOrigin: cropped.cropOrigin
            )
            setSelectionBodyPassThrough(overlay.isAnnotationActive)
        } else {
            annotationOverlay?.update(
                sourceImage: cropped.image,
                selectionRect: screenLocalSelectionRect,
                cropOrigin: cropped.cropOrigin,
                shouldRepositionToolbar: true,
                isLiveDrag: isLiveDrag
            )
        }
        return true
    }

    private func alignedSelectionRect(_ rect: CGRect) -> CGRect {
        // AppKit quantizes `NSWindow.frame` to integral point coordinates even
        // on 2x/3x Retina displays (flooring .5pt origins and expanding size by
        // +1pt). On integer-scaled displays (1x/2x/3x), snapping to whole points
        // guarantees exact 1:1 alignment across `canvasWindow`, `freezeWindows`,
        // and `AllInOneSelectionOverlayView` while keeping exact native pixel crops.
        if let frozenImage, screen.frame.width > 0, screen.frame.height > 0 {
            let scaleX = CGFloat(frozenImage.width) / screen.frame.width
            let scaleY = CGFloat(frozenImage.height) / screen.frame.height
            let hasIntegerPixelScale = abs(scaleX - scaleX.rounded()) < 0.001
                && abs(scaleY - scaleY.rounded()) < 0.001
            if hasIntegerPixelScale {
                return CaptureDisplayGeometry.pixelAlignedRect(
                    rect,
                    backingScale: 1.0,
                    in: screenLocalBounds
                )
            }
            return CaptureDisplayGeometry.pixelAlignedScreenLocalRect(
                rect,
                in: screen.frame.size,
                imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
            )
        }
        return CaptureDisplayGeometry.pixelAlignedRect(
            rect,
            backingScale: 1.0,
            in: screenLocalBounds
        )
    }

    private func croppedFrozenImage(for selectionRect: CGRect) -> (image: CGImage, cropOrigin: CGPoint)? {
        guard let frozenImage else { return nil }
        let cropRect = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: selectionRect,
            screenSize: screen.frame.size,
            imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
        )
        guard !cropRect.isEmpty,
              let image = frozenImage.cropping(to: cropRect) else {
            return nil
        }
        return (image: image, cropOrigin: cropRect.origin)
    }

    private func fittedSelectionRect(for preset: CapturePreset) -> CGRect {
        if let fixedSize = preset.fixedPointSize {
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
        let onRendered: ((CGImage, CGRect) -> Void)?
        switch purpose {
        case .copy: (onLive, onRendered) = (onCopy, onCopyRendered)
        case .save: (onLive, onRendered) = (onSave, onSaveRendered)
        case .pin: (onLive, onRendered) = (onPin, onPinRendered)
        case .ocr:
            // The OCR session must start before asynchronous annotation rendering.
            onOCR?(screenLocalSelectionRect)
            return
        case .upload: return upload()
        }

        guard let annotationOverlay else {
            onLive?(screenLocalSelectionRect)
            return
        }
        annotationOverlay.renderImage(for: purpose, afterCommit: { [weak self] image in
            guard let self else { return }
            if let image {
                onRendered?(image, self.screenLocalSelectionRect)
            } else {
                onLive?(self.screenLocalSelectionRect)
            }
        })
    }

    /// Keeps the annotations on screen until the upload succeeds.
    private func upload() {
        guard let session = annotationOverlay?.session, !session.isUploading else { return }
        session.isUploading = true
        let rect = screenLocalSelectionRect
        Task { [weak self] in
            defer { session.isUploading = false }
            guard let rendered = await session.renderImageForUpload(),
                  let self,
                  self.annotationOverlay?.session === session,
                  self.screenLocalSelectionRect == rect,
                  let onUploadRendered = self.onUploadRendered else {
                return
            }
            let uploaded = await onUploadRendered(rendered, rect)
            guard uploaded,
                  self.annotationOverlay?.session === session,
                  self.screenLocalSelectionRect == rect,
                  !session.isExporting,
                  !session.isEditingText,
                  // A shape being drawn joins the document only on mouse up.
                  NSEvent.pressedMouseButtons == 0 else { return }
            guard await session.matchesRenderedOutput(rendered, for: .upload),
                  self.annotationOverlay?.session === session,
                  self.screenLocalSelectionRect == rect,
                  !session.isExporting,
                  !session.isEditingText,
                  NSEvent.pressedMouseButtons == 0 else { return }
            self.onUploadFinished?()
        }
    }

    /// The key window when it isn't one of the All-in-One windows.
    private var externalKeyWindow: NSWindow? {
        guard let keyWindow = NSApp.keyWindow else { return nil }
        return owns(window: keyWindow) ? nil : keyWindow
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
        panel.close()
        panel.level = .floating
    }

    private func installKeyboardMonitor() {
        removeKeyboardMonitor()
        let sessionToken = monitorSessionToken
        let registrar = eventMonitorRegistrar

        let globalEscToken = registrar.addGlobal(.keyDown) { [weak self] event in
            guard event.keyCode == 53, !event.isARepeat else { return }
            Task { @MainActor in
                guard let self,
                      self.isMonitorSessionActive,
                      self.monitorSessionToken == sessionToken else { return }
                _ = self.handleEscape(swallowing: event)
            }
        }
        globalEscMonitor = OwnedEventMonitor(token: globalEscToken, remove: registrar.remove)

        let localEscToken = registrar.addLocal([.keyDown, .keyUp]) { [weak self] event in
            guard let self,
                  self.isMonitorSessionActive,
                  self.monitorSessionToken == sessionToken else { return event }
            return self.handleKeyboardEvent(event)
        }
        localEscMonitor = OwnedEventMonitor(token: localEscToken, remove: registrar.remove)

        // The toolbar panel can be key while the selection is being dragged, so
        // route flags changes to the selection view here too. Double delivery
        // (view + monitor) is a no-op.
        let localFlagsToken = registrar.addLocal(.flagsChanged) { [weak self] event in
            guard let self,
                  self.isMonitorSessionActive,
                  self.monitorSessionToken == sessionToken,
                  self.owns(window: event.window) else { return event }
            self.selectionOverlayView?.handleFlagsChanged(event)
            return event
        }
        localFlagsMonitor = OwnedEventMonitor(token: localFlagsToken, remove: registrar.remove)
    }

    private func removeKeyboardMonitor() {
        consumedPhaseKeys.removeAll()
        globalEscMonitor?.invalidate()
        globalEscMonitor = nil
        localEscMonitor?.invalidate()
        localEscMonitor = nil
        localFlagsMonitor?.invalidate()
        localFlagsMonitor = nil
    }

    /// Returns `false` when the key belongs to another window.
    private func handleEscape(swallowing event: NSEvent? = nil) -> Bool {
        let isExternalTarget = externalKeyWindow != nil
            || (event?.window != nil && !owns(window: event?.window))
        let action = AllInOneEscapeAction.resolve(
            isEditingText: annotationOverlay?.isEditingText == true,
            // Checked apart from the key window: the color panel may not become
            // key when it opens while another app is active.
            isColorPanelVisible: isColorPanelVisible,
            isExternalWindowKey: isExternalTarget,
            hasSelectedObject: annotationOverlay?.hasSelectedObject == true
        )
        switch action {
        case .commitText:
            annotationOverlay?.commitTextEditing()
        case .closeColorPanel:
            dismissColorPanel()
            annotationOverlay?.focusCanvas()
        case .passThrough:
            return false
        case .clearSelection:
            annotationOverlay?.clearSelection()
        case .cancelCapture:
            if let event {
                EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
            }
            onCancel?()
        }
        return true
    }

    func handleKeyboardEvent(_ event: NSEvent) -> NSEvent? {
        if event.keyCode == 53 {
            if event.type == .keyUp {
                return consumedPhaseKeys.remove(53) != nil ? nil : event
            }
            // The text view commits on Esc itself, after any input-method composition.
            guard event.type == .keyDown, annotationOverlay?.isTextViewFocused != true else { return event }
            // Holding Esc must not run through every step and cancel the capture.
            if event.isARepeat, externalKeyWindow == nil { return nil }
            consumedPhaseKeys.insert(53)
            return handleEscape(swallowing: event) ? nil : event
        }
        // Typing in another window, e.g. a HEX value in the color panel.
        if externalKeyWindow?.firstResponder is NSText { return event }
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
        if event.type == .keyUp {
            return consumedPhaseKeys.remove(event.keyCode) != nil ? nil : event
        }
        guard event.type == .keyDown else { return event }

        if event.isARepeat, consumedPhaseKeys.contains(event.keyCode) {
            return nil
        }

        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])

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
            guard !event.isARepeat else { return nil }
            consumedPhaseKeys.insert(event.keyCode)
            EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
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
        guard frozenImage != nil,
              selectionOverlayView?.passesThroughSelectionBody == true else {
            removeSelectionMouseMonitor()
            return
        }
        guard globalSelectionMouseMonitor == nil && localSelectionMouseMonitor == nil else {
            updateSelectionMouseHandling()
            return
        }

        let sessionToken = monitorSessionToken
        let registrar = eventMonitorRegistrar
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        let globalMouseToken = registrar.addGlobal(mask) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self,
                          self.isMonitorSessionActive,
                          self.monitorSessionToken == sessionToken else { return }
                    self.updateSelectionMouseHandling()
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self,
                          self.isMonitorSessionActive,
                          self.monitorSessionToken == sessionToken else { return }
                    self.updateSelectionMouseHandling()
                }
            }
        }
        globalSelectionMouseMonitor = OwnedEventMonitor(token: globalMouseToken, remove: registrar.remove)

        let localMouseToken = registrar.addLocal(mask) { [weak self] event in
            guard let self,
                  self.isMonitorSessionActive,
                  self.monitorSessionToken == sessionToken else { return event }
            self.updateSelectionMouseHandling()
            return event
        }
        localSelectionMouseMonitor = OwnedEventMonitor(token: localMouseToken, remove: registrar.remove)
        updateSelectionMouseHandling()
    }

    private func removeSelectionMouseMonitor() {
        globalSelectionMouseMonitor?.invalidate()
        globalSelectionMouseMonitor = nil
        localSelectionMouseMonitor?.invalidate()
        localSelectionMouseMonitor = nil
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
    /// Off while an annotation canvas is open, which then keeps the keyboard.
    var allowsKey = true
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 53 else {
            super.keyDown(with: event)
            return
        }
        guard !event.isARepeat else { return }
        EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
        onEscape?()
    }
}

private final class AllInOneToolbarHostingView<Content: View>: NSHostingView<Content> {
    private var lastAppliedCursor: NSCursor?

    // The panel isn't key, so every click is a first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func applyCursor(_ cursor: NSCursor) {
        guard cursor !== lastAppliedCursor else { return }
        lastAppliedCursor = cursor
        cursor.set()
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .arrow)
    }

    override func mouseMoved(with event: NSEvent) {
        applyCursor(.arrow)
        super.mouseMoved(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        applyCursor(.arrow)
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        lastAppliedCursor = nil
        super.mouseExited(with: event)
    }
}

@MainActor
@Observable
private final class CaptureAllInOneToolbarState {
    var width: Int
    var height: Int
    let presets: [CapturePreset.Choice]
    var activePreset: CapturePreset.Choice

    init(selectionRect: CGRect, presets: [CapturePreset.Choice], activePreset: CapturePreset.Choice) {
        self.width = max(1, Int(selectionRect.width.rounded()))
        self.height = max(1, Int(selectionRect.height.rounded()))
        self.presets = presets
        self.activePreset = activePreset
    }
}

extension CapturePreset.Choice {
    var localizedDisplayName: String { preset.localizedDisplayName(isBuiltIn: isBuiltIn) }
}

extension CapturePreset {
    func localizedDisplayName(isBuiltIn: Bool) -> String {
        switch self {
        case .freeform:
            return String(localized: "Free")
        case .aspectRatio(1, 1, "Square") where isBuiltIn:
            return "1:1 (\(String(localized: "Square")))"
        case .aspectRatio:
            return displayName
        case .fixedSize(let width, let height, let name):
            let size = "\(width) × \(height) pt"
            if let name { return "\(size) (\(name))" }
            return size
        }
    }
}

private struct CaptureAllInOneToolbarView: View {
    private enum ModeAction { case ocr, longCapture, more }

    let state: CaptureAllInOneToolbarState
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
    let onPresetSelected: (CapturePreset.Choice) -> Void
    let onCancel: () -> Void

    @State private var hoveredMode: ModeAction?

    var body: some View {
        horizontalBar
    }

    private var horizontalBar: some View {
        HStack(spacing: 8) {
            CaptureIconButton(symbol: "pencil.tip", title: String(localized: "Annotate"), action: onAnnotate)
            selectionActions
            divider
            dimensionPill
            presetMenu
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
            Spacer(minLength: 0)
            divider
            SelectionResultActions(hasCanvas: false, onPin: onPin, onSave: onSave, onCancel: onCancel, onCopy: onCopy)
                .layoutPriority(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .captureSurface()
        .focusEffectDisabled()
        .onHover { hovering in
            if hovering {
                NSCursor.arrow.set()
            }
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.13))
            .frame(width: 1, height: 20)
    }

    private var presetMenu: some View {
        Menu {
            ForEach(state.presets) { preset in
                Button {
                    onPresetSelected(preset)
                } label: {
                    if preset == state.activePreset {
                        Label {
                            Text(preset.localizedDisplayName)
                        } icon: {
                            Image(systemName: "checkmark")
                        }
                    } else {
                        Text(preset.localizedDisplayName)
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
            .padding(.horizontal, 8)
            .frame(minWidth: 76, maxWidth: 144, minHeight: 32, maxHeight: 32)
            .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("Capture preset")
    }

    private var presetLabel: String {
        switch state.activePreset.preset {
        case .freeform:
            return String(localized: "Free")
        case .aspectRatio(let width, let height, _):
            return "\(width):\(height)"
        case .fixedSize(let width, let height, let name):
            return name ?? "\(width) × \(height)"
        }
    }

    private var dimensionPill: some View {
        Text(verbatim: "\(state.width) × \(state.height) pt")
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 10)
            .frame(minWidth: 102, idealWidth: 140, maxWidth: 156, minHeight: 32, maxHeight: 32)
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
        Image(systemName: icon)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(hoveredMode == kind ? Color.white.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .accessibilityLabel(title)
    }
}

/// Internal rather than file-private so interaction tests can drive its
/// mouse/flags handling directly.
final class AllInOneSelectionOverlayView: NSView {
    internal static let backdropDimAlpha: CGFloat = 0.38

    private static let disabledLayerActions: [String: CAAction] = [
        "path": NSNull(),
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "contentsScale": NSNull(),
        "string": NSNull(),
        "fillColor": NSNull(),
        "strokeColor": NSNull(),
        "borderColor": NSNull(),
        "shadowPath": NSNull(),
        "sublayers": NSNull(),
    ]

    var onSelectionPreviewChanged: ((CGRect) -> Void)?
    var onSelectionChanged: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?
    /// Aligns live drag rects to the backing-pixel / frozen-image grid before
    /// syncing layers so `updateSelection` does not trigger a second layer sync.
    var alignSelectionRect: ((CGRect) -> CGRect)?
    var passesThroughSelectionBody = false {
        didSet {
            lastAppliedCursor = nil
            window?.invalidateCursorRects(for: self)
        }
    }

    private enum DragOperation {
        case none
        case move(startRect: CGRect, startPoint: CGPoint)
        case resize(handle: CaptureSelectionResizeHandle, startRect: CGRect)
        case create(startPoint: CGPoint)
    }

    private var selectionRect: CGRect {
        didSet {
            syncLayers()
            if case .none = dragOperation {
                window?.invalidateCursorRects(for: self)
                updateAccessibilityValue(postNotification: true)
            }
        }
    }

    internal var currentSelectionRect: CGRect { selectionRect }

    private let dimBackdropContainerLayer = CALayer()
    private let dimStripLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    private let innerBorderLayer = CALayer()
    private let outerBorderLayer = CALayer()
    private let dimensionPillLayer = CAShapeLayer()
    private let dimensionTextLayer = CATextLayer()
    private let handleLayers: [CAShapeLayer] = (0..<8).map { _ in CAShapeLayer() }
    private var cachedOuterShadowSize: CGSize?
    private var lastAppliedCursor: NSCursor?

    internal var dimBackdropLayer: CALayer { dimBackdropContainerLayer }
    internal var dimBackdropStripLayers: [CALayer] { dimStripLayers }
    internal var selectionOuterBorderLayer: CALayer { outerBorderLayer }
    internal var selectionInnerBorderLayer: CALayer { innerBorderLayer }
    internal var selectionHandleLayers: [CAShapeLayer] { handleLayers }

    private static let handleDiameter: CGFloat = 7
    private static let handleBounds = CGRect(origin: .zero, size: CGSize(width: handleDiameter, height: handleDiameter))
    private static let handleCirclePath = CGPath(ellipseIn: handleBounds, transform: nil)
    private let dimensionHUDFont = NSFont.safeMonospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private lazy var dimensionHUDAttributes: [NSAttributedString.Key: Any] = [
        .font: dimensionHUDFont,
        .foregroundColor: NSColor.white,
    ]
    private var cachedDimensionHUDText: String?
    private var cachedDimensionHUDTextSize: CGSize = .zero
    private var cachedDimensionHUDSize: CGSize = .zero
    private var cachedDimensionHUDAttributedString: NSAttributedString?
    private var cachedDimensionPillSize: CGSize = .zero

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
        setupLayers()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Selection size")
        updateAccessibilityValue(postNotification: false)
        syncLayers()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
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
        syncLayers()
        window?.makeFirstResponder(self)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncLayers()
    }

    override func layout() {
        super.layout()
        syncLayers()
    }

    func setSelectionRect(_ selectionRect: CGRect) {
        self.selectionRect = selectionRect.standardized
    }

    private func updateAccessibilityValue(postNotification: Bool) {
        setAccessibilityValue(CaptureDimensions.selection(selectionRect.size))
        if postNotification {
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }

    func setActivePreset(_ preset: CapturePreset) {
        activePreset = preset
        syncLayers()
        window?.invalidateCursorRects(for: self)
    }

    private func setupLayers() {
        wantsLayer = true
        guard let rootLayer = layer else { return }
        rootLayer.actions = Self.disabledLayerActions

        let dimColor = NSColor.black.withAlphaComponent(Self.backdropDimAlpha).cgColor
        dimBackdropContainerLayer.actions = Self.disabledLayerActions
        dimBackdropContainerLayer.masksToBounds = true
        for strip in dimStripLayers {
            strip.backgroundColor = dimColor
            strip.actions = Self.disabledLayerActions
            dimBackdropContainerLayer.addSublayer(strip)
        }
        rootLayer.addSublayer(dimBackdropContainerLayer)

        // Match CaptureOverlayView's selection border style (1pt subtle inner
        // white border + 1.5pt crisp white outer border with hollow dark glow)
        // so the mouse-up handoff from selection to All-in-One has zero border jump.
        innerBorderLayer.backgroundColor = nil
        innerBorderLayer.borderWidth = 1.0
        innerBorderLayer.borderColor = NSColor.white.withAlphaComponent(0.30).cgColor
        innerBorderLayer.actions = Self.disabledLayerActions
        rootLayer.addSublayer(innerBorderLayer)

        outerBorderLayer.backgroundColor = nil
        outerBorderLayer.borderWidth = 1.5
        outerBorderLayer.borderColor = NSColor.white.withAlphaComponent(0.90).cgColor
        outerBorderLayer.shadowColor = NSColor.black.cgColor
        outerBorderLayer.shadowOpacity = 0.5
        outerBorderLayer.shadowOffset = .zero
        outerBorderLayer.shadowRadius = 5.0
        outerBorderLayer.actions = Self.disabledLayerActions
        rootLayer.addSublayer(outerBorderLayer)

        dimensionPillLayer.fillColor = NSColor.black.withAlphaComponent(0.72).cgColor
        dimensionPillLayer.strokeColor = NSColor.white.withAlphaComponent(0.18).cgColor
        dimensionPillLayer.lineWidth = 0.5
        dimensionPillLayer.actions = Self.disabledLayerActions
        rootLayer.addSublayer(dimensionPillLayer)

        dimensionTextLayer.alignmentMode = .center
        dimensionTextLayer.isWrapped = false
        dimensionTextLayer.actions = Self.disabledLayerActions
        rootLayer.addSublayer(dimensionTextLayer)

        for handleLayer in handleLayers {
            handleLayer.bounds = Self.handleBounds
            handleLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            handleLayer.path = Self.handleCirclePath
            handleLayer.fillColor = NSColor.white.cgColor
            handleLayer.strokeColor = NSColor.black.withAlphaComponent(0.65).cgColor
            handleLayer.lineWidth = 1
            handleLayer.shadowColor = NSColor.black.withAlphaComponent(0.55).cgColor
            handleLayer.shadowOpacity = 1
            handleLayer.shadowRadius = 4
            handleLayer.shadowOffset = .zero
            handleLayer.shadowPath = Self.handleCirclePath
            handleLayer.actions = Self.disabledLayerActions
            rootLayer.addSublayer(handleLayer)
        }
    }

    private func syncLayers() {
        guard let rootLayer = layer else { return }
        let rect = selectionRect.standardized
        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        rootLayer.contentsScale = backingScale

        dimBackdropContainerLayer.frame = bounds
        dimBackdropContainerLayer.contentsScale = backingScale
        let clamped = rect.intersection(bounds)
        let stripRects: [CGRect]
        if clamped.isNull || clamped.width <= 0 || clamped.height <= 0 {
            stripRects = [bounds, .zero, .zero, .zero]
        } else {
            stripRects = [
                CGRect(x: bounds.minX, y: clamped.maxY, width: bounds.width, height: max(0, bounds.maxY - clamped.maxY)),
                CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(0, clamped.minY - bounds.minY)),
                CGRect(x: bounds.minX, y: clamped.minY, width: max(0, clamped.minX - bounds.minX), height: clamped.height),
                CGRect(x: clamped.maxX, y: clamped.minY, width: max(0, bounds.maxX - clamped.maxX), height: clamped.height)
            ]
        }
        for (strip, stripRect) in zip(dimStripLayers, stripRects) {
            if stripRect.width > 0 && stripRect.height > 0 {
                strip.isHidden = false
                if strip.frame != stripRect {
                    strip.frame = stripRect
                }
                if strip.contentsScale != backingScale {
                    strip.contentsScale = backingScale
                }
            } else {
                strip.isHidden = true
            }
        }

        let scale = max(backingScale, 1.0)
        if rect.width > 2 && rect.height > 2 {
            let innerInset = max(1.0 / scale, (0.5 * scale).rounded() / scale)
            innerBorderLayer.isHidden = false
            innerBorderLayer.frame = rect.insetBy(dx: innerInset, dy: innerInset)
            innerBorderLayer.contentsScale = scale
        } else {
            innerBorderLayer.isHidden = true
        }

        let borderWidth: CGFloat = 1.5
        let outerOutset = ((borderWidth / 2) * scale).rounded() / scale
        let outerFrame = rect.insetBy(dx: -outerOutset, dy: -outerOutset)
        let outerHidden = rect.width <= 0 || rect.height <= 0
        outerBorderLayer.isHidden = outerHidden
        outerBorderLayer.frame = outerFrame
        outerBorderLayer.contentsScale = scale
        if !outerHidden, cachedOuterShadowSize != outerFrame.size {
            cachedOuterShadowSize = outerFrame.size
            outerBorderLayer.shadowPath = CaptureOverlayView.hollowFrameShadowPath(
                for: CGRect(origin: .zero, size: outerFrame.size),
                borderWidth: borderWidth
            )
        }

        syncDimensionHUDLayers(selectionRect: rect, backingScale: backingScale)
        syncHandleLayers(rect: rect, backingScale: backingScale)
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

        if let fixedSize = activePreset.fixedPointSize {
            if hitTarget(at: point) != nil {
                dragOperation = .move(startRect: selectionRect, startPoint: point)
                applyCursor(.closedHand)
                return
            }

            let rawFixedRect = CaptureSelectionGeometry.fixedSize(
                CGSize(width: fixedSize.width, height: fixedSize.height),
                centeredAt: point,
                in: bounds
            )
            let fixedRect = alignSelectionRect?(rawFixedRect) ?? rawFixedRect
            selectionRect = fixedRect
            dragOperation = .move(startRect: fixedRect, startPoint: point)
            onSelectionPreviewChanged?(selectionRect)
            applyCursor(.closedHand)
            return
        }

        switch hitTarget(at: point) {
        case .resize(let handle):
            dragOperation = .resize(handle: handle, startRect: selectionRect)
            applyCursor(cursor(for: .resize(handle), at: point))
        case .move:
            dragOperation = .move(startRect: selectionRect, startPoint: point)
            applyCursor(.closedHand)
        case nil:
            dragOperation = .create(startPoint: point)
            applyCursor(.crosshair)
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

        let rawRect: CGRect
        switch dragOperation {
        case .none:
            return
        case let .move(startRect, startPoint):
            rawRect = CaptureSelectionGeometry.move(
                startRect,
                by: CGVector(dx: point.x - startPoint.x, dy: point.y - startPoint.y),
                in: bounds
            )
        case let .resize(handle, startRect):
            if let ratio {
                rawRect = CaptureSelectionGeometry.resize(
                    startRect,
                    handle: handle,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize,
                    aspectRatio: ratio
                )
            } else {
                rawRect = CaptureSelectionGeometry.resize(
                    startRect,
                    handle: handle,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize
                )
            }
        case let .create(startPoint):
            if let ratio {
                rawRect = CaptureSelectionGeometry.rect(
                    from: startPoint,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize,
                    aspectRatio: ratio,
                    centered: isCenterLocked
                )
            } else {
                rawRect = CaptureSelectionGeometry.rect(
                    from: startPoint,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize
                )
            }
        }

        let alignedRect = alignSelectionRect?(rawRect) ?? rawRect
        guard alignedRect != selectionRect else { return }
        selectionRect = alignedRect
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
        let shouldReset = lastAppliedCursor !== NSCursor.arrow
        lastAppliedCursor = nil
        if shouldReset {
            NSCursor.arrow.set()
        }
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

    override func updateLayer() {
        syncLayers()
    }

    private func applyCursor(_ cursor: NSCursor) {
        guard cursor !== lastAppliedCursor else { return }
        lastAppliedCursor = cursor
        cursor.set()
    }

    private func updateCursor(for point: CGPoint) {
        guard wantsMouseEvents(at: point) else {
            lastAppliedCursor = nil
            return
        }

        if activePreset.isFixedSize {
            applyCursor(selectionRect.contains(point) ? .openHand : .arrow)
            return
        }

        applyCursor(cursor(for: hitTarget(at: point), at: point))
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

    private func syncHandleLayers(rect: CGRect, backingScale: CGFloat) {
        let handles = CaptureSelectionChromeLayout.visibleHandles(
            for: rect.size,
            isFixedSize: activePreset.isFixedSize
        )
        for (index, handleLayer) in handleLayers.enumerated() {
            guard index < handles.count else {
                handleLayer.isHidden = true
                continue
            }
            let center = point(for: handles[index], in: rect)
            handleLayer.isHidden = false
            handleLayer.position = center
            if handleLayer.contentsScale != backingScale {
                handleLayer.contentsScale = backingScale
            }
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

    private func syncDimensionHUDLayers(selectionRect: CGRect, backingScale: CGFloat) {
        let text = CaptureDimensions.selection(selectionRect.size)
        let horizontalPadding: CGFloat = 8
        let verticalPadding: CGFloat = 5
        let textChanged = text != cachedDimensionHUDText
        if textChanged {
            let textSize = (text as NSString).size(withAttributes: dimensionHUDAttributes)
            cachedDimensionHUDText = text
            cachedDimensionHUDTextSize = textSize
            cachedDimensionHUDSize = CGSize(
                width: ceil(textSize.width + horizontalPadding * 2),
                height: ceil(textSize.height + verticalPadding * 2)
            )
            cachedDimensionHUDAttributedString = NSAttributedString(
                string: text,
                attributes: dimensionHUDAttributes
            )
            dimensionTextLayer.string = cachedDimensionHUDAttributedString
        }

        let textSize = cachedDimensionHUDTextSize
        let hudSize = cachedDimensionHUDSize
        let origin = CaptureSelectionChromeLayout.dimensionHUDOrigin(
            selectionRect: selectionRect,
            hudSize: hudSize,
            in: bounds
        )

        if cachedDimensionPillSize != hudSize {
            cachedDimensionPillSize = hudSize
            let pillBounds = CGRect(origin: .zero, size: hudSize)
            dimensionPillLayer.bounds = pillBounds
            dimensionPillLayer.path = CGPath(
                roundedRect: pillBounds,
                cornerWidth: 6,
                cornerHeight: 6,
                transform: nil
            )
        }
        dimensionPillLayer.position = CGPoint(
            x: origin.x + hudSize.width / 2,
            y: origin.y + hudSize.height / 2
        )
        if dimensionPillLayer.contentsScale != backingScale {
            dimensionPillLayer.contentsScale = backingScale
        }

        if dimensionTextLayer.contentsScale != backingScale {
            dimensionTextLayer.contentsScale = backingScale
        }
        dimensionTextLayer.frame = CGRect(
            x: origin.x + horizontalPadding,
            y: origin.y + floor((hudSize.height - textSize.height) / 2),
            width: ceil(textSize.width),
            height: ceil(textSize.height)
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
