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
    @Binding var loupeMagnification: CGFloat
    let showsLoupeMagnification: Bool
    let isAutoRedacting: Bool
    let onAutoRedact: () -> Void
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
    var onOCR: (() -> Void)?
    let isUploading: Bool
    let onUpload: () -> Void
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
    var selectedObject: (any AnnotationObject)? = nil
    var areActionShortcutsEnabled: Bool = true

    /// The size slider serves multiple tools: in text / editing mode it means
    /// font size; for other tools it retains its existing role.
    private var isFontSizeMode: Bool {
        currentTool == .text || isEditingText
    }

    private var showsColorControl: Bool {
        AnnotationToolbarChrome.showsColorControl(
            for: currentTool,
            isFontSizeMode: isFontSizeMode,
            selectedObject: selectedObject
        )
    }

    private var showsSizeControl: Bool {
        AnnotationToolbarChrome.showsSizeControl(
            for: currentTool,
            isFontSizeMode: isFontSizeMode,
            redactionMode: redactionMode,
            selectedObject: selectedObject
        )
    }

    private var showsFillToggle: Bool {
        AnnotationToolbarChrome.showsFillToggle(
            for: currentTool,
            isFontSizeMode: isFontSizeMode,
            selectedObject: selectedObject
        )
    }

    private var showsStrokeGroup: Bool {
        showsSizeControl
            || (currentTool == .pixelate && !isFontSizeMode)
            || currentTool == .arrow
            || currentTool == .line
            || isFontSizeMode
            || showsLoupeMagnification
            || showsFillToggle
    }

    var body: some View {
        HStack(spacing: 4) {
            // Only the editing tools scroll. The actions stay pinned so
            // Save/Copy/Close never slide out of reach on a display too
            // narrow for the toolbar's full width (issue #236).
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    toolGroup
                    AnnotationToolbarDivider()
                        .opacity(showsColorControl ? 1 : 0)
                    AnnotationColorControls(
                        currentColor: $currentColor,
                        swatchSize: 17,
                        spacing: 1,
                        selectedRingColor: .white
                    )
                    .opacity(showsColorControl ? 1 : 0)
                    .disabled(!showsColorControl)
                    .allowsHitTesting(showsColorControl)
                    .accessibilityHidden(!showsColorControl)
                    AnnotationToolbarDivider()
                        .opacity(showsStrokeGroup ? 1 : 0)
                    strokeGroup
                        .opacity(showsStrokeGroup ? 1 : 0)
                        .disabled(!showsStrokeGroup)
                        .allowsHitTesting(showsStrokeGroup)
                        .accessibilityHidden(!showsStrokeGroup)
                    AnnotationToolbarDivider()
                    editGroup
                    AnnotationToolbarDivider()
                    undoGroup
                }
            }
            Spacer(minLength: 0)
            actionGroup
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .annotationToolbarSurface()
        .padding(.horizontal, 8)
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
        AnnotationToolbarToolGroup(
            currentTool: currentTool,
            onSelect: { currentTool = $0 }
        )
    }

    private var strokeGroup: some View {
        HStack(spacing: 6) {
            if showsSizeControl {
                Slider(
                    value: $lineWidth,
                    in: AnnotationToolbarChrome.sizeRange(for: currentTool, isFontSizeMode: isFontSizeMode),
                    step: AnnotationToolbarChrome.sizeStep(for: currentTool, isFontSizeMode: isFontSizeMode),
                    onEditingChanged: onSizeSliderEditingChanged
                )
                .frame(width: AnnotationToolbarChrome.sliderWidth)
                .floatingHelp(verbatim: AnnotationToolbarChrome.sizeHelp(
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
                AnnotationToolbarAutoRedactButton(isRunning: isAutoRedacting, showsLabel: false, action: onAutoRedact)
            }

            if currentTool == .arrow || currentTool == .line {
                AnnotationToolbarStrokePatternControl(selection: $strokePattern, itemWidth: 26)
            }

            if currentTool == .arrow {
                Menu {
                    ForEach(ArrowHeadStyle.allCases, id: \.self) { style in
                        Button {
                            arrowHead = style
                        } label: {
                            HStack {
                                Text(style.localizedName)
                                if arrowHead == style {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        ArrowHeadGlyph(style: arrowHead)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 28)
                    .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Arrow Style")
                .floatingHelp("Arrow Style")
            }

            if isFontSizeMode {
                AnnotationToolbarTextEffects(
                    fill: $textFillEnabled,
                    outline: $textOutlineEnabled,
                    trace: $textStrokeEnabled
                )
            }

            if showsLoupeMagnification {
                AnnotationToolbarLoupeMagnificationControl(selection: $loupeMagnification)
            } else if showsFillToggle {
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
        .floatingHelp("Style Presets")
        .disabled(isEditingText)
    }

    private var undoGroup: some View {
        AnnotationToolbarUndoRedoGroup(
            canUndo: canUndo,
            canRedo: canRedo,
            onUndo: onUndo,
            onRedo: onRedo
        )
    }

    private var actionGroup: some View {
        HStack(spacing: 4) {
            AnnotationToolbarIconButton(systemName: "xmark", help: "Close", action: onCancel)

            dragActionButton

            if let onOCR {
                AnnotationToolbarIconButton(systemName: "text.viewfinder", help: "Extract Text", action: onOCR)
                    .accessibilityLabel("Extract Text")
            }

            AnnotationToolbarIconButton(systemName: "pin", help: "Pin", action: onPin)
                .keyboardShortcut("p", modifiers: .command)

            if isUploading {
                AnnotationToolbarUploadProgress()
            } else {
                AnnotationToolbarIconButton(
                    systemName: "icloud.and.arrow.up",
                    help: "Upload to Cloud",
                    action: onUpload
                )
                .keyboardShortcut("u", modifiers: .command)
            }

            AnnotationToolbarIconButton(
                systemName: "square.and.arrow.down",
                help: "Save",
                action: onSave
            )
            .keyboardShortcut("s", modifiers: .command)

            copyActionButton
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
        .floatingHelp(isDragDisabled ? "Finish text editing before dragging" : "Drag Edited Image")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Drag Edited Image")
    }

    private var copyActionButton: some View {
        AnnotationToolbarCopyActionButton(
            isEditingText: isEditingText,
            isPrimary: true,
            areShortcutsEnabled: areActionShortcutsEnabled,
            action: onCopy
        )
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
        case .loupe: return String(localized: "Magnifier")
        }
    }
}

extension ArrowHeadStyle {
    var localizedName: String {
        switch self {
        case .standard: return String(localized: "Standard Arrow")
        case .filled: return String(localized: "Filled Arrow")
        case .double: return String(localized: "Double Arrow")
        case .tapered: return String(localized: "Tapered Arrow")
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

    private var mouseDownEvent: NSEvent?
    private var mouseDownRevision: Int?
    private var pendingDragStart = false
    private var isDragging = false
    private var activeDragFileID: UUID?
    private var dragPreviewCache = DragPreviewCache()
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
        guard DragPreviewCache.dragDistance(from: downEvent, to: event) >= Self.dragStartThreshold else {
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

        let preview = dragPreviewCache.dragImage(
            previewImage: payload.thumbnail,
            size: dragImageSize,
            window: window
        )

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
        draggingItem.setDraggingFrame(
            DragPreviewCache.draggingFrame(in: bounds, size: dragImageSize),
            contents: preview
        )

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
}
