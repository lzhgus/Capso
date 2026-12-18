import AppKit
import AnnotationKit
import CaptureKit
import OCRKit
import SharedKit
import SwiftUI

// MARK: - Unified Toolbar Actions Bridge

struct CaptureAllInOneToolbarActions {
    let presets: [CapturePreset]
    let activePreset: CapturePreset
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
    let onPresetSelected: (CapturePreset) -> Void
    let onPin: () -> Void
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

    var showsSubbarWhenActive: Bool {
        self != .select
    }

    static func slot(containing tool: AnnotationTool) -> AllInOneToolSlot {
        switch tool {
        case .select: .select
        case .rectangle, .ellipse: .shape
        case .arrow, .line: .vector
        case .freehand, .highlighter: .brush
        case .pixelate, .spotlight: .redact
        case .counter: .counter
        case .text: .text
        }
    }

    var defaultsKey: String {
        "annotationSlotLastTool.\(rawValue)"
    }
}

// MARK: - Overlay Controller

@MainActor
final class CaptureAllInOneAnnotationOverlay {
    private static let shadowPadding = CGSize(width: 16, height: 14)

    private let screen: NSScreen
    private(set) var canvasWindow: NSPanel?
    private(set) var toolbarWindow: NSPanel?
    private(set) var session: AllInOneAnnotationSession?
    /// Last selection rect applied to the annotation canvas (used to compute `objectOffset`).
    private var canvasSelectionRect: CGRect?
    /// Latest selection rect used to anchor the floating toolbar.
    private var toolbarSelectionRect: CGRect?
    private var currentActions: CaptureAllInOneToolbarActions?
    private var layoutScheduled = false
    var additionalShortcutWindowCheck: ((NSWindow) -> Bool)?
    var onActiveToolChanged: ((AnnotationTool?) -> Void)?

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
            actions: actions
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
            self?.scheduleToolbarLayout()
        }
        session.onActiveToolChanged = { [weak self] tool in
            self?.onActiveToolChanged?(tool)
        }
        return session
    }

    func show(
        sourceImage: CGImage,
        selectionRect: CGRect,
        actions: CaptureAllInOneToolbarActions? = nil
    ) {
        currentActions = actions
        let session = makeSession(
            sourceImage: sourceImage,
            selectionRect: selectionRect,
            actions: actions
        )
        self.session = session
        canvasSelectionRect = selectionRect
        toolbarSelectionRect = selectionRect

        showCanvas(session: session, selectionRect: selectionRect)
        showToolbar(session: session, selectionRect: selectionRect)
    }

    func update(
        sourceImage: CGImage,
        selectionRect: CGRect,
        actions: CaptureAllInOneToolbarActions? = nil
    ) {
        if let actions {
            currentActions = actions
        }
        let previousSelectionRect = canvasSelectionRect
        if session == nil {
            session = makeSession(
                sourceImage: sourceImage,
                selectionRect: selectionRect,
                actions: currentActions
            )
        }

        guard let session else { return }
        if let currentActions {
            session.actions = currentActions
        }
        let objectOffset = objectOffset(
            from: previousSelectionRect,
            to: selectionRect,
            sourceImage: session.sourceImage
        )
        session.replaceSourceImage(
            sourceImage,
            displayScale: displayScale(for: sourceImage, selectionRect: selectionRect),
            objectOffset: objectOffset
        )
        canvasSelectionRect = selectionRect
        toolbarSelectionRect = selectionRect
        canvasWindow?.setFrame(canvasFrame(for: selectionRect), display: true)
        repositionToolbar(selectionRect: selectionRect, animated: false)
    }

    func updateActions(_ actions: CaptureAllInOneToolbarActions) {
        currentActions = actions
        session?.actions = actions
    }

    func close() {
        layoutScheduled = false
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
        session = nil
        canvasSelectionRect = nil
        toolbarSelectionRect = nil
    }

    func renderImage(afterCommit completion: @escaping (CGImage?) -> Void) {
        guard let session else {
            completion(nil)
            return
        }
        session.renderImage(afterCommit: completion)
    }

    var isEditingText: Bool {
        session?.isEditingText ?? false
    }

    func commitTextEditing() {
        session?.commitEditingTrigger += 1
    }

    var annotationDocument: AnnotationDocument? {
        session?.document
    }

    func performAnnotationClipboardShortcut(with event: NSEvent) -> Bool {
        canvasWindow?.contentView?.layoutSubtreeIfNeeded()
        return canvasWindow?.routeAnnotationClipboardShortcutToCanvas(event) ?? false
    }

    private func showCanvas(session: AllInOneAnnotationSession, selectionRect: CGRect) {
        let panel = AllInOneAnnotationPanel(
            contentRect: canvasFrame(for: selectionRect),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            allowsKeyWindow: true
        )
        panel.level = .screenSaver + 1
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        panel.contentView = AllInOneCanvasHostingView(rootView: AllInOneAnnotationCanvasView(
            session: session
        ))
        canvasWindow = panel
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func showToolbar(session: AllInOneAnnotationSession, selectionRect: CGRect) {
        let hostingView = AllInOneAnnotationToolbarHostingView(
            rootView: AllInOneUnifiedToolbarView(session: session)
        )
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor

        let initialPlacement = toolbarPlacement(for: selectionRect, hostingView: hostingView)
        session.subbarPointsUp = initialPlacement.subbarPointsUp

        let panel = AllInOneAnnotationPanel(
            contentRect: initialPlacement.panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            allowsKeyWindow: false
        )
        panel.level = .screenSaver + 3
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = hostingView

        toolbarWindow = panel
        panel.orderFrontRegardless()
        scheduleToolbarLayout()
    }

    private func scheduleToolbarLayout() {
        guard !layoutScheduled else { return }
        layoutScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutScheduled = false
            guard let rect = self.toolbarSelectionRect else { return }
            self.repositionToolbar(selectionRect: rect, animated: false)
        }
    }

    func repositionToolbar(selectionRect: CGRect, animated: Bool) {
        toolbarSelectionRect = selectionRect
        let placement = toolbarPlacement(for: selectionRect, hostingView: toolbarWindow?.contentView)
        if session?.subbarPointsUp != placement.subbarPointsUp {
            session?.subbarPointsUp = placement.subbarPointsUp
        }
        guard let toolbarWindow else { return }
        if toolbarWindow.frame != placement.panelFrame {
            if animated {
                toolbarWindow.setFrame(placement.panelFrame, display: true, animate: true)
            } else {
                toolbarWindow.setFrame(placement.panelFrame, display: true)
            }
        }
    }

    func focusCanvas() {
        guard let canvasWindow else { return }
        canvasWindow.makeKey()
        if let textEditor = canvasWindow.contentView?.firstSubview(of: AnnotationTextEditor.self) {
            textEditor.focusTextView()
            return
        }
        if let canvas = canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self) {
            canvasWindow.makeFirstResponder(canvas)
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

    private func canvasFrame(for selectionRect: CGRect) -> CGRect {
        let inset: CGFloat = 2
        let rect = selectionRect.insetBy(dx: inset, dy: inset)
        return CGRect(
            x: screen.frame.minX + rect.minX,
            y: screen.frame.minY + rect.minY,
            width: max(1, rect.width),
            height: max(1, rect.height)
        )
    }

    private func toolbarPlacement(
        for selectionRect: CGRect,
        hostingView: NSView?
    ) -> CaptureUnifiedToolbarPlacement {
        let globalRect = CGRect(
            x: screen.frame.minX + selectionRect.minX,
            y: screen.frame.minY + selectionRect.minY,
            width: selectionRect.width,
            height: selectionRect.height
        )
        let showsSubbar = session?.showsSubbar ?? false
        let contentSize = intrinsicContentSize(hostingView: hostingView, showsSubbar: showsSubbar)

        return CaptureChromeLayout.unifiedToolbarPlacement(
            selectionRect: globalRect,
            visibleFrame: screen.visibleFrame,
            contentSize: contentSize,
            shadowPadding: Self.shadowPadding,
            selectionGap: 10,
            margin: 12
        )
    }

    private func intrinsicContentSize(hostingView: NSView?, showsSubbar: Bool) -> CGSize {
        if let hostingView {
            let fitting = hostingView.fittingSize
            let innerWidth = fitting.width - Self.shadowPadding.width * 2
            let innerHeight = fitting.height - Self.shadowPadding.height * 2
            if innerWidth > 40, innerHeight > 20 {
                return CGSize(width: ceil(innerWidth), height: ceil(innerHeight))
            }
        }
        let fallbackWidth: CGFloat = currentActions != nil ? 620 : 340
        let fallbackHeight: CGFloat = showsSubbar ? 94 : 44
        return CGSize(width: fallbackWidth, height: fallbackHeight)
    }

    private func displayScale(for image: CGImage, selectionRect: CGRect) -> CGFloat {
        CaptureDisplayGeometry.displayScale(
            imageSize: CGSize(width: image.width, height: image.height),
            screenRect: selectionRect
        ) ?? 1
    }

    private func objectOffset(from oldRect: CGRect?, to newRect: CGRect, sourceImage: CGImage) -> CGSize {
        guard let oldRect else { return .zero }
        let scale = displayScale(for: sourceImage, selectionRect: oldRect)
        return CGSize(
            width: (oldRect.minX - newRect.minX) * scale,
            height: (newRect.maxY - oldRect.maxY) * scale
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

// MARK: - Session State

@MainActor
final class AllInOneAnnotationSession: ObservableObject {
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

    @Published var sourceImage: CGImage
    @Published var displayScale: CGFloat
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
    @Published var isEditingText = false
    @Published var refreshTrigger = 0
    @Published var commitEditingTrigger = 0
    @Published var textRegions: [CGRect] = []
    @Published var subbarPointsUp = true
    @Published var showsColorPopover = false
    @Published var showsSizePopover = false
    @Published var actions: CaptureAllInOneToolbarActions?
    @Published private(set) var selectedObjectID: ObjectID?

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
    var onRequestCanvasFocus: (() -> Void)?
    var onRequestFocusRestore: (() -> Void)?
    var shouldHandleShortcutWindow: ((NSWindow) -> Bool)?
    var onRequestToolbarLayout: (() -> Void)?
    var onActiveToolChanged: ((AnnotationTool?) -> Void)?

    private var savedLineWidth: Double {
        get { UserDefaults.standard.object(forKey: DefaultsKey.shapeWidth) as? Double ?? 4 }
        set { UserDefaults.standard.set(newValue, forKey: DefaultsKey.shapeWidth) }
    }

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

    var sliderValue: CGFloat {
        isFontSizeMode ? textFontSize : lineWidth
    }

    init(
        sourceImage: CGImage,
        displayScale: CGFloat,
        actions: CaptureAllInOneToolbarActions? = nil
    ) {
        self.sourceImage = sourceImage
        self.displayScale = displayScale
        self.actions = actions
        self.document = AnnotationDocument(imageSize: CGSize(width: sourceImage.width, height: sourceImage.height))
        self.activeTool = nil
        self.slotSelections = Self.storedSlotSelections()
        self.currentColor = Self.storedColor()
        self.filled = UserDefaults.standard.bool(forKey: DefaultsKey.filled)
        self.textFillEnabled = UserDefaults.standard.bool(forKey: DefaultsKey.textFill)
        self.textOutlineEnabled = UserDefaults.standard.bool(forKey: DefaultsKey.textOutline)
        self.textStrokeEnabled = Self.storedTextStrokeEnabled()
        self.lineWidth = Self.storedWidth(for: .rectangle)
        self.textFontSize = Self.storedTextFontSize()
        self.strokePattern = Self.storedStrokePattern()
        self.arrowHead = Self.storedArrowHead()
        self.redactionMode = Self.storedRedactionMode()

        Task { [weak self] in
            guard let self else { return }
            if let regions = try? await OCRProcessFallback.recognize(
                image: sourceImage,
                level: .fast,
                detectURLs: false
            ) {
                self.textRegions = regions.map(\.boundingBox)
            }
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
            windowLevel: .screenSaver + 4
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

    func deactivateTool() {
        if let activeTool, activeTool != .text, activeTool != .select {
            persistWidth(lineWidth, for: activeTool)
        }
        if isEditingText {
            commitEditingTrigger += 1
        }
        document.clearSelection()
        selectedObjectID = nil
        showsColorPopover = false
        showsSizePopover = false
        detachColorPanel(orderOutIfElevated: true)
        activeTool = nil
        onActiveToolChanged?(nil)
        onRequestToolbarLayout?()
    }

    func switchTool(_ newTool: AnnotationTool) {
        document.clearSelection()
        selectedObjectID = nil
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

    func replaceSourceImage(_ image: CGImage, displayScale: CGFloat, objectOffset: CGSize = .zero) {
        sourceImage = image
        self.displayScale = displayScale
        document.updateImageSizePreservingObjects(
            size: CGSize(width: image.width, height: image.height),
            objectOffset: objectOffset
        )
        refreshTrigger += 1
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
        case let freehand as FreehandObject:
            freehand.style.opacity < 0.9 ? .highlighter : .freehand
        default:
            .rectangle
        }
    }

    func invalidate() {
        exportController.invalidate()
    }

    private struct AllInOneExportEditRevision: Equatable {
        let sourceImageID: ObjectIdentifier
        let objectIDs: [ObjectID]
        let canUndo: Bool
        let canRedo: Bool
        let refreshTrigger: Int
    }

    private func currentExportEditRevision() -> AllInOneExportEditRevision {
        AllInOneExportEditRevision(
            sourceImageID: ObjectIdentifier(sourceImage),
            objectIDs: document.objects.map(\.id),
            canUndo: document.canUndo,
            canRedo: document.canRedo,
            refreshTrigger: refreshTrigger
        )
    }

    func renderImage(afterCommit completion: @escaping (CGImage?) -> Void) {
        exportController.export(
            beforeCommit: { self.commitEditingTrigger += 1 },
            makeSnapshot: {
                AnnotationRenderSnapshot(
                    sourceImage: self.sourceImage,
                    objects: self.document.objects.map { $0.copy() }
                )
            },
            captureEditGuard: { [weak self] in
                let snapshotRevision = self?.currentExportEditRevision()
                return { self?.currentExportEditRevision() == snapshotRevision }
            },
            render: { snapshot in
                AnnotationRenderer.render(sourceImage: snapshot.sourceImage, objects: snapshot.objects)
            },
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
            savedLineWidth = Double(width)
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

    var body: some View {
        AnnotationCanvasView(
            document: session.document,
            sourceImage: session.sourceImage,
            currentTool: session.currentTool,
            currentStyle: session.currentStyle,
            redactionMode: session.redactionMode,
            textFontSize: session.textFontSize,
            textFillColor: session.textFillColor,
            textOutlineColor: session.textOutlineColor,
            textGlyphStrokeColor: session.textGlyphStrokeColor,
            zoomScale: session.displayScale,
            refreshTrigger: session.refreshTrigger,
            textRegions: session.textRegions,
            commitEditingTrigger: session.commitEditingTrigger,
            isInteractionDisabled: session.isExporting,
            onDocumentChanged: { session.markChanged() },
            onSwitchToSelect: {
                session.document.clearSelection()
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
private struct CaretBubbleShape: Shape {
    var cornerRadius: CGFloat = 11
    var caretX: CGFloat
    var caretWidth: CGFloat = 12
    var caretHeight: CGFloat = 6
    var pointsUp: Bool

    var animatableData: CGFloat {
        get { caretX }
        set { caretX = newValue }
    }

    func path(in rect: CGRect) -> Path {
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

// MARK: - Unified Main Bar + Anchored Caret Subbar View

private struct AllInOneUnifiedToolbarView: View {
    private enum UtilityButtonID: Hashable {
        case pin, save, close, copy
    }

    @ObservedObject var session: AllInOneAnnotationSession

    @State private var slotCenters: [AllInOneToolSlot: CGFloat] = [:]
    @State private var mainBarWidth: CGFloat = 600
    @State private var subbarWidth: CGFloat = 460
    @State private var hoveredUtility: UtilityButtonID?
    @State private var showsColorPopover = false
    @State private var showsSizePopover = false
    @State private var hexDraft = ""
    @State private var colorSampler: NSColorSampler?
    @StateObject private var sizeScrollMonitor = SizeChipScrollMonitor()

    private let mainBarSpaceName = "allInOneMainBar"

    var body: some View {
        let subbarLayout = resolvedSubbarLayout()

        VStack(spacing: 4) {
            if session.showsSubbar && !session.subbarPointsUp {
                subbarView(layout: subbarLayout)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
            }

            mainBarView

            if session.showsSubbar && session.subbarPointsUp {
                subbarView(layout: subbarLayout)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .environment(\.colorScheme, .dark)
        .focusEffectDisabled()
        .disabled(session.isExporting)
        .animation(.spring(response: 0.18, dampingFraction: 0.88), value: session.subbarTool)
        .animation(.spring(response: 0.18, dampingFraction: 0.88), value: session.subbarPointsUp)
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

                moreActionsMenu(actions)

                barDivider

                utilityIconButton(
                    id: .pin,
                    systemName: "pin",
                    shortcut: "⌘P",
                    help: String(localized: "Pin selected area (\("⌘P"))"),
                    action: actions.onPin
                )
                utilityIconButton(
                    id: .save,
                    systemName: "square.and.arrow.down",
                    shortcut: "⌘S",
                    help: String(localized: "Save selected area (\("⌘S"))"),
                    action: actions.onSave
                )
                utilityIconButton(
                    id: .close,
                    systemName: "xmark",
                    shortcut: "Esc",
                    help: String(localized: "Cancel (\("Esc"))"),
                    action: actions.onCancel
                )

                primaryCopyButton(action: actions.onCopy)
                    .padding(.leading, 3)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(height: 44)
        .fixedSize(horizontal: true, vertical: false)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(.thinMaterial)
                .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 0.5)
        )
        .coordinateSpace(name: mainBarSpaceName)
        .onPreferenceChange(ToolSlotCenterPreferenceKey.self) { centers in
            slotCenters = centers
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(newWidth - mainBarWidth) > 0.5 {
                mainBarWidth = newWidth
                session.onRequestToolbarLayout?()
            }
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

    private func utilityIconButton(
        id: UtilityButtonID,
        systemName: String,
        shortcut: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredUtility == id
        return Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(isHovered ? Color.white.opacity(0.16) : Color.white.opacity(0.001))
                )
                .overlay(alignment: .topTrailing) {
                    if isHovered {
                        shortcutPill(shortcut)
                            .offset(x: 4, y: -6)
                            .transition(.opacity)
                    }
                }
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { entering in
            if entering {
                hoveredUtility = id
            } else if hoveredUtility == id {
                hoveredUtility = nil
            }
        }
        .help(help)
    }

    private func primaryCopyButton(action: @escaping () -> Void) -> some View {
        let isHovered = hoveredUtility == .copy
        return Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .bold))
                Text(String(localized: "Copy"))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentColor.opacity(isHovered ? 0.92 : 1.0))
            )
            .overlay(alignment: .topTrailing) {
                if isHovered {
                    shortcutPill("⌘C")
                        .offset(x: 4, y: -6)
                        .transition(.opacity)
                }
            }
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { entering in
            if entering {
                hoveredUtility = .copy
            } else if hoveredUtility == .copy {
                hoveredUtility = nil
            }
        }
        .help(String(localized: "Copy selected area (\("⌘C · ⏎ · ⌘⇧C"))"))
    }

    private func shortcutPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .frame(height: 14)
            .background(Color.black.opacity(0.72), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.5))
            .allowsHitTesting(false)
    }

    // MARK: Anchored Caret Subbar

    private func resolvedSubbarLayout() -> CaptureSubbarHorizontalLayout {
        let anchorSlot = session.subbarAnchorSlot
        let fallbackAnchor = CGFloat(AllInOneToolSlot.allCases.firstIndex(of: anchorSlot) ?? 1) * 32 + 23
        let anchorX = slotCenters[anchorSlot] ?? fallbackAnchor
        let containerWidth = max(mainBarWidth, subbarWidth)
        return CaptureChromeLayout.subbarHorizontalLayout(
            containerWidth: containerWidth,
            mainBarWidth: mainBarWidth,
            subbarWidth: subbarWidth,
            anchorXInMainBar: anchorX,
            caretInset: 18
        )
    }

    private func subbarView(layout: CaptureSubbarHorizontalLayout) -> some View {
        let shape = CaretBubbleShape(
            cornerRadius: 11,
            caretX: layout.caretXInSubbar,
            caretWidth: 12,
            caretHeight: 6,
            pointsUp: session.subbarPointsUp
        )

        return HStack(spacing: 8) {
            // Show sibling switcher when actively drawing with a grouped slot (not when restyling a selected object).
            if !session.isStylingSelectedObject,
               !session.isEditingText,
               let slot = session.activeSlot,
               slot.isGrouped {
                subtoolSwitcher(for: slot)
                barDivider
            }

            subbarSizeOrRedactionControls

            if showsColorControls {
                barDivider
                subbarColorControls
            }

            if hasContextualExtras {
                barDivider
                subbarContextualExtras
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, session.subbarPointsUp ? 12 : 6)
        .padding(.bottom, session.subbarPointsUp ? 6 : 12)
        .fixedSize(horizontal: true, vertical: false)
        .background(shape.fill(.thinMaterial))
        .overlay(shape.stroke(Color.white.opacity(0.16), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
        .offset(x: layout.subbarOffsetX)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(newWidth - subbarWidth) > 0.5 {
                subbarWidth = newWidth
                session.onRequestToolbarLayout?()
            }
        }
    }

    private func subtoolSwitcher(for slot: AllInOneToolSlot) -> some View {
        HStack(spacing: 2) {
            ForEach(slot.members, id: \.self) { tool in
                let isSelected = session.activeTool == tool
                Button {
                    session.selectSubtool(tool)
                } label: {
                    HStack(spacing: 4) {
                        AnnotationToolGlyph(tool: tool)
                            .scaleEffect(0.86)
                        Text(tool.toolbarHoverLabel)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSelected ? .white : Color.white.opacity(0.72))
                    .padding(.horizontal, 7)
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

        return HStack(spacing: 2) {
            ForEach(Array(presets.enumerated()), id: \.offset) { index, value in
                let isSelected = index == selectedIdx
                Button {
                    session.setSliderValue(value)
                } label: {
                    Circle()
                        .fill(.white)
                        .frame(width: dotDiameters[index], height: dotDiameters[index])
                        .frame(width: 24, height: 24)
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
                .padding(.horizontal, 6)
                .frame(minWidth: 36)
                .frame(height: 24)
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
        HStack(spacing: 5) {
            ForEach(AnnotationColor.allCases, id: \.self) { color in
                let isSelected = session.currentColor == color
                Button {
                    applyColor(color)
                } label: {
                    Circle()
                        .fill(Color(cgColor: color.cgColor))
                        .frame(width: 15, height: 15)
                        .overlay(Circle().stroke(Color.black.opacity(0.24), lineWidth: 0.5))
                        .padding(2)
                        .overlay(
                            Circle()
                                .stroke(isSelected ? Color.white : Color.clear, lineWidth: 1.8)
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(Text(color.displayName))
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
                    .frame(width: 17, height: 17)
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
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .frame(height: 24)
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
        } else if tool == .arrow || tool == .line {
            HStack(spacing: 6) {
                AnnotationToolbarStrokePatternControl(selection: Binding(
                    get: { session.strokePattern },
                    set: { session.setStrokePattern($0) }
                ))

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
                            .frame(width: 34, height: 24)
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
