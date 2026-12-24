import AppKit
import AnnotationKit
import Observation
import SwiftUI

/// A saved combination of tool and style the user can switch back to in one click.
struct AnnotationStylePreset: Codable, Hashable, Identifiable {
    var id = UUID()
    var tool: String
    var color: AnnotationColor
    var lineWidth: Double
    var filled: Bool
    var pattern: StrokePattern
    var arrowHead: ArrowHeadStyle
    var textFill: Bool
    var textOutline: Bool
    var textStroke: Bool

    var annotationTool: AnnotationTool { AnnotationTool(rawValue: tool) ?? .arrow }

    var title: String {
        "\(annotationTool.localizedToolName) · \(Int(lineWidth.rounded())) pt"
    }

    @MainActor private static var swatchCache: [AnnotationColor: NSImage] = [:]
    private static let maxSwatchCacheEntries = 64

    @MainActor
    var swatch: NSImage {
        if let cached = Self.swatchCache[color] { return cached }
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            NSColor(cgColor: color.cgColor)?.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            NSColor.black.withAlphaComponent(0.25).setStroke()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
            return true
        }
        if Self.swatchCache.count >= Self.maxSwatchCacheEntries {
            Self.swatchCache.removeAll(keepingCapacity: true)
        }
        Self.swatchCache[color] = image
        return image
    }

    static func decodeList(_ data: Data) -> [AnnotationStylePreset] {
        (try? JSONDecoder().decode([AnnotationStylePreset].self, from: data)) ?? []
    }

    static func encodeList(_ presets: [AnnotationStylePreset]) -> Data {
        (try? JSONEncoder().encode(presets)) ?? Data()
    }
}

/// Shared tool, style persistence, preset, text-edit, selection, escape, and
/// local-invalidation session state for `AnnotationEditorView` and
/// `InlineAnnotationEditorWindow`.
@MainActor
@Observable
final class AnnotationToolSession {
    let document: AnnotationDocument
    let ocrLoader: HighlighterTextRegionLoader
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored var sourceImage: CGImage
    @ObservationIgnored var zoomScale: CGFloat = 1

    var currentTool: AnnotationTool {
        didSet {
            guard currentTool != oldValue else { return }
            if !isSyncingFromDefaults {
                writeDefaults { AnnotationStyleDefaults.saveTool(currentTool, defaults: defaults) }
            }
            handleToolChange(from: oldValue, to: currentTool)
        }
    }

    var style: AnnotationStyleState {
        didSet {
            guard style != oldValue else { return }
            if !isSyncingFromDefaults {
                writeDefaults {
                    AnnotationStyleDefaults.saveStyleChanges(from: oldValue, to: style, defaults: defaults)
                    if style.lineWidth != oldValue.lineWidth, !isBatchUpdating {
                        if isAdjustingSizeSlider {
                            hasUnpersistedWidthEdit = true
                        } else {
                            AnnotationStyleDefaults.saveWidth(style.lineWidth, for: currentTool, defaults: defaults)
                            hasUnpersistedWidthEdit = false
                        }
                    }
                }
            }
            if !isBatchUpdating { updateSelectedStyle() }
        }
    }

    private(set) var presets: [AnnotationStylePreset]
    var isEditingText = false
    /// Font size of the active inline text edit, kept separate from `style.lineWidth`
    /// so switching tools mid-edit never shrinks the live text editor or overwrites
    /// the saved text font size with another tool's stroke width.
    private(set) var activeTextFontSize: CGFloat?
    /// Monotonic edit version for export staleness guards and canvas expansion recalculation.
    private(set) var editRevision = 0
    /// Monotonic counter for genuine external full-canvas redraws (e.g. Undo/Redo).
    private(set) var externalRedrawRevision = 0
    /// Targeted local invalidations for external style/selection edits.
    private(set) var localInvalidation: AnnotationLocalInvalidation?
    @ObservationIgnored let invalidationMailbox = AnnotationInvalidationMailbox()
    private(set) var isAdjustingSizeSlider = false
    var commitEditingTrigger = 0

    @ObservationIgnored private var pendingPresetWidth: CGFloat?
    @ObservationIgnored private var isBatchUpdating = false
    @ObservationIgnored private var isSyncingFromDefaults = false
    @ObservationIgnored private var isWritingDefaults = false
    @ObservationIgnored private var hasUnpersistedWidthEdit = false
    @ObservationIgnored private var activeTextFontSizeModified = false
    @ObservationIgnored private var hasDeferredExternalDefaultsSync = false
    @ObservationIgnored private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?

    init(
        document: AnnotationDocument,
        sourceImage: CGImage,
        ocrLoader: HighlighterTextRegionLoader = HighlighterTextRegionLoader(),
        defaults: UserDefaults = .standard
    ) {
        self.document = document
        self.sourceImage = sourceImage
        self.ocrLoader = ocrLoader
        self.defaults = defaults
        let initialTool = AnnotationStyleDefaults.loadTool(defaults: defaults)
        self.currentTool = initialTool
        self.style = AnnotationStyleState.load(for: initialTool, defaults: defaults, widthFallbacks: .standard)
        self.presets = AnnotationStylePreset.decodeList(AnnotationStyleDefaults.loadPresetsData(defaults: defaults))
        startObservingDefaults()
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    func startObservingDefaults() {
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncExternalDefaultsIfNeeded() }
        }
    }

    func stopObservingDefaults() {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
            self.defaultsObserver = nil
        }
    }

    var isFontSizeMode: Bool { currentTool == .text || isEditingText }
    var currentStyle: AnnotationKit.StrokeStyle { style.strokeStyle(for: currentTool) }

    var effectiveTextFontSize: CGFloat {
        if isEditingText, let activeTextFontSize {
            return activeTextFontSize
        }
        return currentTool == .text ? style.lineWidth : style.textFontSize
    }

    /// Size slider value: edits `activeTextFontSize` during inline text editing
    /// (without touching `style.lineWidth` for non-text tools) and `style.lineWidth` otherwise.
    var sliderValue: CGFloat {
        get {
            if isEditingText, let activeTextFontSize {
                return activeTextFontSize
            }
            return style.lineWidth
        }
        set {
            if isEditingText {
                guard activeTextFontSize != newValue else { return }
                activeTextFontSize = newValue
                activeTextFontSizeModified = true
                withBatchUpdate(syncingDefaults: true) {
                    style.textFontSize = newValue
                    if currentTool == .text { style.lineWidth = newValue }
                }
                if isAdjustingSizeSlider {
                    hasUnpersistedWidthEdit = true
                } else {
                    persistWidth(newValue, for: .text)
                }
            } else {
                style.lineWidth = newValue
            }
        }
    }

    func showsLoupeMagnification(for tool: AnnotationTool? = nil) -> Bool {
        AnnotationToolbarChrome.showsLoupeMagnification(for: tool ?? currentTool, selectedObject: document.selectedObject)
    }

    /// Shows the selected loupe's own magnification; choosing one also sets it for new loupes.
    var loupeMagnificationBinding: Binding<CGFloat> {
        Binding(
            get: { (self.document.selectedObject as? LoupeObject)?.magnification ?? self.style.loupeMagnification },
            set: { self.setLoupeMagnification($0) }
        )
    }

    func setLoupeMagnification(_ newValue: CGFloat) {
        withBatchUpdate(syncingDefaults: true) { style.loupeMagnification = newValue }
        writeDefaults { AnnotationStyleDefaults.saveLoupeMagnification(newValue, defaults: defaults) }
        guard let loupe = document.selectedObject as? LoupeObject else { return }
        mutateSelectedObject(loupe) { $0.magnification = newValue }
    }

    func handleAppear() {
        startObservingDefaults()
        syncExternalDefaultsIfNeeded()
        ocrLoader.markActive()
        ocrLoader.loadIfNeeded(for: sourceImage, tool: currentTool)
    }

    func handleDisappear() {
        stopObservingDefaults()
        if hasUnpersistedWidthEdit {
            if isEditingText, let fontSize = activeTextFontSize {
                persistWidth(fontSize, for: .text)
            } else {
                persistWidth(style.lineWidth, for: currentTool)
            }
        }
        ocrLoader.cancel()
    }

    func updateSourceImage(_ image: CGImage) {
        sourceImage = image
        ocrLoader.bindSourceImage(image)
        ocrLoader.loadIfNeeded(for: image, tool: currentTool)
    }

    func handleDocumentChanged() {
        editRevision += 1
    }

    func handleExternalDocumentMutation() {
        editRevision += 1
        externalRedrawRevision += 1
    }

    func undo() {
        document.undo()
        handleExternalDocumentMutation()
    }

    func redo() {
        document.redo()
        handleExternalDocumentMutation()
    }

    func switchToSelectTool() {
        clearSelectionLocally()
        currentTool = .select
    }

    func clearSelectionLocally() {
        let previousDynamicBounds = document.selectedObject.map {
            AnnotationCanvasNSView.interactiveBounds(for: $0, isSelected: true, zoomScale: zoomScale)
        }
        document.clearSelection()
        guard let previousDynamicBounds else { return }
        emitLocalInvalidation(dynamicPrevious: previousDynamicBounds)
    }

    func emitLocalInvalidation(
        staticPrevious: CGRect? = nil,
        staticCurrent: CGRect? = nil,
        dynamicPrevious: CGRect? = nil,
        dynamicCurrent: CGRect? = nil
    ) {
        localInvalidation = invalidationMailbox.enqueue(
            staticPrevious: staticPrevious,
            staticCurrent: staticCurrent,
            dynamicPrevious: dynamicPrevious,
            dynamicCurrent: dynamicCurrent
        )
    }

    func handleSizeSliderEditingChanged(_ isEditing: Bool) {
        isAdjustingSizeSlider = isEditing
        guard !isEditing else { return }
        if isEditingText, let fontSize = activeTextFontSize {
            if hasUnpersistedWidthEdit {
                persistWidth(fontSize, for: .text)
            }
        } else if hasUnpersistedWidthEdit {
            persistWidth(style.lineWidth, for: currentTool)
        }
        if let pixelate = document.selectedObject as? PixelateObject {
            let bounds = AnnotationCanvasNSView.renderBounds(for: pixelate)
            emitLocalInvalidation(staticPrevious: bounds, staticCurrent: bounds)
            PixelateObject.prewarmInteractiveCache(for: sourceImage, blockSize: pixelate.blockSize, mode: pixelate.mode)
        }
        reconcileDeferredExternalDefaultsIfNeeded()
    }

    func handleTextEditingStarted(fontSize: CGFloat, hasFill: Bool, hasOutline: Bool, hasStroke: Bool) {
        isEditingText = true
        activeTextFontSize = fontSize
        activeTextFontSizeModified = false
        withBatchUpdate(syncingDefaults: true) {
            style.textFillEnabled = hasFill
            style.textOutlineEnabled = hasOutline
            style.textStrokeEnabled = hasStroke
            if currentTool == .text { style.lineWidth = fontSize }
        }
    }

    func handleTextEditingEnded() {
        let committedFontSize = activeTextFontSize
        let shouldPersistFontSize = activeTextFontSizeModified || hasUnpersistedWidthEdit
        isEditingText = false
        activeTextFontSize = nil
        activeTextFontSizeModified = false
        if let committedFontSize, shouldPersistFontSize {
            persistWidth(committedFontSize, for: .text)
            if currentTool == .text {
                withBatchUpdate(syncingDefaults: true) { style.lineWidth = committedFontSize }
            }
        }
        reconcileDeferredExternalDefaultsIfNeeded()
    }

    func handleEscape(isCropMode: Bool = false, onExitCropMode: (() -> Void)? = nil) {
        switch AnnotationEscapePolicy.action(
            isEditingText: isEditingText,
            isCropMode: isCropMode,
            currentTool: currentTool,
            hasSelection: document.selectedObjectID != nil
        ) {
        case .commitTextEditing: commitEditingTrigger += 1
        case .exitCropMode: onExitCropMode?()
        case .switchToSelectTool: switchToSelectTool()
        case .clearSelection: clearSelectionLocally()
        case .none: break
        }
    }

    func updateSelectedStyle() {
        guard let obj = document.selectedObject else { return }
        mutateSelectedObject(obj) { style.apply(to: $0, for: currentTool, applyTextFontSize: false) }
    }

    func saveCurrentStyleAsPreset() {
        let preset = AnnotationStylePreset(
            tool: currentTool.rawValue,
            color: style.color,
            lineWidth: Double(sliderValue),
            filled: style.filled,
            pattern: style.strokePattern,
            arrowHead: style.arrowHead,
            textFill: style.textFillEnabled,
            textOutline: style.textOutlineEnabled,
            textStroke: style.textStrokeEnabled
        )
        let updated = presets.filter { var p = $0; p.id = preset.id; return p != preset } + [preset]
        presets = updated
        writeDefaults { AnnotationStyleDefaults.savePresetsData(AnnotationStylePreset.encodeList(updated), defaults: defaults) }
    }

    func applyPreset(_ preset: AnnotationStylePreset) {
        let switchesTool = preset.annotationTool != currentTool
        if switchesTool { clearSelectionLocally() }

        var next = style
        next.color = preset.color
        next.filled = preset.filled
        next.strokePattern = preset.pattern
        next.arrowHead = preset.arrowHead
        next.textFillEnabled = preset.textFill
        next.textOutlineEnabled = preset.textOutline
        next.textStrokeEnabled = preset.textStroke

        if switchesTool {
            pendingPresetWidth = CGFloat(preset.lineWidth)
            withBatchUpdate { style = next }
            currentTool = preset.annotationTool
        } else {
            let newWidth = CGFloat(preset.lineWidth)
            next.lineWidth = newWidth
            withBatchUpdate { style = next }
            persistWidth(newWidth, for: currentTool)
            updateSelectedStyle()
        }
    }

    func removePreset(_ preset: AnnotationStylePreset) {
        let updated = presets.filter { $0.id != preset.id }
        presets = updated
        writeDefaults { AnnotationStyleDefaults.savePresetsData(AnnotationStylePreset.encodeList(updated), defaults: defaults) }
    }

    private func mutateSelectedObject<Object: AnnotationObject>(_ obj: Object, _ mutate: (Object) -> Void) {
        let oldStatic = AnnotationCanvasNSView.renderBounds(for: obj)
        let oldDynamic = AnnotationCanvasNSView.interactiveBounds(for: obj, isSelected: true, zoomScale: zoomScale)
        mutate(obj)
        let newStatic = AnnotationCanvasNSView.renderBounds(for: obj)
        let newDynamic = AnnotationCanvasNSView.interactiveBounds(for: obj, isSelected: true, zoomScale: zoomScale)
        editRevision += 1
        emitLocalInvalidation(
            staticPrevious: oldStatic,
            staticCurrent: newStatic,
            dynamicPrevious: oldDynamic,
            dynamicCurrent: newDynamic
        )
    }

    private func savedWidth(for tool: AnnotationTool) -> CGFloat {
        AnnotationStyleDefaults.loadWidth(for: tool, defaults: defaults, fallbacks: .standard)
    }

    private func persistWidth(_ width: CGFloat, for tool: AnnotationTool) {
        hasUnpersistedWidthEdit = false
        if tool == .text {
            activeTextFontSizeModified = false
            if style.textFontSize != width {
                withBatchUpdate(syncingDefaults: true) { style.textFontSize = width }
            }
        }
        writeDefaults { AnnotationStyleDefaults.saveWidth(width, for: tool, defaults: defaults) }
    }

    private func handleToolChange(from oldTool: AnnotationTool, to newTool: AnnotationTool) {
        clearSelectionLocally()
        if !isEditingText && !isSyncingFromDefaults && hasUnpersistedWidthEdit {
            persistWidth(style.lineWidth, for: oldTool)
        }
        let presetWidth = pendingPresetWidth
        pendingPresetWidth = nil
        let targetWidth = presetWidth ?? savedWidth(for: newTool)
        withBatchUpdate(syncingDefaults: true) { style.lineWidth = targetWidth }
        if let presetWidth { persistWidth(presetWidth, for: newTool) }
        ocrLoader.loadIfNeeded(for: sourceImage, tool: newTool)
    }

    private func withBatchUpdate(syncingDefaults: Bool = false, _ body: () -> Void) {
        let prevBatch = isBatchUpdating
        let prevSync = isSyncingFromDefaults
        isBatchUpdating = true
        if syncingDefaults { isSyncingFromDefaults = true }
        body()
        isBatchUpdating = prevBatch
        isSyncingFromDefaults = prevSync
    }

    private func writeDefaults(_ body: () -> Void) {
        isWritingDefaults = true
        body()
        isWritingDefaults = false
    }

    private func reconcileDeferredExternalDefaultsIfNeeded() {
        guard hasDeferredExternalDefaultsSync, !isAdjustingSizeSlider else { return }
        if !isEditingText {
            hasDeferredExternalDefaultsSync = false
        }
        syncExternalDefaultsIfNeeded()
    }

    private func syncExternalDefaultsIfNeeded() {
        guard !isWritingDefaults else { return }
        if isAdjustingSizeSlider {
            hasDeferredExternalDefaultsSync = true
        } else {
            let persistedTool = AnnotationStyleDefaults.loadTool(defaults: defaults)
            if persistedTool != currentTool {
                isSyncingFromDefaults = true
                currentTool = persistedTool
                isSyncingFromDefaults = false
            }
        }
        var updated = AnnotationStyleState.load(for: currentTool, defaults: defaults, widthFallbacks: .standard)
        if isAdjustingSizeSlider {
            updated.lineWidth = style.lineWidth
        }
        if isEditingText {
            hasDeferredExternalDefaultsSync = true
            if currentTool == .text {
                updated.lineWidth = style.lineWidth
            }
            updated.textFillEnabled = style.textFillEnabled
            updated.textOutlineEnabled = style.textOutlineEnabled
            updated.textStrokeEnabled = style.textStrokeEnabled
        }
        if updated != style {
            withBatchUpdate(syncingDefaults: true) { style = updated }
        }
        let persistedPresets = AnnotationStylePreset.decodeList(AnnotationStyleDefaults.loadPresetsData(defaults: defaults))
        if persistedPresets != presets { presets = persistedPresets }
    }
}
