import AppKit
import AnnotationKit
import CaptureKit
import OCRKit
import SharedKit
import SwiftUI

/// Owns the annotation canvas over the frozen selection. Its panel is the only
/// All-in-One window that takes keyboard focus while a frozen capture is open.
@MainActor
final class CaptureAllInOneAnnotationOverlay {
    private let screen: NSScreen
    private(set) var canvasWindow: NSPanel?
    private(set) var session: AllInOneAnnotationSession?
    /// Top-left pixel of the current source image within the frozen screenshot.
    private var currentCropOrigin: CGPoint?

    init(screen: NSScreen) {
        self.screen = screen
    }

    func show(sourceImage: CGImage, cropOrigin: CGPoint, selectionRect: CGRect) {
        let session = AllInOneAnnotationSession(
            sourceImage: sourceImage,
            displayScale: displayScale(for: sourceImage, selectionRect: selectionRect),
            screen: screen
        )
        session.onRequestCanvasFocus = { [weak self] in
            self?.focusCanvas()
        }
        self.session = session
        currentCropOrigin = cropOrigin

        showCanvas(session: session, selectionRect: selectionRect)
    }

    func update(sourceImage: CGImage, cropOrigin: CGPoint, selectionRect: CGRect) {
        guard let session else { return }
        // Objects are in image pixels, so shift them by the whole pixels the crop
        // moved. Converting from points would drift, and uncover redacted content.
        let previousOrigin = currentCropOrigin ?? cropOrigin
        let objectOffset = CGSize(
            width: previousOrigin.x - cropOrigin.x,
            height: previousOrigin.y - cropOrigin.y
        )
        session.replaceSourceImage(
            sourceImage,
            displayScale: displayScale(for: sourceImage, selectionRect: selectionRect),
            objectOffset: objectOffset
        )
        canvasWindow?.setFrame(canvasFrame(for: selectionRect), display: true)
        currentCropOrigin = cropOrigin
    }

    func close() {
        canvasWindow?.close()
        canvasWindow = nil
        session?.autoRedactor.cancel()
        session = nil
        currentCropOrigin = nil
    }

    func renderImage(
        for purpose: AllInOneAnnotationSession.RenderPurpose,
        includeAnnotations: Bool, afterCommit completion: @escaping (AnnotationExport?) -> Void
    ) {
        guard let session else {
            completion(nil)
            return
        }
        session.renderImage(for: purpose, includeAnnotations: includeAnnotations, afterCommit: completion)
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
        let panel = AllInOneAnnotationPanel(
            contentRect: canvasFrame(for: selectionRect),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.animationBehavior = .none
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

    /// Gives the keyboard back to the canvas, or to the text being edited on it.
    func focusCanvas() {
        guard let canvasWindow else { return }
        canvasWindow.makeKey()
        guard let canvas = canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self) else { return }
        let target = canvas.firstSubview(of: NSTextView.self) ?? canvas
        if canvasWindow.firstResponder !== target {
            canvasWindow.makeFirstResponder(target)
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

    private func displayScale(for image: CGImage, selectionRect: CGRect) -> CGFloat {
        CaptureDisplayGeometry.displayScale(
            imageSize: CGSize(width: image.width, height: image.height),
            screenRect: selectionRect
        ) ?? 1
    }
}

private final class AllInOneAnnotationPanel: NSPanel {
    override var canBecomeKey: Bool { true }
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

@MainActor
final class AllInOneAnnotationSession: ObservableObject {
    /// What a rendered image is for. Only images that leave Capso are beautified.
    enum RenderPurpose: CaseIterable {
        case copy, save, upload, pin, ocr

        var allowsBeautify: Bool { self == .copy || self == .save || self == .upload }
    }

    let numberHints = AnnotationToolNumberHints()
    @Published var sourceImage: CGImage
    @Published var displayScale: CGFloat
    @Published var currentTool: AnnotationTool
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
    let uploadHandle = UploadRegistry.Handle()
    @Published var isUploading = false
    @Published var refreshTrigger = 0
    @Published var commitEditingTrigger = 0
    @Published var textRegions: [CGRect] = []
    /// Starts from the global setting; changing it affects this capture only.
    @Published var beautifyEnabled: Bool

    let document: AnnotationDocument
    let autoRedactor: AutoRedactor
    var onRequestCanvasFocus: (() -> Void)?
    private let settings: AppSettings

    private var savedLineWidth: Double {
        get { UserDefaults.standard.object(forKey: "annotationShapeWidth") as? Double ?? 3 }
        set { UserDefaults.standard.set(newValue, forKey: "annotationShapeWidth") }
    }

    init(
        sourceImage: CGImage,
        displayScale: CGFloat,
        settings: AppSettings = AppSettings(),
        screen: NSScreen? = nil
    ) {
        self.settings = settings
        self.autoRedactor = AutoRedactor(toastLevel: CaptureAllInOneToolbarWindow.colorPanelLevel, screen: { screen })
        self.beautifyEnabled = settings.autoBeautifyScreenshots
        self.sourceImage = sourceImage
        self.displayScale = displayScale
        self.document = AnnotationDocument(imageSize: CGSize(width: sourceImage.width, height: sourceImage.height))
        let initialTool = AnnotationTool.lastUsed
        self.currentTool = initialTool
        self.currentColor = Self.storedColor()
        self.filled = UserDefaults.standard.bool(forKey: "annotationFilled")
        self.textFillEnabled = UserDefaults.standard.bool(forKey: "annotationTextFillEnabled")
        self.textOutlineEnabled = UserDefaults.standard.bool(forKey: "annotationTextOutlineEnabled")
        self.textStrokeEnabled = Self.storedTextStrokeEnabled()
        self.lineWidth = Self.storedWidth(for: initialTool)
        self.textFontSize = Self.storedTextFontSize()
        self.strokePattern = Self.storedStrokePattern()
        self.arrowHead = Self.storedArrowHead()
        self.redactionMode = Self.storedRedactionMode()
        self.savedLoupeMagnification = Self.storedLoupeMagnification()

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
        AnnotationKit.StrokeStyle(
            color: currentColor,
            lineWidth: lineWidth,
            opacity: currentTool == .highlighter ? 0.35 : 1.0,
            filled: filled,
            pattern: strokePattern,
            arrowHead: arrowHead
        )
    }

    var isFontSizeMode: Bool {
        currentTool == .text || isEditingText
    }

    /// Solid redaction has no size to adjust.
    var isSizeSliderEnabled: Bool {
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

    func setSliderValue(_ value: CGFloat) {
        if isFontSizeMode {
            textFontSize = value
            persistWidth(value, for: .text)
            if !isEditingText, let text = document.selectedObject as? TextObject {
                resize(text, toFontSize: value)
            }
        } else {
            lineWidth = value
            persistWidth(value, for: currentTool)
            updateSelectedStyle()
        }
    }

    func setArrowHead(_ style: ArrowHeadStyle) {
        arrowHead = style
        UserDefaults.standard.set(style.rawValue, forKey: "annotationArrowHead")
        updateSelectedStyle()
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

    var textFillColor: AnnotationColor? {
        textFillEnabled ? .black : nil
    }

    var textOutlineColor: AnnotationColor? {
        textOutlineEnabled ? .white : nil
    }

    var textGlyphStrokeColor: AnnotationColor? {
        textStrokeEnabled ? .white : nil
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

    func switchTool(_ newTool: AnnotationTool) {
        document.clearSelection()
        if currentTool != .text {
            persistWidth(lineWidth, for: currentTool)
        }
        currentTool = newTool
        lineWidth = Self.storedWidth(for: newTool)
        AnnotationTool.lastUsed = newTool
        onRequestCanvasFocus?()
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

    func renderedOutputImage(for purpose: RenderPurpose) -> CGImage? {
        export(for: purpose, includeAnnotations: false)?.renderedImage
    }

    private func export(for purpose: RenderPurpose, includeAnnotations: Bool) -> AnnotationExport? {
        AnnotationRenderer.export(sourceImage: sourceImage, objects: document.objects,
                                  includeAnnotations: includeAnnotations) { annotated in
            guard purpose.allowsBeautify, beautifyEnabled else { return annotated }
            var style = BeautifySettings.saved(settings: settings)
            style.isEnabled = true
            return BeautifyRenderer.render(image: annotated, settings: style) ?? annotated
        }
    }

    func renderImage(for purpose: RenderPurpose, includeAnnotations: Bool, afterCommit completion: @escaping (AnnotationExport?) -> Void) {
        commitEditingTrigger += 1
        DispatchQueue.main.async { [weak self] in
            completion(self?.export(for: purpose, includeAnnotations: includeAnnotations))
        }
    }

    func markChanged() {
        refreshTrigger += 1
    }

    func persistWidth(_ width: CGFloat, for tool: AnnotationTool) {
        switch tool {
        case .pixelate:
            UserDefaults.standard.set(Double(width), forKey: "annotationBlockSize")
        case .counter:
            UserDefaults.standard.set(Double(width), forKey: "annotationCounterSize")
        case .highlighter:
            UserDefaults.standard.set(Double(width), forKey: "annotationHighlighterWidth")
        case .text:
            UserDefaults.standard.set(Double(width), forKey: "annotationTextFontSize")
        default:
            savedLineWidth = Double(width)
        }
    }

    private static func storedColor() -> AnnotationColor {
        if let raw = UserDefaults.standard.string(forKey: "annotationLastColor"),
           let color = AnnotationColor(rawValue: raw) {
            return color
        }
        return .red
    }

    private static func storedStrokePattern() -> StrokePattern {
        if let raw = UserDefaults.standard.string(forKey: "annotationStrokePattern"),
           let pattern = StrokePattern(rawValue: raw) {
            return pattern
        }
        return .solid
    }

    private static func storedArrowHead() -> ArrowHeadStyle {
        UserDefaults.standard.string(forKey: "annotationArrowHead").flatMap(ArrowHeadStyle.init) ?? .standard
    }

    private static func storedRedactionMode() -> RedactionMode {
        let value = UserDefaults.standard.integer(forKey: "annotationRedactionMode")
        return RedactionMode(rawValue: value) ?? .pixelate
    }

    private static func storedLoupeMagnification() -> CGFloat {
        (UserDefaults.standard.object(forKey: AnnotationToolbarLoupeMagnificationControl.storageKey) as? Double)
            .map { CGFloat($0) } ?? LoupeObject.defaultMagnification
    }

    private static func storedTextStrokeEnabled() -> Bool {
        UserDefaults.standard.object(forKey: "annotationTextStrokeEnabled") as? Bool ?? true
    }

    private static func storedTextFontSize() -> CGFloat {
        CGFloat(UserDefaults.standard.object(forKey: "annotationTextFontSize") as? Double ?? 48)
    }

    private static func storedWidth(for tool: AnnotationTool) -> CGFloat {
        switch tool {
        case .pixelate:
            return CGFloat(UserDefaults.standard.object(forKey: "annotationBlockSize") as? Double ?? 12)
        case .counter:
            return CGFloat(UserDefaults.standard.object(forKey: "annotationCounterSize") as? Double ?? 20)
        case .highlighter:
            return CGFloat(UserDefaults.standard.object(forKey: "annotationHighlighterWidth") as? Double ?? 20)
        case .text:
            return storedTextFontSize()
        default:
            return CGFloat(UserDefaults.standard.object(forKey: "annotationShapeWidth") as? Double ?? 3)
        }
    }
}

private struct AllInOneAnnotationCanvasView: View {
    fileprivate var toolOrder = AllInOneToolOrder()
    @ObservedObject var session: AllInOneAnnotationSession

    var body: some View {
        AnnotationCanvasView(
            document: session.document,
            sourceImage: session.sourceImage,
            currentTool: session.currentTool,
            currentStyle: session.currentStyle,
            redactionMode: session.redactionMode,
            loupeMagnification: session.savedLoupeMagnification,
            textFontSize: session.textFontSize,
            textFillColor: session.textFillColor,
            textOutlineColor: session.textOutlineColor,
            textGlyphStrokeColor: session.textGlyphStrokeColor,
            zoomScale: session.displayScale,
            refreshTrigger: session.refreshTrigger,
            textRegions: session.textRegions,
            commitEditingTrigger: session.commitEditingTrigger,
            onDocumentChanged: { session.markChanged() },
            onSwitchToSelect: {
                session.document.clearSelection()
                session.switchTool(.select)
            },
            onTextEditingStarted: { fontSize, hasFill, hasOutline, hasStroke in
                session.isEditingText = true
                session.textFillEnabled = hasFill
                session.textOutlineEnabled = hasOutline
                session.textStrokeEnabled = hasStroke
                if session.textFontSize != fontSize {
                    session.textFontSize = fontSize
                }
            },
            onTextEditingEnded: {
                session.isEditingText = false
                session.persistWidth(session.textFontSize, for: .text)
            }
        )
        .background(Color.clear)
        .annotationToolShortcuts(
            currentTool: Binding(
                get: { session.currentTool },
                set: { session.switchTool($0) }
            ),
            tools: toolOrder.tools,
            numberHints: session.numberHints,
            isEnabled: !session.isEditingText
        )
    }
}
