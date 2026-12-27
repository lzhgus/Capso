// App/Sources/AnnotationEditor/AnnotationEditorView.swift
import AppKit
import SwiftUI
import AnnotationKit
import CaptureKit
import OCRKit
import SharedKit

struct AnnotationEditorView: View {
    let transfers: EditorUploads
    let initialSourceImage: CGImage
    let document: AnnotationDocument
    let autoRedactor: AutoRedactor
    let sourceAppName: String?
    let sourceWindowTitle: String?
    let captureDate: Date
    let pixelScale: CGFloat
    let screenshotOutput: ScreenshotOutputOptions
    let screenshotFilenameTemplate: String
    let onSave: (AnnotationExport) -> Void
    let onSaveAs: (AnnotationExport) -> Void
    let onCopy: (AnnotationExport) -> Void
    let onPin: (AnnotationExport) -> Void
    let onUpload: (AnnotationExport) async -> Bool
    let onUploadFinished: () -> Void
    let includeAnnotations: Bool
    let onDragStarted: (AnnotationExport) -> Void
    let onDragEnded: () -> Void
    let onCancel: () -> Void

    /// The working image shown in the canvas. Starts equal to
    /// `initialSourceImage` and is swapped if a crop commit includes a
    /// rotate or flip. Annotations live in this image's coordinate space.
    @State private var sourceImage: CGImage
    @State private var sourceTransform = CGAffineTransform.identity

    init(
        sourceImage: CGImage,
        transfers: EditorUploads = .init(),
        document: AnnotationDocument,
        autoRedactor: AutoRedactor,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        captureDate: Date,
        pixelScale: CGFloat = 1,
        screenshotOutput: ScreenshotOutputOptions,
        screenshotFilenameTemplate: String,
        onSave: @escaping (AnnotationExport) -> Void,
        onSaveAs: @escaping (AnnotationExport) -> Void,
        onCopy: @escaping (AnnotationExport) -> Void,
        onPin: @escaping (AnnotationExport) -> Void,
        onUpload: @escaping (AnnotationExport) async -> Bool,
        onUploadFinished: @escaping () -> Void,
        includeAnnotations: Bool,
        onDragStarted: @escaping (AnnotationExport) -> Void,
        onDragEnded: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.transfers = transfers
        self.initialSourceImage = sourceImage
        self.document = document
        self.autoRedactor = autoRedactor
        self.sourceAppName = sourceAppName
        self.sourceWindowTitle = sourceWindowTitle
        self.captureDate = captureDate
        self.pixelScale = pixelScale
        self.screenshotOutput = screenshotOutput
        self.screenshotFilenameTemplate = screenshotFilenameTemplate
        self.onSave = onSave
        self.onSaveAs = onSaveAs
        self.onCopy = onCopy
        self.onPin = onPin
        self.onUpload = onUpload
        self.onUploadFinished = onUploadFinished
        self.includeAnnotations = includeAnnotations
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
        self.onCancel = onCancel
        self._sourceImage = State(initialValue: sourceImage)
    }

    // MARK: - Persisted tool preferences (issue #75)
    // Tool / color / filled / per-tool sizes survive across editor sessions
    // via UserDefaults. `lineWidth` itself is session-local because its
    // meaning changes with the active tool; it is synced on every change into
    // the correct per-tool store below.
    @AppStorage("annotationLastTool") private var currentTool: AnnotationTool = .arrow
    @AppStorage("annotationLastColor") private var currentColor: AnnotationColor = .red
    @AppStorage("annotationFilled") private var filled: Bool = false
    @AppStorage("annotationShapeWidth") private var savedLineWidth: Double = 3
    @AppStorage("annotationBlockSize") private var savedBlockSize: Double = 12
    @AppStorage("annotationCounterSize") private var savedCounterSize: Double = 20
    @AppStorage("annotationHighlighterWidth") private var savedHighlighterWidth: Double = 20
    @AppStorage("annotationRedactionMode") private var redactionMode: RedactionMode = .pixelate
    @AppStorage(AnnotationToolbarLoupeMagnificationControl.storageKey) private var savedLoupeMagnification = Double(LoupeObject.defaultMagnification)
    @AppStorage("annotationStrokePattern") private var savedStrokePattern: StrokePattern = .solid
    @AppStorage("annotationArrowHead") private var arrowHead: ArrowHeadStyle = .standard
    @AppStorage("annotationTextFillEnabled") private var textFillEnabled: Bool = false
    @AppStorage("annotationTextOutlineEnabled") private var textOutlineEnabled: Bool = false
    @AppStorage("annotationTextStrokeEnabled") private var textStrokeEnabled: Bool = true
    /// Preserved font size for the Text tool. Swapped in/out of `lineWidth`
    /// as the user toggles tools — same pattern as savedBlockSize etc.
    @AppStorage("annotationTextFontSize") private var savedTextFontSize: Double = 48
    @AppStorage("annotationStylePresets") private var presetsData = Data()
    /// Width to load when a preset switches tools, instead of that tool's last width.
    @State private var pendingPresetWidth: CGFloat?

    @State private var lineWidth: CGFloat = 3
    @State private var strokePattern: StrokePattern = .solid
    /// True while an inline text editor is active. Lets the toolbar show
    /// the font-size slider even when the tool is `.select` (happens when
    /// re-editing via double-click).
    @State private var isEditingText = false
    @State private var isUploading = false
    @State private var beautifySettings = BeautifySettings.saved()
    @State private var showBeautifyPanel = false
    @State private var refreshTrigger = 0
    @State private var zoomScale: CGFloat = 1.0
    @State private var canvasViewportSize: CGSize = .zero
    @State private var isCropMode = false
    @State private var outputSize: CGSize?
    @State private var commitEditingTrigger = 0
    @State private var dragFileStore = QuickAccessDragFileStore()
    @State private var dragFileID = UUID()
    @State private var dragRenderCache: DragRenderCache?
    /// Cached text line bounding boxes for smart highlighter snapping.
    @State private var textRegions: [CGRect] = []

    @State private var autoBalanceCache = AutoBalanceCache()

    /// Remembers the last border scan so the pixels are read once per image and crop, not per frame.
    @MainActor
    private final class AutoBalanceCache {
        private var image: CGImage?
        private var crop: CGRect?
        private var result: CGRect?

        /// The balanced crop of `image` (within `crop`, if any), in image coordinates.
        func rect(for image: CGImage, crop: CGRect?) -> CGRect? {
            if image === self.image, crop == self.crop { return result }
            self.image = image
            self.crop = crop
            let visible = crop.flatMap { image.cropping(to: $0) } ?? image
            result = ImageAutoBalancer.balancedCropRect(in: visible)?
                .offsetBy(dx: crop?.minX ?? 0, dy: crop?.minY ?? 0)
            return result
        }
    }

    private struct DragRenderCache {
        let export: AnnotationExport
        let previewImage: NSImage
        var fileURL: URL?
    }

    /// The image, grown to hold annotations drawn past its edges. A crop turns growing off.
    private var canvasRect: CGRect {
        let imageSize = CGSize(width: sourceImage.width, height: sourceImage.height)
        guard document.cropRect == nil else { return CGRect(origin: .zero, size: imageSize) }
        return AnnotationRenderer.canvasRect(imageSize: imageSize, objects: document.objects)
    }

    /// The committed crop in whole pixels, as the export applies it.
    private var pixelCropRect: CGRect? {
        document.cropRect.flatMap {
            AnnotationRenderer.pixelCropRect($0, imageSize: CGSize(width: sourceImage.width, height: sourceImage.height))
        }
    }

    /// What a plain export covers, before Auto Balance.
    private var exportRect: CGRect {
        pixelCropRect ?? canvasRect
    }

    /// The Auto Balance crop, grown to keep annotations. Nil when off or nothing needs trimming.
    private var autoBalanceRect: CGRect? {
        guard beautifySettings.isEnabled, beautifySettings.autoBalance,
              let balanced = autoBalanceCache.rect(for: sourceImage, crop: pixelCropRect) else { return nil }
        return ImageAutoBalancer.expand(balanced, toInclude: document.objects, within: exportRect)
    }

    /// Region shown after the committed crop and Auto Balance, in image
    /// coordinates. The canvas view is still rendered at full image size but
    /// clipped+offset to show only this region, so annotations stay in
    /// full-image coordinates while layout and Save output reflect the crop.
    private var visibleRect: CGRect {
        autoBalanceRect ?? exportRect
    }

    private var effectiveImageWidth: CGFloat { visibleRect.width }

    private var effectiveImageHeight: CGFloat { visibleRect.height }

    private var cropOffsetX: CGFloat {
        (canvasRect.minX - visibleRect.minX) * zoomScale
    }

    private var cropOffsetY: CGFloat {
        (canvasRect.minY - visibleRect.minY) * zoomScale
    }

    private var previewLayout: BeautifyLayout {
        let size = visibleRect.size
        return beautifySettings.isEnabled
            ? BeautifyLayout.compute(contentSize: size, settings: beautifySettings)
            : BeautifyLayout(canvasSize: size, imageRect: CGRect(origin: .zero, size: size))
    }

    private var previewContentWidth: CGFloat { previewLayout.canvasSize.width }

    private var previewContentHeight: CGFloat { previewLayout.canvasSize.height }

    private var previewWidth: CGFloat {
        previewContentWidth * zoomScale
    }

    private var previewHeight: CGFloat {
        previewContentHeight * zoomScale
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

    /// Font size currently pushed to the canvas. When the slider is in
    /// font-size mode (text tool active OR mid-edit), the live slider value
    /// wins so dragging it updates the editor in real time. Otherwise we
    /// fall back to the preserved value from the last text session.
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

    /// Preserved width for the given tool. Bridges between the `Double`
    /// UserDefaults stores and the canvas's `CGFloat` slider value.
    private func savedWidth(for tool: AnnotationTool) -> CGFloat {
        switch tool {
        case .pixelate: return CGFloat(savedBlockSize)
        case .counter: return CGFloat(savedCounterSize)
        case .highlighter: return CGFloat(savedHighlighterWidth)
        case .text: return CGFloat(savedTextFontSize)
        default: return CGFloat(savedLineWidth)
        }
    }

    /// Persist the current slider value into the store that owns the given
    /// tool. Called on every slider change so a dragged-then-closed editor
    /// still saves the user's choice.
    private func persistWidth(_ width: CGFloat, for tool: AnnotationTool) {
        switch tool {
        case .pixelate: savedBlockSize = Double(width)
        case .counter: savedCounterSize = Double(width)
        case .highlighter: savedHighlighterWidth = Double(width)
        case .text: savedTextFontSize = Double(width)
        default: savedLineWidth = Double(width)
        }
    }

    /// Live preview of the Beautify background. Solid and gradient just fill a Rect.
    /// For liquid glass, a blurred & saturation-boosted copy of the screenshot
    /// scaled to fill the background area — mirrors what `BeautifyRenderer`
    /// produces on export. Blur radius is scaled by `zoomScale` so that the
    /// perceived amount of blur matches the fixed 120-image-pixel blur used
    /// by the renderer at any zoom level.
    @ViewBuilder
    private var beautifyBackground: some View {
        switch beautifySettings.backgroundStyle {
        case .solid:
            Rectangle()
                .fill(beautifySettings.backgroundColor)
        case .gradient:
            Rectangle()
                .fill(beautifySettings.gradientPreset.linearGradient)
        case .liquidGlass:
            Image(decorative: sourceImage.cropping(to: visibleRect) ?? sourceImage, scale: 1.0)
                .resizable()
                .scaledToFill()
                .saturation(1.9)
                .blur(radius: max(8, 120 * zoomScale), opaque: true)
                .overlay(Color.white.opacity(0.03))
                .clipped()
        case .none:
            Color.clear
        }
    }

    var body: some View {
        Group {
            if isCropMode {
                cropEditor
            } else {
                editorContent
            }
        }
        .background(escapeKeyHandler)
        .background(saveAsKeyHandler)
        .onDisappear { invalidateDragCache() }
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

    private var saveAsKeyHandler: some View {
        Button(action: saveAs) { EmptyView() }
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
            .keyboardShortcut("s", modifiers: [.command, .shift])
    }

    private func handleEscape() {
        switch AnnotationEscapePolicy.action(
            isEditingText: isEditingText,
            isCropMode: isCropMode,
            currentTool: currentTool,
            hasSelection: document.selectedObjectID != nil
        ) {
        case .commitTextEditing:
            commitEditingTrigger += 1
        case .exitCropMode:
            isCropMode = false
        case .switchToSelectTool:
            switchToSelectTool()
        case .clearSelection:
            document.clearSelection()
            refreshTrigger += 1
        case .none:
            break
        }
    }

    private var cropEditor: some View {
        CropEditorView(
            sourceImage: sourceImage,
            initialCropRect: document.cropRect,
            initialOutputSize: outputSize,
            canTransformImage: document.objects.isEmpty,
            onCancel: { isCropMode = false },
            onCommit: commitCrop
        )
    }

    private static let canvasBackground = Color(white: 0.12)

    private var editorContent: some View {
        VStack(spacing: 0) {
            toolbar
                .background(Self.canvasBackground)

            if showBeautifyPanel {
                BeautifyPanel(settings: beautifySettingsBinding)
                    .environment(\.colorScheme, .dark)
                Divider()
            }

            canvasArea
            zoomBar
        }
        .annotationToolShortcuts(currentTool: $currentTool, isEnabled: !isEditingText)
    }

    private var toolbar: some View {
        AnnotationToolbar(
            currentTool: $currentTool,
            currentColor: $currentColor,
            lineWidth: $lineWidth,
            strokePattern: $strokePattern,
            arrowHead: $arrowHead,
            filled: $filled,
            textFillEnabled: $textFillEnabled,
            textOutlineEnabled: $textOutlineEnabled,
            textStrokeEnabled: $textStrokeEnabled,
            redactionMode: $redactionMode,
            loupeMagnification: loupeMagnification,
            showsLoupeMagnification: AnnotationToolbarChrome.showsLoupeMagnification(
                for: currentTool, selectedObject: document.selectedObject
            ),
            isAutoRedacting: autoRedactor.isRunning,
            onAutoRedact: autoRedact,
            showBeautifyPanel: $showBeautifyPanel,
            isEditingText: isEditingText,
            canUndo: document.canUndo,
            canRedo: document.canRedo,
            onUndo: { document.undo(); handleDocumentChanged() },
            onRedo: { document.redo(); handleDocumentChanged() },
            onSave: { save() },
            onCopy: { copy() },
            onPin: { pin() },
            isUploading: isUploading,
            activity: (isUploading ? transfers.selected : transfers.handle(edited: hasUploadEdits)).activity,
            onUpload: upload,
            dragThumbnail: dragFallbackImage,
            onPrepareDrag: prepareDragFile,
            onDragFileURL: dragFileURL,
            onDragPreviewImage: dragPreviewImage,
            onDragStarted: {
                if let export = dragRenderCache?.export { onDragStarted(export) }
            },
            onDragEnded: onDragEnded,
            isDragDisabled: isEditingText,
            onCancel: onCancel,
            onCrop: {
                // A crop can rotate or flip the image, which must not happen under new objects.
                autoRedactor.cancel()
                isCropMode = true
            },
            presets: presets,
            onApplyPreset: applyPreset,
            onSavePreset: saveCurrentStyleAsPreset,
            onRemovePreset: removePreset
        )
    }

    private var canvasArea: some View {
        GeometryReader { geo in
            ZoomableScrollContainer(
                zoomScale: $zoomScale,
                contentSize: CGSize(width: previewWidth, height: previewHeight)
            ) {
                previewCanvas
            }
            .background(Self.canvasBackground)
            .onAppear { handleCanvasAppear(size: geo.size) }
            .onChange(of: currentTool, handleToolChange)
            .onChange(of: currentColor) { _, _ in updateSelectedStyle() }
            .onChange(of: lineWidth, handleLineWidthChange)
            .onChange(of: strokePattern, handleStrokePatternChange)
            .onChange(of: arrowHead) { _, _ in updateSelectedStyle() }
            .onChange(of: filled) { _, _ in updateSelectedStyle() }
            .onChange(of: textFillEnabled) { _, _ in updateSelectedStyle() }
            .onChange(of: textOutlineEnabled) { _, _ in updateSelectedStyle() }
            .onChange(of: textStrokeEnabled) { _, _ in updateSelectedStyle() }
            .onChange(of: redactionMode) { _, _ in updateSelectedStyle() }
            .onChange(of: geo.size, handleCanvasSizeChange)
        }
    }

    private var previewCanvas: some View {
        let imageOrigin = previewLayout.imageRect.origin
        return ZStack(alignment: .topLeading) {
            if beautifySettings.isEnabled {
                beautifyBackground
                    .frame(width: previewWidth, height: previewHeight)
                    .clipped()
            }

            annotationCanvas
                .offset(x: imageOrigin.x * zoomScale, y: imageOrigin.y * zoomScale)
        }
        .frame(width: previewWidth, height: previewHeight, alignment: .topLeading)
    }

    private var annotationCanvas: some View {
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
            zoomScale: zoomScale,
            canvasOrigin: canvasRect.origin,
            refreshTrigger: refreshTrigger,
            textRegions: textRegions,
            commitEditingTrigger: commitEditingTrigger,
            onDocumentChanged: handleDocumentChanged,
            onSwitchToSelect: switchToSelectTool,
            onTextEditingStarted: handleTextEditingStarted,
            onTextEditingEnded: handleTextEditingEnded
        )
        .frame(width: canvasRect.width * zoomScale, height: canvasRect.height * zoomScale)
        .offset(x: cropOffsetX, y: cropOffsetY)
        .frame(
            width: effectiveImageWidth * zoomScale,
            height: effectiveImageHeight * zoomScale,
            alignment: .topLeading
        )
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: canvasCornerRadius, style: .continuous))
        .modifier(BeautifyShadow(
            radius: beautifySettings.isEnabled ? beautifySettings.clampedShadowRadius : 0,
            scale: zoomScale
        ))
    }

    private var zoomBar: some View {
        HStack(spacing: 8) {
            Button(action: zoomOut) {
                Image(systemName: "minus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("-", modifiers: .command)

            Text("\(Int(zoomScale * 100))%")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 44)

            Button(action: zoomIn) {
                Image(systemName: "plus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("=", modifiers: .command)

            Button("Fit", action: refitToCurrentWindow)
                .buttonStyle(.borderless)
                .keyboardShortcut("0", modifiers: .command)

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(.bar)
    }

    private var canvasCornerRadius: CGFloat {
        beautifySettings.isEnabled ? beautifySettings.clampedCornerRadius * zoomScale : 0
    }

    private var beautifySettingsBinding: Binding<BeautifySettings> {
        Binding(
            get: { beautifySettings },
            set: { newValue in
                let aspectRatioChanged = newValue.aspectRatio != beautifySettings.aspectRatio
                beautifySettings = newValue
                newValue.saveStyle()
                invalidateDragCache()
                if aspectRatioChanged, canvasViewportSize.width > 0, canvasViewportSize.height > 0 {
                    fitToWindow(availableSize: canvasViewportSize)
                }
            }
        )
    }

    private var dragFallbackImage: NSImage {
        NSImage(cgImage: sourceImage, size: NSSize(width: sourceImage.width, height: sourceImage.height))
    }

    private func commitCrop(newImage: CGImage?, newRect: CGRect?, newOutputSize: CGSize?, transform: CGAffineTransform) {
        sourceTransform = sourceTransform.concatenating(transform)
        if let newImage {
            sourceImage = newImage
            document.replaceImage(size: CGSize(width: newImage.width, height: newImage.height))
            document.setCropRect(newRect)
        } else {
            document.setCropRect(newRect)
        }
        outputSize = newOutputSize
        isCropMode = false
        invalidateDragCache()
    }

    private func handleCanvasAppear(size: CGSize) {
        canvasViewportSize = size
        fitToWindow(availableSize: size)
        lineWidth = savedWidth(for: currentTool)
        strokePattern = savedStrokePattern
        Task {
            if let regions = try? await OCRProcessFallback.recognize(
                image: sourceImage, level: .fast, detectURLs: false
            ) {
                textRegions = regions.map(\.boundingBox)
            }
        }
    }

    private func handleToolChange(oldTool: AnnotationTool, newTool: AnnotationTool) {
        document.clearSelection()
        persistWidth(lineWidth, for: oldTool)
        lineWidth = pendingPresetWidth ?? savedWidth(for: newTool)
        pendingPresetWidth = nil
    }

    private var presets: [AnnotationStylePreset] { AnnotationStylePreset.decodeList(presetsData) }

    private func saveCurrentStyleAsPreset() {
        let preset = AnnotationStylePreset(
            tool: currentTool.rawValue, color: currentColor, lineWidth: Double(lineWidth), filled: filled,
            pattern: strokePattern, arrowHead: arrowHead,
            textFill: textFillEnabled, textOutline: textOutlineEnabled, textStroke: textStrokeEnabled
        )
        let others = presets.filter { var p = $0; p.id = preset.id; return p != preset }
        presetsData = AnnotationStylePreset.encodeList(others + [preset])
    }

    private func applyPreset(_ preset: AnnotationStylePreset) {
        // Switching tools deselects anyway; doing it first keeps a selection from being half restyled.
        if preset.annotationTool != currentTool { document.clearSelection() }
        currentColor = preset.color
        filled = preset.filled
        strokePattern = preset.pattern
        arrowHead = preset.arrowHead
        textFillEnabled = preset.textFill
        textOutlineEnabled = preset.textOutline
        textStrokeEnabled = preset.textStroke
        if preset.annotationTool == currentTool {
            lineWidth = CGFloat(preset.lineWidth)
        } else {
            pendingPresetWidth = CGFloat(preset.lineWidth)
            currentTool = preset.annotationTool
        }
    }

    private func removePreset(_ preset: AnnotationStylePreset) {
        presetsData = AnnotationStylePreset.encodeList(presets.filter { $0.id != preset.id })
    }

    private func handleLineWidthChange(oldValue: CGFloat, newValue: CGFloat) {
        updateSelectedStyle()
        persistWidth(newValue, for: currentTool)
    }

    private func handleStrokePatternChange(oldValue: StrokePattern, newValue: StrokePattern) {
        savedStrokePattern = newValue
        updateSelectedStyle()
    }

    private func handleCanvasSizeChange(oldSize: CGSize, newSize: CGSize) {
        canvasViewportSize = newSize
    }

    private func handleDocumentChanged() {
        refreshTrigger += 1
        invalidateDragCache()
    }

    private func autoRedact() {
        autoRedactor.run(
            image: { sourceImage },
            document: document,
            mode: redactionMode,
            style: currentStyle,
            onAdded: handleDocumentChanged
        )
    }

    private func switchToSelectTool() {
        document.clearSelection()
        currentTool = .select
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
        invalidateDragCache()
    }

    private func refitToCurrentWindow() {
        if canvasViewportSize.width > 0, canvasViewportSize.height > 0 {
            fitToWindow(availableSize: canvasViewportSize)
            return
        }
        if let window = NSApp.keyWindow {
            let available = CGSize(
                width: window.contentView?.bounds.width ?? 800,
                height: (window.contentView?.bounds.height ?? 600) - AnnotationEditorWindow.chromeHeight
            )
            fitToWindow(availableSize: available)
        }
    }

    private func fitScale(for size: CGSize) -> CGFloat {
        BeautifyLayout.fitScale(
            contentSize: CGSize(width: previewContentWidth, height: previewContentHeight),
            viewportSize: size
        )
    }

    private func fitToWindow(availableSize: CGSize) {
        zoomScale = fitScale(for: availableSize)
    }

    private func zoomIn() {
        zoomScale = CanvasZoom.clampScale(zoomScale * 1.25, min: 0.1, max: 4.0)
    }

    private func zoomOut() {
        zoomScale = CanvasZoom.clampScale(zoomScale / 1.25, min: 0.1, max: 4.0)
    }

    /// Shows the selected loupe's own magnification; choosing one also sets it for new loupes.
    private var loupeMagnification: Binding<CGFloat> {
        Binding(
            get: { (document.selectedObject as? LoupeObject)?.magnification ?? CGFloat(savedLoupeMagnification) },
            set: { newValue in
                savedLoupeMagnification = Double(newValue)
                guard let loupe = document.selectedObject as? LoupeObject else { return }
                loupe.magnification = newValue
                handleDocumentChanged()
            }
        )
    }

    /// Update the selected object's style when color/lineWidth/filled changes
    private func updateSelectedStyle() {
        if let obj = document.selectedObject {
            if let pixelate = obj as? PixelateObject {
                pixelate.blockSize = lineWidth
                pixelate.mode = redactionMode
                pixelate.style = currentStyle
            } else if let counter = obj as? CounterObject {
                counter.radius = lineWidth
                counter.style = AnnotationKit.StrokeStyle(color: currentColor, lineWidth: lineWidth, filled: filled)
            } else if let text = obj as? TextObject {
                text.fillColor = textFillColor
                text.outlineColor = textOutlineColor
                text.glyphStrokeColor = textGlyphStrokeColor
                text.style = currentStyle
            } else {
                obj.style = currentStyle
            }
            refreshTrigger += 1
            invalidateDragCache()
        }
    }

    private func renderedOutputImage() -> AnnotationExport? {
        AnnotationRenderer.export(
            sourceImage: sourceImage, objects: document.objects, cropRect: document.cropRect,
            expandsCanvas: true, sourceTransform: sourceTransform,
            includeAnnotations: includeAnnotations, finish: finishOutput
        )
    }

    private func finishOutput(_ annotated: CGImage) -> CGImage? {
        // Reuse the preview's crop, so without one the renderer must not look for its own.
        let balanceRect = autoBalanceRect?.offsetBy(dx: -exportRect.minX, dy: -exportRect.minY)
        var settings = beautifySettings
        settings.autoBalance = balanceRect != nil
        guard let rendered = BeautifyRenderer.render(
            image: annotated, settings: settings, precomputedBalanceRect: balanceRect
        ) else {
            return nil
        }
        guard let outputSize else { return rendered }

        let width = max(1, Int(outputSize.width.rounded()))
        let height = max(1, Int(outputSize.height.rounded()))
        guard width != rendered.width || height != rendered.height else {
            return rendered
        }
        return ImageUtilities.resized(rendered, width: width, height: height) ?? rendered
    }

    private func dragFileURL() -> URL? {
        guard !isEditingText else {
            return nil
        }
        if let fileURL = dragRenderCache?.fileURL,
           FileManager.default.isReadableFile(atPath: fileURL.path) {
            return fileURL
        }
        guard var cache = dragRenderCache ?? makeDragRenderCache() else {
            return nil
        }

        do {
            let fileURL = try dragFileStore.fileURL(
                for: cache.export.renderedImage,
                id: dragFileID,
                output: screenshotOutput,
                date: captureDate,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                template: screenshotFilenameTemplate,
                pixelScale: pixelScale
            )
            cache.fileURL = fileURL
            dragRenderCache = cache
            return fileURL
        } catch {
            return nil
        }
    }

    private func dragPreviewImage() -> NSImage? {
        guard !isEditingText else { return nil }
        return (dragRenderCache ?? makeDragRenderCache())?.previewImage
    }

    private func prepareDragFile() {
        _ = dragFileURL()
    }

    private func makeDragRenderCache() -> DragRenderCache? {
        guard let export = renderedOutputImage() else { return nil }
        let rendered = export.renderedImage
        let previewImage = NSImage(cgImage: rendered, size: NSSize(width: rendered.width, height: rendered.height))
        let cache = DragRenderCache(export: export, previewImage: previewImage)
        dragRenderCache = cache
        return cache
    }

    private func invalidateDragCache() {
        try? dragFileStore.removeFile(for: dragFileID)
        dragFileID = UUID()
        dragRenderCache = nil
    }

    private func save() {
        if NSEvent.modifierFlags.contains(.option) {
            saveAs()
            return
        }
        commitEditingTrigger += 1
        DispatchQueue.main.async {
            if let rendered = renderedOutputImage() {
                onSave(rendered)
            }
        }
    }

    private func saveAs() {
        guard !isCropMode else { return }
        commitEditingTrigger += 1
        DispatchQueue.main.async {
            if let rendered = renderedOutputImage() {
                onSaveAs(rendered)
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

    /// The editor stays usable during the upload, so it only closes when what was
    /// uploaded is still what it shows.
    private var hasUploadEdits: Bool {
        !document.objects.isEmpty || document.cropRect != nil || !sourceTransform.isIdentity || beautifySettings.isEnabled
    }

    private func upload() {
        guard !isUploading else { return }
        isUploading = true
        commitEditingTrigger += 1
        DispatchQueue.main.async {
            guard let rendered = renderedOutputImage() else {
                isUploading = false
                return
            }
            transfers.select(edited: hasUploadEdits)
            Task {
                let uploaded = await onUpload(rendered)
                isUploading = false
                guard uploaded, !isEditingText, !isCropMode,
                      // A shape being drawn joins the document only on mouse up.
                      NSEvent.pressedMouseButtons == 0,
                      renderedOutputImage()?.renderedImage.hasSamePixels(as: rendered.renderedImage) == true else { return }
                onUploadFinished()
            }
        }
    }
}

/// SwiftUI version of the shadows `BeautifyRenderer` draws.
private struct BeautifyShadow: ViewModifier {
    let radius: CGFloat
    let scale: CGFloat

    func body(content: Content) -> some View {
        let contact = BeautifyShadowLayer.contact(radius: radius)
        let ambient = BeautifyShadowLayer.ambient(radius: radius)
        content
            .shadow(color: color(contact), radius: contact.blur / 2 * scale, y: contact.offsetY * scale)
            .shadow(color: color(ambient), radius: ambient.blur / 2 * scale, y: ambient.offsetY * scale)
    }

    private func color(_ layer: BeautifyShadowLayer) -> Color {
        .black.opacity(radius > 0 ? layer.opacity : 0)
    }
}
