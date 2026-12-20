// App/Sources/AnnotationEditor/AnnotationCanvasView.swift
import SwiftUI
import AppKit
import AnnotationKit
import OCRKit
import Observation
import SharedKit

/// Describes a targeted, image-space invalidation emitted by SwiftUI editor
/// controls (e.g. selected-object style edits or Escape clearing selection)
/// so `AnnotationCanvasView.updateNSView` updates only the affected region
/// instead of marking both layers fully dirty.
struct AnnotationLocalInvalidation: Equatable {
    let token: Int
    let staticPrevious: CGRect?
    let staticCurrent: CGRect?
    let dynamicPrevious: CGRect?
    let dynamicCurrent: CGRect?
    let requiresFullStaticCanvas: Bool

    init(
        token: Int,
        staticPrevious: CGRect? = nil,
        staticCurrent: CGRect? = nil,
        dynamicPrevious: CGRect? = nil,
        dynamicCurrent: CGRect? = nil,
        requiresFullStaticCanvas: Bool = false
    ) {
        self.token = token
        self.staticPrevious = staticPrevious
        self.staticCurrent = staticCurrent
        self.dynamicPrevious = dynamicPrevious
        self.dynamicCurrent = dynamicCurrent
        self.requiresFullStaticCanvas = requiresFullStaticCanvas
    }
}

/// On-demand, cancellable, source-versioned OCR loader for smart highlighter
/// line snapping. Runs `.fast` OCR only when `.highlighter` is active (or
/// selected for the first time), caches results per source `CGImage` (including
/// empty results and across non-destructive crops), cancels on image swap or
/// window close, and discards stale completions whose version no longer matches.
@MainActor
@Observable
final class HighlighterTextRegionLoader {
    enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    typealias Recognizer = @Sendable (CGImage) async throws -> [CGRect]

    private(set) var textRegions: [CGRect] = []
    private(set) var state: LoadState = .idle
    private(set) var sourceVersion: Int = 0

    @ObservationIgnored private let recognizer: Recognizer
    @ObservationIgnored private var currentSourceID: ObjectIdentifier?
    @ObservationIgnored private var loadedSourceID: ObjectIdentifier?
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false

    init(recognizer: @escaping Recognizer = HighlighterTextRegionLoader.defaultRecognizer) {
        self.recognizer = recognizer
    }

    private static let defaultRecognizer: Recognizer = { image in
        let regions = try await OCRProcessFallback.recognize(
            image: image,
            level: .fast,
            detectURLs: false
        )
        return regions.map(\.boundingBox)
    }

    func markActive() {
        isClosed = false
    }

    /// Associates the loader with `image`. Replacing the source image (e.g.
    /// rotate/flip commit) cancels any in-flight OCR, increments `sourceVersion`,
    /// and clears stale regions. Binding the same `CGImage` instance (e.g.
    /// cancelling or applying a non-destructive crop) preserves cached regions.
    func bindSourceImage(_ image: CGImage) {
        let newID = ObjectIdentifier(image)
        guard currentSourceID != newID else { return }
        activeTask?.cancel()
        activeTask = nil
        sourceVersion += 1
        currentSourceID = newID
        loadedSourceID = nil
        textRegions = []
        state = .idle
    }

    /// Triggers `.fast` OCR only when `tool == .highlighter` and the current
    /// source image has not already been loaded or started loading.
    func loadIfNeeded(for image: CGImage, tool: AnnotationTool) {
        bindSourceImage(image)
        guard !isClosed, tool == .highlighter else { return }
        let targetSourceID = ObjectIdentifier(image)
        if loadedSourceID == targetSourceID, state == .loaded || state == .loading {
            return
        }

        state = .loading
        loadedSourceID = targetSourceID
        let expectedVersion = sourceVersion
        let recognize = recognizer
        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                try await recognize(image)
            }
            do {
                let regions = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard let self,
                      !Task.isCancelled,
                      !self.isClosed,
                      self.sourceVersion == expectedVersion,
                      self.currentSourceID == targetSourceID else {
                    return
                }
                self.textRegions = regions
                self.state = .loaded
                self.activeTask = nil
            } catch is CancellationError {
                guard let self, self.sourceVersion == expectedVersion else { return }
                if self.state == .loading {
                    self.state = .idle
                    self.loadedSourceID = nil
                }
                self.activeTask = nil
            } catch {
                guard let self,
                      !Task.isCancelled,
                      !self.isClosed,
                      self.sourceVersion == expectedVersion,
                      self.currentSourceID == targetSourceID else {
                    return
                }
                self.textRegions = []
                self.state = .failed
                self.activeTask = nil
            }
        }
    }

    func cancel() {
        isClosed = true
        activeTask?.cancel()
        activeTask = nil
        if state == .loading {
            state = .idle
            loadedSourceID = nil
        }
    }
}

struct AnnotationCanvasView: NSViewRepresentable {
    let document: AnnotationDocument
    let sourceImage: CGImage
    let currentTool: AnnotationTool
    let currentStyle: AnnotationKit.StrokeStyle
    let redactionMode: RedactionMode
    /// Font size for the text tool / active inline edit. Bound to the
    /// font-size slider in SwiftUI.
    let textFontSize: CGFloat
    let textFillColor: AnnotationColor?
    let textOutlineColor: AnnotationColor?
    let textGlyphStrokeColor: AnnotationColor?
    let zoomScale: CGFloat
    /// Top-left of the visible canvas in image coordinates; negative once annotations grow it past the image.
    var canvasOrigin: CGPoint = .zero
    /// Monotonic counter for genuine external full-canvas redraws (e.g. Undo/Redo).
    /// Callers that already invalidated locally inside `AnnotationCanvasNSView`
    /// should bump their own `editRevision` without bumping `refreshTrigger`.
    let refreshTrigger: Int
    var textRegions: [CGRect] = []
    var commitEditingTrigger: Int = 0
    var isInteractionDisabled: Bool = false
    /// Keeps the canvas backdrop clear and suppresses the gray/checkerboard layers
    /// when embedded over a frozen capture screenshot.
    var usesTransparentBackdrop: Bool = false
    var onDocumentChanged: (() -> Void)?
    var onSwitchToSelect: (() -> Void)?
    /// Called when the inline text editor appears. Passes the effective
    /// fontSize (existing object's size when re-editing, current slider
    /// value for a new edit). SwiftUI flips `isEditingText` and — for
    /// re-edits — syncs the size slider.
    var onTextEditingStarted: ((CGFloat, Bool, Bool, Bool) -> Void)?
    /// Called when the inline text editor commits / dismisses.
    var onTextEditingEnded: (() -> Void)?
    /// Called for each trackpad pinch step. Passes the per-event magnification
    /// delta and the focal location in canvas (flipped, top-left) coordinates.
    /// Optional — canvases that don't support gesture zoom simply leave it nil.
    var onMagnify: ((CGFloat, CGPoint) -> Void)?
    /// Called for each two-finger scroll / ⌘-scroll step, for canvases that
    /// route the gesture themselves. Optional — leave nil to keep the default
    /// hand-off to an enclosing scroll view.
    var onScroll: ((CanvasScrollEvent) -> Void)?
    /// Optional targeted local invalidation for external mutations (style edits,
    /// selection clear) without full-canvas redraw.
    var localInvalidation: AnnotationLocalInvalidation? = nil
    /// True while a toolbar slider is being scrubbed continuously.
    var isAdjustingStyle: Bool = false

    /// Tools that stay active after each annotation so the user can keep
    /// annotating without reaching back to the toolbar (issues #75, #417).
    /// All drawing tools — including text — stay active until the user picks
    /// another tool or presses Esc.
    static let stickyTools: Set<AnnotationTool> = [
        .arrow, .line, .rectangle, .ellipse, .text, .pixelate,
        .counter, .freehand, .highlighter, .spotlight
    ]

    func makeNSView(context: Context) -> AnnotationCanvasNSView {
        let view = AnnotationCanvasNSView()
        view.document = document
        view.syncGeometry(sourceImage: sourceImage, zoomScale: zoomScale, canvasOrigin: canvasOrigin)
        view.currentTool = currentTool
        view.currentStyle = currentStyle
        view.redactionMode = redactionMode
        view.currentTextFontSize = textFontSize
        view.currentTextFillColor = textFillColor
        view.currentTextOutlineColor = textOutlineColor
        view.currentTextGlyphStrokeColor = textGlyphStrokeColor
        view.textRegions = textRegions
        view.isInteractionDisabled = isInteractionDisabled
        view.usesTransparentBackdrop = usesTransparentBackdrop
        view.isAdjustingStyle = isAdjustingStyle
        view.onDocumentChanged = { onDocumentChanged?() }
        view.onObjectCreated = {
            if !Self.stickyTools.contains(currentTool) {
                onSwitchToSelect?()
            }
        }
        view.onTextEditingStarted = { fontSize, hasFill, hasOutline, hasStroke in
            onTextEditingStarted?(fontSize, hasFill, hasOutline, hasStroke)
        }
        view.onTextEditingEnded = { onTextEditingEnded?() }
        // Pass the optional through directly: a nil here must stay nil so the
        // NSView forwards pinch to an enclosing scroll view (main editor) instead
        // of swallowing it in a no-op wrapper.
        view.onMagnify = onMagnify
        view.onScroll = onScroll
        view.squareCenterLockShortcut = context.coordinator.settings.squareCenterLockShortcut
        context.coordinator.lastRefreshTrigger = refreshTrigger
        context.coordinator.lastLocalInvalidationToken = localInvalidation?.token ?? 0
        return view
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func updateNSView(_ nsView: AnnotationCanvasNSView, context: Context) {
        if nsView.document !== document {
            nsView.document = document
        }

        let geometryInvalidated = nsView.syncGeometry(
            sourceImage: sourceImage,
            zoomScale: zoomScale,
            canvasOrigin: canvasOrigin
        )

        let toolChanged = nsView.currentTool != currentTool
        if toolChanged {
            nsView.currentTool = currentTool
        }
        if nsView.currentStyle != currentStyle {
            nsView.currentStyle = currentStyle
        }
        if nsView.redactionMode != redactionMode {
            nsView.redactionMode = redactionMode
        }
        if nsView.currentTextFontSize != textFontSize {
            nsView.currentTextFontSize = textFontSize
        }
        if nsView.currentTextFillColor != textFillColor {
            nsView.currentTextFillColor = textFillColor
        }
        if nsView.currentTextOutlineColor != textOutlineColor {
            nsView.currentTextOutlineColor = textOutlineColor
        }
        if nsView.currentTextGlyphStrokeColor != textGlyphStrokeColor {
            nsView.currentTextGlyphStrokeColor = textGlyphStrokeColor
        }
        // OCR textRegions are only consulted on highlighter mouseDown; updating
        // them must never trigger static or dynamic layer repaints.
        if nsView.textRegions != textRegions {
            nsView.textRegions = textRegions
        }
        if nsView.isInteractionDisabled != isInteractionDisabled {
            nsView.isInteractionDisabled = isInteractionDisabled
        }
        if nsView.usesTransparentBackdrop != usesTransparentBackdrop {
            nsView.usesTransparentBackdrop = usesTransparentBackdrop
        }
        if nsView.isAdjustingStyle != isAdjustingStyle {
            nsView.isAdjustingStyle = isAdjustingStyle
        }

        nsView.onDocumentChanged = { onDocumentChanged?() }
        nsView.onObjectCreated = {
            if !Self.stickyTools.contains(currentTool) {
                onSwitchToSelect?()
            }
        }
        nsView.onTextEditingStarted = { fontSize, hasFill, hasOutline, hasStroke in
            onTextEditingStarted?(fontSize, hasFill, hasOutline, hasStroke)
        }
        nsView.onTextEditingEnded = { onTextEditingEnded?() }
        nsView.onMagnify = onMagnify
        nsView.onScroll = onScroll
        let shortcut = context.coordinator.settings.squareCenterLockShortcut
        if nsView.squareCenterLockShortcut != shortcut {
            nsView.squareCenterLockShortcut = shortcut
        }

        if context.coordinator.lastCommitEditingTrigger != commitEditingTrigger {
            context.coordinator.lastCommitEditingTrigger = commitEditingTrigger
            nsView.commitTextEditingIfNeeded()
        }

        let externalRefreshChanged = context.coordinator.lastRefreshTrigger != refreshTrigger
        if externalRefreshChanged {
            context.coordinator.lastRefreshTrigger = refreshTrigger
        }

        let localChanged: Bool
        if let localInvalidation,
           localInvalidation.token != context.coordinator.lastLocalInvalidationToken {
            context.coordinator.lastLocalInvalidationToken = localInvalidation.token
            localChanged = true
        } else {
            localChanged = false
        }

        if !geometryInvalidated {
            if externalRefreshChanged {
                nsView.invalidateFullCanvas()
            } else if localChanged, let localInvalidation {
                nsView.applyLocalInvalidation(localInvalidation)
            }
        }

        if toolChanged {
            nsView.window?.invalidateCursorRects(for: nsView)
        }
    }

    final class Coordinator {
        let settings = AppSettings()
        var lastCommitEditingTrigger = 0
        var lastRefreshTrigger = 0
        var lastLocalInvalidationToken = 0
    }
}
