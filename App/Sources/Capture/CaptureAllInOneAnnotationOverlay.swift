import AppKit
import AnnotationKit
import CaptureKit
import OCRKit
import SharedKit
import SwiftUI

// MARK: - Unified Toolbar Actions Bridge

struct CaptureAllInOneToolbarActions {
    let presets: [CapturePreset.Choice]
    let activePreset: CapturePreset.Choice
    let canCaptureSubtitles: Bool
    let canShareToCloud: Bool
    let canRecordSelection: Bool
    let onLongCapture: (CaptureAllInOneToolbarWindow.LongCapture) -> Void
    let onOCR: () -> Void
    let onImageAction: (CaptureAllInOneToolbarWindow.ImageAction) -> Void
    let onTimer: () -> Void
    let onRecording: () -> Void
    let onFullscreen: () -> Void
    let onWindow: () -> Void
    let onArea: () -> Void
    let onPresetSelected: (CapturePreset.Choice) -> Void
    let onPin: () -> Void
    let onUpload: () -> Void
    let onSave: () -> Void
    let onCopy: () -> Void
    let onCancel: () -> Void
}

// MARK: - Grouped Tool Slots

enum AllInOneToolSlot: String, CaseIterable, Identifiable, Hashable {
    case select
    case shape
    case vector
    case brush
    case redact
    case loupe
    case counter
    case text

    var id: String { rawValue }

    var members: [AnnotationTool] {
        switch self {
        case .select: [.select]
        case .shape: [.rectangle, .ellipse]
        case .vector: [.arrow, .line]
        case .brush: [.freehand, .highlighter]
        case .redact: [.pixelate, .spotlight]
        case .loupe: [.loupe]
        case .counter: [.counter]
        case .text: [.text]
        }
    }

    var isGrouped: Bool {
        members.count > 1
    }

    var defaultTool: AnnotationTool {
        members[0]
    }

    static func slot(containing tool: AnnotationTool) -> AllInOneToolSlot {
        switch tool {
        case .select: .select
        case .rectangle, .ellipse: .shape
        case .arrow, .line: .vector
        case .freehand, .highlighter: .brush
        case .pixelate, .spotlight: .redact
        case .loupe: .loupe
        case .counter: .counter
        case .text: .text
        }
    }

    var defaultsKey: String {
        "annotationSlotLastTool.\(rawValue)"
    }
}

// MARK: - Overlay Controller

/// Owns the annotation canvas and unified toolbar over the frozen selection.
@MainActor
final class CaptureAllInOneAnnotationOverlay {
    internal static let shadowPadding = CGSize(width: 16, height: 18)
    internal static let mainBarHeight: CGFloat = 44
    internal static let stackSpacing: CGFloat = 4
    internal static let subbarHeight: CGFloat = 48
    internal static let expandedContentHeight: CGFloat = mainBarHeight + stackSpacing + subbarHeight
    private static let dragEdgeHysteresis: CGFloat = 20

    private let screen: NSScreen
    private(set) var canvasWindow: NSPanel?
    private(set) var toolbarWindow: NSPanel?
    private(set) var session: AllInOneAnnotationSession?
    private weak var cachedCanvasNSView: AnnotationCanvasNSView?
    /// Last selection rect applied to the annotation canvas (used to compute `objectOffset`).
    private var canvasSelectionRect: CGRect?
    /// Last frozen-image top-left crop origin (pixels) applied to the canvas.
    private var canvasCropOrigin: CGPoint?
    /// Latest selection rect used to anchor the floating toolbar.
    private var toolbarSelectionRect: CGRect?
    /// Current toolbar vertical placement edge for hysteresis and interactive latching.
    private(set) var currentToolbarEdge: CaptureToolbarEdge?
    /// Exact width of the single-row main bar measured synchronously before first show.
    private var measuredMainBarWidth: CGFloat?
    /// Cached toolbar content size reused during live drag when subbar visibility is unchanged.
    private var cachedToolbarContentSize: CGSize?
    private var cachedToolbarShowsSubbar: Bool?
    private var currentActions: CaptureAllInOneToolbarActions?
    private var layoutScheduled = false
    /// Diagnostic counters for unit tests verifying drag fast paths.
    internal private(set) var liveToolbarFastOriginMoveCountForTesting = 0
    internal private(set) var fullToolbarLayoutPassCountForTesting = 0
    var additionalShortcutWindowCheck: ((NSWindow) -> Bool)?
    var onActiveToolChanged: ((AnnotationTool?) -> Void)?
    var recognizeTextRegions: AllInOneAnnotationSession.HighlighterTextRecognizer?

    init(screen: NSScreen) {
        self.screen = screen
    }

    func owns(window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window === canvasWindow || window === toolbarWindow
    }

    var activeTool: AnnotationTool? {
        session?.activeTool
    }

    var isAnnotationActive: Bool {
        session?.activeTool != nil
    }

    private func makeSession(
        sourceImage: CGImage,
        selectionRect: CGRect,
        actions: CaptureAllInOneToolbarActions?
    ) -> AllInOneAnnotationSession {
        let session = AllInOneAnnotationSession(
            sourceImage: sourceImage,
            displayScale: displayScale(for: sourceImage, selectionRect: selectionRect),
            screen: screen,
            actions: actions,
            recognizeTextRegions: recognizeTextRegions ?? AllInOneAnnotationSession.defaultTextRecognizer
        )
        session.onRequestCanvasFocus = { [weak self] in
            self?.focusCanvas()
        }
        session.onRequestFocusRestore = { [weak self] in
            self?.scheduleCanvasFocusRestore()
        }
        session.shouldHandleShortcutWindow = { [weak self] window in
            guard let self else { return false }
            return self.owns(window: window) || (self.additionalShortcutWindowCheck?(window) ?? false)
        }
        session.onRequestToolbarLayout = { [weak self] in
            self?.handleInteractiveToolbarLayoutRequest()
        }
        session.onActiveToolChanged = { [weak self] tool in
            self?.onActiveToolChanged?(tool)
        }
        return session
    }

    func show(
        sourceImage: CGImage,
        selectionRect: CGRect,
        actions: CaptureAllInOneToolbarActions? = nil,
        cropOrigin: CGPoint? = nil
    ) {
        currentActions = actions
        let session = makeSession(
            sourceImage: sourceImage,
            selectionRect: selectionRect,
            actions: actions
        )
        self.session = session
        canvasSelectionRect = selectionRect
        canvasCropOrigin = cropOrigin
        toolbarSelectionRect = selectionRect
        currentToolbarEdge = nil
        measuredMainBarWidth = nil
        cachedToolbarContentSize = nil
        cachedToolbarShowsSubbar = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        showCanvas(session: session, selectionRect: selectionRect)
        showToolbar(session: session, selectionRect: selectionRect)
        CATransaction.commit()
    }

    func update(
        sourceImage: CGImage,
        selectionRect: CGRect,
        actions: CaptureAllInOneToolbarActions? = nil,
        cropOrigin: CGPoint? = nil,
        shouldRepositionToolbar: Bool = true,
        isLiveDrag: Bool = false
    ) {
        if let actions {
            currentActions = actions
        }
        let previousSelectionRect = canvasSelectionRect
        let previousCropOrigin = canvasCropOrigin
        if session == nil {
            session = makeSession(
                sourceImage: sourceImage,
                selectionRect: selectionRect,
                actions: currentActions
            )
        }

        guard let session else { return }
        if let actions {
            session.actions = actions
        }
        let objectOffset = objectOffset(
            from: previousSelectionRect,
            to: selectionRect,
            sourceImage: session.sourceImage,
            fromCropOrigin: previousCropOrigin,
            toCropOrigin: cropOrigin
        )
        let newScale = displayScale(for: sourceImage, selectionRect: selectionRect)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let canvasView: AnnotationCanvasNSView?
        if let canvasWindow {
            canvasView = cachedCanvasNSView ?? canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self)
            cachedCanvasNSView = canvasView
        } else {
            canvasView = nil
        }

        session.replaceSourceImage(
            sourceImage,
            displayScale: newScale,
            objectOffset: objectOffset,
            isLiveDrag: isLiveDrag,
            syncedCanvasDirectly: canvasView != nil
        )
        canvasSelectionRect = selectionRect
        canvasCropOrigin = cropOrigin
        toolbarSelectionRect = selectionRect

        let newCanvasFrame = canvasFrame(for: selectionRect)
        if let canvasWindow {
            if !Self.framesApproximatelyEqual(canvasWindow.frame, newCanvasFrame, tolerance: 0.01) {
                let sizeUnchanged = abs(canvasWindow.frame.width - newCanvasFrame.width) <= 0.01
                    && abs(canvasWindow.frame.height - newCanvasFrame.height) <= 0.01
                if sizeUnchanged {
                    canvasWindow.setFrameOrigin(newCanvasFrame.origin)
                } else {
                    canvasWindow.setFrame(newCanvasFrame, display: false)
                }
            }
            canvasView?.syncSourceImageAndZoom(sourceImage, zoomScale: newScale)
            if !isLiveDrag {
                canvasWindow.displayIfNeeded()
            }
        }

        if shouldRepositionToolbar {
            repositionToolbar(
                selectionRect: selectionRect,
                isLiveDrag: isLiveDrag,
                lockEdge: false
            )
        }

        CATransaction.commit()
    }

    func finishSelectionInteraction() {
        session?.finishSelectionInteraction()
    }

    func updateActions(_ actions: CaptureAllInOneToolbarActions) {
        currentActions = actions
        session?.actions = actions
    }

    func setInteractionEnabled(_ enabled: Bool) {
        canvasWindow?.ignoresMouseEvents = !enabled
        toolbarWindow?.ignoresMouseEvents = !enabled
    }

    func close() {
        layoutScheduled = false
        session?.autoRedactor.cancel()
        session?.detachColorPanel(orderOutIfElevated: true)
        session?.invalidate()
        toolbarWindow?.close()
        // Clear hosted SwiftUI views immediately so view-owned monitors
        // (e.g. AnnotationToolShortcutMonitor) tear down before panel deallocation.
        toolbarWindow?.contentView = nil
        toolbarWindow = nil
        canvasWindow?.close()
        canvasWindow?.contentView = nil
        canvasWindow = nil
        cachedCanvasNSView = nil
        session = nil
        canvasSelectionRect = nil
        canvasCropOrigin = nil
        toolbarSelectionRect = nil
        currentToolbarEdge = nil
        measuredMainBarWidth = nil
        cachedToolbarContentSize = nil
        cachedToolbarShowsSubbar = nil
    }

    func renderImage(
        for purpose: AllInOneAnnotationSession.RenderPurpose = .pin,
        afterCommit completion: @escaping (CGImage?) -> Void
    ) {
        guard let session else {
            completion(nil)
            return
        }
        session.renderImage(for: purpose, afterCommit: completion)
    }

    var isEditingText: Bool {
        session?.isEditingText ?? false
    }

    /// Whether key events currently go to the text being edited on the canvas.
    var isTextViewFocused: Bool {
        guard let canvasWindow, canvasWindow.isKeyWindow else { return false }
        return canvasWindow.firstResponder is NSTextView
    }

    func commitTextEditing() {
        session?.commitEditingTrigger += 1
    }

    var hasSelectedObject: Bool {
        session?.document.selectedObject != nil
    }

    func clearSelection() {
        session?.document.clearSelection()
        session?.markChanged()
    }

    var annotationDocument: AnnotationDocument? {
        session?.document
    }

    func performAnnotationClipboardShortcut(with event: NSEvent) -> Bool {
        canvasWindow?.contentView?.layoutSubtreeIfNeeded()
        return canvasWindow?.routeAnnotationClipboardShortcutToCanvas(event) ?? false
    }

    private func showCanvas(session: AllInOneAnnotationSession, selectionRect: CGRect) {
        let frame = canvasFrame(for: selectionRect)
        let panel = AllInOneAnnotationPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            allowsKeyWindow: true
        )
        panel.level = .screenSaver + 1
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let hostingView = AllInOneCanvasHostingView(rootView: AllInOneAnnotationCanvasView(
            session: session,
            canvasGeometry: session.canvasGeometry
        ))
        hostingView.frame = CGRect(origin: .zero, size: frame.size)
        panel.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        cachedCanvasNSView = hostingView.firstSubview(of: AnnotationCanvasNSView.self)
        panel.displayIfNeeded()

        canvasWindow = panel
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func showToolbar(session: AllInOneAnnotationSession, selectionRect: CGRect) {
        let hostingView = AllInOneAnnotationToolbarHostingView(
            rootView: AllInOneUnifiedToolbarView(session: session)
        )
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor

        let panel = AllInOneAnnotationPanel(
            contentRect: CGRect(origin: screen.visibleFrame.origin, size: CGSize(width: 640, height: 120)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            allowsKeyWindow: false
        )
        panel.level = .screenSaver + 3
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = hostingView
        toolbarWindow = panel

        // Attach to window and measure synchronously BEFORE positioning & ordering front (B1).
        hostingView.layoutSubtreeIfNeeded()
        let measuredWidth = measureInnerWidth(hostingView: hostingView)
        if let measuredWidth {
            measuredMainBarWidth = measuredWidth
            session.measuredMainBarWidth = measuredWidth
        }

        let initialPlacement = toolbarPlacement(
            for: selectionRect,
            hostingView: hostingView,
            isLiveDrag: false,
            lockEdge: false,
            contentSizeOverride: nil
        )
        let showsSubbar = session.showsSubbar
        cachedToolbarContentSize = intrinsicContentSize(hostingView: hostingView, showsSubbar: showsSubbar)
        cachedToolbarShowsSubbar = showsSubbar
        currentToolbarEdge = initialPlacement.edge
        session.subbarPointsUp = initialPlacement.subbarPointsUp
        session.mainBarLeadInContent = initialPlacement.mainBarLeadInContent

        panel.setFrame(initialPlacement.panelFrame, display: false)
        hostingView.frame = CGRect(origin: .zero, size: initialPlacement.panelFrame.size)
        hostingView.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        panel.orderFrontRegardless()
        if measuredMainBarWidth == nil {
            let resolvedWidth = measureInnerWidth(hostingView: hostingView)
                ?? max(40, panel.frame.size.width - Self.shadowPadding.width * 2)
            measuredMainBarWidth = resolvedWidth
            session.measuredMainBarWidth = resolvedWidth
            cachedToolbarContentSize = CGSize(width: resolvedWidth, height: showsSubbar ? Self.expandedContentHeight : Self.mainBarHeight)
        }
    }

    private func handleInteractiveToolbarLayoutRequest() {
        if let rect = toolbarSelectionRect {
            repositionToolbar(
                selectionRect: rect,
                isLiveDrag: false,
                lockEdge: true
            )
        }
        // Coalesced post-update pass in case SwiftUI defers reflecting a wider
        // localized subbar until the end of the current run-loop turn.
        scheduleToolbarLayout(lockEdge: true)
    }

    private func scheduleToolbarLayout(lockEdge: Bool = true) {
        guard !layoutScheduled else { return }
        layoutScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutScheduled = false
            guard let rect = self.toolbarSelectionRect else { return }
            self.repositionToolbar(
                selectionRect: rect,
                isLiveDrag: false,
                lockEdge: lockEdge
            )
        }
    }

    func repositionToolbar(
        selectionRect: CGRect,
        isLiveDrag: Bool = false,
        lockEdge: Bool = false
    ) {
        toolbarSelectionRect = selectionRect
        guard let toolbarWindow else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let showsSubbar = session?.showsSubbar ?? false
        let contentSize: CGSize
        if isLiveDrag,
           let cachedSize = cachedToolbarContentSize,
           cachedToolbarShowsSubbar == showsSubbar {
            contentSize = cachedSize
        } else {
            if let contentView = toolbarWindow.contentView {
                contentView.needsLayout = true
                contentView.layoutSubtreeIfNeeded()
            }
            let measured = intrinsicContentSize(hostingView: toolbarWindow.contentView, showsSubbar: showsSubbar)
            cachedToolbarContentSize = measured
            cachedToolbarShowsSubbar = showsSubbar
            contentSize = measured
        }

        let placement = toolbarPlacement(
            for: selectionRect,
            hostingView: toolbarWindow.contentView,
            isLiveDrag: isLiveDrag,
            lockEdge: lockEdge,
            contentSizeOverride: contentSize
        )
        currentToolbarEdge = placement.edge
        var appearanceChanged = false
        if let session {
            if session.subbarPointsUp != placement.subbarPointsUp {
                session.subbarPointsUp = placement.subbarPointsUp
                appearanceChanged = true
            }
            if abs(session.mainBarLeadInContent - placement.mainBarLeadInContent) > 0.5 {
                session.mainBarLeadInContent = placement.mainBarLeadInContent
                appearanceChanged = true
            }
        }

        let currentFrame = toolbarWindow.frame
        let sizeChanged = abs(currentFrame.size.width - placement.panelFrame.size.width) > 0.25
            || abs(currentFrame.size.height - placement.panelFrame.size.height) > 0.25
        let originChanged = abs(currentFrame.origin.x - placement.panelFrame.origin.x) > 0.25
            || abs(currentFrame.origin.y - placement.panelFrame.origin.y) > 0.25

        if isLiveDrag && !sizeChanged && !appearanceChanged {
            if originChanged {
                toolbarWindow.setFrameOrigin(placement.panelFrame.origin)
                liveToolbarFastOriginMoveCountForTesting += 1
            }
        } else if sizeChanged || originChanged || appearanceChanged {
            toolbarWindow.setFrame(placement.panelFrame, display: false)
            toolbarWindow.contentView?.frame = CGRect(origin: .zero, size: placement.panelFrame.size)
            toolbarWindow.contentView?.layoutSubtreeIfNeeded()
            toolbarWindow.displayIfNeeded()
            fullToolbarLayoutPassCountForTesting += 1
        }

        CATransaction.commit()
    }

    /// Gives the keyboard back to the canvas, or to the text being edited on it.
    func focusCanvas() {
        guard let canvasWindow else { return }
        canvasWindow.makeKey()
        if let textEditor = canvasWindow.contentView?.firstSubview(of: AnnotationTextEditor.self) {
            textEditor.focusTextView()
            return
        }
        guard let canvas = canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self) else { return }
        let target = canvas.firstSubview(of: NSTextView.self) ?? canvas
        if canvasWindow.firstResponder !== target {
            canvasWindow.makeFirstResponder(target)
        }
    }

    func restoreCanvasFocusIfNeeded() {
        guard let canvasWindow, canvasWindow.isVisible else { return }
        guard session?.isToolbarPopoverPresented != true else { return }
        let keyWindow = NSApp.keyWindow
        let shouldRestore = keyWindow == nil
            || owns(window: keyWindow)
            || keyWindow?.parent === toolbarWindow
        guard shouldRestore else { return }
        focusCanvas()
    }

    private func scheduleCanvasFocusRestore() {
        restoreCanvasFocusIfNeeded()
        // AppKit's _NSPopoverWindow can finish ordering out and resigning key
        // on the next run-loop turn after SwiftUI flips the presentation binding.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canvasWindow != nil else { return }
            self.restoreCanvasFocusIfNeeded()
        }
    }

    internal func canvasFrame(for selectionRect: CGRect) -> CGRect {
        CGRect(
            x: screen.frame.minX + selectionRect.minX,
            y: screen.frame.minY + selectionRect.minY,
            width: max(1, selectionRect.width),
            height: max(1, selectionRect.height)
        )
    }

    private func toolbarPlacement(
        for selectionRect: CGRect,
        hostingView: NSView?,
        isLiveDrag: Bool,
        lockEdge: Bool,
        contentSizeOverride: CGSize?
    ) -> CaptureUnifiedToolbarPlacement {
        let globalRect = CGRect(
            x: screen.frame.minX + selectionRect.minX,
            y: screen.frame.minY + selectionRect.minY,
            width: selectionRect.width,
            height: selectionRect.height
        )
        let showsSubbar = session?.showsSubbar ?? false
        let contentSize = contentSizeOverride ?? intrinsicContentSize(hostingView: hostingView, showsSubbar: showsSubbar)
        let mainWidth = measuredMainBarWidth ?? contentSize.width

        return CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: globalRect,
            visibleFrame: screen.visibleFrame,
            contentSize: contentSize,
            shadowPadding: Self.shadowPadding,
            selectionGap: 10,
            margin: 12,
            expandedContentHeight: Self.expandedContentHeight,
            mainBarWidth: mainWidth,
            preferredEdge: currentToolbarEdge,
            edgeHysteresis: isLiveDrag ? Self.dragEdgeHysteresis : 0,
            lockEdge: lockEdge
        )
    }

    private func measureInnerWidth(hostingView: NSView?) -> CGFloat? {
        guard let hostingView else { return nil }
        let fitting = hostingView.fittingSize
        let innerWidth = fitting.width - Self.shadowPadding.width * 2
        guard innerWidth > 40 else { return nil }
        return ceil(innerWidth)
    }

    private func intrinsicContentSize(hostingView: NSView?, showsSubbar: Bool) -> CGSize {
        let deterministicHeight = showsSubbar ? Self.expandedContentHeight : Self.mainBarHeight
        let fallbackWidth: CGFloat = currentActions != nil ? 634 : 343

        if !showsSubbar {
            let width = measuredMainBarWidth ?? measureInnerWidth(hostingView: hostingView) ?? fallbackWidth
            return CGSize(width: width, height: deterministicHeight)
        }

        let measuredWidth = measureInnerWidth(hostingView: hostingView)
        let width = max(measuredMainBarWidth ?? fallbackWidth, measuredWidth ?? fallbackWidth)
        return CGSize(width: width, height: deterministicHeight)
    }

    internal static func framesApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 0.01) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= tolerance
            && abs(lhs.origin.y - rhs.origin.y) <= tolerance
            && abs(lhs.size.width - rhs.size.width) <= tolerance
            && abs(lhs.size.height - rhs.size.height) <= tolerance
    }

    private func displayScale(for image: CGImage, selectionRect: CGRect) -> CGFloat {
        CaptureDisplayGeometry.displayScale(
            imageSize: CGSize(width: image.width, height: image.height),
            screenRect: selectionRect
        ) ?? 1
    }

    internal func objectOffset(
        from oldRect: CGRect?,
        to newRect: CGRect,
        sourceImage: CGImage,
        fromCropOrigin oldCropOrigin: CGPoint? = nil,
        toCropOrigin newCropOrigin: CGPoint? = nil
    ) -> CGSize {
        if let oldCropOrigin, let newCropOrigin {
            return CaptureDisplayGeometry.annotationObjectOffset(
                fromCropOrigin: oldCropOrigin,
                toCropOrigin: newCropOrigin
            )
        }
        guard let oldRect else { return .zero }
        let scale = displayScale(for: sourceImage, selectionRect: oldRect)
        return CaptureDisplayGeometry.annotationObjectOffset(
            from: oldRect,
            to: newRect,
            displayScale: scale
        )
    }
}

// MARK: - Panel & Hosting Views

private final class AllInOneAnnotationPanel: NSPanel {
    private let allowsKeyWindow: Bool

    init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool,
        allowsKeyWindow: Bool = true
    ) {
        self.allowsKeyWindow = allowsKeyWindow
        super.init(
            contentRect: contentRect,
            styleMask: style,
            backing: backingStoreType,
            defer: flag
        )
    }

    override var canBecomeKey: Bool { allowsKeyWindow }
    override var canBecomeMain: Bool { false }
}

private final class AllInOneCanvasHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        if let canvas = firstSubview(of: AnnotationCanvasNSView.self) {
            window?.makeFirstResponder(canvas)
        }
        super.mouseDown(with: event)
    }
}

private final class AllInOneAnnotationToolbarHostingView<Content: View>: NSHostingView<Content> {
    override var isOpaque: Bool {
        get { false }
        set { }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - High-Frequency Canvas Geometry State

/// Isolates high-frequency selection drag geometry (`sourceImage`, `displayScale`,
/// `textRegions`) from `AllInOneAnnotationSession` so moving/resizing the selection
/// does not invalidate `AllInOneUnifiedToolbarView`.
@MainActor
final class AllInOneCanvasGeometryState: ObservableObject {
    /// Stored non-published so direct AppKit live-drag updates (`syncedCanvasDirectly == true`)
    /// do not fire `objectWillChange` and force redundant SwiftUI body diffs at 60-120Hz.
    /// SwiftUI updates are driven explicitly via `canvasRefreshTrigger`.
    var sourceImage: CGImage
    var displayScale: CGFloat
    @Published var textRegions: [CGRect] = []
    @Published var canvasRefreshTrigger = 0

    init(sourceImage: CGImage, displayScale: CGFloat) {
        self.sourceImage = sourceImage
        self.displayScale = displayScale
    }
}

// MARK: - Session State

@MainActor
final class AllInOneAnnotationSession: ObservableObject {
    /// What a rendered image is for. Only images that leave Capso are beautified.
    enum RenderPurpose: CaseIterable {
        case copy, save, upload, pin, ocr

        var allowsBeautify: Bool { self == .copy || self == .save || self == .upload }
    }

    typealias HighlighterTextRecognizer = @Sendable (CGImage) async throws -> [CGRect]

    static let defaultTextRecognizer: HighlighterTextRecognizer = { image in
        try await OCRProcessFallback.recognize(
            image: image,
            level: .fast,
            detectURLs: false
        ).map(\.boundingBox)
    }

    private enum DefaultsKey {
        static let lastTool = "annotationLastTool"
        static let lastColor = "annotationLastColor"
        static let shapeWidth = "annotationShapeWidth"
        static let blockSize = "annotationBlockSize"
        static let counterSize = "annotationCounterSize"
        static let highlighterWidth = "annotationHighlighterWidth"
        static let textFontSize = "annotationTextFontSize"
        static let filled = "annotationFilled"
        static let strokePattern = "annotationStrokePattern"
        static let arrowHead = "annotationArrowHead"
        static let redactionMode = "annotationRedactionMode"
        static let textFill = "annotationTextFillEnabled"
        static let textOutline = "annotationTextOutlineEnabled"
        static let textStroke = "annotationTextStrokeEnabled"
    }

    let canvasGeometry: AllInOneCanvasGeometryState

    var sourceImage: CGImage {
        get { canvasGeometry.sourceImage }
        set {
            canvasGeometry.sourceImage = newValue
            canvasGeometry.canvasRefreshTrigger &+= 1
        }
    }

    var displayScale: CGFloat {
        get { canvasGeometry.displayScale }
        set {
            if abs(canvasGeometry.displayScale - newValue) > 1e-6 {
                canvasGeometry.displayScale = newValue
                canvasGeometry.canvasRefreshTrigger &+= 1
            }
        }
    }

    var textRegions: [CGRect] {
        get { canvasGeometry.textRegions }
        set {
            if canvasGeometry.textRegions != newValue {
                canvasGeometry.textRegions = newValue
            }
        }
    }

    /// `nil` means idle single-row state (dragging inside selection moves it directly).
    /// Non-nil activates that annotation tool.
    @Published var activeTool: AnnotationTool?
    @Published var slotSelections: [AllInOneToolSlot: AnnotationTool]
    @Published var currentColor: AnnotationColor
    @Published var filled: Bool
    @Published var textFillEnabled: Bool
    @Published var textOutlineEnabled: Bool
    @Published var textStrokeEnabled: Bool
    @Published var lineWidth: CGFloat
    @Published var textFontSize: CGFloat
    @Published var strokePattern: StrokePattern
    @Published var arrowHead: ArrowHeadStyle
    @Published var redactionMode: RedactionMode
    /// Magnification of new loupes.
    @Published private(set) var savedLoupeMagnification: CGFloat
    @Published var isEditingText = false
    @Published var isUploading = false
    @Published var refreshTrigger = 0
    @Published var commitEditingTrigger = 0
    @Published var subbarPointsUp = true
    @Published var mainBarLeadInContent: CGFloat = 0
    @Published var measuredMainBarWidth: CGFloat = 600
    @Published var showsColorPopover = false
    @Published var showsSizePopover = false
    @Published var actions: CaptureAllInOneToolbarActions?
    @Published private(set) var selectedObjectID: ObjectID?
    /// Starts from the global setting; changing it affects this capture only.
    @Published var beautifyEnabled: Bool

    private let settings: AppSettings
    private let recognizeTextRegions: HighlighterTextRecognizer
    private var sourceImageVersion: UInt64 = 0
    private var recognizedTextVersion: UInt64?
    private var cachedRecognizedRegions: [CGRect] = []
    private var ocrTask: Task<Void, Never>?
    private var ocrRequestID: UInt64 = 0
    private var isInvalidated = false

    var hasActiveOCRTaskForTesting: Bool { ocrTask != nil }

    var isColorPopoverPresented = false
    var isSizePopoverPresented = false

    var isToolbarPopoverPresented: Bool {
        isColorPopoverPresented || isSizePopoverPresented
    }

    let colorPanelController = AnnotationColorPanelController()
    private let exportController = AnnotationExportController()

    var isExporting: Bool {
        exportController.isExporting
    }

    let document: AnnotationDocument
    let autoRedactor: AutoRedactor
    var onRequestCanvasFocus: (() -> Void)?
    var onRequestFocusRestore: (() -> Void)?
    var shouldHandleShortcutWindow: ((NSWindow) -> Bool)?
    var onRequestToolbarLayout: (() -> Void)?
    var onActiveToolChanged: ((AnnotationTool?) -> Void)?

    /// Tool forwarded to `AnnotationCanvasView`. When idle (`activeTool == nil`),
    /// the selection overlay intercepts body drags to move the selection directly.
    var currentTool: AnnotationTool {
        activeTool ?? .select
    }

    var activeSlot: AllInOneToolSlot? {
        guard let activeTool else { return nil }
        return AllInOneToolSlot.slot(containing: activeTool)
    }

    /// True when `.select` is active and styling an existing selected annotation (not switching tools).
    var isStylingSelectedObject: Bool {
        activeTool == .select && !isEditingText && document.selectedObject != nil
    }

    /// The effective tool whose style controls are displayed in the anchored subbar.
    /// Keeps style controls accessible when selecting an existing annotation or editing text in `.select` mode.
    var subbarTool: AnnotationTool? {
        if isEditingText {
            return .text
        }
        if activeTool == .select, let selected = document.selectedObject {
            return Self.tool(for: selected)
        }
        guard let activeTool, activeTool != .select else { return nil }
        return activeTool
    }

    /// Main-bar slot the caret should point at.
    var subbarAnchorSlot: AllInOneToolSlot {
        if isEditingText {
            return .text
        }
        if isStylingSelectedObject {
            return .select
        }
        return activeSlot ?? .shape
    }

    var showsSubbar: Bool {
        subbarTool != nil
    }

    var isFontSizeMode: Bool {
        subbarTool == .text || isEditingText
    }

    /// Solid redaction has no size to adjust.
    var showsSizeSlider: Bool {
        isFontSizeMode || !(currentTool == .pixelate && redactionMode == .solid)
    }

    /// Also offered for a shape picked with the Select tool, so its fill stays editable.
    var showsFillToggle: Bool {
        switch currentTool {
        case .rectangle, .ellipse:
            return true
        case .select:
            return document.selectedObject is RectangleObject || document.selectedObject is EllipseObject
        default:
            return false
        }
    }

    /// The toolbar slider edits the font size while text is in play, and the tool's width otherwise.
    var sliderValue: CGFloat {
        isFontSizeMode ? textFontSize : lineWidth
    }

    init(
        sourceImage: CGImage,
        displayScale: CGFloat,
        settings: AppSettings = AppSettings(),
        screen: NSScreen? = nil,
        actions: CaptureAllInOneToolbarActions? = nil,
        initialTool: AnnotationTool? = nil,
        recognizeTextRegions: @escaping HighlighterTextRecognizer = AllInOneAnnotationSession.defaultTextRecognizer
    ) {
        self.settings = settings
        self.autoRedactor = AutoRedactor(toastLevel: CaptureAllInOneToolbarWindow.colorPanelLevel, screen: { screen })
        self.beautifyEnabled = settings.autoBeautifyScreenshots
        self.canvasGeometry = AllInOneCanvasGeometryState(
            sourceImage: sourceImage,
            displayScale: displayScale
        )
        self.actions = actions
        self.recognizeTextRegions = recognizeTextRegions
        self.document = AnnotationDocument(imageSize: CGSize(width: sourceImage.width, height: sourceImage.height))
        self.activeTool = initialTool
        self.slotSelections = Self.storedSlotSelections()
        self.currentColor = Self.storedColor()
        self.filled = UserDefaults.standard.bool(forKey: DefaultsKey.filled)
        self.textFillEnabled = UserDefaults.standard.bool(forKey: DefaultsKey.textFill)
        self.textOutlineEnabled = UserDefaults.standard.bool(forKey: DefaultsKey.textOutline)
        self.textStrokeEnabled = Self.storedTextStrokeEnabled()
        self.lineWidth = Self.storedWidth(for: initialTool ?? .rectangle)
        self.textFontSize = Self.storedTextFontSize()
        self.strokePattern = Self.storedStrokePattern()
        self.arrowHead = Self.storedArrowHead()
        self.redactionMode = Self.storedRedactionMode()
        self.savedLoupeMagnification = Self.storedLoupeMagnification()

        if initialTool == .highlighter {
            requestHighlighterTextRegionsIfNeeded()
        }
    }

    var currentStyle: AnnotationKit.StrokeStyle {
        let styleTool = subbarTool ?? currentTool
        return AnnotationKit.StrokeStyle(
            color: currentColor,
            lineWidth: lineWidth,
            opacity: styleTool == .highlighter ? 0.35 : 1.0,
            filled: filled,
            pattern: strokePattern,
            arrowHead: arrowHead
        )
    }

    func setSliderValue(_ value: CGFloat) {
        let targetTool = subbarTool ?? currentTool
        if isFontSizeMode {
            let clamped = min(120, max(12, value))
            textFontSize = clamped
            persistWidth(clamped, for: .text)
            if !isEditingText, let text = document.selectedObject as? TextObject {
                resize(text, toFontSize: clamped)
            }
            updateSelectedStyle()
        } else {
            let range = AnnotationToolbarChrome.sizeRange(for: targetTool, isFontSizeMode: false)
            let clamped = min(range.upperBound, max(range.lowerBound, value))
            lineWidth = clamped
            persistWidth(clamped, for: targetTool)
            updateSelectedStyle()
        }
    }

    func stepSize(by delta: CGFloat) {
        setSliderValue(sliderValue + delta)
    }

    /// Handles mouse-wheel deltas over the numeric size chip.
    func handleSizeScroll(deltaY: CGFloat) {
        guard abs(deltaY) > 0.01 else { return }
        let targetTool = subbarTool ?? currentTool
        let step = AnnotationToolbarChrome.sizeStep(for: targetTool, isFontSizeMode: isFontSizeMode)
        let direction: CGFloat = deltaY > 0 ? 1 : -1
        stepSize(by: direction * step)
    }

    func thicknessPresets(for tool: AnnotationTool) -> [CGFloat] {
        switch tool {
        case .pixelate: return [8, 14, 24]
        case .highlighter: return [14, 24, 40]
        case .counter: return [16, 22, 30]
        default: return [2, 4, 8]
        }
    }

    func closestPresetIndex(for tool: AnnotationTool) -> Int {
        let presets = thicknessPresets(for: tool)
        var bestIndex = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, preset) in presets.enumerated() {
            let distance = abs(lineWidth - preset)
            if distance < bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    // MARK: Style Mutators

    func setColor(_ color: AnnotationColor) {
        currentColor = color
        UserDefaults.standard.set(color.rawValue, forKey: DefaultsKey.lastColor)
        updateSelectedStyle()
    }

    func toggleFilled() {
        filled.toggle()
        UserDefaults.standard.set(filled, forKey: DefaultsKey.filled)
        updateSelectedStyle()
    }

    func setStrokePattern(_ pattern: StrokePattern) {
        strokePattern = pattern
        UserDefaults.standard.set(pattern.rawValue, forKey: DefaultsKey.strokePattern)
        updateSelectedStyle()
    }

    func setArrowHead(_ style: ArrowHeadStyle) {
        arrowHead = style
        UserDefaults.standard.set(style.rawValue, forKey: DefaultsKey.arrowHead)
        updateSelectedStyle()
    }

    func setRedactionMode(_ mode: RedactionMode) {
        redactionMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKey.redactionMode)
        updateSelectedStyle()
        onRequestToolbarLayout?()
    }

    /// The selected loupe's own magnification, else the one for new loupes.
    var loupeMagnification: CGFloat {
        (document.selectedObject as? LoupeObject)?.magnification ?? savedLoupeMagnification
    }

    func setLoupeMagnification(_ magnification: CGFloat) {
        savedLoupeMagnification = magnification
        UserDefaults.standard.set(
            Double(magnification), forKey: AnnotationToolbarLoupeMagnificationControl.storageKey
        )
        guard let loupe = document.selectedObject as? LoupeObject else { return }
        loupe.magnification = magnification
        markChanged()
    }

    /// Scales the text box with the font so lines keep wrapping at the same words.
    private func resize(_ text: TextObject, toFontSize fontSize: CGFloat) {
        guard text.fontSize > 0 else { return }
        let ratio = fontSize / text.fontSize
        let padding: CGFloat = 10
        if let box = text.boxSize {
            text.boxSize = CGSize(
                width: ceil(max(0, box.width - padding) * ratio + padding),
                height: ceil(max(0, box.height - padding) * ratio + padding)
            )
        }
        text.fontSize = fontSize
        refreshTrigger += 1
    }

    func toggleTextFill() {
        textFillEnabled.toggle()
        UserDefaults.standard.set(textFillEnabled, forKey: DefaultsKey.textFill)
        updateSelectedStyle()
    }

    func toggleTextOutline() {
        textOutlineEnabled.toggle()
        UserDefaults.standard.set(textOutlineEnabled, forKey: DefaultsKey.textOutline)
        updateSelectedStyle()
    }

    func toggleTextStroke() {
        textStrokeEnabled.toggle()
        UserDefaults.standard.set(textStrokeEnabled, forKey: DefaultsKey.textStroke)
        updateSelectedStyle()
    }

    func showElevatedColorPanel() {
        colorPanelController.show(
            initialColor: currentColor.nsColor,
            level: CaptureAllInOneToolbarWindow.colorPanelLevel
        ) { [weak self] nsColor in
            self?.setColor(AnnotationColor(nsColor: nsColor))
        }
    }

    func detachColorPanel(orderOutIfElevated: Bool = false) {
        colorPanelController.detach(orderOutIfElevated: orderOutIfElevated)
    }
    var textFillColor: AnnotationColor? {
        textFillEnabled ? .black : nil
    }

    var textOutlineColor: AnnotationColor? {
        textOutlineEnabled ? .white : nil
    }

    var textGlyphStrokeColor: AnnotationColor? {
        textStrokeEnabled ? .white : nil
    }

    func displayedTool(for slot: AllInOneToolSlot) -> AnnotationTool {
        slotSelections[slot] ?? slot.defaultTool
    }

    /// Tapping an inactive slot activates its remembered tool.
    /// Re-tapping the currently active slot deactivates and collapses the subbar.
    func tapSlot(_ slot: AllInOneToolSlot) {
        if activeSlot == slot {
            deactivateTool()
            return
        }
        let targetTool = displayedTool(for: slot)
        switchTool(targetTool)
    }

    /// Selecting a sibling tool inside the subbar keeps the slot active and remembers the choice.
    func selectSubtool(_ tool: AnnotationTool) {
        switchTool(tool)
    }

    private func clearSelectionIfNeeded() {
        let hadSelection = document.selectedObjectID != nil || selectedObjectID != nil
        document.clearSelection()
        selectedObjectID = nil
        if hadSelection {
            refreshTrigger &+= 1
        }
    }

    func deactivateTool() {
        if let activeTool, activeTool != .text, activeTool != .select {
            persistWidth(lineWidth, for: activeTool)
        }
        if isEditingText {
            commitEditingTrigger += 1
        }
        clearSelectionIfNeeded()
        showsColorPopover = false
        showsSizePopover = false
        detachColorPanel(orderOutIfElevated: true)
        cancelTextRecognitionTask()
        activeTool = nil
        onActiveToolChanged?(nil)
        onRequestToolbarLayout?()
    }

    func switchTool(_ newTool: AnnotationTool) {
        clearSelectionIfNeeded()
        if let previous = activeTool, previous != .text, previous != .select {
            persistWidth(lineWidth, for: previous)
        }
        let slot = AllInOneToolSlot.slot(containing: newTool)
        if slot.isGrouped {
            slotSelections[slot] = newTool
            UserDefaults.standard.set(newTool.rawValue, forKey: slot.defaultsKey)
        }
        activeTool = newTool
        lineWidth = Self.storedWidth(for: newTool)
        UserDefaults.standard.set(newTool.rawValue, forKey: DefaultsKey.lastTool)
        if newTool == .highlighter {
            requestHighlighterTextRegionsIfNeeded()
        } else {
            cancelTextRecognitionTask()
        }
        onActiveToolChanged?(newTool)
        onRequestToolbarLayout?()
        onRequestCanvasFocus?()
    }

    func handleTextEditingStarted(fontSize: CGFloat, hasFill: Bool, hasOutline: Bool, hasStroke: Bool) {
        isEditingText = true
        textFillEnabled = hasFill
        textOutlineEnabled = hasOutline
        textStrokeEnabled = hasStroke
        if textFontSize != fontSize {
            textFontSize = fontSize
        }
        onRequestToolbarLayout?()
    }

    func handleTextEditingEnded() {
        isEditingText = false
        persistWidth(textFontSize, for: .text)
        onRequestToolbarLayout?()
    }

    func replaceSourceImage(
        _ image: CGImage,
        displayScale: CGFloat,
        objectOffset: CGSize = .zero,
        isLiveDrag: Bool = false,
        syncedCanvasDirectly: Bool = false
    ) {
        sourceImageVersion &+= 1
        cancelTextRecognitionTask()
        recognizedTextVersion = nil
        cachedRecognizedRegions = []
        if !canvasGeometry.textRegions.isEmpty {
            canvasGeometry.textRegions = []
        }

        canvasGeometry.sourceImage = image
        if abs(canvasGeometry.displayScale - displayScale) > 1e-6 {
            canvasGeometry.displayScale = displayScale
        }
        document.updateImageSizePreservingObjects(
            size: CGSize(width: image.width, height: image.height),
            objectOffset: objectOffset
        )
        if !syncedCanvasDirectly {
            canvasGeometry.canvasRefreshTrigger &+= 1
        }
        if !isLiveDrag, activeTool == .highlighter {
            requestHighlighterTextRegionsIfNeeded()
        }
    }

    func finishSelectionInteraction() {
        if activeTool == .highlighter {
            requestHighlighterTextRegionsIfNeeded()
        }
    }

    private func cancelTextRecognitionTask() {
        ocrRequestID &+= 1
        ocrTask?.cancel()
        ocrTask = nil
    }

    private func requestHighlighterTextRegionsIfNeeded() {
        guard !isInvalidated, activeTool == .highlighter else { return }
        if recognizedTextVersion == sourceImageVersion {
            if canvasGeometry.textRegions != cachedRecognizedRegions {
                canvasGeometry.textRegions = cachedRecognizedRegions
            }
            return
        }
        guard ocrTask == nil else { return }

        ocrRequestID &+= 1
        let requestID = ocrRequestID
        let targetVersion = sourceImageVersion
        let image = canvasGeometry.sourceImage
        let recognize = recognizeTextRegions
        ocrTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let regions = try await recognize(image)
                guard !Task.isCancelled,
                      let self,
                      !self.isInvalidated,
                      self.ocrRequestID == requestID,
                      self.sourceImageVersion == targetVersion else {
                    return
                }
                self.ocrTask = nil
                self.recognizedTextVersion = targetVersion
                self.cachedRecognizedRegions = regions
                if self.activeTool == .highlighter {
                    self.textRegions = regions
                }
            } catch {
                guard let self,
                      self.ocrRequestID == requestID,
                      self.sourceImageVersion == targetVersion else {
                    return
                }
                self.ocrTask = nil
            }
        }
    }
    func updateSelectedStyle() {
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
                text.fontSize = textFontSize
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

    func markChanged() {
        let previousSelected = selectedObjectID
        let currentSelected = document.selectedObjectID
        selectedObjectID = currentSelected

        if activeTool == .select, let obj = document.selectedObject {
            syncControls(from: obj)
        }
        if currentSelected != previousSelected {
            onRequestToolbarLayout?()
        }
        refreshTrigger += 1
    }

    /// Covers sensitive data in the capture, using the current redaction style.
    func autoRedact() {
        autoRedactor.run(
            // The scan is canceled when the session ends, so the fallback is never scanned.
            image: { [weak self, sourceImage] in self?.sourceImage ?? sourceImage },
            document: document,
            mode: redactionMode,
            style: currentStyle,
            onAdded: { [weak self] in self?.markChanged() }
        )
    }

    private func syncControls(from object: any AnnotationObject) {
        currentColor = object.style.color
        filled = object.style.filled
        strokePattern = object.style.pattern
        arrowHead = object.style.arrowHead

        if let pixelate = object as? PixelateObject {
            redactionMode = pixelate.mode
            lineWidth = pixelate.blockSize
        } else if let counter = object as? CounterObject {
            lineWidth = counter.radius
        } else if let text = object as? TextObject {
            textFontSize = text.fontSize
            textFillEnabled = text.fillColor != nil
            textOutlineEnabled = text.outlineColor != nil
            textStrokeEnabled = text.glyphStrokeColor != nil
        } else {
            lineWidth = object.style.lineWidth
        }
    }

    static func tool(for object: any AnnotationObject) -> AnnotationTool {
        switch object {
        case is RectangleObject: .rectangle
        case is EllipseObject: .ellipse
        case is ArrowObject: .arrow
        case is LineObject: .line
        case is TextObject: .text
        case is PixelateObject: .pixelate
        case is CounterObject: .counter
        case is SpotlightObject: .spotlight
        case is LoupeObject: .loupe
        case let freehand as FreehandObject:
            freehand.style.opacity < 0.9 ? .highlighter : .freehand
        default:
            .rectangle
        }
    }

    func invalidate() {
        isInvalidated = true
        autoRedactor.cancel()
        cancelTextRecognitionTask()
        exportController.invalidate()
    }

    private struct AllInOneExportEditRevision: Equatable {
        let sourceImageID: ObjectIdentifier
        let objectIDs: [ObjectID]
        let canUndo: Bool
        let canRedo: Bool
        let refreshTrigger: Int
        let beautifyEnabled: Bool
    }

    private struct AllInOneRenderSnapshot: Sendable {
        let sourceImage: CGImage
        let objects: [any AnnotationObject]
        let beautifySettings: BeautifySettings?
    }

    private func currentExportEditRevision() -> AllInOneExportEditRevision {
        AllInOneExportEditRevision(
            sourceImageID: ObjectIdentifier(sourceImage),
            objectIDs: document.objects.map(\.id),
            canUndo: document.canUndo,
            canRedo: document.canRedo,
            refreshTrigger: refreshTrigger,
            beautifyEnabled: beautifyEnabled
        )
    }

    func renderedOutputImage(for purpose: RenderPurpose) -> CGImage? {
        guard let annotated = AnnotationRenderer.render(sourceImage: sourceImage, objects: document.objects) else {
            return nil
        }
        guard purpose.allowsBeautify, beautifyEnabled else { return annotated }
        var style = BeautifySettings.saved(settings: settings)
        style.isEnabled = true
        return BeautifyRenderer.render(image: annotated, settings: style) ?? annotated
    }

    private func makeRenderSnapshot(for purpose: RenderPurpose) -> AllInOneRenderSnapshot {
        let beautify: BeautifySettings? = if purpose.allowsBeautify, beautifyEnabled {
            {
                var style = BeautifySettings.saved(settings: settings)
                style.isEnabled = true
                return style.resolvedForBackgroundRendering()
            }()
        } else {
            nil
        }
        return AllInOneRenderSnapshot(
            sourceImage: sourceImage,
            objects: document.objects.map { $0.copyForRendering() },
            beautifySettings: beautify
        )
    }

    private nonisolated static func renderOutputImage(from snapshot: AllInOneRenderSnapshot) -> CGImage? {
        guard let annotated = AnnotationRenderer.render(
            sourceImage: snapshot.sourceImage,
            objects: snapshot.objects
        ) else {
            return nil
        }
        guard let beautify = snapshot.beautifySettings else { return annotated }
        return BeautifyRenderer.render(image: annotated, settings: beautify) ?? annotated
    }

    /// Commits any active text edit and renders off the main actor for upload.
    /// Always completes so the caller can reliably clear `isUploading` even if
    /// edits or selection changes occur during rendering.
    func renderImageForUpload() async -> CGImage? {
        commitEditingTrigger += 1
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        let snapshot = makeRenderSnapshot(for: .upload)
        return await Task.detached(priority: .userInitiated) {
            Self.renderOutputImage(from: snapshot)
        }.value
    }

    /// Verifies off the main actor that the session's current rendered output
    /// still matches `expected` pixel-for-pixel, and that no edit occurred
    /// while the verification render was running.
    func matchesRenderedOutput(_ expected: CGImage, for purpose: RenderPurpose) async -> Bool {
        let snapshot = makeRenderSnapshot(for: purpose)
        let revision = currentExportEditRevision()
        let latest = await Task.detached(priority: .userInitiated) {
            Self.renderOutputImage(from: snapshot)
        }.value
        return currentExportEditRevision() == revision
            && latest?.hasSamePixels(as: expected) == true
    }

    func renderImage(
        for purpose: RenderPurpose = .pin,
        afterCommit completion: @escaping (CGImage?) -> Void
    ) {
        exportController.export(
            beforeCommit: { self.commitEditingTrigger += 1 },
            makeSnapshot: { self.makeRenderSnapshot(for: purpose) },
            captureEditGuard: { [weak self] in
                let snapshotRevision = self?.currentExportEditRevision()
                return { self?.currentExportEditRevision() == snapshotRevision }
            },
            render: { snapshot in Self.renderOutputImage(from: snapshot) },
            completion: completion
        )
    }

    func persistWidth(_ width: CGFloat, for tool: AnnotationTool) {
        switch tool {
        case .select:
            return
        case .pixelate:
            UserDefaults.standard.set(Double(width), forKey: DefaultsKey.blockSize)
        case .counter:
            UserDefaults.standard.set(Double(width), forKey: DefaultsKey.counterSize)
        case .highlighter:
            UserDefaults.standard.set(Double(width), forKey: DefaultsKey.highlighterWidth)
        case .text:
            UserDefaults.standard.set(Double(width), forKey: DefaultsKey.textFontSize)
        default:
            UserDefaults.standard.set(Double(width), forKey: DefaultsKey.shapeWidth)
        }
    }

    private static func storedSlotSelections() -> [AllInOneToolSlot: AnnotationTool] {
        var result: [AllInOneToolSlot: AnnotationTool] = [:]
        for slot in AllInOneToolSlot.allCases {
            if slot.isGrouped,
               let raw = UserDefaults.standard.string(forKey: slot.defaultsKey),
               let tool = AnnotationTool(rawValue: raw),
               slot.members.contains(tool) {
                result[slot] = tool
            } else {
                result[slot] = slot.defaultTool
            }
        }
        return result
    }

    private static func storedColor() -> AnnotationColor {
        if let raw = UserDefaults.standard.string(forKey: DefaultsKey.lastColor),
           let color = AnnotationColor(rawValue: raw) {
            return color
        }
        return .red
    }

    private static func storedStrokePattern() -> StrokePattern {
        if let raw = UserDefaults.standard.string(forKey: DefaultsKey.strokePattern),
           let pattern = StrokePattern(rawValue: raw) {
            return pattern
        }
        return .solid
    }

    private static func storedArrowHead() -> ArrowHeadStyle {
        if let raw = UserDefaults.standard.string(forKey: DefaultsKey.arrowHead),
           let style = ArrowHeadStyle(rawValue: raw) {
            return style
        }
        return .standard
    }
    private static func storedRedactionMode() -> RedactionMode {
        let value = UserDefaults.standard.integer(forKey: DefaultsKey.redactionMode)
        return RedactionMode(rawValue: value) ?? .pixelate
    }

    private static func storedLoupeMagnification() -> CGFloat {
        (UserDefaults.standard.object(forKey: AnnotationToolbarLoupeMagnificationControl.storageKey) as? Double)
            .map { CGFloat($0) } ?? LoupeObject.defaultMagnification
    }

    private static func storedTextStrokeEnabled() -> Bool {
        UserDefaults.standard.object(forKey: DefaultsKey.textStroke) as? Bool ?? true
    }

    private static func storedTextFontSize() -> CGFloat {
        CGFloat(UserDefaults.standard.object(forKey: DefaultsKey.textFontSize) as? Double ?? 36)
    }

    private static func storedWidth(for tool: AnnotationTool) -> CGFloat {
        switch tool {
        case .pixelate:
            return CGFloat(UserDefaults.standard.object(forKey: DefaultsKey.blockSize) as? Double ?? 14)
        case .counter:
            return CGFloat(UserDefaults.standard.object(forKey: DefaultsKey.counterSize) as? Double ?? 22)
        case .highlighter:
            return CGFloat(UserDefaults.standard.object(forKey: DefaultsKey.highlighterWidth) as? Double ?? 24)
        case .text:
            return storedTextFontSize()
        default:
            return CGFloat(UserDefaults.standard.object(forKey: DefaultsKey.shapeWidth) as? Double ?? 4)
        }
    }
}

// MARK: - Canvas View

private struct AllInOneAnnotationCanvasView: View {
    @ObservedObject var session: AllInOneAnnotationSession
    @ObservedObject var canvasGeometry: AllInOneCanvasGeometryState

    var body: some View {
        AnnotationCanvasView(
            document: session.document,
            sourceImage: canvasGeometry.sourceImage,
            currentTool: session.currentTool,
            currentStyle: session.currentStyle,
            redactionMode: session.redactionMode,
            loupeMagnification: session.savedLoupeMagnification,
            textFontSize: session.textFontSize,
            textFillColor: session.textFillColor,
            textOutlineColor: session.textOutlineColor,
            textGlyphStrokeColor: session.textGlyphStrokeColor,
            zoomScale: canvasGeometry.displayScale,
            refreshTrigger: session.refreshTrigger &+ canvasGeometry.canvasRefreshTrigger,
            textRegions: canvasGeometry.textRegions,
            commitEditingTrigger: session.commitEditingTrigger,
            isInteractionDisabled: session.isExporting,
            usesTransparentBackdrop: true,
            onDocumentChanged: { session.markChanged() },
            onSwitchToSelect: {
                session.switchTool(.select)
            },
            onTextEditingStarted: { fontSize, hasFill, hasOutline, hasStroke in
                session.handleTextEditingStarted(
                    fontSize: fontSize,
                    hasFill: hasFill,
                    hasOutline: hasOutline,
                    hasStroke: hasStroke
                )
            },
            onTextEditingEnded: {
                session.handleTextEditingEnded()
            }
        )
        .background(Color.clear)
        .allowsHitTesting(!session.isExporting)
        .annotationToolShortcuts(
            currentTool: Binding(
                get: { session.currentTool },
                set: { session.switchTool($0) }
            ),
            isEnabled: !session.isEditingText && !session.isExporting,
            shouldHandleWindow: session.shouldHandleShortcutWindow
        )
    }
}

// MARK: - Caret Bubble Shape & Slot Geometry Keys

private struct ToolSlotCenterPreferenceKey: PreferenceKey {
    static let defaultValue: [AllInOneToolSlot: CGFloat] = [:]
    static func reduce(value: inout [AllInOneToolSlot: CGFloat], nextValue: () -> [AllInOneToolSlot: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Seamless rounded capsule with an integrated triangular caret pointing up or down.
/// Computes the caret X coordinate synchronously from `rect.width` in `path(in:)` so
/// tool switches never clip or lag behind a stale `@State subbarWidth`.
private struct CaretBubbleShape: Shape {
    var cornerRadius: CGFloat = 11
    var mainBarWidth: CGFloat
    var mainBarLeadInContent: CGFloat
    var anchorXInMainBar: CGFloat
    var caretWidth: CGFloat = 12
    var caretHeight: CGFloat = 6
    var pointsUp: Bool

    func path(in rect: CGRect) -> Path {
        let containerWidth = max(mainBarWidth, rect.width)
        let clampedLead = min(max(0, mainBarLeadInContent), max(0, containerWidth - mainBarWidth))
        let horizontal = CaptureChromeLayout.subbarHorizontalLayout(
            containerWidth: containerWidth,
            mainBarWidth: mainBarWidth,
            subbarWidth: rect.width,
            anchorXInMainBar: anchorXInMainBar,
            mainBarLeftInContainer: clampedLead,
            caretInset: 18
        )
        let caretX = horizontal.caretXInSubbar

        let r = min(cornerRadius, (rect.height - caretHeight) / 2, rect.width / 2)
        let topY = pointsUp ? rect.minY + caretHeight : rect.minY
        let bottomY = pointsUp ? rect.maxY : rect.maxY - caretHeight
        let halfCaret = caretWidth / 2
        let minTipX = rect.minX + r + halfCaret + 2
        let maxTipX = max(minTipX, rect.maxX - r - halfCaret - 2)
        let tipX = min(max(caretX, minTipX), maxTipX)

        var path = Path()

        path.move(to: CGPoint(x: rect.minX + r, y: topY))

        if pointsUp {
            path.addLine(to: CGPoint(x: tipX - halfCaret, y: topY))
            path.addLine(to: CGPoint(x: tipX, y: rect.minY))
            path.addLine(to: CGPoint(x: tipX + halfCaret, y: topY))
        }

        path.addLine(to: CGPoint(x: rect.maxX - r, y: topY))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: topY + r),
            radius: r,
            startAngle: .degrees(-90),
            endAngle: .degrees(0),
            clockwise: false
        )

        path.addLine(to: CGPoint(x: rect.maxX, y: bottomY - r))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: bottomY - r),
            radius: r,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )

        if !pointsUp {
            path.addLine(to: CGPoint(x: tipX + halfCaret, y: bottomY))
            path.addLine(to: CGPoint(x: tipX, y: rect.maxY))
            path.addLine(to: CGPoint(x: tipX - halfCaret, y: bottomY))
        }

        path.addLine(to: CGPoint(x: rect.minX + r, y: bottomY))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: bottomY - r),
            radius: r,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )

        path.addLine(to: CGPoint(x: rect.minX, y: topY + r))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: topY + r),
            radius: r,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )

        path.closeSubpath()
        return path
    }
}

private struct GroupedCornerTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Hover Scroll Monitor for Size Chip

@MainActor
private final class SizeChipScrollMonitor: ObservableObject {
    nonisolated(unsafe) private var monitor: Any?
    var isHovering = false
    var onScroll: ((CGFloat) -> Void)?

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func setHovering(_ hovering: Bool, onScroll: @escaping (CGFloat) -> Void) {
        self.onScroll = onScroll
        isHovering = hovering
        if hovering {
            installIfNeeded()
        } else {
            uninstall()
        }
    }

    private func installIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, self.isHovering else { return event }
            let delta = event.scrollingDeltaY
            if abs(delta) > 0.01 {
                self.onScroll?(delta)
                return nil
            }
            return event
        }
    }

    func uninstall() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

/// Single-pass deterministic layout for the unified main bar + optional caret subbar.
/// Anchors `mainBarView` to the top (when `subbarPointsUp`) or bottom (when `!subbarPointsUp`)
/// and aligns both rows horizontally without any multi-frame `@State`/`.onGeometryChange` loop.
private struct AnchoredToolbarStackLayout: Layout {
    let spacing: CGFloat
    let subbarPointsUp: Bool
    let mainBarLeadInContent: CGFloat
    let anchorXInMainBar: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let mainSubview = subviews.first else { return .zero }
        let mainSize = mainSubview.sizeThatFits(.unspecified)
        guard subviews.count > 1 else {
            return mainSize
        }
        let subbarSize = subviews[1].sizeThatFits(.unspecified)
        return CGSize(
            width: max(mainSize.width, subbarSize.width),
            height: mainSize.height + spacing + subbarSize.height
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let mainSubview = subviews.first else { return }
        let mainSize = mainSubview.sizeThatFits(.unspecified)
        let clampedLead = min(max(0, mainBarLeadInContent), max(0, bounds.width - mainSize.width))
        let mainX = bounds.minX + clampedLead

        if subviews.count == 1 {
            let mainY = subbarPointsUp ? bounds.minY : (bounds.maxY - mainSize.height)
            mainSubview.place(
                at: CGPoint(x: mainX, y: mainY),
                anchor: .topLeading,
                proposal: ProposedViewSize(mainSize)
            )
            return
        }

        let subbarSubview = subviews[1]
        let subbarSize = subbarSubview.sizeThatFits(.unspecified)
        let horizontal = CaptureChromeLayout.subbarHorizontalLayout(
            containerWidth: bounds.width,
            mainBarWidth: mainSize.width,
            subbarWidth: subbarSize.width,
            anchorXInMainBar: anchorXInMainBar,
            mainBarLeftInContainer: clampedLead,
            caretInset: 18
        )
        let subbarX = bounds.midX + horizontal.subbarOffsetX - subbarSize.width / 2

        if subbarPointsUp {
            let mainY = bounds.minY
            let subbarY = mainY + mainSize.height + spacing
            mainSubview.place(
                at: CGPoint(x: mainX, y: mainY),
                anchor: .topLeading,
                proposal: ProposedViewSize(mainSize)
            )
            subbarSubview.place(
                at: CGPoint(x: subbarX, y: subbarY),
                anchor: .topLeading,
                proposal: ProposedViewSize(subbarSize)
            )
        } else {
            let mainY = bounds.maxY - mainSize.height
            let subbarY = mainY - spacing - subbarSize.height
            mainSubview.place(
                at: CGPoint(x: mainX, y: mainY),
                anchor: .topLeading,
                proposal: ProposedViewSize(mainSize)
            )
            subbarSubview.place(
                at: CGPoint(x: subbarX, y: subbarY),
                anchor: .topLeading,
                proposal: ProposedViewSize(subbarSize)
            )
        }
    }
}

// MARK: - Unified Main Bar + Anchored Caret Subbar View

private struct AllInOneUnifiedToolbarView: View {
    @ObservedObject var session: AllInOneAnnotationSession

    @State private var slotCenters: [AllInOneToolSlot: CGFloat] = [:]
    @State private var showsColorPopover = false
    @State private var showsSizePopover = false
    @State private var hexDraft = ""
    @State private var colorSampler: NSColorSampler?
    @StateObject private var sizeScrollMonitor = SizeChipScrollMonitor()

    private let mainBarSpaceName = "allInOneMainBar"

    private var anchorXInMainBar: CGFloat {
        let anchorSlot = session.subbarAnchorSlot
        let fallbackAnchor = CGFloat(AllInOneToolSlot.allCases.firstIndex(of: anchorSlot) ?? 1) * 32 + 23
        return slotCenters[anchorSlot] ?? fallbackAnchor
    }

    var body: some View {
        let anchorX = anchorXInMainBar

        AnchoredToolbarStackLayout(
            spacing: CaptureAllInOneAnnotationOverlay.stackSpacing,
            subbarPointsUp: session.subbarPointsUp,
            mainBarLeadInContent: session.mainBarLeadInContent,
            anchorXInMainBar: anchorX
        ) {
            mainBarView

            if session.showsSubbar {
                subbarView(anchorXInMainBar: anchorX)
            }
        }
        .padding(.horizontal, CaptureAllInOneAnnotationOverlay.shadowPadding.width)
        .padding(.vertical, CaptureAllInOneAnnotationOverlay.shadowPadding.height)
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: session.subbarPointsUp ? .top : .bottom
        )
        .environment(\.colorScheme, .dark)
        .focusEffectDisabled()
        .disabled(session.isExporting)
        .onHover { hovering in
            if hovering {
                NSCursor.arrow.set()
            }
        }
        .onDisappear {
            sizeScrollMonitor.uninstall()
        }
        .onChange(of: session.activeTool) { _, tool in
            if tool == nil {
                showsColorPopover = false
                showsSizePopover = false
            }
        }
        .onChange(of: session.showsColorPopover) { _, requested in
            if showsColorPopover != requested {
                showsColorPopover = requested
            }
        }
        .onChange(of: showsColorPopover) { _, isPresented in
            session.isColorPopoverPresented = isPresented
            if session.showsColorPopover != isPresented {
                DispatchQueue.main.async { [weak session] in
                    guard let session, session.isColorPopoverPresented == isPresented else { return }
                    session.showsColorPopover = isPresented
                }
            }
            if isPresented {
                hexDraft = session.currentColor.hexRGB
            } else {
                session.onRequestFocusRestore?()
            }
        }
        .onChange(of: session.showsSizePopover) { _, requested in
            if showsSizePopover != requested {
                showsSizePopover = requested
            }
        }
        .onChange(of: showsSizePopover) { _, isPresented in
            session.isSizePopoverPresented = isPresented
            if session.showsSizePopover != isPresented {
                DispatchQueue.main.async { [weak session] in
                    guard let session, session.isSizePopoverPresented == isPresented else { return }
                    session.showsSizePopover = isPresented
                }
            }
            if !isPresented {
                session.onRequestFocusRestore?()
            }
        }
    }

    // MARK: Main Single-Row Bar

    private var mainBarView: some View {
        HStack(spacing: 2) {
            ForEach(AllInOneToolSlot.allCases) { slot in
                slotButton(slot)
            }

            barDivider

            compactIconButton(
                systemName: "arrow.uturn.backward",
                help: "Undo",
                isEnabled: session.document.canUndo,
                action: {
                    session.document.undo()
                    session.markChanged()
                }
            )
            compactIconButton(
                systemName: "arrow.uturn.forward",
                help: "Redo",
                isEnabled: session.document.canRedo,
                action: {
                    session.document.redo()
                    session.markChanged()
                }
            )

            if let actions = session.actions {
                barDivider

                longCaptureMenu(actions)

                compactIconButton(
                    systemName: "text.viewfinder",
                    help: "Capture Text (OCR)",
                    action: actions.onOCR
                )

                Button {
                    session.beautifyEnabled.toggle()
                } label: {
                    Image(systemName: "sparkles")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                .fill(session.beautifyEnabled ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.001))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                .stroke(session.beautifyEnabled ? Color.accentColor.opacity(0.75) : Color.clear, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("Beautify copied and saved images")
                .accessibilityLabel(Text("Beautify"))
                .accessibilityValue(Text(session.beautifyEnabled ? "On" : "Off"))

                moreActionsMenu(actions)

                barDivider

                SelectionResultActions(
                    hasCanvas: true,
                    onPin: actions.onPin,
                    onSave: actions.onSave,
                    onCancel: actions.onCancel,
                    onCopy: actions.onCopy,
                    isUploading: session.isUploading,
                    onUpload: actions.onUpload
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(height: 44)
        .fixedSize(horizontal: true, vertical: false)
        .captureSurface()
        .coordinateSpace(name: mainBarSpaceName)
        .onPreferenceChange(ToolSlotCenterPreferenceKey.self) { centers in
            slotCenters = centers
        }
    }

    private func slotButton(_ slot: AllInOneToolSlot) -> some View {
        let displayed = session.displayedTool(for: slot)
        let isActive = session.activeSlot == slot

        return Button {
            session.tapSlot(slot)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                AnnotationToolGlyph(tool: displayed)
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)

                if slot.isGrouped {
                    GroupedCornerTriangle()
                        .fill(isActive ? Color.white.opacity(0.92) : Color.white.opacity(0.45))
                        .frame(width: 5, height: 5)
                        .padding(3)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.001))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .stroke(isActive ? Color.accentColor.opacity(0.75) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(slotHelpTitle(for: slot, displayed: displayed))
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: ToolSlotCenterPreferenceKey.self,
                    value: [slot: proxy.frame(in: .named(mainBarSpaceName)).midX]
                )
            }
        )
    }

    private func slotHelpTitle(for slot: AllInOneToolSlot, displayed: AnnotationTool) -> String {
        if !slot.isGrouped {
            return displayed.localizedShortcutHelpTitle
        }
        return slot.members.map(\.localizedShortcutHelpTitle).joined(separator: " / ")
    }

    private func longCaptureMenu(_ actions: CaptureAllInOneToolbarActions) -> some View {
        Menu {
            Button("Scrolling Capture", systemImage: "arrow.down.to.line.compact") {
                actions.onLongCapture(.scrolling)
            }
            Button("Subtitle Capture", systemImage: "captions.bubble") {
                actions.onLongCapture(.subtitles)
            }
            .disabled(!actions.canCaptureSubtitles)
        } label: {
            Image(systemName: "arrow.up.and.down.square")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Color.white.opacity(0.001), in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .focusEffectDisabled()
        .help("Long Capture")
    }

    private func moreActionsMenu(_ actions: CaptureAllInOneToolbarActions) -> some View {
        Menu {
            Button("Translate", systemImage: "character.bubble") {
                actions.onImageAction(.translate)
            }
            Button("Share to Cloud", systemImage: "icloud.and.arrow.up") {
                actions.onImageAction(.share)
            }
            .disabled(!actions.canShareToCloud)
            .help(actions.canShareToCloud ? "Share to Cloud" : "Cloud Share is not configured.")
            Button("Self-Timer", systemImage: "timer", action: actions.onTimer)
            Button("Record Selection", systemImage: "video", action: actions.onRecording)
                .disabled(!actions.canRecordSelection)

            Divider()

            Button("Select Full Screen", systemImage: "display", action: actions.onFullscreen)
            Button("Capture Window", systemImage: "macwindow", action: actions.onWindow)
            Button("Change Area", systemImage: "viewfinder", action: actions.onArea)

            if actions.presets.count > 1 {
                Menu("Capture preset") {
                    ForEach(actions.presets) { preset in
                        Button {
                            actions.onPresetSelected(preset)
                        } label: {
                            if preset == actions.activePreset {
                                Label(preset.localizedDisplayName, systemImage: "checkmark")
                            } else {
                                Text(preset.localizedDisplayName)
                            }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Color.white.opacity(0.001), in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .focusEffectDisabled()
        .help("More actions")
    }

    private func compactIconButton(
        systemName: String,
        help: LocalizedStringKey,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Color.white.opacity(0.001), in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                .opacity(isEnabled ? 1 : 0.34)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(!isEnabled)
        .help(help)
    }

    // MARK: Anchored Caret Subbar

    private func subbarView(anchorXInMainBar: CGFloat) -> some View {
        let shape = CaretBubbleShape(
            cornerRadius: 11,
            mainBarWidth: session.measuredMainBarWidth,
            mainBarLeadInContent: session.mainBarLeadInContent,
            anchorXInMainBar: anchorXInMainBar,
            caretWidth: 12,
            caretHeight: 6,
            pointsUp: session.subbarPointsUp
        )

        return HStack(spacing: 6) {
            // Show sibling switcher when actively drawing with a grouped slot (not when restyling a selected object).
            if !session.isStylingSelectedObject,
               !session.isEditingText,
               let slot = session.activeSlot,
               slot.isGrouped {
                subtoolSwitcher(for: slot)
                subbarDivider
            }

            subbarSizeOrRedactionControls

            if showsColorControls {
                subbarDivider
                subbarColorControls
            }

            if hasContextualExtras {
                subbarDivider
                subbarContextualExtras
            }
        }
        .frame(height: 30)
        .padding(.horizontal, 8)
        .padding(.top, session.subbarPointsUp ? 12 : 6)
        .padding(.bottom, session.subbarPointsUp ? 6 : 12)
        .frame(height: CaptureAllInOneAnnotationOverlay.subbarHeight)
        .fixedSize(horizontal: true, vertical: false)
        .background(shape.fill(.thinMaterial))
        .overlay(shape.stroke(Color.white.opacity(0.16), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
    }

    private var subbarDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.15))
            .frame(width: 1, height: 18)
            .padding(.horizontal, 1)
    }

    private func subtoolSwitcher(for slot: AllInOneToolSlot) -> some View {
        HStack(spacing: 2) {
            ForEach(slot.members, id: \.self) { tool in
                let isSelected = session.activeTool == tool
                Button {
                    session.selectSubtool(tool)
                } label: {
                    HStack(spacing: 3) {
                        AnnotationToolGlyph(tool: tool)
                            .scaleEffect(0.84)
                        Text(tool.localizedToolName)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSelected ? .white : Color.white.opacity(0.72))
                    .padding(.horizontal, 5)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.48) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(isSelected ? Color.accentColor.opacity(0.72) : Color.clear, lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(tool.localizedShortcutHelpTitle)
            }
        }
        .padding(2)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private var subbarSizeOrRedactionControls: some View {
        let tool = session.subbarTool ?? session.currentTool
        if session.isFontSizeMode {
            HStack(spacing: 4) {
                stepChipButton("A-", help: "Decrease Font Size") {
                    session.stepSize(by: -4)
                }
                sizeValueChip(label: "\(Int(session.textFontSize))pt")
                stepChipButton("A+", help: "Increase Font Size") {
                    session.stepSize(by: 4)
                }
            }
        } else if tool == .pixelate {
            HStack(spacing: 6) {
                AnnotationToolbarRedactionModeControl(selection: Binding(
                    get: { session.redactionMode },
                    set: { session.setRedactionMode($0) }
                ))

                if session.redactionMode != .solid {
                    threeDotSizeControl(for: .pixelate)
                    sizeValueChip(label: "\(Int(session.lineWidth))px")
                }

                AnnotationToolbarAutoRedactButton(
                    isRunning: session.autoRedactor.isRunning,
                    action: { session.autoRedact() }
                )
            }
        } else {
            HStack(spacing: 5) {
                threeDotSizeControl(for: tool)
                sizeValueChip(label: "\(Int(session.lineWidth))pt")
            }
        }
    }

    private func threeDotSizeControl(for tool: AnnotationTool) -> some View {
        let presets = session.thicknessPresets(for: tool)
        let selectedIdx = session.closestPresetIndex(for: tool)
        let dotDiameters: [CGFloat] = [5, 8, 12]

        return HStack(spacing: 1) {
            ForEach(Array(presets.enumerated()), id: \.offset) { index, value in
                let isSelected = index == selectedIdx
                Button {
                    session.setSliderValue(value)
                } label: {
                    Circle()
                        .fill(.white)
                        .frame(width: dotDiameters[index], height: dotDiameters[index])
                        .frame(width: 22, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.45) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(isSelected ? Color.accentColor.opacity(0.75) : Color.clear, lineWidth: 0.8)
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(AnnotationToolbarChrome.sizeHelp(for: tool, isFontSizeMode: false, value: value))
            }
        }
    }

    private func stepChipButton(_ title: String, help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .frame(height: 24)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(help)
    }

    private func sizeValueChip(label: String) -> some View {
        let targetTool = session.subbarTool ?? session.currentTool
        return Button {
            showsSizePopover.toggle()
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 44, height: 24)
                .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering in
            sizeScrollMonitor.setHovering(hovering) { [weak session] deltaY in
                session?.handleSizeScroll(deltaY: deltaY)
            }
        }
        .help("Click or scroll to adjust size")
        .popover(isPresented: $showsSizePopover, arrowEdge: session.subbarPointsUp ? .bottom : .top) {
            HStack(spacing: 8) {
                Slider(
                    value: Binding(
                        get: { session.sliderValue },
                        set: { session.setSliderValue($0) }
                    ),
                    in: AnnotationToolbarChrome.sizeRange(for: targetTool, isFontSizeMode: session.isFontSizeMode),
                    step: AnnotationToolbarChrome.sizeStep(for: targetTool, isFontSizeMode: session.isFontSizeMode)
                )
                .frame(width: 120)

                Text(label)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .frame(minWidth: 36, alignment: .trailing)
            }
            .padding(10)
            .focusEffectDisabled()
            .environment(\.colorScheme, .dark)
        }
    }

    private var showsColorControls: Bool {
        if session.subbarTool == .pixelate && session.redactionMode != .solid {
            return false
        }
        return true
    }

    private var subbarColorControls: some View {
        HStack(spacing: 3) {
            ForEach(AnnotationColor.allCases, id: \.self) { color in
                let isSelected = session.currentColor == color
                Button {
                    applyColor(color)
                } label: {
                    Circle()
                        .fill(Color(cgColor: color.cgColor))
                        .frame(width: 14, height: 14)
                        .overlay(Circle().stroke(Color.black.opacity(0.24), lineWidth: 0.5))
                        .padding(1.5)
                        .overlay(
                            Circle()
                                .stroke(isSelected ? Color.white : Color.clear, lineWidth: 1.6)
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityLabel(color.localizedDisplayName)
                .help(color.localizedDisplayName)
            }

            Button {
                showsColorPopover.toggle()
            } label: {
                Circle()
                    .fill(
                        AngularGradient(
                            colors: [.red, .orange, .yellow, .green, .blue, .purple, .red],
                            center: .center
                        )
                    )
                    .frame(width: 16, height: 16)
                    .overlay(Circle().stroke(Color.white.opacity(0.65), lineWidth: 1.2))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Custom Color / Eyedropper / HEX")
            .popover(isPresented: $showsColorPopover, arrowEdge: session.subbarPointsUp ? .bottom : .top) {
                advancedColorPopover
            }
        }
    }

    private var advancedColorPopover: some View {
        HStack(spacing: 8) {
            Button {
                session.showElevatedColorPanel()
            } label: {
                Image(systemName: "paintpalette.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 26)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Custom Color")

            Button {
                let sampler = NSColorSampler()
                colorSampler = sampler
                sampler.show { nsColor in
                    if let nsColor {
                        applyColor(AnnotationColor(nsColor: nsColor))
                    }
                    colorSampler = nil
                }
            } label: {
                Image(systemName: "eyedropper")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 26)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Pick Color From Screen")

            TextField("#FF3B30", text: $hexDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .frame(width: 72, height: 26)
                .background(Color.black.opacity(0.30), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.5))
                .onSubmit {
                    if let parsed = AnnotationColor(rawValue: hexDraft) {
                        applyColor(parsed)
                        hexDraft = parsed.hexRGB
                    } else {
                        hexDraft = session.currentColor.hexRGB
                    }
                }

            Button {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(session.currentColor.hexRGB, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 24, height: 26)
                    .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Copy HEX Color")
        }
        .padding(10)
        .environment(\.colorScheme, .dark)
    }

    private func applyColor(_ color: AnnotationColor) {
        session.setColor(color)
        hexDraft = color.hexRGB
    }

    private var hasContextualExtras: Bool {
        if session.isFontSizeMode { return true }
        if AnnotationToolbarChrome.showsLoupeMagnification(
            for: session.subbarTool ?? session.currentTool,
            selectedObject: session.document.selectedObject
        ) {
            return true
        }
        switch session.subbarTool {
        case .rectangle, .ellipse, .arrow, .line:
            return true
        default:
            return false
        }
    }

    @ViewBuilder
    private var subbarContextualExtras: some View {
        let tool = session.subbarTool
        if session.isFontSizeMode {
            HStack(spacing: 2) {
                textEffectPill(
                    title: String(localized: "Fill"),
                    isOn: session.textFillEnabled,
                    help: "Text Fill",
                    action: { session.toggleTextFill() }
                )
                textEffectPill(
                    title: String(localized: "Box"),
                    isOn: session.textOutlineEnabled,
                    help: "Text Box Outline",
                    action: { session.toggleTextOutline() }
                )
                textEffectPill(
                    title: String(localized: "Trace"),
                    isOn: session.textStrokeEnabled,
                    help: "Text Trace",
                    action: { session.toggleTextStroke() }
                )
            }
            .padding(2)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else if tool == .rectangle || tool == .ellipse {
            let iconName: String = if tool == .ellipse {
                session.filled ? "circle.fill" : "circle"
            } else {
                session.filled ? "square.fill" : "square"
            }
            Button {
                session.toggleFilled()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: iconName)
                        .font(.system(size: 12, weight: .semibold))
                    Text(session.filled ? String(localized: "Filled") : String(localized: "Hollow"))
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .frame(width: 88, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .fill(session.filled ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.09))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .stroke(session.filled ? Color.accentColor.opacity(0.75) : Color.white.opacity(0.14), lineWidth: 0.7)
                )
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Fill Shape")
        } else if AnnotationToolbarChrome.showsLoupeMagnification(
            for: tool ?? session.currentTool,
            selectedObject: session.document.selectedObject
        ) {
            AnnotationToolbarLoupeMagnificationControl(selection: Binding(
                get: { session.loupeMagnification },
                set: { session.setLoupeMagnification($0) }
            ))
        } else if tool == .arrow || tool == .line {
            HStack(spacing: 4) {
                AnnotationToolbarSegmentedControl(
                    options: StrokePattern.allCases,
                    selection: Binding(
                        get: { session.strokePattern },
                        set: { session.setStrokePattern($0) }
                    ),
                    itemWidth: 26,
                    help: "Stroke Pattern",
                    itemHelp: { $0.rawValue.capitalized }
                ) { pattern in
                    StrokePatternGlyph(pattern: pattern)
                }

                if tool == .arrow {
                    Menu {
                        ForEach(ArrowHeadStyle.allCases, id: \.self) { style in
                            Button {
                                session.setArrowHead(style)
                            } label: {
                                HStack {
                                    Text(style.rawValue.capitalized)
                                    if session.arrowHead == style {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        ArrowHeadGlyph(style: session.arrowHead)
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 24)
                            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .focusEffectDisabled()
                    .help("Arrow Style")
                }
            }
        }
    }

    private func textEffectPill(
        title: String,
        isOn: Bool,
        help: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isOn ? .white : Color.white.opacity(0.72))
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(isOn ? Color.accentColor.opacity(0.48) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .stroke(isOn ? Color.accentColor.opacity(0.72) : Color.clear, lineWidth: 0.7)
                )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(help)
    }

    private var barDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.15))
            .frame(width: 1, height: 20)
            .padding(.horizontal, 3)
    }
}
