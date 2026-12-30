import AppKit
import SwiftUI
import AnnotationKit
import CaptureKit
import OCRKit
import SharedKit

@MainActor
final class InlineAnnotationEditorWindow: NSPanel, NSWindowDelegate {
    let document: AnnotationDocument
    private let onCloseCallback: () -> Void
    /// Injectable so tests never present a real modal alert.
    var confirmDiscard: () -> Bool = { false }

    init(
        image: CGImage,
        screen: NSScreen,
        screenLocalRect: CGRect,
        includeAnnotations: Bool = false,
        onSave: @escaping (AnnotationExport) -> Void,
        onCopy: @escaping (AnnotationExport) -> Void,
        onPin: @escaping (AnnotationExport, CGRect?) -> Void,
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

        let view = InlineAnnotationEditorView(
            sourceImage: image,
            document: document,
            screenSize: screen.frame.size,
            screenLocalRect: screenLocalRect,
            includeAnnotations: includeAnnotations,
            onSave: { [weak self] rendered in
                onSave(rendered)
                self?.close()
            },
            onCopy: { [weak self] rendered in
                onCopy(rendered)
                self?.close()
            },
            onPin: { [weak self] rendered in
                onPin(rendered, pinAnchor)
                self?.close()
            },
            onCancel: { [weak self] in
                self?.requestClose()
            }
        )

        self.contentView = NSHostingView(rootView: view)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func show() {
        orderFrontRegardless()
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

private struct InlineAnnotationEditorView: View {
    let sourceImage: CGImage
    let document: AnnotationDocument
    let screenSize: CGSize
    let screenLocalRect: CGRect
    let includeAnnotations: Bool
    let onSave: (AnnotationExport) -> Void
    let onCopy: (AnnotationExport) -> Void
    let onPin: (AnnotationExport) -> Void
    let onCancel: () -> Void

    @State private var numberHints = AnnotationToolNumberHints()
    @State private var currentTool = AnnotationTool.lastUsed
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
    @AppStorage("annotationTextFillEnabled") private var textFillEnabled: Bool = false
    @AppStorage("annotationTextOutlineEnabled") private var textOutlineEnabled: Bool = false
    @AppStorage("annotationTextStrokeEnabled") private var textStrokeEnabled: Bool = true

    @State private var lineWidth: CGFloat = 3
    @State private var strokePattern: StrokePattern = .solid
    @State private var isEditingText = false
    @State private var refreshTrigger = 0
    @State private var commitEditingTrigger = 0
    @State private var textRegions: [CGRect] = []
    /// User-applied pinch zoom multiplier layered on top of `displayScale`.
    /// 1.0 == the natural life-size fit; the overlay never zooms below fit.
    @State private var userZoom: CGFloat = 1.0
    /// Top-left of the (possibly enlarged) canvas in the ZStack's coordinate
    /// space. Panned during focal zoom so the pinch point stays fixed.
    @State private var contentOrigin: CGPoint = .zero
    @State private var didInitOrigin = false

    private var imageSize: CGSize {
        CGSize(width: sourceImage.width, height: sourceImage.height)
    }

    private var displayScale: CGFloat {
        CaptureDisplayGeometry.displayScale(
            imageSize: imageSize,
            screenRect: screenLocalRect
        ) ?? 1
    }

    /// The scale actually handed to the canvas: base fit scale times the user's
    /// pinch zoom. Keeps `toImagePoint` / handle chrome correct at any zoom.
    private var effectiveScale: CGFloat { displayScale * userZoom }

    /// Size of the canvas at the current effective scale. Equals the viewport
    /// (`canvasRect`) size at `userZoom == 1` and grows when zoomed in.
    private var canvasSize: CGSize {
        CGSize(width: imageSize.width * effectiveScale, height: imageSize.height * effectiveScale)
    }

    /// Content top-left, falling back to the viewport origin until the first
    /// layout initializes it, so the canvas doesn't flash offset on appear.
    private var resolvedContentOrigin: CGPoint {
        didInitOrigin ? contentOrigin : canvasRect.origin
    }

    private var currentStyle: AnnotationKit.StrokeStyle {
        AnnotationKit.StrokeStyle(
            color: currentColor,
            lineWidth: lineWidth,
            opacity: currentTool == .highlighter ? 0.35 : 1.0,
            filled: filled,
            pattern: strokePattern,
            arrowHead: ArrowHeadStyle(rawValue: UserDefaults.standard.string(forKey: "annotationArrowHead") ?? "") ?? .standard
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
        let width = imageSize.width * displayScale
        let height = imageSize.height * displayScale
        let screenTopY = screenSize.height - screenLocalRect.maxY
        return CGRect(
            x: screenLocalRect.midX - width / 2,
            y: screenTopY + (screenLocalRect.height - height) / 2,
            width: width,
            height: height
        )
    }

    private var toolbarRect: CGRect {
        let margin: CGFloat = 16
        let gap: CGFloat = 12
        let toolbarWidth = max(360, min(screenSize.width - margin * 2, 880))
        let toolbarHeight: CGFloat = (currentTool == .text || isEditingText) ? 102 : 58
        let targetX = canvasRect.midX - toolbarWidth / 2
        let maxX = max(margin, screenSize.width - toolbarWidth - margin)
        let x = min(max(targetX, margin), maxX)

        let belowY = canvasRect.maxY + gap
        let y: CGFloat
        if belowY + toolbarHeight <= screenSize.height - margin {
            y = belowY
        } else {
            y = max(margin, canvasRect.minY - toolbarHeight - gap)
        }

        return CGRect(x: x, y: y, width: toolbarWidth, height: toolbarHeight)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            dimmingOverlay
            canvas
            toolbar
            resetZoomShortcut
            escapeKeyHandler
        }
        .frame(width: screenSize.width, height: screenSize.height)
        .background(Color.clear)
        .onAppear(perform: handleAppear)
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
            currentTool: $currentTool, tools: InlineAnnotationToolbar.tools,
            numberHints: numberHints, isEnabled: !isEditingText
        )
    }

    private var dimmingOverlay: some View {
        DimmingCutout(cutout: canvasRect.insetBy(dx: -1, dy: -1))
            .fill(Color.black.opacity(0.34), style: FillStyle(eoFill: true))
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
            refreshTrigger: refreshTrigger,
            textRegions: textRegions,
            commitEditingTrigger: commitEditingTrigger,
            onSwitchToSelect: switchToSelectTool,
            onTextEditingStarted: handleTextEditingStarted,
            onTextEditingEnded: handleTextEditingEnded,
            onMagnify: handleMagnify,
            onScroll: handleScroll
        )
        // Render at full (possibly enlarged) size, panned by the focal offset,
        // then clip to the fixed capture-footprint viewport so a zoomed canvas
        // never covers the toolbar or spills across the screen.
        .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
        .offset(
            x: resolvedContentOrigin.x - canvasRect.minX,
            y: resolvedContentOrigin.y - canvasRect.minY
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
        InlineAnnotationToolbar(
            numberHints: numberHints,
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
            canUndo: document.canUndo,
            canRedo: document.canRedo,
            onUndo: undo,
            onRedo: redo,
            onCancel: onCancel,
            onCopy: copy,
            onPin: pin,
            onSave: save
        )
        .frame(width: toolbarRect.width, height: toolbarRect.height)
        .position(x: toolbarRect.midX, y: toolbarRect.midY)
    }

    private func handleAppear() {
        if !didInitOrigin {
            contentOrigin = canvasRect.origin
            didInitOrigin = true
        }
        lineWidth = savedWidth(for: currentTool)
        strokePattern = savedStrokePattern
        Task {
            if let regions = try? await OCRProcessFallback.recognize(
                image: sourceImage,
                level: .fast,
                detectURLs: false
            ) {
                textRegions = regions.map(\.boundingBox)
            }
        }
    }

    private func handleToolChange(oldTool: AnnotationTool, newTool: AnnotationTool) {
        AnnotationTool.lastUsed = newTool
        document.clearSelection()
        persistWidth(lineWidth, for: oldTool)
        lineWidth = savedWidth(for: newTool)
    }

    private func handleLineWidthChange(oldValue: CGFloat, newValue: CGFloat) {
        updateSelectedStyle()
        persistWidth(newValue, for: currentTool)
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

        let origin = resolvedContentOrigin
        let focal = CGPoint(x: origin.x + locInView.x, y: origin.y + locInView.y)
        let zoomed = CanvasZoom.focalOffset(
            oldScale: oldScale,
            newScale: newScale,
            focalPoint: focal,
            currentOffset: origin
        )

        let newSize = CGSize(width: imageSize.width * newScale, height: imageSize.height * newScale)
        userZoom = newUserZoom
        contentOrigin = clampedOrigin(zoomed, contentSize: newSize)
        didInitOrigin = true
    }

    /// Move the canvas by a scroll delta. No-ops at fit, where the canvas exactly
    /// covers its viewport and there is nothing to reveal.
    private func panContent(dx: CGFloat, dy: CGFloat) {
        guard userZoom > 1 else { return }
        let origin = resolvedContentOrigin
        contentOrigin = clampedOrigin(
            CGPoint(x: origin.x + dx, y: origin.y + dy),
            contentSize: canvasSize
        )
        didInitOrigin = true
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
        userZoom = 1
        contentOrigin = canvasRect.origin
        didInitOrigin = true
    }

    private func switchToSelectTool() {
        document.clearSelection()
        currentTool = .select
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
            document.clearSelection()
            refreshTrigger += 1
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
        refreshTrigger += 1
    }

    private func redo() {
        document.redo()
        refreshTrigger += 1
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
                loupe.magnification = newValue
                refreshTrigger += 1
            }
        )
    }

    private func updateSelectedStyle() {
        if let obj = document.selectedObject {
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
            refreshTrigger += 1
        }
    }

    private func renderedOutputImage() -> AnnotationExport? {
        AnnotationRenderer.export(sourceImage: sourceImage, objects: document.objects, includeAnnotations: includeAnnotations)
    }

    private func save() {
        commitEditingTrigger += 1
        DispatchQueue.main.async {
            if let rendered = renderedOutputImage() {
                onSave(rendered)
            }
        }
    }

    private func copy() {
        commitEditingTrigger += 1
        DispatchQueue.main.async {
            if let rendered = renderedOutputImage() {
                onCopy(rendered)
            }
        }
    }

    private func pin() {
        commitEditingTrigger += 1
        DispatchQueue.main.async {
            if let rendered = renderedOutputImage() {
                onPin(rendered)
            }
        }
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
    static let tools: [AnnotationTool] = [
        .select, .arrow, .line, .rectangle, .ellipse, .text, .freehand, .pixelate, .counter, .highlighter,
    ]

    let numberHints: AnnotationToolNumberHints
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
    let canUndo: Bool
    let canRedo: Bool
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onCancel: () -> Void
    let onCopy: () -> Void
    let onPin: () -> Void
    let onSave: () -> Void

    private var isFontSizeMode: Bool {
        currentTool == .text || isEditingText
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    ForEach(Self.tools, id: \.self) { tool in
                        toolButton(tool)
                    }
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

                Spacer(minLength: 4)

                actionControls
            }

            if isFontSizeMode {
                textEffectsGroup
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.32), radius: 18, y: 8)
        .environment(\.colorScheme, .dark)
    }

    private var primaryControls: some View {
        HStack(spacing: 7) {
            if !(currentTool == .pixelate && redactionMode == .solid) {
                SteppedSlider(value: $lineWidth, range: sliderRange, step: sliderStep)
                    .frame(width: 82)
                    .help(sliderHelp)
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
            .overlay(alignment: .bottom) {
                AnnotationToolNumberHint(tool: tool, tools: Self.tools, hints: numberHints)
                    // The 28 pt inline button has extra room in the toolbar padding.
                    .offset(y: 6)
            }
        }
        .buttonStyle(.plain)
        .help(AnnotationToolShortcut.helpTitle(tool.localizedToolName, for: tool, in: Self.tools))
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
