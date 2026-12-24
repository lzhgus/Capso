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
    /// First sequence token merged into this coalesced batch. When equal to
    /// `previousToken + 1` (or less), every intermediate invalidation was
    /// preserved in the dirty-rect union; when greater, a caller overwrote
    /// an unconsumed invalidation and `AnnotationCanvasView` falls back to a
    /// full-canvas redraw.
    let firstToken: Int
    let staticPrevious: CGRect?
    let staticCurrent: CGRect?
    let dynamicPrevious: CGRect?
    let dynamicCurrent: CGRect?
    let requiresFullStaticCanvas: Bool
    let requiresFullDynamicCanvas: Bool

    init(
        token: Int,
        firstToken: Int? = nil,
        staticPrevious: CGRect? = nil,
        staticCurrent: CGRect? = nil,
        dynamicPrevious: CGRect? = nil,
        dynamicCurrent: CGRect? = nil,
        requiresFullStaticCanvas: Bool = false,
        requiresFullDynamicCanvas: Bool = false
    ) {
        self.token = token
        self.firstToken = firstToken ?? token
        self.staticPrevious = staticPrevious
        self.staticCurrent = staticCurrent
        self.dynamicPrevious = dynamicPrevious
        self.dynamicCurrent = dynamicCurrent
        self.requiresFullStaticCanvas = requiresFullStaticCanvas
        self.requiresFullDynamicCanvas = requiresFullDynamicCanvas
    }

    func merged(with next: AnnotationLocalInvalidation) -> AnnotationLocalInvalidation {
        AnnotationLocalInvalidation(
            token: next.token,
            firstToken: min(firstToken, next.firstToken),
            staticPrevious: Self.unionRect(staticPrevious, next.staticPrevious),
            staticCurrent: Self.unionRect(staticCurrent, next.staticCurrent),
            dynamicPrevious: Self.unionRect(dynamicPrevious, next.dynamicPrevious),
            dynamicCurrent: Self.unionRect(dynamicCurrent, next.dynamicCurrent),
            requiresFullStaticCanvas: requiresFullStaticCanvas || next.requiresFullStaticCanvas,
            requiresFullDynamicCanvas: requiresFullDynamicCanvas || next.requiresFullDynamicCanvas
        )
    }

    private static func unionRect(_ lhs: CGRect?, _ rhs: CGRect?) -> CGRect? {
        switch (lhs, rhs) {
        case (nil, nil):
            return nil
        case let (rect?, nil), let (nil, rect?):
            return rect.isNull ? nil : rect
        case let (a?, b?):
            if a.isNull { return b.isNull ? nil : b }
            if b.isNull { return a }
            return a.union(b)
        }
    }
}

/// Coalesces multiple same-frame local invalidations emitted before
/// `AnnotationCanvasView.updateNSView` runs (for example, applying a preset
/// that triggers `.onChange` for color, fill, and lineWidth in one turn) so
/// earlier dirty rects are never overwritten before repainting.
@MainActor
final class AnnotationInvalidationMailbox {
    private var nextToken = 0
    private var lastConsumedToken = 0
    private var pending: AnnotationLocalInvalidation?

    func enqueue(
        staticPrevious: CGRect? = nil,
        staticCurrent: CGRect? = nil,
        dynamicPrevious: CGRect? = nil,
        dynamicCurrent: CGRect? = nil,
        requiresFullStaticCanvas: Bool = false,
        requiresFullDynamicCanvas: Bool = false
    ) -> AnnotationLocalInvalidation {
        nextToken += 1
        let incoming = AnnotationLocalInvalidation(
            token: nextToken,
            firstToken: nextToken,
            staticPrevious: staticPrevious,
            staticCurrent: staticCurrent,
            dynamicPrevious: dynamicPrevious,
            dynamicCurrent: dynamicCurrent,
            requiresFullStaticCanvas: requiresFullStaticCanvas,
            requiresFullDynamicCanvas: requiresFullDynamicCanvas
        )
        if let existing = pending, existing.token > lastConsumedToken {
            let merged = existing.merged(with: incoming)
            pending = merged
            return merged
        }
        pending = incoming
        return incoming
    }

    func markConsumed(upTo token: Int) {
        guard token > lastConsumedToken else { return }
        lastConsumedToken = token
        if let existing = pending, existing.token <= lastConsumedToken {
            pending = nil
        }
    }
}

/// On-demand, cancellable, source-versioned OCR loader for smart highlighter
/// line snapping. Runs `.fast` OCR only when `.highlighter` is active (or
/// selected for the first time), caches results per source `CGImage` (including
/// empty results and across non-destructive crops), cancels on image swap or
/// window close, and discards stale completions whose request ID or source
/// version no longer matches.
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

    private(set) var textRegions: [CGRect] = [] {
        didSet {
            if textRegions != oldValue {
                onRegionsChanged?(textRegions)
            }
        }
    }
    private(set) var state: LoadState = .idle
    private(set) var sourceVersion: Int = 0
    @ObservationIgnored var onRegionsChanged: (([CGRect]) -> Void)?

    @ObservationIgnored private let recognizer: Recognizer
    /// Strong reference to the active source `CGImage` (cleared on `cancel()`)
    /// so pointer identity (`===`) can never suffer heap-address reuse ABA.
    @ObservationIgnored private var currentSourceImage: CGImage?
    @ObservationIgnored private var loadedSourceVersion: Int?
    @ObservationIgnored private var nextRequestID: UInt64 = 0
    @ObservationIgnored private var activeRequestID: UInt64?
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false

    internal var hasActiveTask: Bool { activeTask != nil }
    internal var currentRequestID: UInt64? { activeRequestID }
    internal var retainsSourceImage: Bool { currentSourceImage != nil }

    init(recognizer: @escaping Recognizer = HighlighterTextRegionLoader.defaultRecognizer) {
        self.recognizer = recognizer
    }

    static let defaultRecognizer: Recognizer = { image in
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
        guard currentSourceImage !== image else { return }
        activeTask?.cancel()
        activeTask = nil
        activeRequestID = nil
        sourceVersion += 1
        currentSourceImage = image
        loadedSourceVersion = nil
        textRegions = []
        state = .idle
    }

    /// Triggers `.fast` OCR only when `tool == .highlighter` and the current
    /// source image has not already been loaded or started loading. Switching
    /// away from `.highlighter` while a load is still in flight cancels it
    /// without discarding already-cached results.
    func loadIfNeeded(for image: CGImage, tool: AnnotationTool) {
        bindSourceImage(image)
        guard !isClosed else { return }
        guard tool == .highlighter else {
            if state == .loading {
                activeTask?.cancel()
                activeTask = nil
                activeRequestID = nil
                state = .idle
            }
            return
        }
        if state == .loaded, loadedSourceVersion == sourceVersion {
            return
        }
        if state == .loading, activeRequestID != nil {
            return
        }

        state = .loading
        let expectedVersion = sourceVersion
        nextRequestID += 1
        let requestID = nextRequestID
        activeRequestID = requestID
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
                      self.activeRequestID == requestID,
                      self.sourceVersion == expectedVersion,
                      self.currentSourceImage === image else {
                    return
                }
                self.textRegions = regions
                self.state = .loaded
                self.loadedSourceVersion = expectedVersion
                self.activeTask = nil
                self.activeRequestID = nil
            } catch is CancellationError {
                guard let self,
                      self.activeRequestID == requestID,
                      self.sourceVersion == expectedVersion else {
                    return
                }
                if self.state == .loading {
                    self.state = .idle
                }
                self.activeTask = nil
                self.activeRequestID = nil
            } catch {
                guard let self,
                      !Task.isCancelled,
                      !self.isClosed,
                      self.activeRequestID == requestID,
                      self.sourceVersion == expectedVersion,
                      self.currentSourceImage === image else {
                    return
                }
                self.textRegions = []
                self.state = .failed
                self.loadedSourceVersion = nil
                self.activeTask = nil
                self.activeRequestID = nil
            }
        }
    }

    func cancel() {
        isClosed = true
        activeTask?.cancel()
        activeTask = nil
        activeRequestID = nil
        sourceVersion += 1
        currentSourceImage = nil
        loadedSourceVersion = nil
        textRegions = []
        state = .idle
    }
}

struct AnnotationCanvasView: NSViewRepresentable {
    let document: AnnotationDocument
    let sourceImage: CGImage
    let currentTool: AnnotationTool
    let currentStyle: AnnotationKit.StrokeStyle
    let redactionMode: RedactionMode
    let loupeMagnification: CGFloat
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
    /// Optional mailbox notified once `updateNSView` consumes `localInvalidation`
    /// so subsequent edits start a fresh dirty-rect batch.
    var invalidationMailbox: AnnotationInvalidationMailbox? = nil
    /// True while a toolbar slider is being scrubbed continuously.
    var isAdjustingStyle: Bool = false

    /// Tools that stay active after each annotation so the user can keep
    /// annotating without reaching back to the toolbar (issues #75, #417).
    /// All drawing tools — including text — stay active until the user picks
    /// another tool or presses Esc.
    static let stickyTools: Set<AnnotationTool> = [
        .arrow, .line, .rectangle, .ellipse, .text, .pixelate,
        .counter, .freehand, .highlighter, .spotlight, .loupe
    ]

    func makeNSView(context: Context) -> AnnotationCanvasNSView {
        let view = AnnotationCanvasNSView()
        view.document = document
        view.syncGeometry(sourceImage: sourceImage, zoomScale: zoomScale, canvasOrigin: canvasOrigin)
        view.currentTool = currentTool
        view.currentStyle = currentStyle
        view.redactionMode = redactionMode
        view.loupeMagnification = loupeMagnification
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
        view.squareCenterLockShortcut = context.coordinator.squareCenterLockShortcut
        context.coordinator.lastRefreshTrigger = refreshTrigger
        if let localInvalidation {
            context.coordinator.lastLocalInvalidationToken = localInvalidation.token
            invalidationMailbox?.markConsumed(upTo: localInvalidation.token)
        } else {
            context.coordinator.lastLocalInvalidationToken = 0
        }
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
        if nsView.loupeMagnification != loupeMagnification {
            nsView.loupeMagnification = loupeMagnification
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
        let shortcut = context.coordinator.squareCenterLockShortcut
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

        let previousLocalToken = context.coordinator.lastLocalInvalidationToken
        let localChanged: Bool
        let skippedUnmergedLocalInvalidation: Bool
        if let localInvalidation,
           localInvalidation.token != previousLocalToken {
            skippedUnmergedLocalInvalidation = localInvalidation.firstToken > previousLocalToken + 1
            context.coordinator.lastLocalInvalidationToken = localInvalidation.token
            localChanged = true
        } else {
            skippedUnmergedLocalInvalidation = false
            localChanged = false
        }

        if !geometryInvalidated {
            if externalRefreshChanged {
                nsView.invalidateFullCanvas()
            } else if localChanged, let localInvalidation {
                if skippedUnmergedLocalInvalidation {
                    nsView.invalidateFullCanvas()
                } else {
                    nsView.applyLocalInvalidation(localInvalidation)
                }
            }
        }

        if let localInvalidation {
            invalidationMailbox?.markConsumed(upTo: localInvalidation.token)
        }

        if toolChanged {
            nsView.window?.invalidateCursorRects(for: nsView)
        }
    }

    @MainActor
    final class Coordinator {
        private let settings = AppSettings()
        private(set) var squareCenterLockShortcut: SquareCenterLockShortcut
        private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?
        var lastCommitEditingTrigger = 0
        var lastRefreshTrigger = 0
        var lastLocalInvalidationToken = 0

        init() {
            self.squareCenterLockShortcut = settings.squareCenterLockShortcut
            defaultsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let updated = self.settings.squareCenterLockShortcut
                    if self.squareCenterLockShortcut != updated {
                        self.squareCenterLockShortcut = updated
                    }
                }
            }
        }

        deinit {
            if let defaultsObserver {
                NotificationCenter.default.removeObserver(defaultsObserver)
            }
        }
    }
}

extension AnnotationCanvasView {
    @MainActor
    init(
        session: AnnotationToolSession,
        sourceImage: CGImage,
        zoomScale: CGFloat,
        canvasOrigin: CGPoint = .zero,
        isInteractionDisabled: Bool = false,
        usesTransparentBackdrop: Bool = false,
        onMagnify: ((CGFloat, CGPoint) -> Void)? = nil,
        onScroll: ((CanvasScrollEvent) -> Void)? = nil
    ) {
        self.init(
            document: session.document,
            sourceImage: sourceImage,
            currentTool: session.currentTool,
            currentStyle: session.currentStyle,
            redactionMode: session.style.redactionMode,
            loupeMagnification: session.style.loupeMagnification,
            textFontSize: session.effectiveTextFontSize,
            textFillColor: session.style.textFillColor,
            textOutlineColor: session.style.textOutlineColor,
            textGlyphStrokeColor: session.style.textGlyphStrokeColor,
            zoomScale: zoomScale,
            canvasOrigin: canvasOrigin,
            refreshTrigger: session.externalRedrawRevision,
            textRegions: session.ocrLoader.textRegions,
            commitEditingTrigger: session.commitEditingTrigger,
            isInteractionDisabled: isInteractionDisabled,
            usesTransparentBackdrop: usesTransparentBackdrop,
            onDocumentChanged: { session.handleDocumentChanged() },
            onSwitchToSelect: { session.switchToSelectTool() },
            onTextEditingStarted: { fontSize, hasFill, hasOutline, hasStroke in
                session.handleTextEditingStarted(
                    fontSize: fontSize,
                    hasFill: hasFill,
                    hasOutline: hasOutline,
                    hasStroke: hasStroke
                )
            },
            onTextEditingEnded: { session.handleTextEditingEnded() },
            onMagnify: onMagnify,
            onScroll: onScroll,
            localInvalidation: session.localInvalidation,
            invalidationMailbox: session.invalidationMailbox,
            isAdjustingStyle: session.isAdjustingSizeSlider
        )
    }
}
