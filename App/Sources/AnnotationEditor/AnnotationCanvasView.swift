// App/Sources/AnnotationEditor/AnnotationCanvasView.swift
import SwiftUI
import AppKit
import AnnotationKit
import SharedKit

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
        view.sourceImage = sourceImage
        view.currentTool = currentTool
        view.currentStyle = currentStyle
        view.redactionMode = redactionMode
        view.currentTextFontSize = textFontSize
        view.currentTextFillColor = textFillColor
        view.currentTextOutlineColor = textOutlineColor
        view.currentTextGlyphStrokeColor = textGlyphStrokeColor
        view.zoomScale = zoomScale
        view.canvasOrigin = canvasOrigin
        view.textRegions = textRegions
        view.isInteractionDisabled = isInteractionDisabled
        view.usesTransparentBackdrop = usesTransparentBackdrop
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
        return view
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func updateNSView(_ nsView: AnnotationCanvasNSView, context: Context) {
        let toolChanged = nsView.currentTool != currentTool
        let needsRedraw =
            nsView.sourceImage !== sourceImage ||
            toolChanged ||
            nsView.currentStyle != currentStyle ||
            nsView.redactionMode != redactionMode ||
            nsView.currentTextFontSize != textFontSize ||
            nsView.currentTextFillColor != textFillColor ||
            nsView.currentTextOutlineColor != textOutlineColor ||
            nsView.currentTextGlyphStrokeColor != textGlyphStrokeColor ||
            nsView.zoomScale != zoomScale ||
            nsView.canvasOrigin != canvasOrigin ||
            nsView.textRegions != textRegions ||
            context.coordinator.lastRefreshTrigger != refreshTrigger

        nsView.sourceImage = sourceImage
        nsView.currentTool = currentTool
        nsView.currentStyle = currentStyle
        nsView.redactionMode = redactionMode
        nsView.currentTextFontSize = textFontSize
        nsView.currentTextFillColor = textFillColor
        nsView.currentTextOutlineColor = textOutlineColor
        nsView.currentTextGlyphStrokeColor = textGlyphStrokeColor
        nsView.zoomScale = zoomScale
        nsView.canvasOrigin = canvasOrigin
        nsView.textRegions = textRegions
        nsView.isInteractionDisabled = isInteractionDisabled
        nsView.usesTransparentBackdrop = usesTransparentBackdrop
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
        nsView.squareCenterLockShortcut = context.coordinator.settings.squareCenterLockShortcut
        if context.coordinator.lastCommitEditingTrigger != commitEditingTrigger {
            context.coordinator.lastCommitEditingTrigger = commitEditingTrigger
            nsView.commitTextEditingIfNeeded()
        }
        context.coordinator.lastRefreshTrigger = refreshTrigger
        if needsRedraw {
            nsView.needsDisplay = true
        }
        if toolChanged {
            nsView.window?.invalidateCursorRects(for: nsView)
        }
    }

    final class Coordinator {
        let settings = AppSettings()
        var lastCommitEditingTrigger = 0
        var lastRefreshTrigger = 0
    }
}
