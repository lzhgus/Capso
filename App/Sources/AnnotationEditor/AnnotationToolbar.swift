// App/Sources/AnnotationEditor/AnnotationToolbar.swift
import AppKit
import SwiftUI
import AnnotationKit

struct AnnotationToolbar: View {
    @Binding var currentTool: AnnotationTool
    @Binding var currentColor: AnnotationColor
    @Binding var lineWidth: CGFloat
    @Binding var strokePattern: StrokePattern
    @Binding var arrowHead: ArrowHeadStyle
    @Binding var filled: Bool
    @Binding var textFillEnabled: Bool
    @Binding var textOutlineEnabled: Bool
    @Binding var textStrokeEnabled: Bool
    @Binding var redactionMode: RedactionMode
    @Binding var showBeautifyPanel: Bool
    /// True when an inline text edit is active (either via the text tool or
    /// by double-clicking an existing TextObject in select mode). When set,
    /// the size slider behaves as a Font Size control regardless of the
    /// currently selected tool — so users can keep tuning size while typing.
    var isEditingText: Bool = false
    let canUndo: Bool
    let canRedo: Bool
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onSave: () -> Void
    let onCopy: () -> Void
    let onPin: () -> Void
    let dragThumbnail: NSImage
    var dragController: AnnotationDragController? = nil
    var onPrepareDrag: () -> Void = {}
    let onDragStarted: (UUID) -> Void
    let onDragEnded: (Bool, UUID) -> Void
    let isDragDisabled: Bool
    var onSizeSliderEditingChanged: (Bool) -> Void = { _ in }
    let onCancel: () -> Void
    let onCrop: () -> Void
    var presets: [AnnotationStylePreset] = []
    var onApplyPreset: (AnnotationStylePreset) -> Void = { _ in }
    var onSavePreset: () -> Void = {}
    var onRemovePreset: (AnnotationStylePreset) -> Void = { _ in }

    /// The size slider serves multiple tools: in text / editing mode it means
    /// font size; for other tools it retains its existing role.
    private var isFontSizeMode: Bool {
        currentTool == .text || isEditingText
    }

    var body: some View {
        HStack(spacing: 10) {
            // Only the editing tools scroll. The actions stay pinned so
            // Save/Copy/Close never slide out of reach on a display too
            // narrow for the toolbar's full width (issue #236).
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    toolGroup
                    AnnotationToolbarDivider()
                    AnnotationColorControls(
                        currentColor: $currentColor,
                        swatchSize: 17,
                        selectedRingColor: .white
                    )
                    AnnotationToolbarDivider()
                    strokeGroup
                    AnnotationToolbarDivider()
                    editGroup
                    AnnotationToolbarDivider()
                    undoGroup
                }
            }
            Spacer(minLength: 0)
            actionGroup
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .annotationToolbarSurface()
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onHover { hovering in
            if hovering {
                NSCursor.arrow.set()
            }
        }
        .onChange(of: currentTool) { _, _ in
            NSCursor.arrow.set()
        }
    }

    private var toolGroup: some View {
        HStack(spacing: 4) {
            ForEach(AnnotationTool.allCases, id: \.self) { tool in
                AnnotationToolbarToolButton(
                    tool: tool,
                    isActive: currentTool == tool,
                    action: { currentTool = tool }
                )
            }
        }
    }

    private var strokeGroup: some View {
        HStack(spacing: 7) {
            if isFontSizeMode || !(currentTool == .pixelate && redactionMode == .solid) {
                Slider(
                    value: $lineWidth,
                    in: AnnotationToolbarChrome.sizeRange(for: currentTool, isFontSizeMode: isFontSizeMode),
                    step: AnnotationToolbarChrome.sizeStep(for: currentTool, isFontSizeMode: isFontSizeMode),
                    onEditingChanged: onSizeSliderEditingChanged
                )
                .frame(width: AnnotationToolbarChrome.sliderWidth)
                .help(AnnotationToolbarChrome.sizeHelp(
                    for: currentTool,
                    isFontSizeMode: isFontSizeMode,
                    value: lineWidth
                ))
            } else {
                Color.clear
                    .frame(width: AnnotationToolbarChrome.sliderWidth, height: 28)
                    .accessibilityHidden(true)
            }

            if currentTool == .pixelate && !isFontSizeMode {
                AnnotationToolbarRedactionModeControl(selection: $redactionMode)
            }

            if currentTool == .arrow || currentTool == .line {
                AnnotationToolbarStrokePatternControl(selection: $strokePattern)
            }

            if currentTool == .arrow {
                AnnotationToolbarSegmentedControl(
                    options: ArrowHeadStyle.allCases,
                    selection: $arrowHead,
                    itemWidth: 34,
                    help: "Arrow Style",
                    itemHelp: { _ in Text("Arrow Style") }
                ) { style in
                    ArrowHeadGlyph(style: style)
                }
            }

            if isFontSizeMode {
                AnnotationToolbarTextEffects(
                    fill: $textFillEnabled,
                    outline: $textOutlineEnabled,
                    trace: $textStrokeEnabled
                )
            }

            if AnnotationToolbarChrome.showsFillToggle(for: currentTool, isFontSizeMode: isFontSizeMode) {
                AnnotationToolbarIconButton(
                    systemName: filled ? "square.fill" : "square",
                    help: "Fill Shape",
                    isActive: filled,
                    action: { filled.toggle() }
                )
            }
        }
        .frame(width: AnnotationToolbarChrome.strokeGroupWidth, alignment: .leading)
    }

    private var editGroup: some View {
        HStack(spacing: 4) {
            presetsMenu

            AnnotationToolbarIconButton(
                systemName: "crop",
                help: "Crop",
                isEnabled: !isEditingText,
                action: onCrop
            )

            AnnotationToolbarIconButton(
                systemName: showBeautifyPanel ? "sparkles.rectangle.stack.fill" : "sparkles",
                help: "Beautify",
                isActive: showBeautifyPanel,
                action: { showBeautifyPanel.toggle() }
            )
        }
    }

    private var presetsMenu: some View {
        Menu {
            ForEach(presets) { preset in
                Button { onApplyPreset(preset) } label: {
                    Label { Text(preset.title) } icon: { Image(nsImage: preset.swatch) }
                        .labelStyle(.titleAndIcon)
                }
            }
            if !presets.isEmpty { Divider() }
            Button("Save Current Style", action: onSavePreset)
            if !presets.isEmpty {
                Menu("Remove") {
                    ForEach(presets) { preset in
                        Button(preset.title) { onRemovePreset(preset) }
                    }
                }
            }
        } label: {
            AnnotationToolbarIconFace(systemName: "bookmark", isEnabled: !isEditingText)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Style Presets")
        .disabled(isEditingText)
    }

    private var undoGroup: some View {
        HStack(spacing: 4) {
            AnnotationToolbarIconButton(
                systemName: "arrow.uturn.backward",
                help: "Undo",
                isEnabled: canUndo,
                action: onUndo
            )
            .keyboardShortcut("z", modifiers: .command)

            AnnotationToolbarIconButton(
                systemName: "arrow.uturn.forward",
                help: "Redo",
                isEnabled: canRedo,
                action: onRedo
            )
            .keyboardShortcut("z", modifiers: [.command, .shift])
        }
    }

    private var actionGroup: some View {
        HStack(spacing: 4) {
            AnnotationToolbarIconButton(systemName: "xmark", help: "Close", action: onCancel)

            dragActionButton

            copyActionButton

            AnnotationToolbarIconButton(systemName: "pin", help: "Pin", action: onPin)
                .keyboardShortcut("p", modifiers: .command)

            AnnotationToolbarIconButton(
                systemName: "square.and.arrow.down",
                help: "Save",
                isPrimary: true,
                action: onSave
            )
            .keyboardShortcut("s", modifiers: .command)
        }
    }

    private var dragActionButton: some View {
        ZStack {
            AnnotationToolbarIconFace(systemName: "hand.draw", isEnabled: !isDragDisabled)

            AnnotationDragSourceView(
                thumbnail: dragThumbnail,
                dragImageSize: CGSize(width: 240, height: 160),
                isDragDisabled: isDragDisabled,
                dragController: dragController,
                onPrepareDrag: onPrepareDrag,
                onDragStarted: onDragStarted,
                onDragEnded: onDragEnded
            )
            .frame(width: 30, height: 28)
            .disabled(isDragDisabled)
            .accessibilityHidden(true)
        }
        .help(isDragDisabled ? "Finish text editing before dragging" : "Drag Edited Image")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Drag Edited Image")
    }

    @ViewBuilder
    private var copyActionButton: some View {
        let button = AnnotationToolbarIconButton(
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
}

extension AnnotationTool {
    var localizedShortcutHelpTitle: String {
        AnnotationToolShortcut.helpTitle(localizedToolName, for: self)
    }

    var localizedToolName: String {
        switch self {
        case .select: return String(localized: "Select")
        case .arrow: return String(localized: "Arrow")
        case .line: return String(localized: "Line")
        case .rectangle: return String(localized: "Rectangle")
        case .ellipse: return String(localized: "Ellipse")
        case .text: return String(localized: "Text")
        case .freehand: return String(localized: "Draw")
        case .pixelate: return String(localized: "Pixelate / Blur")
        case .counter: return String(localized: "Counter")
        case .highlighter: return String(localized: "Highlighter")
        case .spotlight: return String(localized: "Spotlight")
        }
    }
}

/// Segmented pickers on macOS only draw `Image` / `Text` labels, so glyphs are
/// rendered into template images (tinted for light and dark mode by the system)
/// and cached statically so SwiftUI body re-evaluations don't redraw them.
private func makeTemplateGlyphImage(width: CGFloat, height: CGFloat, draw: @escaping (CGContext, CGSize) -> Void) -> NSImage {
    let size = NSSize(width: width, height: height)
    let image = NSImage(size: size, flipped: true) { _ in
        if let ctx = NSGraphicsContext.current?.cgContext { draw(ctx, size) }
        return true
    }
    image.isTemplate = true
    return image
}

/// A small sample arrow drawn with the real renderer, so the picker matches the canvas.
struct ArrowHeadGlyph: View {
    let style: ArrowHeadStyle

    @MainActor private static var imageCache: [ArrowHeadStyle: NSImage] = [:]

    private static func image(for style: ArrowHeadStyle) -> NSImage {
        if let cached = imageCache[style] {
            return cached
        }
        let rendered = makeTemplateGlyphImage(width: 24, height: 14) { ctx, size in
            let arrow = ArrowObject(
                start: CGPoint(x: 3, y: size.height / 2),
                end: CGPoint(x: size.width - 3, y: size.height / 2),
                style: AnnotationKit.StrokeStyle(color: .black, lineWidth: 2, arrowHead: style)
            )
            arrow.headLength = 6
            arrow.render(in: ctx)
        }
        imageCache[style] = rendered
        return rendered
    }

    var body: some View {
        Image(nsImage: Self.image(for: style))
    }
}

struct StrokePatternGlyph: View {
    let pattern: StrokePattern

    @MainActor private static var imageCache: [StrokePattern: NSImage] = [:]

    private static func image(for pattern: StrokePattern) -> NSImage {
        if let cached = imageCache[pattern] {
            return cached
        }
        let rendered = makeTemplateGlyphImage(width: 22, height: 14) { ctx, size in
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineCap(.round)
            switch pattern {
            case .solid:
                ctx.setLineWidth(2)
            case .dashed:
                ctx.setLineWidth(2)
                ctx.setLineDash(phase: 0, lengths: [7, 5])
            case .dotted:
                ctx.setLineWidth(2.4)
                ctx.setLineDash(phase: 0, lengths: [0, 5])
            }
            ctx.move(to: CGPoint(x: 3, y: size.height / 2))
            ctx.addLine(to: CGPoint(x: size.width - 3, y: size.height / 2))
            ctx.strokePath()
        }
        imageCache[pattern] = rendered
        return rendered
    }

    var body: some View {
        Image(nsImage: Self.image(for: pattern))
    }
}

/// Non-blocking drag handle for `AnnotationToolbar`.
/// Starts asynchronous rendering + disk encoding on hover or mouseDown, never
/// blocks `mouseDragged` on the main thread, and begins the AppKit dragging
/// session as soon as the prepared file for the pressed revision is ready.
struct AnnotationDragSourceView: NSViewRepresentable {
    let thumbnail: NSImage
    let dragImageSize: CGSize
    let isDragDisabled: Bool
    let dragController: AnnotationDragController?
    let onPrepareDrag: () -> Void
    let onDragStarted: (UUID) -> Void
    let onDragEnded: (Bool, UUID) -> Void

    func makeNSView(context: Context) -> AnnotationDragSourceNSView {
        let view = AnnotationDragSourceNSView(
            thumbnail: thumbnail,
            dragImageSize: dragImageSize,
            isDragDisabled: isDragDisabled,
            dragController: dragController,
            onPrepareDrag: onPrepareDrag,
            onDragStarted: onDragStarted,
            onDragEnded: onDragEnded
        )
        bindControllerCallback(view)
        return view
    }

    func updateNSView(_ nsView: AnnotationDragSourceNSView, context: Context) {
        nsView.thumbnail = thumbnail
        nsView.dragImageSize = dragImageSize
        nsView.isDragDisabled = isDragDisabled
        nsView.dragController = dragController
        nsView.onPrepareDrag = onPrepareDrag
        nsView.onDragStarted = onDragStarted
        nsView.onDragEnded = onDragEnded
        bindControllerCallback(nsView)
        if nsView.hasPendingPressState,
           let ready = dragController?.readyDragForCurrentRevision() {
            nsView.tryCompletePendingDrag(with: ready)
        }
    }

    private func bindControllerCallback(_ view: AnnotationDragSourceNSView) {
        dragController?.onPreparedReady = { [weak view] payload in
            view?.tryCompletePendingDrag(with: payload)
        }
    }
}

@MainActor
final class AnnotationDragSourceNSView: NSView, NSDraggingSource {
    private static let dragStartThreshold: CGFloat = 4
    private static let hoverPrepareDelay: TimeInterval = 0.2

    var thumbnail: NSImage
    var dragImageSize: CGSize
    var isDragDisabled: Bool {
        didSet {
            if isDragDisabled {
                cancelPendingHoverPrepare()
                clearPressState()
            }
        }
    }
    weak var dragController: AnnotationDragController?
    var onPrepareDrag: () -> Void
    var onDragStarted: (UUID) -> Void
    var onDragEnded: (Bool, UUID) -> Void

    /// Injectable for unit tests that synthesize mouse events without physical hardware button state.
    internal var isPrimaryMouseButtonPressed: () -> Bool = {
        (NSEvent.pressedMouseButtons & 1) != 0
    }

    /// Injectable hook for unit tests to observe drag session initiation without entering AppKit's nested drag loop.
    /// Returns `true` when the session started, or `false` to simulate a failed start and exercise rollback.
    internal var beginDragSessionHandler: ((AnnotationDragController.PreparedDrag, NSEvent, NSImage) -> Bool)?

    internal var isDraggingActive: Bool { isDragging }
    internal var currentActiveDragFileID: UUID? { activeDragFileID }
    internal var hasPendingPressState: Bool {
        mouseDownEvent != nil || mouseDownRevision != nil || pendingDragStart
    }

    private final class WeakImageBox {
        weak var image: NSImage?
        init(_ image: NSImage) { self.image = image }
    }

    private struct CachedDragPreview {
        let source: WeakImageBox
        let size: CGSize
        let scale: CGFloat
        let image: NSImage
    }

    private var mouseDownEvent: NSEvent?
    private var mouseDownRevision: Int?
    private var pendingDragStart = false
    private var isDragging = false
    private var activeDragFileID: UUID?
    private var cachedDragPreview: CachedDragPreview?
    private nonisolated(unsafe) var hoverPrepareWorkItem: DispatchWorkItem?

    deinit {
        hoverPrepareWorkItem?.cancel()
    }

    init(
        thumbnail: NSImage,
        dragImageSize: CGSize,
        isDragDisabled: Bool,
        dragController: AnnotationDragController?,
        onPrepareDrag: @escaping () -> Void,
        onDragStarted: @escaping (UUID) -> Void,
        onDragEnded: @escaping (Bool, UUID) -> Void
    ) {
        self.thumbnail = thumbnail
        self.dragImageSize = dragImageSize
        self.isDragDisabled = isDragDisabled
        self.dragController = dragController
        self.onPrepareDrag = onPrepareDrag
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            cancelPendingHoverPrepare()
            clearPressState()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isDragDisabled else { return }
        scheduleHoverPrepare()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        cancelPendingHoverPrepare()
    }

    override func mouseDown(with event: NSEvent) {
        guard !isDragDisabled, !isDragging else { return }
        cancelPendingHoverPrepare()
        mouseDownEvent = event
        mouseDownRevision = dragController?.revision ?? 0
        pendingDragStart = false
        onPrepareDrag()
    }

    private func scheduleHoverPrepare() {
        hoverPrepareWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isDragDisabled, self.window != nil else { return }
                self.hoverPrepareWorkItem = nil
                self.onPrepareDrag()
            }
        }
        hoverPrepareWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverPrepareDelay, execute: item)
    }

    private func cancelPendingHoverPrepare() {
        hoverPrepareWorkItem?.cancel()
        hoverPrepareWorkItem = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isDragDisabled,
              !isDragging,
              let downEvent = mouseDownEvent,
              let downRevision = mouseDownRevision else {
            return
        }
        guard dragDistance(from: downEvent, to: event) >= Self.dragStartThreshold else {
            return
        }
        let currentRevision = dragController?.revision ?? downRevision
        guard currentRevision == downRevision else {
            clearPressState()
            return
        }

        if let ready = dragController?.readyDragForCurrentRevision(),
           ready.revision == downRevision {
            clearPressState()
            beginDrag(for: ready, from: downEvent)
            return
        }

        // File is still rendering/encoding off the main thread. Remember drag
        // intent without blocking the UI thread; `tryCompletePendingDrag` will
        // launch the drag session once ready if the press and revision still match.
        pendingDragStart = true
        onPrepareDrag()
    }

    override func mouseUp(with event: NSEvent) {
        clearPressState()
    }

    func tryCompletePendingDrag(with payload: AnnotationDragController.PreparedDrag) {
        guard pendingDragStart else { return }

        guard !isDragDisabled,
              !isDragging,
              let downEvent = mouseDownEvent,
              let downRevision = mouseDownRevision,
              let window,
              window.isVisible,
              isPrimaryMouseButtonPressed(),
              (dragController?.revision ?? downRevision) == downRevision,
              payload.revision == downRevision else {
            clearPressState()
            return
        }
        clearPressState()
        beginDrag(for: payload, from: downEvent)
    }

    private func clearPressState() {
        mouseDownEvent = nil
        mouseDownRevision = nil
        pendingDragStart = false
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        completeDragSession(didDrop: !operation.isEmpty)
    }

    internal func completeDragSession(didDrop: Bool) {
        guard isDragging, let fileID = activeDragFileID else { return }
        isDragging = false
        activeDragFileID = nil
        onDragEnded(didDrop, fileID)
    }

    private func beginDrag(for payload: AnnotationDragController.PreparedDrag, from event: NSEvent) {
        guard !isDragging,
              !isDragDisabled,
              let window,
              window.isVisible else {
            return
        }

        let preview = dragImage(previewImage: payload.thumbnail)

        // Pre-register active drag state identically across production and test
        // paths before calling into AppKit so synchronous reentrant teardown
        // callbacks see consistent ownership and cannot be dropped or clobbered.
        isDragging = true
        activeDragFileID = payload.fileID
        onDragStarted(payload.fileID)

        // Roll back if `onDragStarted` reentrantly disabled dragging, hid/closed
        // the window, or ended the session.
        guard isDragging,
              activeDragFileID == payload.fileID,
              !isDragDisabled,
              self.window === window,
              window.isVisible else {
            rollbackDragSessionIfStillActive(fileID: payload.fileID)
            return
        }

        if let beginDragSessionHandler {
            let started = beginDragSessionHandler(payload, event, preview)
            if !started {
                rollbackDragSessionIfStillActive(fileID: payload.fileID)
            }
            return
        }

        let draggingItem = NSDraggingItem(pasteboardWriter: payload.fileURL as NSURL)
        draggingItem.setDraggingFrame(draggingFrame, contents: preview)

        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
    }

    private func rollbackDragSessionIfStillActive(fileID: UUID) {
        guard isDragging, activeDragFileID == fileID else { return }
        isDragging = false
        activeDragFileID = nil
        onDragEnded(false, fileID)
    }

    private var draggingFrame: NSRect {
        let size = NSSize(width: dragImageSize.width, height: dragImageSize.height)
        let origin = NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2)
        return NSRect(origin: origin, size: size)
    }

    private func dragImage(previewImage: NSImage) -> NSImage {
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        if let cached = cachedDragPreview,
           let cachedSource = cached.source.image,
           cachedSource === previewImage,
           cached.size == dragImageSize,
           cached.scale == scale {
            return cached.image
        }

        let size = NSSize(width: dragImageSize.width, height: dragImageSize.height)
        let rendered = renderDragImage(previewImage: previewImage, size: size, scale: scale)
        cachedDragPreview = CachedDragPreview(
            source: WeakImageBox(previewImage),
            size: dragImageSize,
            scale: scale,
            image: rendered
        )
        return rendered
    }

    private func renderDragImage(previewImage: NSImage, size: NSSize, scale: CGFloat) -> NSImage {
        let pixelWidth = max(1, Int((size.width * scale).rounded()))
        let pixelHeight = max(1, Int((size.height * scale).rounded()))

        if let cgPreview = previewImage.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let context = CGContext(
               data: nil,
               width: pixelWidth,
               height: pixelHeight,
               bitsPerComponent: 8,
               bytesPerRow: pixelWidth * 4,
               space: CGColorSpaceCreateDeviceRGB(),
               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
           ) {
            context.scaleBy(x: scale, y: scale)
            let rect = CGRect(origin: .zero, size: size)
            let clipPath = CGPath(roundedRect: rect, cornerWidth: 7, cornerHeight: 7, transform: nil)
            context.addPath(clipPath)
            context.clip()

            context.setFillColor(CGColor(gray: 0, alpha: 0.12))
            context.fill(rect)

            context.interpolationQuality = .medium
            let drawRect = aspectFitRect(for: previewImage.size, in: rect)
            context.draw(cgPreview, in: drawRect)

            context.setStrokeColor(CGColor(gray: 0, alpha: 0.18))
            context.setLineWidth(1)
            context.addPath(clipPath)
            context.strokePath()

            if let output = context.makeImage() {
                return NSImage(cgImage: output, size: size)
            }
        }

        return NSImage(size: size, flipped: false) { rect in
            let clipPath = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
            clipPath.addClip()

            NSColor.black.withAlphaComponent(0.12).setFill()
            rect.fill()

            previewImage.draw(
                in: self.aspectFitRect(for: previewImage.size, in: rect),
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: [.interpolation: NSImageInterpolation.medium]
            )

            NSColor.black.withAlphaComponent(0.18).setStroke()
            clipPath.lineWidth = 1
            clipPath.stroke()
            return true
        }
    }

    private func aspectFitRect(for imageSize: NSSize, in bounds: NSRect) -> NSRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return bounds }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let size = NSSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return NSRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    private func dragDistance(from startEvent: NSEvent, to currentEvent: NSEvent) -> CGFloat {
        let start = startEvent.locationInWindow
        let current = currentEvent.locationInWindow
        let dx = current.x - start.x
        let dy = current.y - start.y
        return sqrt(dx * dx + dy * dy)
    }
}
