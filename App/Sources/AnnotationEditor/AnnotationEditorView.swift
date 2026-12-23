// App/Sources/AnnotationEditor/AnnotationEditorView.swift
import AppKit
import SwiftUI
import AnnotationKit
import CaptureKit
import OCRKit
import SharedKit

struct AnnotationEditorView: View {
    let document: AnnotationDocument
    let autoRedactor: AutoRedactor
    let sourceAppName: String?
    let sourceWindowTitle: String?
    let captureDate: Date
    let pixelScale: CGFloat
    let screenshotOutput: ScreenshotOutputOptions
    let screenshotFilenameTemplate: String
    let onSave: (CGImage) -> Void
    let onSaveAs: (CGImage) -> Void
    let onCopy: (CGImage) -> Void
    let onPin: (CGImage) -> Void
    let beginOCR: ((NSScreen?) -> (CGImage) -> Void)?
    let onUpload: (CGImage) async -> Bool
    let onUploadFinished: () -> Void
    let onDragStarted: () -> Void
    let onDragEnded: () -> Void
    let onCancel: () -> Void
    /// Internal test seam allowing tests to invoke `applyPreset(_:)` directly.
    var onRegisterPresetApplier: ((@escaping (AnnotationStylePreset) -> Void) -> Void)? = nil
    /// Shows only the toolbar, with the Pixelate options, so the window can measure
    /// the width they need whatever tool it opens with.
    var measuresRedactionToolbar = false

    /// The working image shown in the canvas. Starts equal to the incoming
    /// `sourceImage` and is swapped if a crop commit includes a rotate or flip.
    /// Annotations live in this image's coordinate space.
    @State private var sourceImage: CGImage
    @State private var cachedDragFallbackImage: NSImage
    @State private var cachedPresets: [AnnotationStylePreset]

    init(
        sourceImage: CGImage,
        document: AnnotationDocument,
        autoRedactor: AutoRedactor,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        captureDate: Date,
        pixelScale: CGFloat = 1,
        screenshotOutput: ScreenshotOutputOptions,
        screenshotFilenameTemplate: String,
        exportController: AnnotationExportController? = nil,
        initialZoomScale: CGFloat? = nil,
        onSave: @escaping (CGImage) -> Void,
        onSaveAs: @escaping (CGImage) -> Void,
        onCopy: @escaping (CGImage) -> Void,
        onPin: @escaping (CGImage) -> Void,
        beginOCR: ((NSScreen?) -> (CGImage) -> Void)? = nil,
        onUpload: @escaping (CGImage) async -> Bool,
        onUploadFinished: @escaping () -> Void,
        onDragStarted: @escaping () -> Void,
        onDragEnded: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onRegisterPresetApplier: ((@escaping (AnnotationStylePreset) -> Void) -> Void)? = nil
    ) {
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
        self.beginOCR = beginOCR
        self.onUpload = onUpload
        self.onUploadFinished = onUploadFinished
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
        self.onCancel = onCancel
        self.onRegisterPresetApplier = onRegisterPresetApplier
        self._sourceImage = State(initialValue: sourceImage)
        self._cachedDragFallbackImage = State(
            initialValue: NSImage(size: NSSize(width: 1, height: 1))
        )
        let savedPresetsData = UserDefaults.standard.data(forKey: "annotationStylePresets") ?? Data()
        self._cachedPresets = State(initialValue: AnnotationStylePreset.decodeList(savedPresetsData))
        self._activeCropRect = State(initialValue: document.cropRect)
        self._exportController = State(initialValue: exportController ?? AnnotationExportController())

        let initialTool = InlineAnnotationStyleDefaults.persistedTool()
        self._lineWidth = State(initialValue: InlineAnnotationStyleDefaults.persistedLineWidth(for: initialTool))
        self._strokePattern = State(initialValue: InlineAnnotationStyleDefaults.persistedStrokePattern())

        let initialBeautify = BeautifySettings.saved()
        self._beautifySettings = State(initialValue: initialBeautify)
        let seededZoom = initialZoomScale ?? Self.defaultInitialZoomScale(
            imageSize: CGSize(width: sourceImage.width, height: sourceImage.height),
            cropRect: document.cropRect,
            beautifySettings: initialBeautify
        )
        self._zoomScale = State(initialValue: seededZoom)
    }

    private static func defaultInitialZoomScale(
        imageSize: CGSize,
        cropRect: CGRect?,
        beautifySettings: BeautifySettings
    ) -> CGFloat {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let backingScale = screen?.backingScaleFactor ?? 2
        let visibleSize = screen?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let chromeHeight: CGFloat = 110
        let contentSize = AnnotationEditorWindowGeometry.contentSize(
            imagePixelSize: imageSize,
            backingScaleFactor: backingScale,
            visibleSize: visibleSize,
            chromeHeight: chromeHeight
        )
        let effectiveSize = cropRect?.size ?? imageSize
        let previewPixelSize = beautifySettings.isEnabled
            ? CGSize(
                width: effectiveSize.width + beautifySettings.outerInset * 2,
                height: effectiveSize.height + beautifySettings.outerInset * 2
            )
            : effectiveSize
        return AnnotationEditorWindowGeometry.fitZoomScale(
            contentPixelSize: previewPixelSize,
            availableViewportSize: CGSize(
                width: max(contentSize.width, 1),
                height: max(contentSize.height - chromeHeight, 1)
            )
        )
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

    @State private var lineWidth: CGFloat
    @State private var strokePattern: StrokePattern
    /// True while an inline text editor is active. Lets the toolbar show
    /// the font-size slider even when the tool is `.select` (happens when
    /// re-editing via double-click).
    @State private var isEditingText = false
    @State private var isUploading = false
    @State private var beautifySettings: BeautifySettings
    @State private var beautifyPersistence = BeautifyStylePersistenceDebouncer()
    @State private var showBeautifyPanel = false
    /// Monotonic edit version for export staleness guards and canvas expansion recalculation.
    @State private var editRevision = 0
    /// Monotonic counter for genuine external full-canvas redraws (e.g. Undo/Redo).
    @State private var externalRedrawRevision = 0
    /// Targeted local invalidations for external style/selection edits.
    @State private var localInvalidation: AnnotationLocalInvalidation?
    @State private var invalidationMailbox = AnnotationInvalidationMailbox()
    @State private var isAdjustingSizeSlider = false
    @State private var zoomScale: CGFloat
    @State private var canvasViewportSize: CGSize = .zero
    @State private var isCropMode = false
    @State private var outputSize: CGSize?
    @State private var commitEditingTrigger = 0
    @State private var dragController = AnnotationDragController()
    @State private var liquidGlassBackdropCache: LiquidGlassBackdropCache?
    @State private var liquidGlassSourceVersion = 0
    @State private var activeCropRect: CGRect?
    @State private var exportController: AnnotationExportController
    /// On-demand, cancellable OCR text-line loader for smart highlighter snapping.
    @State private var ocrLoader = HighlighterTextRegionLoader()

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

    private struct LiquidGlassBackdropCache {
        let sourceImage: CGImage
        let cropRect: CGRect?
        let backdrop: CGImage
    }

    private struct LiquidGlassPreviewTaskID: Equatable {
        let isNeeded: Bool
        let sourceVersion: Int
        let cropRect: CGRect?
    }

    private struct RenderSnapshot: Sendable {
        let sourceImage: CGImage
        let objects: [any AnnotationObject]
        let cropRect: CGRect?
        let beautifySettings: BeautifySettings
        let precomputedBalanceRect: CGRect?
        let outputSize: CGSize?
    }

    private struct ExportEditRevision: Equatable {
        let sourceImageID: ObjectIdentifier
        let objectIDs: [ObjectID]
        let canUndo: Bool
        let canRedo: Bool
        let cropRect: CGRect?
        let editRevision: Int
        let beautifySettings: BeautifySettings
        let outputSize: CGSize?
    }

    /// The image, grown to hold annotations drawn past its edges. A crop turns growing off.
    private var canvasRect: CGRect {
        _ = editRevision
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
    private func exportRect(for resolvedCanvasRect: CGRect) -> CGRect {
        pixelCropRect ?? resolvedCanvasRect
    }

    /// The Auto Balance crop, grown to keep annotations. Nil when off or nothing needs trimming.
    private func autoBalanceRect(for resolvedExportRect: CGRect) -> CGRect? {
        guard beautifySettings.isEnabled, beautifySettings.autoBalance,
              let balanced = autoBalanceCache.rect(for: sourceImage, crop: pixelCropRect) else { return nil }
        return ImageAutoBalancer.expand(balanced, toInclude: document.objects, within: resolvedExportRect)
    }

    /// Region shown after the committed crop and Auto Balance, in image coordinates.
    private func visibleRect(for resolvedCanvasRect: CGRect) -> CGRect {
        let resolvedExportRect = exportRect(for: resolvedCanvasRect)
        return autoBalanceRect(for: resolvedExportRect) ?? resolvedExportRect
    }

    private func previewLayout(for resolvedVisibleRect: CGRect) -> BeautifyLayout {
        let size = resolvedVisibleRect.size
        return beautifySettings.isEnabled
            ? BeautifyLayout.compute(contentSize: size, settings: beautifySettings)
            : BeautifyLayout(canvasSize: size, imageRect: CGRect(origin: .zero, size: size))
    }

    private var previewContentSize: CGSize {
        previewLayout(for: visibleRect(for: canvasRect)).canvasSize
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

    private var liquidGlassCropRect: CGRect? {
        let resolvedCanvasRect = canvasRect
        let resolvedVisible = visibleRect(for: resolvedCanvasRect)
        let fullImageRect = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        return resolvedVisible == fullImageRect ? activeCropRect : resolvedVisible
    }

    private var liquidGlassPreviewTaskID: LiquidGlassPreviewTaskID {
        LiquidGlassPreviewTaskID(
            isNeeded: beautifySettings.isEnabled && beautifySettings.backgroundStyle == .liquidGlass,
            sourceVersion: liquidGlassSourceVersion,
            cropRect: liquidGlassCropRect
        )
    }

    private var activeLiquidGlassBackdrop: CGImage? {
        guard let cached = liquidGlassBackdropCache,
              cached.sourceImage === sourceImage,
              cached.cropRect == liquidGlassCropRect else {
            return nil
        }
        return cached.backdrop
    }

    /// Live preview of the Beautify background. Solid and gradient just fill a Rect.
    /// For liquid glass, renders a static frosted texture pre-generated off the
    /// main thread via SharedKit's downsampled `FrostedBackdropRenderer` and
    /// cached per source image / crop, avoiding live full-res SwiftUI blur.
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
            ZStack {
                Color(white: 0.1)
                if let backdrop = activeLiquidGlassBackdrop {
                    Image(decorative: backdrop, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                }
                Color.white.opacity(0.03)
            }
            .clipped()
        case .none:
            Color.clear
        }
    }

    var body: some View {
        Group {
            if measuresRedactionToolbar {
                toolbar(currentTool: .constant(.pixelate), redactionMode: .constant(.pixelate))
            } else if isCropMode {
                cropEditor
            } else {
                editorContent
            }
        }
        .background(escapeKeyHandler)
        .background(saveAsKeyHandler)
        .background(
            AnnotationWindowAccessor { window in
                exportController.attachWindow(window)
            }
        )
        .task(id: liquidGlassPreviewTaskID) {
            await refreshLiquidGlassBackdropIfNeeded()
        }
        .task(id: ObjectIdentifier(sourceImage)) {
            await refreshDragFallbackThumbnail(for: sourceImage)
        }
        .onAppear {
            exportController.markActive()
            dragController.markActive()
            ocrLoader.markActive()
            onRegisterPresetApplier?(applyPreset)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if exportController.handleWindowWillClose(notification.object as? NSWindow) {
                flushPendingBeautifyChanges()
                ocrLoader.cancel()
                dragController.close()
            }
        }
        .onDisappear {
            exportController.cancel()
            persistWidth(lineWidth, for: currentTool)
            flushPendingBeautifyChanges()
            ocrLoader.cancel()
            dragController.close()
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
            clearSelectionLocally()
        case .none:
            break
        }
    }

    private func clearSelectionLocally() {
        let previousDynamicBounds = document.selectedObject.map {
            AnnotationCanvasNSView.interactiveBounds(
                for: $0,
                isSelected: true,
                zoomScale: zoomScale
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

    private var cropEditor: some View {
        let initialCropZoom: CGFloat = if canvasViewportSize.width > 0, canvasViewportSize.height > 0 {
            CropEditorView.fitScale(
                imageSize: CGSize(width: sourceImage.width, height: sourceImage.height),
                available: canvasViewportSize
            )
        } else {
            zoomScale
        }
        return CropEditorView(
            sourceImage: sourceImage,
            initialCropRect: document.cropRect,
            initialOutputSize: outputSize,
            initialZoomScale: initialCropZoom,
            canTransformImage: document.objects.isEmpty,
            onCancel: { isCropMode = false },
            onCommit: commitCrop
        )
    }

    private static let canvasBackground = Color(white: 0.12)

    private var editorContent: some View {
        VStack(spacing: 0) {
            toolbar(currentTool: $currentTool, redactionMode: $redactionMode)
                .background(Self.canvasBackground)
                .disabled(exportController.isInteractionLocked)

            if showBeautifyPanel {
                BeautifyPanel(settings: beautifySettingsBinding)
                    .environment(\.colorScheme, .dark)
                    .disabled(exportController.isInteractionLocked)
                Divider()
            }

            canvasArea
                .allowsHitTesting(!exportController.isInteractionLocked)
            zoomBar
                .disabled(exportController.isInteractionLocked)
        }
        .annotationToolShortcuts(
            currentTool: $currentTool,
            isEnabled: !isEditingText && !exportController.isInteractionLocked
        )
    }

    private func toolbar(
        currentTool: Binding<AnnotationTool>,
        redactionMode: Binding<RedactionMode>
    ) -> some View {
        let extract: (() -> Void)? = beginOCR.map { begin in
            {
                guard !exportController.isInteractionLocked, !exportController.isClosed else { return }
                performExportAction(begin(exportController.hostWindow?.screen))
            }
        }
        return AnnotationToolbar(
            currentTool: currentTool,
            currentColor: $currentColor,
            lineWidth: $lineWidth,
            strokePattern: $strokePattern,
            arrowHead: $arrowHead,
            filled: $filled,
            textFillEnabled: $textFillEnabled,
            textOutlineEnabled: $textOutlineEnabled,
            textStrokeEnabled: $textStrokeEnabled,
            redactionMode: redactionMode,
            loupeMagnification: loupeMagnification,
            showsLoupeMagnification: AnnotationToolbarChrome.showsLoupeMagnification(
                for: currentTool.wrappedValue, selectedObject: document.selectedObject
            ),
            isAutoRedacting: autoRedactor.isRunning,
            onAutoRedact: autoRedact,
            showBeautifyPanel: $showBeautifyPanel,
            isEditingText: isEditingText,
            canUndo: document.canUndo,
            canRedo: document.canRedo,
            onUndo: {
                document.undo()
                handleExternalDocumentMutation()
            },
            onRedo: {
                document.redo()
                handleExternalDocumentMutation()
            },
            onSave: { save() },
            onCopy: { copy() },
            onPin: { pin() },
            onOCR: extract,
            isUploading: isUploading,
            onUpload: upload,
            dragThumbnail: dragFallbackImage,
            dragController: dragController,
            onPrepareDrag: prepareDragIfNeeded,
            onDragStarted: handleDragStarted,
            onDragEnded: handleDragEnded,
            isDragDisabled: isEditingText,
            onSizeSliderEditingChanged: handleSizeSliderEditingChanged,
            onCancel: {
                flushPendingBeautifyChanges()
                onCancel()
            },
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
        let resolvedCanvasRect = canvasRect
        let resolvedVisibleRect = visibleRect(for: resolvedCanvasRect)
        let resolvedLayout = previewLayout(for: resolvedVisibleRect)
        let scaledPreviewSize = CGSize(
            width: resolvedLayout.canvasSize.width * zoomScale,
            height: resolvedLayout.canvasSize.height * zoomScale
        )
        return GeometryReader { geo in
            ZoomableScrollContainer(
                zoomScale: $zoomScale,
                contentSize: scaledPreviewSize,
                canvasOrigin: resolvedCanvasRect.origin
            ) {
                previewCanvas(
                    resolvedCanvasRect: resolvedCanvasRect,
                    resolvedVisibleRect: resolvedVisibleRect,
                    resolvedLayout: resolvedLayout,
                    scaledPreviewSize: scaledPreviewSize
                )
            }
            .background(Self.canvasBackground)
            .onAppear {
                canvasViewportSize = geo.size
                handleCanvasAppear(size: geo.size)
            }
            .onChange(of: geo.size) { _, newSize in
                canvasViewportSize = newSize
            }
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
            .onChange(of: presetsData) { _, newData in
                cachedPresets = AnnotationStylePreset.decodeList(newData)
            }
        }
    }

    private func previewCanvas(
        resolvedCanvasRect: CGRect,
        resolvedVisibleRect: CGRect,
        resolvedLayout: BeautifyLayout,
        scaledPreviewSize: CGSize
    ) -> some View {
        let imageOrigin = resolvedLayout.imageRect.origin
        return ZStack(alignment: .topLeading) {
            if beautifySettings.isEnabled {
                beautifyBackground
                    .frame(width: scaledPreviewSize.width, height: scaledPreviewSize.height)
                    .clipped()
            }

            annotationCanvas(
                resolvedCanvasRect: resolvedCanvasRect,
                resolvedVisibleRect: resolvedVisibleRect
            )
            .offset(x: imageOrigin.x * zoomScale, y: imageOrigin.y * zoomScale)
        }
        .frame(width: scaledPreviewSize.width, height: scaledPreviewSize.height, alignment: .topLeading)
    }

    private func annotationCanvas(
        resolvedCanvasRect: CGRect,
        resolvedVisibleRect: CGRect
    ) -> some View {
        let cropOffsetX = (resolvedCanvasRect.minX - resolvedVisibleRect.minX) * zoomScale
        let cropOffsetY = (resolvedCanvasRect.minY - resolvedVisibleRect.minY) * zoomScale
        return AnnotationCanvasView(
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
            canvasOrigin: resolvedCanvasRect.origin,
            refreshTrigger: externalRedrawRevision,
            textRegions: ocrLoader.textRegions,
            commitEditingTrigger: commitEditingTrigger,
            isInteractionDisabled: exportController.isInteractionLocked,
            onDocumentChanged: handleDocumentChanged,
            onSwitchToSelect: switchToSelectTool,
            onTextEditingStarted: handleTextEditingStarted,
            onTextEditingEnded: handleTextEditingEnded,
            localInvalidation: localInvalidation,
            invalidationMailbox: invalidationMailbox,
            isAdjustingStyle: isAdjustingSizeSlider
        )
        .frame(width: resolvedCanvasRect.width * zoomScale, height: resolvedCanvasRect.height * zoomScale)
        .offset(x: cropOffsetX, y: cropOffsetY)
        .frame(
            width: resolvedVisibleRect.width * zoomScale,
            height: resolvedVisibleRect.height * zoomScale,
            alignment: .topLeading
        )
        .clipped()
        .modifier(BeautifyCanvasDecorationModifier(
            isEnabled: beautifySettings.isEnabled,
            cornerRadius: canvasCornerRadius,
            shadowRadius: beautifySettings.isEnabled ? beautifySettings.clampedShadowRadius : 0,
            zoomScale: zoomScale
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
                guard newValue != beautifySettings else { return }
                let aspectRatioChanged = newValue.aspectRatio != beautifySettings.aspectRatio
                beautifySettings = newValue
                // Bump drag revision immediately so persistence debouncing
                // never delays invalidating a stale drag cache.
                invalidateDragCache()
                beautifyPersistence.schedule(newValue)
                if aspectRatioChanged, canvasViewportSize.width > 0, canvasViewportSize.height > 0 {
                    fitToWindow(availableSize: canvasViewportSize)
                }
            }
        )
    }

    private func flushPendingBeautifyChanges() {
        beautifyPersistence.flush()
    }

    private func refreshLiquidGlassBackdropIfNeeded() async {
        guard liquidGlassPreviewTaskID.isNeeded else { return }
        if activeLiquidGlassBackdrop != nil { return }
        let image = sourceImage
        let crop = liquidGlassCropRect
        let rendered = await Task.detached(priority: .userInitiated) {
            LiquidGlassPreviewRenderer.render(from: image, cropRect: crop)
        }.value
        guard !Task.isCancelled, let rendered else { return }
        guard sourceImage === image, liquidGlassCropRect == crop else { return }
        liquidGlassBackdropCache = LiquidGlassBackdropCache(
            sourceImage: image,
            cropRect: crop,
            backdrop: rendered
        )
    }

    private var dragFallbackImage: NSImage {
        cachedDragFallbackImage
    }

    private func refreshDragFallbackThumbnail(for image: CGImage) async {
        let renderedCG = await Task.detached(priority: .utility) {
            AnnotationDragController.makeThumbnailCGImage(
                from: image,
                maxPixelDimension: AnnotationDragController.maxThumbnailPixelDimension
            )
        }.value
        guard !Task.isCancelled, sourceImage === image else { return }
        let target = renderedCG ?? image
        cachedDragFallbackImage = NSImage(
            cgImage: target,
            size: NSSize(width: target.width, height: target.height)
        )
    }

    private func commitCrop(newImage: CGImage?, newRect: CGRect?, newOutputSize: CGSize?) {
        if let newImage {
            sourceImage = newImage
            liquidGlassBackdropCache = nil
            liquidGlassSourceVersion += 1
            ocrLoader.bindSourceImage(newImage)
            document.replaceImage(size: CGSize(width: newImage.width, height: newImage.height))
            document.setCropRect(newRect)
        } else {
            document.setCropRect(newRect)
        }
        activeCropRect = document.cropRect
        outputSize = newOutputSize
        isCropMode = false
        editRevision += 1
        invalidateDragCache()
        if newImage != nil {
            ocrLoader.loadIfNeeded(for: sourceImage, tool: currentTool)
        }
    }

    private func handleCanvasAppear(size: CGSize) {
        canvasViewportSize = size
        fitToWindow(availableSize: size)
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
        lineWidth = pendingPresetWidth ?? savedWidth(for: newTool)
        pendingPresetWidth = nil
        ocrLoader.loadIfNeeded(for: sourceImage, tool: newTool)
    }

    private var presets: [AnnotationStylePreset] { cachedPresets }

    private func saveCurrentStyleAsPreset() {
        let preset = AnnotationStylePreset(
            tool: currentTool.rawValue, color: currentColor, lineWidth: Double(lineWidth), filled: filled,
            pattern: strokePattern, arrowHead: arrowHead,
            textFill: textFillEnabled, textOutline: textOutlineEnabled, textStroke: textStrokeEnabled
        )
        let others = cachedPresets.filter { var p = $0; p.id = preset.id; return p != preset }
        let updated = others + [preset]
        cachedPresets = updated
        presetsData = AnnotationStylePreset.encodeList(updated)
    }

    private func applyPreset(_ preset: AnnotationStylePreset) {
        // Switching tools deselects anyway; doing it first keeps a selection from being half restyled
        // while still emitting the dynamic-layer invalidation for the deselected chrome.
        if preset.annotationTool != currentTool { clearSelectionLocally() }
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
        let updated = cachedPresets.filter { $0.id != preset.id }
        cachedPresets = updated
        presetsData = AnnotationStylePreset.encodeList(updated)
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


    private func handleDocumentChanged() {
        if activeCropRect != document.cropRect {
            activeCropRect = document.cropRect
        }
        // Canvas-internal edits already invalidated their exact local dirty rects;
        // bump only `editRevision` (not `externalRedrawRevision`) so `updateNSView`
        // does not trigger a redundant full-canvas redraw.
        editRevision += 1
        invalidateDragCache()
    }

    private func handleExternalDocumentMutation() {
        if activeCropRect != document.cropRect {
            activeCropRect = document.cropRect
        }
        editRevision += 1
        externalRedrawRevision += 1
        invalidateDragCache()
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

    private func autoRedact() {
        autoRedactor.run(
            image: { sourceImage },
            document: document,
            mode: redactionMode,
            style: currentStyle,
            onAdded: handleExternalDocumentMutation
        )
    }
    private func switchToSelectTool() {
        clearSelectionLocally()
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
            let toolbarH: CGFloat = 90
            let available = CGSize(
                width: window.contentView?.bounds.width ?? 800,
                height: (window.contentView?.bounds.height ?? 600) - toolbarH
            )
            fitToWindow(availableSize: available)
        }
    }

    private func fitScale(for size: CGSize) -> CGFloat {
        BeautifyLayout.fitScale(
            contentSize: previewContentSize,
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
                let oldBounds = AnnotationCanvasNSView.renderBounds(for: loupe)
                loupe.magnification = newValue
                let newBounds = AnnotationCanvasNSView.renderBounds(for: loupe)
                editRevision += 1
                emitLocalInvalidation(staticPrevious: oldBounds, staticCurrent: newBounds)
                invalidateDragCache()
            }
        )
    }

    /// Update the selected object's style when color/lineWidth/filled changes
    private func updateSelectedStyle() {
        if let obj = document.selectedObject {
            let oldStaticBounds = AnnotationCanvasNSView.renderBounds(for: obj)
            let oldDynamicBounds = AnnotationCanvasNSView.interactiveBounds(
                for: obj,
                isSelected: true,
                zoomScale: zoomScale
            )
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
            let newStaticBounds = AnnotationCanvasNSView.renderBounds(for: obj)
            let newDynamicBounds = AnnotationCanvasNSView.interactiveBounds(
                for: obj,
                isSelected: true,
                zoomScale: zoomScale
            )
            editRevision += 1
            emitLocalInvalidation(
                staticPrevious: oldStaticBounds,
                staticCurrent: newStaticBounds,
                dynamicPrevious: oldDynamicBounds,
                dynamicCurrent: newDynamicBounds
            )
            invalidateDragCache()
        }
    }

    private func makeRenderSnapshot() -> RenderSnapshot {
        let resolvedExportRect = exportRect(for: canvasRect)
        let balanceRect = autoBalanceRect(for: resolvedExportRect)?
            .offsetBy(dx: -resolvedExportRect.minX, dy: -resolvedExportRect.minY)
        var resolvedBeautify = beautifySettings.resolvedForBackgroundRendering()
        resolvedBeautify.autoBalance = balanceRect != nil
        return RenderSnapshot(
            sourceImage: sourceImage,
            objects: document.objects.map { $0.copyForRendering() },
            cropRect: document.cropRect,
            beautifySettings: resolvedBeautify,
            precomputedBalanceRect: balanceRect,
            outputSize: outputSize
        )
    }

    nonisolated private static func renderOutputImage(from snapshot: RenderSnapshot) -> CGImage? {
        guard let annotated = AnnotationRenderer.render(
            sourceImage: snapshot.sourceImage,
            objects: snapshot.objects,
            cropRect: snapshot.cropRect,
            expandsCanvas: true
        ) else {
            return nil
        }
        guard let rendered = BeautifyRenderer.render(
            image: annotated,
            settings: snapshot.beautifySettings,
            precomputedBalanceRect: snapshot.precomputedBalanceRect
        ) else {
            return nil
        }
        guard let outputSize = snapshot.outputSize else { return rendered }

        let width = max(1, Int(outputSize.width.rounded()))
        let height = max(1, Int(outputSize.height.rounded()))
        guard width != rendered.width || height != rendered.height else {
            return rendered
        }
        return ImageUtilities.resized(rendered, width: width, height: height) ?? rendered
    }

    private func prepareDragIfNeeded() {
        guard !isEditingText else { return }
        flushPendingBeautifyChanges()
        dragController.prepareIfNeeded(
            makeSnapshot: { makeRenderSnapshot() },
            render: { snapshot in Self.renderOutputImage(from: snapshot) },
            output: screenshotOutput,
            date: captureDate,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: screenshotFilenameTemplate,
            pixelScale: pixelScale
        )
    }

    private func handleDragStarted(_ fileID: UUID) {
        dragController.handleDragStarted(fileID: fileID)
        onDragStarted()
    }

    private func handleDragEnded(_ didDrop: Bool, _ fileID: UUID) {
        dragController.handleDragEnded(didDrop: didDrop, fileID: fileID)
        onDragEnded()
    }

    private func invalidateDragCache() {
        dragController.invalidate()
    }

    private func currentExportEditRevision() -> ExportEditRevision {
        ExportEditRevision(
            sourceImageID: ObjectIdentifier(sourceImage),
            objectIDs: document.objects.map(\.id),
            canUndo: document.canUndo,
            canRedo: document.canRedo,
            cropRect: document.cropRect,
            editRevision: editRevision,
            beautifySettings: beautifySettings,
            outputSize: outputSize
        )
    }

    private func performExportAction(_ completion: @escaping (CGImage) -> Void) {
        exportController.export(
            beforeCommit: {
                flushPendingBeautifyChanges()
                commitEditingTrigger += 1
            },
            makeSnapshot: { makeRenderSnapshot() },
            captureEditGuard: {
                let snapshotRevision = currentExportEditRevision()
                return { currentExportEditRevision() == snapshotRevision }
            },
            render: { snapshot in Self.renderOutputImage(from: snapshot) },
            onRendered: completion
        )
    }

    private func save() {
        if NSEvent.modifierFlags.contains(.option) {
            saveAs()
            return
        }
        performExportAction(onSave)
    }

    private func saveAs() {
        guard !isCropMode else { return }
        performExportAction(onSaveAs)
    }

    private func copy() {
        performExportAction(onCopy)
    }

    private func pin() {
        performExportAction(onPin)
    }

    /// The editor stays usable during the upload, so it only closes when what was
    /// uploaded is still what it shows.
    private func upload() {
        guard !isUploading else { return }
        isUploading = true
        flushPendingBeautifyChanges()
        commitEditingTrigger += 1
        DispatchQueue.main.async {
            let snapshot = makeRenderSnapshot()
            Task {
                let rendered = await Task.detached(priority: .userInitiated) {
                    Self.renderOutputImage(from: snapshot)
                }.value
                guard let rendered else {
                    isUploading = false
                    return
                }
                let uploaded = await onUpload(rendered)
                isUploading = false
                guard uploaded, !exportController.isInteractionLocked, !isEditingText, !isCropMode,
                      // A shape being drawn joins the document only on mouse up.
                      NSEvent.pressedMouseButtons == 0 else { return }
                let latestSnapshot = makeRenderSnapshot()
                let latestRevision = currentExportEditRevision()
                let latestRendered = await Task.detached(priority: .userInitiated) {
                    Self.renderOutputImage(from: latestSnapshot)
                }.value
                guard !isEditingText, !isCropMode,
                      NSEvent.pressedMouseButtons == 0,
                      currentExportEditRevision() == latestRevision,
                      latestRendered?.hasSamePixels(as: rendered) == true else { return }
                onUploadFinished()
            }
        }
    }
}

struct AnnotationRenderSnapshot: Sendable {
    let sourceImage: CGImage
    let objects: [any AnnotationObject]
}

@MainActor
@Observable
final class AnnotationExportController {
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var isExporting = false
    private(set) var isExternalSaveInProgress = false
    private(set) var isClosed = false
    @ObservationIgnored private var exportTask: Task<Void, Never>?

    var isInteractionLocked: Bool {
        isExporting || isExternalSaveInProgress
    }

    func markActive() {
        isClosed = false
    }

    func beginExternalSave() {
        isExternalSaveInProgress = true
    }

    func endExternalSave() {
        isExternalSaveInProgress = false
    }

    func attachWindow(_ window: NSWindow?) {
        guard let window else { return }
        if hostWindow === window && !isClosed {
            return
        }
        hostWindow = window
        isClosed = false
    }

    func handleWindowWillClose(_ closingWindow: NSWindow?) -> Bool {
        guard let hostWindow, let closingWindow, closingWindow === hostWindow else {
            return false
        }
        cancel()
        return true
    }

    func cancel() {
        isClosed = true
        isExporting = false
        isExternalSaveInProgress = false
        exportTask?.cancel()
        exportTask = nil
    }

    func invalidate() {
        cancel()
    }

    /// Runs the commit-flush -> snapshot -> detached render -> main-actor callback pipeline.
    /// Prevents reentrancy while an export or external save is in flight, suppresses `completion`
    /// completely (including `nil`) once cancelled or invalidated, and discards stale renders if
    /// the optional `captureEditGuard` reports intervening edits while detached rendering was in flight.
    func export<Snapshot: Sendable>(
        beforeCommit: () -> Void,
        makeSnapshot: @escaping () -> Snapshot,
        captureEditGuard: (() -> () -> Bool)? = nil,
        render: @escaping @Sendable (Snapshot) -> CGImage?,
        completion: @escaping (CGImage?) -> Void
    ) {
        guard !isInteractionLocked, !isClosed else { return }
        isExporting = true
        beforeCommit()
        exportTask = Task { @MainActor [weak self] in
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
            guard let self, !Task.isCancelled, !self.isClosed else { return }
            let snapshot = makeSnapshot()
            let isUnchangedSinceSnapshot = captureEditGuard?()
            let renderWork = Task.detached(priority: .userInitiated) {
                render(snapshot)
            }
            let rendered = await withTaskCancellationHandler {
                await renderWork.value
            } onCancel: {
                renderWork.cancel()
            }
            guard !Task.isCancelled, !self.isClosed else { return }
            self.isExporting = false
            self.exportTask = nil
            if let isUnchangedSinceSnapshot, !isUnchangedSinceSnapshot() {
                return
            }
            completion(rendered)
        }
    }

    /// Non-optional convenience overload for Save/Copy/Pin actions.
    /// Never falls back to an unannotated image if rendering returns `nil`.
    func export<Snapshot: Sendable>(
        beforeCommit: () -> Void,
        makeSnapshot: @escaping () -> Snapshot,
        captureEditGuard: (() -> () -> Bool)? = nil,
        render: @escaping @Sendable (Snapshot) -> CGImage?,
        onRendered: @escaping (CGImage) -> Void
    ) {
        export(
            beforeCommit: beforeCommit,
            makeSnapshot: makeSnapshot,
            captureEditGuard: captureEditGuard,
            render: render,
            completion: { rendered in
                guard let rendered else { return }
                onRendered(rendered)
            }
        )
    }
}

private struct AnnotationWindowAccessor: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> WindowObserverNSView {
        let view = WindowObserverNSView()
        view.onWindowChange = onWindowChange
        return view
    }

    func updateNSView(_ nsView: WindowObserverNSView, context: Context) {
        nsView.onWindowChange = onWindowChange
        if let window = nsView.window {
            onWindowChange(window)
        }
    }

    final class WindowObserverNSView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

/// Applies Beautify rounded-corner clipping and GPU-composited dual-layer `CALayer.shadowPath`
/// shadows only when Beautify is enabled, eliminating offscreen SwiftUI shadow rasterization
/// during interactive slider drags while keeping export parity with `BeautifyRenderer`.
private struct BeautifyCanvasDecorationModifier: ViewModifier {
    let isEnabled: Bool
    let cornerRadius: CGFloat
    let shadowRadius: CGFloat
    let zoomScale: CGFloat

    func body(content: Content) -> some View {
        if isEnabled {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            if shadowRadius > 0 {
                content
                    .clipShape(shape)
                    .background {
                        BeautifyGPUShadowHostView(
                            cornerRadius: cornerRadius,
                            shadowRadius: shadowRadius,
                            zoomScale: zoomScale
                        )
                    }
            } else {
                content
                    .clipShape(shape)
            }
        } else {
            content
        }
    }
}

/// Zero-allocation Core Animation GPU shadow host using explicit continuous-squircle
/// `CALayer.shadowPath` for both contact and ambient shadow layers, avoiding offscreen
/// shadow blur passes during 5K Beautify slider scrubbing.
private struct BeautifyGPUShadowHostView: NSViewRepresentable {
    let cornerRadius: CGFloat
    let shadowRadius: CGFloat
    let zoomScale: CGFloat

    func makeNSView(context: Context) -> BeautifyShadowCALayerNSView {
        let view = BeautifyShadowCALayerNSView()
        view.update(cornerRadius: cornerRadius, shadowRadius: shadowRadius, zoomScale: zoomScale)
        return view
    }

    func updateNSView(_ nsView: BeautifyShadowCALayerNSView, context: Context) {
        nsView.update(cornerRadius: cornerRadius, shadowRadius: shadowRadius, zoomScale: zoomScale)
    }

    @MainActor
    final class BeautifyShadowCALayerNSView: NSView {
        private static let disabledActions: [String: CAAction] = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "path": NSNull(),
            "fillColor": NSNull(),
            "shadowPath": NSNull(),
            "shadowRadius": NSNull(),
            "shadowOffset": NSNull(),
            "shadowOpacity": NSNull(),
            "backgroundColor": NSNull(),
        ]
        private let ambientLayer = CALayer()
        private let contactLayer = CAShapeLayer()
        private var currentCornerRadius: CGFloat = 0
        private var currentShadowRadius: CGFloat = 0
        private var currentZoomScale: CGFloat = 1
        private var lastPathSize: CGSize = .zero
        private var lastPathCornerRadius: CGFloat = -1

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = false
            layer?.actions = Self.disabledActions

            ambientLayer.masksToBounds = false
            ambientLayer.actions = Self.disabledActions
            ambientLayer.shadowColor = CGColor(gray: 0, alpha: 1)
            layer?.addSublayer(ambientLayer)

            contactLayer.masksToBounds = false
            contactLayer.actions = Self.disabledActions
            contactLayer.fillColor = CGColor(gray: 0.12, alpha: 1)
            contactLayer.shadowColor = CGColor(gray: 0, alpha: 1)
            layer?.addSublayer(contactLayer)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func update(cornerRadius: CGFloat, shadowRadius: CGFloat, zoomScale: CGFloat) {
            let changed = currentCornerRadius != cornerRadius
                || currentShadowRadius != shadowRadius
                || currentZoomScale != zoomScale
            currentCornerRadius = cornerRadius
            currentShadowRadius = shadowRadius
            currentZoomScale = zoomScale
            if changed {
                syncLayers()
            }
        }

        override func layout() {
            super.layout()
            syncLayers()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            syncLayers()
        }

        private func syncLayers() {
            let rect = bounds
            guard rect.width > 0, rect.height > 0 else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }

            let needsPath = rect.size != lastPathSize || currentCornerRadius != lastPathCornerRadius
            if needsPath {
                lastPathSize = rect.size
                lastPathCornerRadius = currentCornerRadius
                let cgPath = Path(
                    roundedRect: rect,
                    cornerRadius: currentCornerRadius,
                    style: .continuous
                ).cgPath
                ambientLayer.frame = rect
                contactLayer.frame = rect
                ambientLayer.shadowPath = cgPath
                contactLayer.path = cgPath
                contactLayer.shadowPath = cgPath
            }

            let ambient = BeautifyShadowLayer.ambient(radius: currentShadowRadius)
            let contact = BeautifyShadowLayer.contact(radius: currentShadowRadius)
            let scale = currentZoomScale

            // Core Animation `shadowRadius` matches SwiftUI's half-CG-blur Gaussian sigma.
            // On macOS Core Animation, `CALayer.shadowOffset.height` is always +Y = UP
            // regardless of `NSView.isFlipped`, so negate `offsetY` to cast downward
            // (matching SwiftUI `.shadow(y: +offsetY)` and `BeautifyRenderer` export).
            ambientLayer.shadowRadius = ambient.blur * 0.5 * scale
            ambientLayer.shadowOffset = CGSize(width: 0, height: -ambient.offsetY * scale)
            ambientLayer.shadowOpacity = currentShadowRadius > 0 ? Float(ambient.opacity) : 0

            contactLayer.shadowRadius = contact.blur * 0.5 * scale
            contactLayer.shadowOffset = CGSize(width: 0, height: -contact.offsetY * scale)
            contactLayer.shadowOpacity = currentShadowRadius > 0 ? Float(contact.opacity) : 0
        }
    }
}

/// Manages cancellable off-main-thread rendering, disk encoding, thumbnail
/// generation, revision tracking, and drop-vs-cancel temporary file lifecycle
/// for `AnnotationEditorView`'s drag handle.
@MainActor
@Observable
final class AnnotationDragController {
    struct PreparedDrag: Equatable {
        let revision: Int
        let fileID: UUID
        let fileURL: URL
        let thumbnail: NSImage

        static func == (lhs: PreparedDrag, rhs: PreparedDrag) -> Bool {
            lhs.revision == rhs.revision
                && lhs.fileID == rhs.fileID
                && lhs.fileURL == rhs.fileURL
        }
    }

    nonisolated static let maxThumbnailPixelDimension: CGFloat = 480

    @ObservationIgnored private let dragFileStore: QuickAccessDragFileStore
    private(set) var revision: Int = 0
    private(set) var preparedDrag: PreparedDrag?

    @ObservationIgnored private var preparationTask: Task<Void, Never>?
    @ObservationIgnored private var preparingRevision: Int?
    @ObservationIgnored private var preparingFileID: UUID?
    @ObservationIgnored private var activeDragFileID: UUID?
    @ObservationIgnored private var deliveredFileIDs: Set<UUID> = []
    @ObservationIgnored private var isClosed = false
    /// Invoked directly on `@MainActor` when preparation finishes for the current
    /// revision so an in-progress mouse drag can start immediately without waiting
    /// for a SwiftUI layout pass.
    @ObservationIgnored var onPreparedReady: ((PreparedDrag) -> Void)?

    init(dragFileStore: QuickAccessDragFileStore = .shared) {
        self.dragFileStore = dragFileStore
    }

    func markActive() {
        isClosed = false
    }

    /// Returns the cached drag payload only when it matches the current revision
    /// and its backing file is still readable on disk.
    func readyDragForCurrentRevision() -> PreparedDrag? {
        guard !isClosed,
              let preparedDrag,
              preparedDrag.revision == revision,
              FileManager.default.isReadableFile(atPath: preparedDrag.fileURL.path) else {
            return nil
        }
        return preparedDrag
    }

    /// Starts (or reuses) a cancellable background preparation for the current
    /// revision. The full-resolution rendered `CGImage` is released immediately
    /// after encoding and thumbnail generation; only `revision + URL + thumbnail`
    /// are retained in memory.
    func prepareIfNeeded<Snapshot: Sendable>(
        makeSnapshot: () -> Snapshot?,
        render: @escaping @Sendable (Snapshot) -> CGImage?,
        output: ScreenshotOutputOptions,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String?,
        pixelScale: CGFloat = 1
    ) {
        guard !isClosed else { return }
        if let existing = readyDragForCurrentRevision() {
            onPreparedReady?(existing)
            return
        }
        if preparingRevision == revision, preparationTask != nil {
            return
        }
        guard let snapshot = makeSnapshot() else { return }

        let targetRevision = revision
        let fileID = UUID()
        let store = dragFileStore

        preparationTask?.cancel()
        preparingRevision = targetRevision
        preparingFileID = fileID

        preparationTask = Task { @MainActor [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> (URL, CGImage)? in
                guard !Task.isCancelled else { return nil }
                guard let rendered = render(snapshot) else { return nil }
                guard !Task.isCancelled else { return nil }
                let thumbnailCG = Self.makeThumbnailCGImage(
                    from: rendered,
                    maxPixelDimension: Self.maxThumbnailPixelDimension
                ) ?? rendered
                guard !Task.isCancelled else { return nil }
                let fileURL = try? await store.prepareFileURL(
                    for: rendered,
                    id: fileID,
                    output: output,
                    date: date,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    template: template,
                    pixelScale: pixelScale,
                    priority: .userInitiated
                )
                guard let fileURL else { return nil }
                return (fileURL, thumbnailCG)
            }

            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }

            guard let self else {
                Task.detached(priority: .utility) {
                    try? await store.removeFileAsync(for: fileID)
                }
                return
            }

            if self.preparingFileID == fileID {
                self.preparingRevision = nil
                self.preparingFileID = nil
                self.preparationTask = nil
            }

            guard !Task.isCancelled,
                  !self.isClosed,
                  self.revision == targetRevision,
                  let (fileURL, thumbnailCG) = result else {
                if self.activeDragFileID != fileID,
                   !self.deliveredFileIDs.contains(fileID) {
                    Task.detached(priority: .utility) {
                        try? await store.removeFileAsync(for: fileID)
                    }
                }
                return
            }

            let thumbnail = NSImage(
                cgImage: thumbnailCG,
                size: NSSize(width: thumbnailCG.width, height: thumbnailCG.height)
            )
            let prepared = PreparedDrag(
                revision: targetRevision,
                fileID: fileID,
                fileURL: fileURL,
                thumbnail: thumbnail
            )
            self.preparedDrag = prepared
            self.onPreparedReady?(prepared)
        }
    }

    func invalidate() {
        revision += 1
        preparationTask?.cancel()
        preparationTask = nil
        preparingRevision = nil
        preparingFileID = nil

        if let existing = preparedDrag {
            preparedDrag = nil
            if existing.fileID != activeDragFileID, !deliveredFileIDs.contains(existing.fileID) {
                let store = dragFileStore
                let fileID = existing.fileID
                Task.detached(priority: .utility) {
                    try? await store.removeFileAsync(for: fileID)
                }
            }
        }
    }

    func handleDragStarted(fileID: UUID) {
        activeDragFileID = fileID
    }

    func handleDragEnded(didDrop: Bool, fileID: UUID) {
        if activeDragFileID == fileID {
            activeDragFileID = nil
        }

        if didDrop {
            // Drop succeeded: keep the file on disk for the receiver app and
            // relinquish only our in-memory cache pin.
            deliveredFileIDs.insert(fileID)
            dragFileStore.releaseCacheEntry(for: fileID)
            if preparedDrag?.fileID == fileID {
                preparedDrag = nil
            }
        } else {
            // Drag cancelled: remove the temporary file and clear the entry.
            if preparedDrag?.fileID == fileID {
                preparedDrag = nil
            }
            if !deliveredFileIDs.contains(fileID) {
                let store = dragFileStore
                Task.detached(priority: .utility) {
                    try? await store.removeFileAsync(for: fileID)
                }
            }
        }
    }

    func close() {
        isClosed = true
        invalidate()
    }

    nonisolated static func makeThumbnailCGImage(
        from image: CGImage,
        maxPixelDimension: CGFloat = maxThumbnailPixelDimension
    ) -> CGImage? {
        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        guard srcW > 0, srcH > 0, maxPixelDimension > 0 else { return nil }
        let longest = max(srcW, srcH)
        let scale = longest > maxPixelDimension ? (maxPixelDimension / longest) : 1.0
        let dstW = max(1, Int((srcW * scale).rounded()))
        let dstH = max(1, Int((srcH * scale).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: dstW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage()
    }
}
