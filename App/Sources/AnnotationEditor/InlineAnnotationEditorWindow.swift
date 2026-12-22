import AppKit
import SwiftUI
import AnnotationKit
import CaptureKit
import OCRKit

@MainActor
final class InlineAnnotationEditorWindow: NSPanel, NSWindowDelegate {
    static let backdropDimmingAlpha: Double = 0.38

    let document: AnnotationDocument
    private let onCloseCallback: () -> Void
    private let exportController = AnnotationExportController()
    private let ocrLoader = HighlighterTextRegionLoader()
    private var isClosed = false
    /// Injectable so tests never present a real modal alert.
    var confirmDiscard: () -> Bool = { false }

    init(
        image: CGImage,
        screen: NSScreen,
        screenLocalRect: CGRect,
        onSave: @escaping (CGImage) -> Void,
        onCopy: @escaping (CGImage) -> Void,
        onPin: @escaping (CGImage, CGRect?) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.document = AnnotationDocument(
            imageSize: CGSize(width: image.width, height: image.height)
        )
        self.onCloseCallback = onClose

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
        self.animationBehavior = .none
        self.isReleasedWhenClosed = false
        self.hidesOnDeactivate = false
        self.acceptsMouseMovedEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.isMovable = false
        self.isRestorable = false
        self.setFrame(screen.frame, display: false)

        self.confirmDiscard = { [weak self] in
            AnnotationEditorCloseGuard.presentDiscardAlert(above: self)
        }
        self.delegate = self

        let pinAnchor = CGRect(
            x: screen.frame.minX + screenLocalRect.minX,
            y: screen.frame.minY + screenLocalRect.minY,
            width: screenLocalRect.width,
            height: screenLocalRect.height
        )
        let visibleRectTopLeft = InlineAnnotationToolbarLayout.visibleRectTopLeft(
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )

        let view = InlineAnnotationEditorView(
            sourceImage: image,
            document: document,
            screenSize: screen.frame.size,
            visibleRectTopLeft: visibleRectTopLeft,
            backingScaleFactor: screen.backingScaleFactor,
            screenLocalRect: screenLocalRect,
            exportController: exportController,
            ocrLoader: ocrLoader,
            onSave: { [weak self] rendered in
                guard let self, !self.isClosed else { return }
                onSave(rendered)
                self.close()
            },
            onCopy: { [weak self] rendered in
                guard let self, !self.isClosed else { return }
                onCopy(rendered)
                self.close()
            },
            onPin: { [weak self] rendered in
                guard let self, !self.isClosed else { return }
                onPin(rendered, pinAnchor)
                self.close()
            },
            onCancel: { [weak self] in
                self?.requestClose()
            }
        )

        let hostingView = NSHostingView(rootView: view)
        self.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func show(flush: Bool = true) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView?.layoutSubtreeIfNeeded()
        displayIfNeeded()
        orderFrontRegardless()
        CATransaction.commit()
        if flush {
            CATransaction.flush()
        }
        makeKey()
    }

    /// Closes if there's nothing to lose, otherwise confirms with the user
    /// first. Used by the toolbar's Close button and the red titlebar button
    /// — never by Save/Copy/Pin, which call `close()` directly and should
    /// never prompt. Esc never reaches this; see `AnnotationEscapePolicy`.
    func requestClose() {
        guard AnnotationEditorCloseGuard.shouldClose(
            hasUnsavedChanges: document.hasUnsavedChanges,
            confirmDiscard: confirmDiscard
        ) else { return }
        close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        AnnotationEditorCloseGuard.shouldClose(
            hasUnsavedChanges: document.hasUnsavedChanges,
            confirmDiscard: confirmDiscard
        )
    }

    func windowWillClose(_ notification: Notification) {
        isClosed = true
        exportController.cancel()
        ocrLoader.cancel()
        onCloseCallback()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.isInjectedCopyShortcut {
            return true
        }
        if routeAnnotationClipboardShortcutToCanvas(event) || routeUndoShortcutToTextEditing(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.isInjectedCopyShortcut {
            return
        }
        if event.type == .keyDown,
           routeAnnotationClipboardShortcutToCanvas(event) {
            return
        }
        super.sendEvent(event)
    }
}

enum InlineAnnotationToolbarLayout {
    enum PlacementEdge: Equatable {
        case below
        case above
    }

    struct Placement: Equatable {
        let rect: CGRect
        let edge: PlacementEdge
        let primaryRowRect: CGRect
    }

    static let compactHeight: CGFloat = 58
    static let expandedHeight: CGFloat = 102
    static let textEffectsRowHeight: CGFloat = expandedHeight - compactHeight
    static let margin: CGFloat = 16
    static let gap: CGFloat = 12
    static let minWidth: CGFloat = 360
    static let maxWidth: CGFloat = 1200

    /// Converts AppKit's bottom-left `visibleFrame` into screen-local top-left
    /// SwiftUI coordinates relative to `screenFrame`.
    static func visibleRectTopLeft(screenFrame: CGRect, visibleFrame: CGRect) -> CGRect {
        CGRect(
            x: visibleFrame.minX - screenFrame.minX,
            y: screenFrame.maxY - visibleFrame.maxY,
            width: visibleFrame.width,
            height: visibleFrame.height
        )
    }

    /// Places the inline toolbar within `visibleRectTopLeft` while keeping the
    /// primary button row stationary when toggling text mode (`58pt <-> 102pt`).
    /// Edge selection always uses the expanded height budget so entering text
    /// mode near the bottom edge never teleports the toolbar across the canvas.
    static func placement(
        canvasRect: CGRect,
        visibleRectTopLeft: CGRect,
        isExpanded: Bool
    ) -> Placement {
        let maxAvailableWidth = max(0, visibleRectTopLeft.width - margin * 2)
        let toolbarWidth: CGFloat
        if maxAvailableWidth >= minWidth {
            toolbarWidth = min(maxAvailableWidth, maxWidth)
        } else {
            toolbarWidth = max(maxAvailableWidth, min(visibleRectTopLeft.width, minWidth))
        }

        let minX = visibleRectTopLeft.minX + margin
        let maxX = max(minX, visibleRectTopLeft.maxX - toolbarWidth - margin)
        let x = min(max(canvasRect.midX - toolbarWidth / 2, minX), maxX)

        let safeMinY = visibleRectTopLeft.minY + margin
        let safeMaxY = visibleRectTopLeft.maxY - margin
        let belowTop = canvasRect.maxY + gap
        let aboveBottom = canvasRect.minY - gap

        let fitsBelowExpanded = belowTop + expandedHeight <= safeMaxY
        let fitsAboveExpanded = aboveBottom - expandedHeight >= safeMinY

        let edge: PlacementEdge
        if fitsBelowExpanded {
            edge = .below
        } else if fitsAboveExpanded {
            edge = .above
        } else {
            let belowRoom = safeMaxY - canvasRect.maxY
            let aboveRoom = canvasRect.minY - safeMinY
            edge = belowRoom >= aboveRoom ? .below : .above
        }

        let height = isExpanded ? expandedHeight : compactHeight
        switch edge {
        case .below:
            let maxAnchoredTop = max(safeMinY, safeMaxY - expandedHeight)
            let top = min(max(belowTop, safeMinY), maxAnchoredTop)
            return Placement(
                rect: CGRect(x: x, y: top, width: toolbarWidth, height: height),
                edge: .below,
                primaryRowRect: CGRect(x: x, y: top, width: toolbarWidth, height: compactHeight)
            )
        case .above:
            let minAnchoredBottom = min(safeMaxY, safeMinY + expandedHeight)
            let bottom = max(min(aboveBottom, safeMaxY), minAnchoredBottom)
            let top = bottom - height
            return Placement(
                rect: CGRect(x: x, y: top, width: toolbarWidth, height: height),
                edge: .above,
                primaryRowRect: CGRect(x: x, y: bottom - compactHeight, width: toolbarWidth, height: compactHeight)
            )
        }
    }
}

enum InlineAnnotationCanvasGeometry {
    static func displayScale(
        imageSize: CGSize,
        screenLocalRect: CGRect,
        backingScaleFactor: CGFloat
    ) -> CGFloat {
        let scale = max(backingScaleFactor, 1)
        let expectedWidth = screenLocalRect.width * scale
        let expectedHeight = screenLocalRect.height * scale
        if imageSize.width > 0,
           imageSize.height > 0,
           abs(imageSize.width - expectedWidth) <= 2,
           abs(imageSize.height - expectedHeight) <= 2 {
            return 1 / scale
        }
        return CaptureDisplayGeometry.displayScale(
            imageSize: imageSize,
            screenRect: screenLocalRect
        ) ?? 1
    }

    static func canvasRect(
        imageSize: CGSize,
        screenSize: CGSize,
        screenLocalRect: CGRect,
        backingScaleFactor: CGFloat
    ) -> CGRect {
        let scale = max(backingScaleFactor, 1)
        let resolvedScale = displayScale(
            imageSize: imageSize,
            screenLocalRect: screenLocalRect,
            backingScaleFactor: scale
        )
        let width = imageSize.width * resolvedScale
        let height = imageSize.height * resolvedScale
        let screenTopY = screenSize.height - screenLocalRect.maxY
        let rawX = screenLocalRect.midX - width / 2
        let rawY = screenTopY + (screenLocalRect.height - height) / 2
        let alignedX = (rawX * scale).rounded() / scale
        let alignedY = (rawY * scale).rounded() / scale
        return CGRect(x: alignedX, y: alignedY, width: width, height: height)
    }
}

enum InlineAnnotationStyleDefaults {
    static func persistedTool(defaults: UserDefaults = .standard) -> AnnotationTool {
        if let raw = defaults.string(forKey: "annotationLastTool"),
           let tool = AnnotationTool(rawValue: raw) {
            return tool
        }
        return .arrow
    }

    static func persistedLineWidth(
        for tool: AnnotationTool,
        defaults: UserDefaults = .standard
    ) -> CGFloat {
        func stored(_ key: String, default fallback: Double) -> CGFloat {
            defaults.object(forKey: key) != nil
                ? CGFloat(defaults.double(forKey: key))
                : CGFloat(fallback)
        }
        switch tool {
        case .pixelate: return stored("annotationBlockSize", default: 12)
        case .counter: return stored("annotationCounterSize", default: 20)
        case .highlighter: return stored("annotationHighlighterWidth", default: 20)
        case .text: return stored("annotationTextFontSize", default: 48)
        default: return stored("annotationShapeWidth", default: 3)
        }
    }

    static func persistedStrokePattern(defaults: UserDefaults = .standard) -> StrokePattern {
        if let raw = defaults.string(forKey: "annotationStrokePattern"),
           let pattern = StrokePattern(rawValue: raw) {
            return pattern
        }
        return .solid
    }
}

private struct InlineAnnotationEditorView: View {
    let sourceImage: CGImage
    let document: AnnotationDocument
    let screenSize: CGSize
    let visibleRectTopLeft: CGRect
    let backingScaleFactor: CGFloat
    let screenLocalRect: CGRect
    let exportController: AnnotationExportController
    let ocrLoader: HighlighterTextRegionLoader
    let onSave: (CGImage) -> Void
    let onCopy: (CGImage) -> Void
    let onPin: (CGImage) -> Void
    let onCancel: () -> Void

    @AppStorage("annotationLastTool") private var currentTool: AnnotationTool = .arrow
    @AppStorage("annotationLastColor") private var currentColor: AnnotationColor = .red
    @AppStorage("annotationFilled") private var filled: Bool = false
    @AppStorage("annotationShapeWidth") private var savedLineWidth: Double = 3
    @AppStorage("annotationBlockSize") private var savedBlockSize: Double = 12
    @AppStorage("annotationCounterSize") private var savedCounterSize: Double = 20
    @AppStorage("annotationHighlighterWidth") private var savedHighlighterWidth: Double = 20
    @AppStorage("annotationRedactionMode") private var redactionMode: RedactionMode = .pixelate
    @AppStorage(AnnotationToolbarLoupeMagnificationControl.storageKey) private var savedLoupeMagnification = Double(LoupeObject.defaultMagnification)
    @AppStorage("annotationTextFontSize") private var savedTextFontSize: Double = 48
    @AppStorage("annotationStrokePattern") private var savedStrokePattern: StrokePattern = .solid
    @AppStorage("annotationArrowHead") private var arrowHead: ArrowHeadStyle = .standard
    @AppStorage("annotationTextFillEnabled") private var textFillEnabled: Bool = false
    @AppStorage("annotationTextOutlineEnabled") private var textOutlineEnabled: Bool = false
    @AppStorage("annotationTextStrokeEnabled") private var textStrokeEnabled: Bool = true

    @State private var lineWidth: CGFloat
    @State private var strokePattern: StrokePattern
    @State private var isEditingText = false
    @State private var editRevision = 0
    @State private var externalRedrawRevision = 0
    @State private var localInvalidation: AnnotationLocalInvalidation?
    @State private var invalidationMailbox = AnnotationInvalidationMailbox()
    @State private var isAdjustingSizeSlider = false
    @State private var commitEditingTrigger = 0
    /// User-applied pinch zoom multiplier layered on top of `displayScale`.
    /// 1.0 == the natural life-size fit; the overlay never zooms below fit.
    @State private var userZoom: CGFloat = 1.0
    /// Top-left of the (possibly enlarged) canvas in the ZStack's coordinate
    /// space. Panned during focal zoom so the pinch point stays fixed.
    @State private var contentOrigin: CGPoint

    init(
        sourceImage: CGImage,
        document: AnnotationDocument,
        screenSize: CGSize,
        visibleRectTopLeft: CGRect,
        backingScaleFactor: CGFloat,
        screenLocalRect: CGRect,
        exportController: AnnotationExportController,
        ocrLoader: HighlighterTextRegionLoader,
        onSave: @escaping (CGImage) -> Void,
        onCopy: @escaping (CGImage) -> Void,
        onPin: @escaping (CGImage) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.sourceImage = sourceImage
        self.document = document
        self.screenSize = screenSize
        self.visibleRectTopLeft = visibleRectTopLeft
        self.backingScaleFactor = backingScaleFactor
        self.screenLocalRect = screenLocalRect
        self.exportController = exportController
        self.ocrLoader = ocrLoader
        self.onSave = onSave
        self.onCopy = onCopy
        self.onPin = onPin
        self.onCancel = onCancel

        let initialTool = InlineAnnotationStyleDefaults.persistedTool()
        let initialLineWidth = InlineAnnotationStyleDefaults.persistedLineWidth(for: initialTool)
        let initialStrokePattern = InlineAnnotationStyleDefaults.persistedStrokePattern()
        let initialCanvasRect = InlineAnnotationCanvasGeometry.canvasRect(
            imageSize: CGSize(width: sourceImage.width, height: sourceImage.height),
            screenSize: screenSize,
            screenLocalRect: screenLocalRect,
            backingScaleFactor: backingScaleFactor
        )
        self._lineWidth = State(initialValue: initialLineWidth)
        self._strokePattern = State(initialValue: initialStrokePattern)
        self._contentOrigin = State(initialValue: initialCanvasRect.origin)
    }

    private var imageSize: CGSize {
        CGSize(width: sourceImage.width, height: sourceImage.height)
    }

    private var displayScale: CGFloat {
        InlineAnnotationCanvasGeometry.displayScale(
            imageSize: imageSize,
            screenLocalRect: screenLocalRect,
            backingScaleFactor: backingScaleFactor
        )
    }

    /// The scale actually handed to the canvas: base fit scale times the user's
    /// pinch zoom. Keeps `toImagePoint` / handle chrome correct at any zoom.
    private var effectiveScale: CGFloat { displayScale * userZoom }

    /// Size of the canvas at the current effective scale. Equals the viewport
    /// (`canvasRect`) size at `userZoom == 1` and grows when zoomed in.
    private var canvasSize: CGSize {
        CGSize(width: imageSize.width * effectiveScale, height: imageSize.height * effectiveScale)
    }

    private var currentStyle: AnnotationKit.StrokeStyle {
        AnnotationKit.StrokeStyle(
            color: currentColor,
            lineWidth: lineWidth,
            opacity: currentTool == .highlighter ? 0.35 : 1.0,
            filled: filled,
            pattern: strokePattern,
            arrowHead: arrowHead
        )
    }

    private var effectiveTextFontSize: CGFloat {
        (currentTool == .text || isEditingText) ? lineWidth : CGFloat(savedTextFontSize)
    }

    private var textFillColor: AnnotationColor? {
        textFillEnabled ? .black : nil
    }

    private var textOutlineColor: AnnotationColor? {
        textOutlineEnabled ? .white : nil
    }

    private var textGlyphStrokeColor: AnnotationColor? {
        textStrokeEnabled ? .white : nil
    }

    private var canvasRect: CGRect {
        InlineAnnotationCanvasGeometry.canvasRect(
            imageSize: imageSize,
            screenSize: screenSize,
            screenLocalRect: screenLocalRect,
            backingScaleFactor: backingScaleFactor
        )
    }

    private var toolbarPlacement: InlineAnnotationToolbarLayout.Placement {
        InlineAnnotationToolbarLayout.placement(
            canvasRect: canvasRect,
            visibleRectTopLeft: visibleRectTopLeft,
            isExpanded: currentTool == .text || isEditingText
        )
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            dimmingOverlay
            canvas
                .allowsHitTesting(!exportController.isExporting)
            toolbar
                .disabled(exportController.isExporting)
            resetZoomShortcut
            escapeKeyHandler
        }
        .frame(width: screenSize.width, height: screenSize.height)
        .background(Color.clear)
        .onAppear(perform: handleAppear)
        .onDisappear {
            exportController.cancel()
            persistWidth(lineWidth, for: currentTool)
            ocrLoader.cancel()
        }
        .onChange(of: currentTool, handleToolChange)
        .onChange(of: currentColor) { _, _ in updateSelectedStyle() }
        .onChange(of: lineWidth, handleLineWidthChange)
        .onChange(of: strokePattern, handleStrokePatternChange)
        .onChange(of: filled) { _, _ in updateSelectedStyle() }
        .onChange(of: textFillEnabled) { _, _ in updateSelectedStyle() }
        .onChange(of: textOutlineEnabled) { _, _ in updateSelectedStyle() }
        .onChange(of: textStrokeEnabled) { _, _ in updateSelectedStyle() }
        .onChange(of: redactionMode) { _, _ in updateSelectedStyle() }
        .annotationToolShortcuts(
            currentTool: $currentTool,
            isEnabled: !isEditingText && !exportController.isExporting
        )
    }

    private var dimmingOverlay: some View {
        DimmingCutout(cutout: canvasRect.insetBy(dx: -1, dy: -1))
            .fill(Color.black.opacity(InlineAnnotationEditorWindow.backdropDimmingAlpha), style: FillStyle(eoFill: true))
    }

    private var canvas: some View {
        AnnotationCanvasView(
            document: document,
            sourceImage: sourceImage,
            currentTool: currentTool,
            currentStyle: currentStyle,
            redactionMode: redactionMode,
            loupeMagnification: CGFloat(savedLoupeMagnification),
            textFontSize: effectiveTextFontSize,
            textFillColor: textFillColor,
            textOutlineColor: textOutlineColor,
            textGlyphStrokeColor: textGlyphStrokeColor,
            zoomScale: effectiveScale,
            refreshTrigger: externalRedrawRevision,
            textRegions: ocrLoader.textRegions,
            commitEditingTrigger: commitEditingTrigger,
            isInteractionDisabled: exportController.isExporting,
            onDocumentChanged: { editRevision += 1 },
            onSwitchToSelect: switchToSelectTool,
            onTextEditingStarted: handleTextEditingStarted,
            onTextEditingEnded: handleTextEditingEnded,
            onMagnify: handleMagnify,
            onScroll: handleScroll,
            localInvalidation: localInvalidation,
            invalidationMailbox: invalidationMailbox,
            isAdjustingStyle: isAdjustingSizeSlider
        )
        // Render at full (possibly enlarged) size, panned by the focal offset,
        // then clip to the fixed capture-footprint viewport so a zoomed canvas
        // never covers the toolbar or spills across the screen.
        .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
        .offset(
            x: contentOrigin.x - canvasRect.minX,
            y: contentOrigin.y - canvasRect.minY
        )
        .frame(width: canvasRect.width, height: canvasRect.height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(canvasBorder)
        .position(x: canvasRect.midX, y: canvasRect.midY)
    }

    /// Zero-footprint button carrying the ⌘0 "reset zoom" shortcut. Kept in the
    /// hierarchy (opacity 0, no hit testing) so the shortcut stays live.
    private var resetZoomShortcut: some View {
        Button("", action: resetZoom)
            .keyboardShortcut("0", modifiers: .command)
            .opacity(0)
            .allowsHitTesting(false)
            .frame(width: 0, height: 0)
    }

    private var canvasBorder: some View {
        RoundedRectangle(cornerRadius: 6)
            .stroke(Color.white.opacity(0.92), lineWidth: 1.5)
            .shadow(color: .black.opacity(0.55), radius: 8)
    }

    private var toolbar: some View {
        let placement = toolbarPlacement
        return InlineAnnotationToolbar(
            currentTool: $currentTool,
            currentColor: $currentColor,
            lineWidth: $lineWidth,
            strokePattern: $strokePattern,
            filled: $filled,
            textFillEnabled: $textFillEnabled,
            textOutlineEnabled: $textOutlineEnabled,
            textStrokeEnabled: $textStrokeEnabled,
            redactionMode: $redactionMode,
            loupeMagnification: loupeMagnification,
            showsLoupeMagnification: AnnotationToolbarChrome.showsLoupeMagnification(
                for: currentTool, selectedObject: document.selectedObject
            ),
            isEditingText: isEditingText,
            textEffectsExpandUpward: placement.edge == .above,
            canUndo: document.canUndo,
            canRedo: document.canRedo,
            onUndo: undo,
            onRedo: redo,
            onSizeSliderEditingChanged: handleSizeSliderEditingChanged,
            onCancel: onCancel,
            onCopy: copy,
            onPin: pin,
            onSave: save
        )
        .frame(width: placement.rect.width, height: placement.rect.height)
        .position(x: placement.rect.midX, y: placement.rect.midY)
    }

    private func handleAppear() {
        let targetWidth = savedWidth(for: currentTool)
        if lineWidth != targetWidth {
            lineWidth = targetWidth
        }
        if strokePattern != savedStrokePattern {
            strokePattern = savedStrokePattern
        }
        ocrLoader.markActive()
        ocrLoader.loadIfNeeded(for: sourceImage, tool: currentTool)
    }

    private func handleToolChange(oldTool: AnnotationTool, newTool: AnnotationTool) {
        clearSelectionLocally()
        persistWidth(lineWidth, for: oldTool)
        lineWidth = savedWidth(for: newTool)
        ocrLoader.loadIfNeeded(for: sourceImage, tool: newTool)
    }

    private func handleLineWidthChange(oldValue: CGFloat, newValue: CGFloat) {
        updateSelectedStyle()
        if !isAdjustingSizeSlider {
            persistWidth(newValue, for: currentTool)
        }
    }

    private func handleStrokePatternChange(oldValue: StrokePattern, newValue: StrokePattern) {
        savedStrokePattern = newValue
        updateSelectedStyle()
    }

    /// Trackpad pinch. `locInView` is in the canvas's flipped, top-left coords.
    private func handleMagnify(_ magnification: CGFloat, _ locInView: CGPoint) {
        applyUserZoom(
            CanvasZoom.clampScale(userZoom * (1 + magnification), min: 1.0, max: 8.0),
            focalInView: locInView
        )
    }

    /// This overlay has no enclosing scroll view, so it routes scroll events
    /// itself: ⌘-scroll zooms toward the cursor, a plain two-finger scroll pans.
    /// Both are swallowed either way, since there is nothing else to scroll here.
    private func handleScroll(_ scroll: CanvasScrollEvent) {
        switch CanvasScrollGesture.action(
            commandHeld: scroll.commandHeld,
            isMomentum: scroll.isMomentum,
            verticalDelta: scroll.deltaY,
            horizontalDelta: scroll.deltaX,
            hasPreciseDeltas: scroll.hasPreciseDeltas
        ) {
        case let .zoom(factor):
            applyUserZoom(
                CanvasZoom.clampScale(userZoom * factor, min: 1.0, max: 8.0),
                focalInView: scroll.locationInView
            )
        case let .pan(dx, dy):
            panContent(dx: dx, dy: dy)
        case .ignore:
            break
        }
    }

    /// Focal-point zoom: keeps the content point under `locInView` fixed while
    /// scaling, then constrains the pan so the canvas keeps covering its viewport.
    private func applyUserZoom(_ newUserZoom: CGFloat, focalInView locInView: CGPoint) {
        guard newUserZoom != userZoom else { return }
        let oldScale = effectiveScale
        let newScale = displayScale * newUserZoom

        let origin = contentOrigin
        let focal = CGPoint(x: origin.x + locInView.x, y: origin.y + locInView.y)
        let zoomed = CanvasZoom.focalOffset(
            oldScale: oldScale,
            newScale: newScale,
            focalPoint: focal,
            currentOffset: origin
        )

        let newSize = CGSize(width: imageSize.width * newScale, height: imageSize.height * newScale)
        let nextOrigin = clampedOrigin(zoomed, contentSize: newSize)
        userZoom = newUserZoom
        if contentOrigin != nextOrigin {
            contentOrigin = nextOrigin
        }
    }

    /// Move the canvas by a scroll delta. No-ops at fit, where the canvas exactly
    /// covers its viewport and there is nothing to reveal, or when already clamped
    /// at the pan boundary.
    private func panContent(dx: CGFloat, dy: CGFloat) {
        guard userZoom > 1 else { return }
        let nextOrigin = clampedOrigin(
            CGPoint(x: contentOrigin.x + dx, y: contentOrigin.y + dy),
            contentSize: canvasSize
        )
        guard nextOrigin != contentOrigin else { return }
        contentOrigin = nextOrigin
    }

    /// Clamp a content origin so the canvas keeps covering the viewport. Converts
    /// into viewport-relative space for `CanvasZoom`, then back into the ZStack's
    /// coordinate space.
    private func clampedOrigin(_ origin: CGPoint, contentSize: CGSize) -> CGPoint {
        let relative = CanvasZoom.clampOffset(
            CGPoint(x: origin.x - canvasRect.minX, y: origin.y - canvasRect.minY),
            contentSize: contentSize,
            viewportSize: canvasRect.size
        )
        return CGPoint(x: relative.x + canvasRect.minX, y: relative.y + canvasRect.minY)
    }

    private func resetZoom() {
        let targetOrigin = canvasRect.origin
        if userZoom != 1 {
            userZoom = 1
        }
        if contentOrigin != targetOrigin {
            contentOrigin = targetOrigin
        }
    }

    private func switchToSelectTool() {
        clearSelectionLocally()
        currentTool = .select
    }

    private func clearSelectionLocally() {
        let previousDynamicBounds = document.selectedObject.map {
            AnnotationCanvasNSView.interactiveBounds(
                for: $0,
                isSelected: true,
                zoomScale: effectiveScale
            )
        }
        document.clearSelection()
        guard let previousDynamicBounds else { return }
        emitLocalInvalidation(dynamicPrevious: previousDynamicBounds)
    }

    private func emitLocalInvalidation(
        staticPrevious: CGRect? = nil,
        staticCurrent: CGRect? = nil,
        dynamicPrevious: CGRect? = nil,
        dynamicCurrent: CGRect? = nil,
        requiresFullStaticCanvas: Bool = false,
        requiresFullDynamicCanvas: Bool = false
    ) {
        localInvalidation = invalidationMailbox.enqueue(
            staticPrevious: staticPrevious,
            staticCurrent: staticCurrent,
            dynamicPrevious: dynamicPrevious,
            dynamicCurrent: dynamicCurrent,
            requiresFullStaticCanvas: requiresFullStaticCanvas,
            requiresFullDynamicCanvas: requiresFullDynamicCanvas
        )
    }

    private func handleSizeSliderEditingChanged(_ isEditing: Bool) {
        isAdjustingSizeSlider = isEditing
        if !isEditing {
            persistWidth(lineWidth, for: currentTool)
            if let pixelate = document.selectedObject as? PixelateObject {
                let bounds = AnnotationCanvasNSView.renderBounds(for: pixelate)
                emitLocalInvalidation(staticPrevious: bounds, staticCurrent: bounds)
                PixelateObject.prewarmInteractiveCache(
                    for: sourceImage,
                    blockSize: pixelate.blockSize,
                    mode: pixelate.mode
                )
            }
        }
    }

    /// A zero-size button is the same key-equivalent mechanism the toolbar's
    /// Close button used to use, so Esc keeps working without focus. Unlike
    /// that button, this one never closes the editor — see
    /// `AnnotationEscapePolicy` for the full precedence.
    private var escapeKeyHandler: some View {
        Button(action: handleEscape) { EmptyView() }
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
            .keyboardShortcut(.escape, modifiers: [])
    }

    private func handleEscape() {
        switch AnnotationEscapePolicy.action(
            isEditingText: isEditingText,
            isCropMode: false,
            currentTool: currentTool,
            hasSelection: document.selectedObjectID != nil
        ) {
        case .commitTextEditing:
            commitEditingTrigger += 1
        case .exitCropMode:
            // Unreachable here (isCropMode is always false above). Kept so
            // this switch stays exhaustive and matches AnnotationEditorWindow.
            break
        case .switchToSelectTool:
            switchToSelectTool()
        case .clearSelection:
            clearSelectionLocally()
        case .none:
            break
        }
    }

    private func handleTextEditingStarted(
        fontSize: CGFloat,
        hasFill: Bool,
        hasOutline: Bool,
        hasStroke: Bool
    ) {
        isEditingText = true
        textFillEnabled = hasFill
        textOutlineEnabled = hasOutline
        textStrokeEnabled = hasStroke
        if lineWidth != fontSize {
            lineWidth = fontSize
        }
    }

    private func handleTextEditingEnded() {
        isEditingText = false
        savedTextFontSize = Double(lineWidth)
    }

    private func undo() {
        document.undo()
        editRevision += 1
        externalRedrawRevision += 1
    }

    private func redo() {
        document.redo()
        editRevision += 1
        externalRedrawRevision += 1
    }

    private func savedWidth(for tool: AnnotationTool) -> CGFloat {
        switch tool {
        case .pixelate: return CGFloat(savedBlockSize)
        case .counter: return CGFloat(savedCounterSize)
        case .highlighter: return CGFloat(savedHighlighterWidth)
        case .text: return CGFloat(savedTextFontSize)
        default: return CGFloat(savedLineWidth)
        }
    }

    private func persistWidth(_ width: CGFloat, for tool: AnnotationTool) {
        switch tool {
        case .pixelate: savedBlockSize = Double(width)
        case .counter: savedCounterSize = Double(width)
        case .highlighter: savedHighlighterWidth = Double(width)
        case .text: savedTextFontSize = Double(width)
        default: savedLineWidth = Double(width)
        }
    }

    /// Shows the selected loupe's own magnification; choosing one also sets it for new loupes.
    private var loupeMagnification: Binding<CGFloat> {
        Binding(
            get: { (document.selectedObject as? LoupeObject)?.magnification ?? CGFloat(savedLoupeMagnification) },
            set: { newValue in
                savedLoupeMagnification = Double(newValue)
                guard let loupe = document.selectedObject as? LoupeObject else { return }
                let oldStaticBounds = AnnotationCanvasNSView.renderBounds(for: loupe)
                let oldDynamicBounds = AnnotationCanvasNSView.interactiveBounds(
                    for: loupe,
                    isSelected: true,
                    zoomScale: effectiveScale
                )
                loupe.magnification = newValue
                let newStaticBounds = AnnotationCanvasNSView.renderBounds(for: loupe)
                let newDynamicBounds = AnnotationCanvasNSView.interactiveBounds(
                    for: loupe,
                    isSelected: true,
                    zoomScale: effectiveScale
                )
                editRevision += 1
                emitLocalInvalidation(
                    staticPrevious: oldStaticBounds,
                    staticCurrent: newStaticBounds,
                    dynamicPrevious: oldDynamicBounds,
                    dynamicCurrent: newDynamicBounds
                )
            }
        )
    }

    private func updateSelectedStyle() {
        if let obj = document.selectedObject {
            let oldStaticBounds = AnnotationCanvasNSView.renderBounds(for: obj)
            let oldDynamicBounds = AnnotationCanvasNSView.interactiveBounds(
                for: obj,
                isSelected: true,
                zoomScale: effectiveScale
            )
            if let pixelate = obj as? PixelateObject {
                pixelate.blockSize = lineWidth
                pixelate.mode = redactionMode
                pixelate.style = currentStyle
            } else if let counter = obj as? CounterObject {
                counter.radius = lineWidth
                counter.style = AnnotationKit.StrokeStyle(
                    color: currentColor,
                    lineWidth: lineWidth,
                    filled: filled
                )
            } else if let text = obj as? TextObject {
                text.fillColor = textFillColor
                text.outlineColor = textOutlineColor
                text.glyphStrokeColor = textGlyphStrokeColor
                text.style = currentStyle
            } else {
                obj.style = currentStyle
            }
            let newStaticBounds = AnnotationCanvasNSView.renderBounds(for: obj)
            let newDynamicBounds = AnnotationCanvasNSView.interactiveBounds(
                for: obj,
                isSelected: true,
                zoomScale: effectiveScale
            )
            editRevision += 1
            emitLocalInvalidation(
                staticPrevious: oldStaticBounds,
                staticCurrent: newStaticBounds,
                dynamicPrevious: oldDynamicBounds,
                dynamicCurrent: newDynamicBounds
            )
        }
    }

    private struct InlineExportEditRevision: Equatable {
        let sourceImageID: ObjectIdentifier
        let objectIDs: [ObjectID]
        let canUndo: Bool
        let canRedo: Bool
        let editRevision: Int
    }

    private func currentExportEditRevision() -> InlineExportEditRevision {
        InlineExportEditRevision(
            sourceImageID: ObjectIdentifier(sourceImage),
            objectIDs: document.objects.map(\.id),
            canUndo: document.canUndo,
            canRedo: document.canRedo,
            editRevision: editRevision
        )
    }

    private func performExportAction(_ completion: @escaping (CGImage) -> Void) {
        exportController.export(
            beforeCommit: { commitEditingTrigger += 1 },
            makeSnapshot: {
                AnnotationRenderSnapshot(
                    sourceImage: sourceImage,
                    objects: document.objects.map { $0.copyForRendering() }
                )
            },
            captureEditGuard: {
                let snapshotRevision = currentExportEditRevision()
                return { currentExportEditRevision() == snapshotRevision }
            },
            render: { snapshot in
                AnnotationRenderer.render(sourceImage: snapshot.sourceImage, objects: snapshot.objects)
            },
            onRendered: completion
        )
    }

    private func save() {
        performExportAction(onSave)
    }

    private func copy() {
        performExportAction(onCopy)
    }

    private func pin() {
        performExportAction(onPin)
    }
}

private struct DimmingCutout: Shape {
    let cutout: CGRect

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        path.addRoundedRect(in: cutout, cornerSize: CGSize(width: 6, height: 6))
        return path
    }
}

private struct InlineAnnotationToolbar: View {
    @Binding var currentTool: AnnotationTool
    @Binding var currentColor: AnnotationColor
    @Binding var lineWidth: CGFloat
    @Binding var strokePattern: StrokePattern
    @Binding var filled: Bool
    @Binding var textFillEnabled: Bool
    @Binding var textOutlineEnabled: Bool
    @Binding var textStrokeEnabled: Bool
    @Binding var redactionMode: RedactionMode
    @Binding var loupeMagnification: CGFloat
    let showsLoupeMagnification: Bool

    let isEditingText: Bool
    let textEffectsExpandUpward: Bool
    let canUndo: Bool
    let canRedo: Bool
    let onUndo: () -> Void
    let onRedo: () -> Void
    var onSizeSliderEditingChanged: (Bool) -> Void = { _ in }
    let onCancel: () -> Void
    let onCopy: () -> Void
    let onPin: () -> Void
    let onSave: () -> Void

    private static let primaryControlsWidth: CGFloat = 257

    private var isFontSizeMode: Bool {
        currentTool == .text || isEditingText
    }

    var body: some View {
        VStack(spacing: 0) {
            if textEffectsExpandUpward && isFontSizeMode {
                textEffectsBand
            }

            mainRow
                .frame(height: InlineAnnotationToolbarLayout.compactHeight)

            if !textEffectsExpandUpward && isFontSizeMode {
                textEffectsBand
            }
        }
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.32), radius: 18, y: 8)
        .environment(\.colorScheme, .dark)
    }

    private var mainRow: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        toolButton(.select)
                        toolButton(.arrow)
                        toolButton(.line)
                        toolButton(.rectangle)
                        toolButton(.ellipse)
                        toolButton(.text)
                        toolButton(.freehand)
                        toolButton(.pixelate)
                        toolButton(.counter)
                        toolButton(.highlighter)
                    }

                    divider

                    AnnotationColorControls(
                        currentColor: $currentColor,
                        swatchSize: 17,
                        selectedRingColor: .white
                    )

                    divider

                    primaryControls

                    divider

                    undoRedoControls
                }
            }

            Spacer(minLength: 4)

            actionControls
        }
        .padding(.horizontal, 14)
    }

    private var textEffectsBand: some View {
        VStack(spacing: 0) {
            if !textEffectsExpandUpward {
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: 0.5)
            }
            textEffectsGroup
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if textEffectsExpandUpward {
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: 0.5)
            }
        }
        .frame(height: InlineAnnotationToolbarLayout.textEffectsRowHeight)
    }

    private var primaryControls: some View {
        HStack(spacing: 7) {
            if !(currentTool == .pixelate && redactionMode == .solid) {
                Slider(
                    value: $lineWidth,
                    in: sliderRange,
                    step: sliderStep,
                    onEditingChanged: onSizeSliderEditingChanged
                )
                    .frame(width: 82)
                    .help(sliderHelp)
            } else {
                Color.clear
                    .frame(width: 82, height: 28)
                    .accessibilityHidden(true)
            }

            if currentTool == .pixelate {
                Picker("", selection: $redactionMode) {
                    ForEach(RedactionMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 168)
                .help("Redaction Mode")
            }

            if currentTool == .arrow || currentTool == .line {
                Picker("", selection: $strokePattern) {
                    ForEach(StrokePattern.allCases, id: \.self) { pattern in
                        StrokePatternGlyph(pattern: pattern)
                            .tag(pattern)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 104)
                .help("Stroke Pattern")
            }

            if showsLoupeMagnification {
                AnnotationToolbarLoupeMagnificationControl(selection: $loupeMagnification)
            } else if currentTool != .counter
                && currentTool != .arrow
                && currentTool != .line
                && currentTool != .highlighter
                && currentTool != .pixelate
                && !isFontSizeMode {
                iconButton(
                    systemName: filled ? "square.fill" : "square",
                    help: "Fill Shape",
                    isActive: filled,
                    action: { filled.toggle() }
                )
            }
        }
        .frame(width: Self.primaryControlsWidth, alignment: .leading)
    }

    private var undoRedoControls: some View {
        HStack(spacing: 4) {
            iconButton(
                systemName: "arrow.uturn.backward",
                help: "Undo",
                isEnabled: canUndo,
                action: onUndo
            )
            .keyboardShortcut("z", modifiers: .command)

            iconButton(
                systemName: "arrow.uturn.forward",
                help: "Redo",
                isEnabled: canRedo,
                action: onRedo
            )
            .keyboardShortcut("z", modifiers: [.command, .shift])
        }
    }

    private var actionControls: some View {
        HStack(spacing: 4) {
            iconButton(systemName: "xmark", help: "Close", action: onCancel)
            copyActionButton
            iconButton(systemName: "pin", help: "Pin to Screen", action: onPin)
                .keyboardShortcut("p", modifiers: .command)
            iconButton(systemName: "square.and.arrow.down", help: "Save", isPrimary: true, action: onSave)
                .keyboardShortcut("s", modifiers: .command)
        }
    }

    @ViewBuilder
    private var copyActionButton: some View {
        let button = iconButton(
            systemName: "doc.on.doc",
            help: "Copy Image and Close (⌘C · ⏎ · ⌘⇧C)",
            action: onCopy
        )
        .keyboardShortcut("c", modifiers: [.command, .shift])
        if isEditingText {
            // Leave ⌘C and Return to the text field being edited.
            button
        } else {
            button.background {
                ZStack {
                    hiddenCopyShortcut(.return, modifiers: [])
                    // Plain ⌘C only reaches here when the canvas declined it,
                    // i.e. no annotation object is selected (issue #236/#237).
                    hiddenCopyShortcut(KeyEquivalent("c"), modifiers: .command)
                }
            }
        }
    }

    private func hiddenCopyShortcut(
        _ key: KeyEquivalent,
        modifiers: EventModifiers
    ) -> some View {
        Button(action: onCopy) { EmptyView() }
            .keyboardShortcut(key, modifiers: modifiers)
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }

    private var textEffectsGroup: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                textEffectToggle("Fill", isOn: $textFillEnabled, help: "Text Fill")
                textEffectToggle("Outline", isOn: $textOutlineEnabled, help: "Text Box Outline")
                textEffectToggle("Trace", isOn: $textStrokeEnabled, help: "Text Trace")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func textEffectToggle(
        _ title: LocalizedStringKey,
        isOn: Binding<Bool>,
        help: LocalizedStringKey
    ) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .frame(minWidth: 46, minHeight: 20)
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .help(help)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 1, height: 30)
    }

    private var sliderRange: ClosedRange<CGFloat> {
        if isFontSizeMode { return 12...120 }
        switch currentTool {
        case .pixelate: return 4...48
        case .counter: return 12...40
        case .highlighter: return 10...100
        default: return 1...40
        }
    }

    private var sliderStep: CGFloat {
        switch currentTool {
        case .pixelate, .highlighter: return 2
        default: return 1
        }
    }

    private var sliderHelp: String {
        if isFontSizeMode { return "\(String(localized: "Font Size")): \(Int(lineWidth))" }
        switch currentTool {
        case .pixelate: return "\(String(localized: "Block Size")): \(Int(lineWidth))"
        case .counter: return "\(String(localized: "Counter Size")): \(Int(lineWidth))"
        case .highlighter: return "\(String(localized: "Highlighter Width")): \(Int(lineWidth))"
        default: return "\(String(localized: "Line Width")): \(Int(lineWidth))"
        }
    }

    @ViewBuilder
    private func toolButton(_ tool: AnnotationTool) -> some View {
        Button(action: { currentTool = tool }) {
            Group {
                if tool == .text {
                    Text(verbatim: "Aa")
                        .font(.system(size: 13, weight: .semibold))
                } else {
                    Image(systemName: iconName(for: tool))
                        .font(.system(size: 14, weight: .medium))
                }
            }
            .foregroundStyle(.white)
            .frame(width: 29, height: 28)
            .background(currentTool == tool ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.001))
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .help(tool.localizedShortcutHelpTitle)
    }

    private func iconButton(
        systemName: String,
        help: LocalizedStringKey,
        isActive: Bool = false,
        isPrimary: Bool = false,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 28)
                .background(buttonBackground(isActive: isActive, isPrimary: isPrimary, isEnabled: isEnabled))
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.35)
        .help(help)
    }

    private func buttonBackground(isActive: Bool, isPrimary: Bool, isEnabled: Bool) -> Color {
        if !isEnabled { return Color.white.opacity(0.06) }
        if isPrimary { return Color.accentColor.opacity(0.82) }
        if isActive { return Color.accentColor.opacity(0.45) }
        return Color.white.opacity(0.10)
    }

    private func iconName(for tool: AnnotationTool) -> String {
        switch tool {
        case .select: return "cursorarrow"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .text: return "textformat"
        case .freehand: return "pencil.tip"
        case .pixelate: return "eye.slash.fill"
        case .counter: return "number.circle.fill"
        case .highlighter: return "highlighter"
        case .spotlight: return "flashlight.on.fill"
        case .loupe: return "plus.magnifyingglass"
        }
    }

}
