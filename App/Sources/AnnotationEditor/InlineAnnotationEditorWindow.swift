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
        handleAnnotationKeyEquivalent(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        guard !handleAnnotationSendEvent(event) else { return }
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

private struct InlineAnnotationEditorView: View {
    let sourceImage: CGImage
    let document: AnnotationDocument
    let screenSize: CGSize
    let visibleRectTopLeft: CGRect
    let backingScaleFactor: CGFloat
    let screenLocalRect: CGRect
    let exportController: AnnotationExportController
    let onSave: (CGImage) -> Void
    let onCopy: (CGImage) -> Void
    let onPin: (CGImage) -> Void
    let onCancel: () -> Void

    @State private var session: AnnotationToolSession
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
        self.onSave = onSave
        self.onCopy = onCopy
        self.onPin = onPin
        self.onCancel = onCancel

        let initialCanvasRect = InlineAnnotationCanvasGeometry.canvasRect(
            imageSize: CGSize(width: sourceImage.width, height: sourceImage.height),
            screenSize: screenSize,
            screenLocalRect: screenLocalRect,
            backingScaleFactor: backingScaleFactor
        )
        let toolSession = AnnotationToolSession(
            document: document,
            sourceImage: sourceImage,
            ocrLoader: ocrLoader
        )
        toolSession.zoomScale = InlineAnnotationCanvasGeometry.displayScale(
            imageSize: CGSize(width: sourceImage.width, height: sourceImage.height),
            screenLocalRect: screenLocalRect,
            backingScaleFactor: backingScaleFactor
        )
        self._session = State(initialValue: toolSession)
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
            isExpanded: session.isFontSizeMode
        )
    }

    var body: some View {
        @Bindable var bindableSession = session
        return ZStack(alignment: .topLeading) {
            dimmingOverlay
            canvas
                .allowsHitTesting(!exportController.isExporting)
            toolbar
                .disabled(exportController.isExporting)
            resetZoomShortcut
            AnnotationEscapeKeyHandler { session.handleEscape() }
        }
        .frame(width: screenSize.width, height: screenSize.height)
        .background(Color.clear)
        .onAppear {
            session.zoomScale = effectiveScale
            session.handleAppear()
        }
        .onChange(of: effectiveScale) { _, newScale in
            session.zoomScale = newScale
        }
        .onDisappear {
            exportController.cancel()
            session.handleDisappear()
        }
        .annotationToolShortcuts(
            currentTool: $bindableSession.currentTool,
            isEnabled: !session.isEditingText && !exportController.isExporting
        )
    }

    private var dimmingOverlay: some View {
        DimmingCutout(cutout: canvasRect.insetBy(dx: -1, dy: -1))
            .fill(Color.black.opacity(InlineAnnotationEditorWindow.backdropDimmingAlpha), style: FillStyle(eoFill: true))
    }

    private var canvas: some View {
        AnnotationCanvasView(
            session: session,
            sourceImage: sourceImage,
            zoomScale: effectiveScale,
            isInteractionDisabled: exportController.isExporting,
            onMagnify: handleMagnify,
            onScroll: handleScroll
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
            session: session,
            textEffectsExpandUpward: placement.edge == .above,
            onCancel: onCancel,
            onCopy: { performExportAction(onCopy) },
            onPin: { performExportAction(onPin) },
            onSave: { performExportAction(onSave) }
        )
        .frame(width: placement.rect.width, height: placement.rect.height)
        .position(x: placement.rect.midX, y: placement.rect.midY)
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

    private func currentExportEditRevision() -> AnnotationExportEditRevision<Bool> {
        AnnotationExportEditRevision(
            sourceImage: sourceImage,
            document: document,
            editRevision: session.editRevision,
            extra: false
        )
    }

    private func performExportAction(_ completion: @escaping (CGImage) -> Void) {
        exportController.export(
            beforeCommit: { session.commitEditingTrigger += 1 },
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
    @Bindable var session: AnnotationToolSession
    let textEffectsExpandUpward: Bool
    let onCancel: () -> Void
    let onCopy: () -> Void
    let onPin: () -> Void
    let onSave: () -> Void

    private static let primaryControlsWidth: CGFloat = 257
    private static let tools: [AnnotationTool] = [
        .select, .arrow, .line, .rectangle, .ellipse,
        .text, .freehand, .pixelate, .counter, .highlighter
    ]

    var body: some View {
        VStack(spacing: 0) {
            if textEffectsExpandUpward && session.isFontSizeMode {
                textEffectsBand
            }

            mainRow
                .frame(height: InlineAnnotationToolbarLayout.compactHeight)

            if !textEffectsExpandUpward && session.isFontSizeMode {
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
                        ForEach(Self.tools, id: \.self) { tool in
                            toolButton(tool)
                        }
                    }

                    AnnotationToolbarDivider()

                    AnnotationColorControls(
                        currentColor: $session.style.color,
                        swatchSize: 17,
                        selectedRingColor: .white
                    )

                    AnnotationToolbarDivider()

                    primaryControls

                    AnnotationToolbarDivider()

                    AnnotationToolbarUndoRedoGroup(
                        canUndo: session.document.canUndo,
                        canRedo: session.document.canRedo,
                        onUndo: { session.undo() },
                        onRedo: { session.redo() }
                    )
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
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    textEffectToggle("Fill", isOn: $session.style.textFillEnabled, help: "Text Fill")
                    textEffectToggle("Outline", isOn: $session.style.textOutlineEnabled, help: "Text Box Outline")
                    textEffectToggle("Trace", isOn: $session.style.textStrokeEnabled, help: "Text Trace")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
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
            if session.isFontSizeMode || !(session.currentTool == .pixelate && session.style.redactionMode == .solid) {
                Slider(
                    value: $session.sliderValue,
                    in: AnnotationToolbarChrome.sizeRange(for: session.currentTool, isFontSizeMode: session.isFontSizeMode),
                    step: AnnotationToolbarChrome.sizeStep(for: session.currentTool, isFontSizeMode: session.isFontSizeMode),
                    onEditingChanged: { session.handleSizeSliderEditingChanged($0) }
                )
                .frame(width: 82)
                .help(AnnotationToolbarChrome.sizeHelp(
                    for: session.currentTool,
                    isFontSizeMode: session.isFontSizeMode,
                    value: session.sliderValue
                ))
            } else {
                Color.clear
                    .frame(width: 82, height: 28)
                    .accessibilityHidden(true)
            }

            if session.currentTool == .pixelate && !session.isFontSizeMode {
                AnnotationToolbarRedactionModeControl(selection: $session.style.redactionMode)
            }

            if session.currentTool == .arrow || session.currentTool == .line {
                AnnotationToolbarStrokePatternControl(selection: $session.style.strokePattern)
            }

            if session.showsLoupeMagnification() {
                AnnotationToolbarLoupeMagnificationControl(selection: session.loupeMagnificationBinding)
            } else if AnnotationToolbarChrome.showsFillToggle(for: session.currentTool, isFontSizeMode: session.isFontSizeMode) {
                AnnotationToolbarIconButton(
                    systemName: session.style.filled ? "square.fill" : "square",
                    help: "Fill Shape",
                    isActive: session.style.filled,
                    action: { session.style.filled.toggle() }
                )
            }
        }
        .frame(width: Self.primaryControlsWidth, alignment: .leading)
    }

    private var actionControls: some View {
        HStack(spacing: 4) {
            AnnotationToolbarIconButton(systemName: "xmark", help: "Close", action: onCancel)
            AnnotationToolbarCopyActionButton(isEditingText: session.isEditingText, action: onCopy)
            AnnotationToolbarIconButton(systemName: "pin", help: "Pin to Screen", action: onPin)
                .keyboardShortcut("p", modifiers: .command)
            AnnotationToolbarIconButton(systemName: "square.and.arrow.down", help: "Save", isPrimary: true, action: onSave)
                .keyboardShortcut("s", modifiers: .command)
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

    private func toolButton(_ tool: AnnotationTool) -> some View {
        Button(action: { session.currentTool = tool }) {
            AnnotationToolGlyph(tool: tool)
                .foregroundStyle(.white)
                .frame(width: 29, height: 28)
                .background(session.currentTool == tool ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.001))
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .help(tool.localizedShortcutHelpTitle)
    }
}
