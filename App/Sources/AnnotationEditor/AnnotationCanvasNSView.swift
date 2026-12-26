// App/Sources/AnnotationEditor/AnnotationCanvasNSView.swift
import AppKit
import CoreGraphics
import AnnotationKit
import SharedKit

/// Which visible handle is being dragged for resize or path adjustment.
private enum ResizeHandle {
    case topLeft, topRight, bottomLeft, bottomRight
    case pathStart, pathEnd, pathControl
    case counterTip

    var textResizeHandle: TextResizeHandle? {
        switch self {
        case .topLeft:
            .topLeft
        case .topRight:
            .topRight
        case .bottomLeft:
            .bottomLeft
        case .bottomRight:
            .bottomRight
        case .pathStart, .pathEnd, .pathControl, .counterTip:
            nil
        }
    }
}

private enum SelectionAction {
    case delete
    case incrementCounter
    case decrementCounter
}

/// The parts of a scroll `NSEvent` a canvas owner needs to route the gesture
/// itself. Used by surfaces with no enclosing `NSScrollView` (the inline
/// editor), which have to implement pan / ⌘-scroll zoom on their own.
struct CanvasScrollEvent {
    let deltaX: CGFloat
    let deltaY: CGFloat
    /// Pointer location in the canvas's flipped, top-left coordinates.
    let locationInView: CGPoint
    let commandHeld: Bool
    let isMomentum: Bool
    let hasPreciseDeltas: Bool
}

private protocol PathEditableAnnotation: AnnotationObject {
    var start: CGPoint { get set }
    var end: CGPoint { get set }
    var controlPoint: CGPoint? { get set }
}

extension LineObject: PathEditableAnnotation {}
extension ArrowObject: PathEditableAnnotation {}

extension NSView {
    func firstSubview<T: NSView>(of type: T.Type) -> T? {
        if let view = self as? T {
            return view
        }
        for subview in subviews {
            if let match = subview.firstSubview(of: type) {
                return match
            }
        }
        return nil
    }
}

extension NSWindow {
    func routeAnnotationClipboardShortcutToCanvas(_ event: NSEvent) -> Bool {
        guard !(firstResponder is NSTextView),
              !(firstResponder is NSTextField),
              !(firstResponder is NSComboBox),
              let canvas = contentView?.firstSubview(of: AnnotationCanvasNSView.self) else {
            return false
        }
        return canvas.performAnnotationClipboardShortcut(with: event)
    }

    /// Keeps ⌘Z / ⇧⌘Z inside a focused text view so the toolbar's undo
    /// shortcut does not undo an annotation while the user is typing.
    func routeUndoShortcutToTextEditing(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.keyCode == 6,
              let undoManager = (firstResponder as? NSTextView)?.undoManager else {
            return false
        }
        switch event.modifierFlags.intersection([.command, .shift, .option, .control]) {
        case .command:
            if undoManager.canUndo { undoManager.undo() }
        case [.command, .shift]:
            if undoManager.canRedo { undoManager.redo() }
        default:
            return false
        }
        return true
    }
}

@MainActor
final class AnnotationCanvasNSView: NSView {
    var document: AnnotationDocument?
    var annotationClipboard = AnnotationClipboard.shared
    var sourceImage: CGImage?
    var currentTool: AnnotationTool = .select
    var currentStyle: StrokeStyle = StrokeStyle() {
        didSet { syncEditorStyle() }
    }
    var redactionMode: RedactionMode = .pixelate
    /// Magnification of newly drawn loupes.
    var loupeMagnification = LoupeObject.defaultMagnification
    /// Font size used for newly created TextObjects and propagated live to
    /// the inline editor. Pushed from SwiftUI by AnnotationCanvasView.
    var currentTextFontSize: CGFloat = 48 {
        didSet { textEditor?.fontSize = currentTextFontSize }
    }
    /// Optional text effects for newly created text and active inline edits.
    var currentTextFillColor: AnnotationColor? {
        didSet {
            textEditor?.fillColor = currentTextFillColor?.nsColor.withAlphaComponent(0.5)
            needsDisplay = true
        }
    }
    var currentTextOutlineColor: AnnotationColor? {
        didSet {
            textEditor?.boxOutlineColor = currentTextOutlineColor?.nsColor
            needsDisplay = true
        }
    }
    var currentTextGlyphStrokeColor: AnnotationColor? {
        didSet {
            textEditor?.glyphStrokeColor = currentTextGlyphStrokeColor?.nsColor
            needsDisplay = true
        }
    }
    var onDocumentChanged: (() -> Void)?
    var onObjectCreated: (() -> Void)?
    /// Fired when an inline text edit begins. Passes the effective fontSize
    /// and text effect states, so SwiftUI can sync toolbar state.
    var onTextEditingStarted: ((CGFloat, Bool, Bool, Bool) -> Void)?
    /// Fired on commit / cancel.
    var onTextEditingEnded: (() -> Void)?
    /// Fired for each trackpad pinch step. Passes the per-event magnification
    /// delta and the focal location in this view's (flipped, top-left) coords.
    /// Optional: when nil, `magnify(with:)` forwards to `super` so consumers that
    /// don't opt in (the main editor's scroll container, the all-in-one overlay)
    /// are unaffected.
    var onMagnify: ((_ magnification: CGFloat, _ locationInView: CGPoint) -> Void)?
    /// Fired for each two-finger scroll / ⌘-scroll step. Owners that supply this
    /// route the gesture themselves (pan vs zoom) via `CanvasScrollGesture`.
    /// Optional: when nil, `scrollWheel(with:)` hands off to an enclosing scroll
    /// view as before, so the main editor and the all-in-one overlay are
    /// unaffected.
    var onScroll: ((CanvasScrollEvent) -> Void)?

    var isEditingText: Bool { textEditor != nil }

    func commitTextEditingIfNeeded() {
        commitTextEditing()
    }

    var zoomScale: CGFloat = 1.0 {
        didSet {
            updateBoundsOrigin()
            guard zoomScale != oldValue, let editor = textEditor else { return }
            editor.zoomScale = zoomScale
            repositionEditor()
        }
    }

    private var dragStart: CGPoint?
    private var dragCurrent: CGPoint?
    /// Whether Shift is held, constraining the creation drag: box tools lock to
    /// 1:1 and line tools snap to 45°. Seeded on mouse down so a Shift press
    /// that precedes the drag is honored.
    private var squareLock = false
    /// Whether the configurable extra key (default C) is held.
    private var centerLockKeyHeld = false
    /// Extra key that, with Shift, grows a constrained creation from the click.
    var squareCenterLockShortcut = SquareCenterLockShortcut.default
    var isCenterLockKeyPressed: (SquareCenterLockShortcut) -> Bool = { $0.isHardwareKeyPressed }
    private var isDragging = false
    private var dragObjectID: ObjectID?
    private enum CopyDrag { case pending, dragging }
    private var copyDrag: CopyDrag?
    private var activeResizeHandle: ResizeHandle?
    private var resizeOriginalBounds: CGRect?
    private var resizeOriginalFreehandPoints: [CGPoint]?
    private var resizeOriginalEndpoints: (start: CGPoint, end: CGPoint)?
    private var resizeOriginalLineControlPoint: CGPoint?
    /// Original fontSize captured when a TextObject resize drag begins.
    /// Text uses intrinsic sizing (bounds derived from fontSize), so we scale
    /// fontSize from this original value — not the live one, which drifts each tick.
    private var resizeOriginalTextFontSize: CGFloat?
    private var activeFreehand: FreehandObject?
    /// Cached text regions from OCR for smart highlighter snapping.
    var textRegions: [CGRect] = []
    /// When the highlighter starts on a text line, stores the line's
    /// bounding box so the stroke is constrained to a horizontal band.
    private var highlighterSnapRect: CGRect?

    // MARK: - Inline text editing state

    /// The currently-visible inline editor, if any.
    private var textEditor: AnnotationTextEditor?
    /// When re-editing an existing TextObject (double-click), holds it so we
    /// can mutate it on commit rather than creating a new object.
    private var editingOriginalObject: TextObject?
    private var isResizingTextEditor = false
    private var textEditorResizeHandle: ResizeHandle?
    private var textEditorResizeStart: CGPoint?
    private var textEditorOriginalBounds: CGRect?

    private let handleRadius: CGFloat = 5  // in image coords (adjusted by zoom in drawing)

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Ensure we become first responder when added to a window so that
    // keyDown events (e.g. Delete to remove selected annotation) are delivered.
    // Without this, the NSView hosted inside SwiftUI's NSHostingView never
    // receives key events and the system just beeps.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    // Trackpad pinch. Two-finger magnify is a distinct event stream from the
    // one-finger mouse drags used for drawing, so this never interferes with
    // annotation creation. Forwarded to the owner (which applies focal-point
    // zoom); when no owner opts in we defer to the default responder-chain
    // behavior so an enclosing scroll view can handle it instead.
    override func magnify(with event: NSEvent) {
        guard let onMagnify else {
            // No gesture owner (main editor / all-in-one overlay). Hand off to an
            // enclosing scroll view when there is one — the responder chain does
            // not reliably forward `magnify` up through the SwiftUI hosting views,
            // so without this an over-image pinch is swallowed.
            if let scrollView = enclosingScrollView {
                scrollView.magnify(with: event)
            } else {
                super.magnify(with: event)
            }
            return
        }
        let location = convert(event.locationInWindow, from: nil)
        onMagnify(event.magnification, location)
    }

    // Two-finger scroll (pan) and ⌘-scroll (zoom). Like `magnify`, the SwiftUI
    // hosting views don't reliably forward `scrollWheel` up the responder chain,
    // so an over-image two-finger drag never reaches the enclosing scroll view.
    // Hand it off explicitly so panning works over the image, not just the
    // margins. The canvas itself has no use for scroll events.
    override func scrollWheel(with event: NSEvent) {
        // An owner that routes the gesture itself (the inline editor, which has
        // no scroll view to fall back on) gets it first.
        if let onScroll {
            onScroll(CanvasScrollEvent(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                locationInView: convert(event.locationInWindow, from: nil),
                commandHeld: event.modifierFlags.contains(.command),
                isMomentum: event.momentumPhase != [],
                hasPreciseDeltas: event.hasPreciseScrollingDeltas
            ))
            return
        }
        if let scrollView = enclosingScrollView {
            scrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    var canvasOrigin: CGPoint = .zero {
        didSet { updateBoundsOrigin() }
    }

    /// Shifting the bounds keeps view coordinates equal to image coordinates × zoom,
    /// so a canvas grown past the image's top-left needs no other conversions.
    private func updateBoundsOrigin() {
        let origin = CGPoint(x: canvasOrigin.x * zoomScale, y: canvasOrigin.y * zoomScale)
        guard bounds.origin != origin else { return }
        setBoundsOrigin(origin)
        needsDisplay = true
    }

    private func toImagePoint(_ viewPoint: CGPoint) -> CGPoint {
        CGPoint(x: viewPoint.x / zoomScale, y: viewPoint.y / zoomScale)
    }

    private func nextCounterNumber() -> Int {
        guard let doc = document else { return 1 }
        let maxNumber = doc.objects
            .compactMap { ($0 as? CounterObject)?.number }
            .max() ?? 0
        return maxNumber + 1
    }

    // MARK: - Handle Hit Testing

    private func handleHitTest(point: CGPoint, object: any AnnotationObject) -> ResizeHandle? {
        if let counter = object as? CounterObject,
           let handle = counterHandleHitTest(point: point, counter: counter) {
            return handle
        }

        if let pathObject = object as? any PathEditableAnnotation {
            return pathHandleHitTest(point: point, object: pathObject)
        }

        let r = max(10 / max(zoomScale, 0.1), handleRadius + 4)
        for (handle, corner) in selectionHandleCenters(for: object) {
            if hypot(point.x - corner.x, point.y - corner.y) <= r {
                return handle
            }
        }
        return nil
    }

    private func counterHandleHitTest(point: CGPoint, counter: CounterObject) -> ResizeHandle? {
        let r = max(10 / max(zoomScale, 0.1), handleRadius + 4)
        let center = counterTipHandleCenter(for: counter)
        if hypot(point.x - center.x, point.y - center.y) <= r {
            return .counterTip
        }
        return nil
    }

    private func pathHandleHitTest(point: CGPoint, object: any PathEditableAnnotation) -> ResizeHandle? {
        let r = max(10 / max(zoomScale, 0.1), handleRadius + 4)
        for (handle, center) in pathHandleCenters(for: object) {
            if hypot(point.x - center.x, point.y - center.y) <= r {
                return handle
            }
        }
        return nil
    }

    // MARK: - Cursor Management

    override func hitTest(_ point: NSPoint) -> NSView? {
        if liveTextHandleHitTest(pointInView: point) != nil {
            return self
        }
        return super.hitTest(point)
    }

    override func resetCursorRects() {
        discardCursorRects()
        let cursor: NSCursor = currentTool == .select ? .arrow : .crosshair
        addCursorRect(visibleRect, cursor: cursor)
    }

    private func optionOnly(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.intersection([.command, .shift, .option, .control]) == .option
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isDragging else { return }
        updateCursor(at: convert(event.locationInWindow, from: nil), flags: event.modifierFlags)
    }

    private func updateCursor(at pointInView: CGPoint, flags: NSEvent.ModifierFlags) {
        // Mouse-moved events can still reach this first-responder canvas while
        // the pointer is over SwiftUI toolbar controls. Do not let the canvas
        // leak its drawing cursor into non-canvas chrome.
        guard bounds.contains(pointInView) else {
            NSCursor.arrow.set()
            return
        }

        if let handle = liveTextHandleHitTest(pointInView: pointInView) {
            cursorForHandle(handle).set()
            return
        }

        let point = toImagePoint(pointInView)
        guard let doc = document else { return }

        if let selected = doc.selectedObject {
            if let handle = handleHitTest(point: point, object: selected) {
                cursorForHandle(handle).set()
                return
            }
            if currentTool == .select, let counter = selected as? CounterObject,
               counterSelectionAction(at: point, counter: counter) != nil {
                NSCursor.arrow.set()
                return
            }
        }

        if currentTool == .select, doc.objectAt(point: point) != nil {
            let copy = !isEditingText && visibleRect.contains(pointInView) && optionOnly(flags)
            (copy ? NSCursor.dragCopy : NSCursor.openHand).set()
        } else if currentTool == .select {
            NSCursor.arrow.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard copyDrag == nil else { return }
        NSCursor.arrow.set()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil
        ))
    }

    private func cursorForHandle(_ handle: ResizeHandle) -> NSCursor {
        let symbolName: String
        switch handle {
        case .pathStart, .pathEnd, .pathControl, .counterTip:
            return NSCursor.openHand
        case .topLeft, .bottomRight:
            // ↖↘ diagonal
            symbolName = "arrow.up.left.and.arrow.down.right"
        case .topRight, .bottomLeft:
            // ↗↙ diagonal
            symbolName = "arrow.up.right.and.arrow.down.left"
        }
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium)) {
            return NSCursor(image: img, hotSpot: NSPoint(x: 8, y: 8))
        }
        return NSCursor.crosshair
    }

    // MARK: - Drawing

    /// Checkerboard for the transparent area a grown canvas adds around the image.
    private func drawTransparencyChecker(ctx: CGContext, outside imageRect: CGRect, dirtyRect: CGRect) {
        let area = bounds.intersection(dirtyRect)
        guard !imageRect.contains(area) else { return }
        let tile: CGFloat = 8
        ctx.saveGState()
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(area)
        ctx.setFillColor(CGColor(gray: 0.85, alpha: 1))
        var y = (area.minY / tile).rounded(.down) * tile
        while y < area.maxY {
            var x = (area.minX / tile).rounded(.down) * tile
            if Int((x + y) / tile) % 2 != 0 { x += tile }
            while x < area.maxX {
                ctx.addRect(CGRect(x: x, y: y, width: tile, height: tile))
                x += tile * 2
            }
            y += tile
        }
        ctx.fillPath()
        ctx.restoreGState()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
        ctx.fill(bounds)
        if let img = sourceImage {
            drawTransparencyChecker(ctx: ctx, outside: CGRect(x: 0, y: 0, width: CGFloat(img.width) * zoomScale, height: CGFloat(img.height) * zoomScale), dirtyRect: dirtyRect)
        }

        ctx.saveGState()
        ctx.scaleBy(x: zoomScale, y: zoomScale)

        if let img = sourceImage {
            let imgW = CGFloat(img.width)
            let imgH = CGFloat(img.height)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: imgH)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: imgW, height: imgH))
            ctx.restoreGState()
        }

        if let doc = document {
            if let img = sourceImage {
                SpotlightObject.renderDim(
                    for: doc.objects,
                    canvas: CGRect(origin: canvasOrigin, size: CGSize(width: bounds.width / zoomScale, height: bounds.height / zoomScale))
                        .union(CGRect(x: 0, y: 0, width: img.width, height: img.height)),
                    in: ctx
                )
            }
            // While a TextObject is being re-edited inline, hide it from
            // the canvas render so we don't double-draw the text under
            // the live editor.
            var visibleObjects = doc.objects.filter { object in
                editingOriginalObject.map { $0 !== object } ?? true
            }
            if let previewLoupe { visibleObjects.append(previewLoupe) }
            AnnotationRenderer.drawObjects(visibleObjects, sourceImage: sourceImage, in: ctx)

            if let freehand = activeFreehand {
                freehand.render(in: ctx)
            }

            if let selected = doc.selectedObject {
                if let text = selected as? TextObject, text === editingOriginalObject {
                    // The live inline editor draws matching selection chrome below.
                } else if let counter = selected as? CounterObject {
                    drawCounterSelectionChrome(ctx: ctx, counter: counter)
                } else if let pathObject = selected as? any PathEditableAnnotation {
                    drawPathSelectionHandles(ctx: ctx, object: pathObject)
                } else {
                    drawSelectionHandles(ctx: ctx, object: selected)
                }
            }

            if let drag = previewDrag,
               isDragging, activeResizeHandle == nil,
               currentTool != .select, currentTool != .freehand, currentTool != .text, currentTool != .highlighter {
                drawPreview(ctx: ctx, from: drag.start, to: drag.end)
            }
        }

        ctx.restoreGState()

        drawLiveTextEditorChrome()
    }

    private func drawLiveTextEditorChrome() {
        guard let editor = textEditor else { return }
        let boxFrame = editor.viewBoxFrame
        guard !boxFrame.isEmpty else { return }

        let pillRect = boxFrame.insetBy(dx: -4, dy: -4)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4)
        if let fillColor = editor.fillColor {
            fillColor.setFill()
            path.fill()
        } else {
            NSColor.black.withAlphaComponent(0.08).setFill()
            path.fill()
        }

        if let outlineColor = editor.boxOutlineColor {
            outlineColor.setStroke()
            path.lineWidth = 2
            path.stroke()
        }

        editor.drawGlyphTraceBehindText()

        NSColor.controlAccentColor.withAlphaComponent(0.82).setStroke()
        let selection = NSBezierPath(rect: boxFrame)
        selection.lineWidth = 1
        selection.setLineDash([4, 3], count: 2, phase: 0)
        selection.stroke()

        let handleSize: CGFloat = 8
        for (_, center) in liveTextHandleCenters(boxFrame: boxFrame) {
            let rect = CGRect(
                x: center.x - handleSize / 2,
                y: center.y - handleSize / 2,
                width: handleSize,
                height: handleSize
            )
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSColor.controlAccentColor.setStroke()
            let border = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            border.lineWidth = 1.5
            border.stroke()
        }
    }

    private func drawPathSelectionHandles(ctx: CGContext, object: any PathEditableAnnotation) {
        ctx.saveGState()

        let scale = max(zoomScale, 0.1)
        let endpointSize: CGFloat = 8 / scale
        let controlSize: CGFloat = 7 / scale
        let lw: CGFloat = 1.5 / scale
        let accent = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        let controlFill = NSColor.white.withAlphaComponent(0.92).cgColor

        if let controlPoint = object.controlPoint {
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.36).cgColor)
            ctx.setLineWidth(1 / scale)
            ctx.setLineDash(phase: 0, lengths: [3 / scale, 4 / scale])
            ctx.move(to: object.start)
            ctx.addLine(to: controlPoint)
            ctx.addLine(to: object.end)
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
        }

        for (_, center) in [(ResizeHandle.pathStart, object.start), (.pathEnd, object.end)] {
            let rect = CGRect(
                x: center.x - endpointSize / 2,
                y: center.y - endpointSize / 2,
                width: endpointSize,
                height: endpointSize
            )
            ctx.setFillColor(accent)
            ctx.fillEllipse(in: rect)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(lw)
            ctx.strokeEllipse(in: rect.insetBy(dx: lw / 2, dy: lw / 2))
        }

        let controlPoint = object.controlPoint ?? pathMidpoint(object)
        let controlRect = CGRect(
            x: controlPoint.x - controlSize / 2,
            y: controlPoint.y - controlSize / 2,
            width: controlSize,
            height: controlSize
        )
        ctx.setFillColor(controlFill)
        ctx.fillEllipse(in: controlRect)
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(lw)
        ctx.strokeEllipse(in: controlRect.insetBy(dx: lw / 2, dy: lw / 2))

        ctx.restoreGState()
    }

    private func drawCounterSelectionChrome(ctx: CGContext, counter: CounterObject) {
        drawSelectionHandles(ctx: ctx, object: counter)

        ctx.saveGState()
        let scale = max(zoomScale, 0.1)
        let handleSize: CGFloat = 8 / scale
        let lw: CGFloat = 1.5 / scale
        let accent = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        let fill = NSColor.white.withAlphaComponent(0.92).cgColor
        let tipCenter = counterTipHandleCenter(for: counter)

        if !counter.hasArrow {
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.36).cgColor)
            ctx.setLineWidth(1 / scale)
            ctx.setLineDash(phase: 0, lengths: [3 / scale, 4 / scale])
            ctx.move(to: counter.center)
            ctx.addLine(to: tipCenter)
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
        }

        let tipRect = CGRect(
            x: tipCenter.x - handleSize / 2,
            y: tipCenter.y - handleSize / 2,
            width: handleSize,
            height: handleSize
        )
        ctx.setFillColor(fill)
        ctx.fillEllipse(in: tipRect)
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(lw)
        ctx.strokeEllipse(in: tipRect.insetBy(dx: lw / 2, dy: lw / 2))

        drawActionButton(ctx: ctx, rect: counterDeleteButtonRect(for: counter), kind: .xmark)
        drawActionButton(
            ctx: ctx,
            rect: counterStepButtonRect(for: counter, increment: false),
            kind: .minus,
            enabled: counter.number > 1
        )
        drawActionButton(ctx: ctx, rect: counterStepButtonRect(for: counter, increment: true), kind: .plus)
        ctx.restoreGState()
    }

    private func pathHandleCenters(for object: any PathEditableAnnotation) -> [(ResizeHandle, CGPoint)] {
        [
            (.pathStart, object.start),
            (.pathEnd, object.end),
            (.pathControl, object.controlPoint ?? pathMidpoint(object)),
        ]
    }

    private func pathMidpoint(_ object: any PathEditableAnnotation) -> CGPoint {
        CGPoint(x: (object.start.x + object.end.x) / 2, y: (object.start.y + object.end.y) / 2)
    }

    private func counterTipHandleCenter(for counter: CounterObject) -> CGPoint {
        if let tip = counter.tip {
            return tip
        }
        let offset = counter.radius + CounterObject.arrowClearance + 4 / max(zoomScale, 0.1)
        return CGPoint(x: counter.center.x, y: counter.center.y - offset)
    }

    private func drawSelectionHandles(ctx: CGContext, object: any AnnotationObject) {
        ctx.saveGState()

        let scale = max(zoomScale, 0.1)
        let hs: CGFloat = 4 / scale
        let lw: CGFloat = 1 / scale
        let selColor = NSColor.controlAccentColor.withAlphaComponent(0.78).cgColor
        let frame = selectionFrame(for: object.bounds)

        // Selection border
        ctx.setStrokeColor(selColor)
        ctx.setLineWidth(lw)
        ctx.setLineDash(phase: 0, lengths: [4 / scale, 3 / scale])
        if object is LoupeObject {
            ctx.strokeEllipse(in: frame)
        } else {
            ctx.stroke(frame)
        }
        ctx.setLineDash(phase: 0, lengths: [])

        // Corner handles
        for (_, corner) in selectionHandleCenters(for: object) {
            let r = CGRect(x: corner.x - hs, y: corner.y - hs, width: hs * 2, height: hs * 2)
            ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor)
            ctx.fillEllipse(in: r)
            ctx.setStrokeColor(selColor)
            ctx.setLineWidth(lw)
            ctx.strokeEllipse(in: r)
        }

        ctx.restoreGState()
    }

    private func selectionFrame(for bounds: CGRect) -> CGRect {
        let outset = 6 / max(zoomScale, 0.1)
        return bounds.insetBy(dx: -outset, dy: -outset)
    }

    private func selectionHandleCenters(for object: any AnnotationObject) -> [(ResizeHandle, CGPoint)] {
        var frame = selectionFrame(for: object.bounds)
        if object is LoupeObject {
            // On the round selection border, at its diagonals.
            let inset = frame.width / 2 * (1 - 0.5.squareRoot())
            frame = frame.insetBy(dx: inset, dy: inset)
        }
        return [
            (.topLeft, CGPoint(x: frame.minX, y: frame.minY)),
            (.topRight, CGPoint(x: frame.maxX, y: frame.minY)),
            (.bottomLeft, CGPoint(x: frame.minX, y: frame.maxY)),
            (.bottomRight, CGPoint(x: frame.maxX, y: frame.maxY)),
        ]
    }

    private func counterDeleteButtonRect(for counter: CounterObject) -> CGRect {
        let scale = max(zoomScale, 0.1)
        let size = 22 / scale
        let frame = selectionFrame(for: counter.bounds)
        return CGRect(
            x: frame.maxX + 5 / scale,
            y: frame.minY - size / 2,
            width: size,
            height: size
        )
    }

    private func counterStepButtonRect(for counter: CounterObject, increment: Bool) -> CGRect {
        let scale = max(zoomScale, 0.1)
        let size = 20 / scale
        let gap = 4 / scale
        let centerX = increment
            ? counter.center.x + gap / 2 + size / 2
            : counter.center.x - gap / 2 - size / 2
        let centerY = counter.center.y + counter.radius + 8 / scale + size / 2
        return CGRect(x: centerX - size / 2, y: centerY - size / 2, width: size, height: size)
    }

    private enum CounterActionButtonKind {
        case xmark, plus, minus
    }

    private func drawActionButton(
        ctx: CGContext,
        rect: CGRect,
        kind: CounterActionButtonKind,
        enabled: Bool = true
    ) {
        let scale = max(zoomScale, 0.1)
        let alpha: CGFloat = enabled ? 1 : 0.4
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = rect.width / 2

        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 0.12, alpha: 0.94 * alpha).cgColor)
        ctx.fillEllipse(in: rect)
        ctx.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.9 * alpha).cgColor)
        ctx.setLineWidth(1.4 / scale)
        ctx.strokeEllipse(in: rect.insetBy(dx: 0.7 / scale, dy: 0.7 / scale))
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.96 * alpha).cgColor)
        ctx.setLineWidth(1.7 / scale)
        ctx.setLineCap(.round)

        let glyph = radius * 0.42
        switch kind {
        case .xmark:
            ctx.move(to: CGPoint(x: center.x - glyph, y: center.y - glyph))
            ctx.addLine(to: CGPoint(x: center.x + glyph, y: center.y + glyph))
            ctx.move(to: CGPoint(x: center.x + glyph, y: center.y - glyph))
            ctx.addLine(to: CGPoint(x: center.x - glyph, y: center.y + glyph))
        case .plus:
            ctx.move(to: CGPoint(x: center.x - glyph, y: center.y))
            ctx.addLine(to: CGPoint(x: center.x + glyph, y: center.y))
            ctx.move(to: CGPoint(x: center.x, y: center.y - glyph))
            ctx.addLine(to: CGPoint(x: center.x, y: center.y + glyph))
        case .minus:
            ctx.move(to: CGPoint(x: center.x - glyph, y: center.y))
            ctx.addLine(to: CGPoint(x: center.x + glyph, y: center.y))
        }

        ctx.strokePath()
        ctx.restoreGState()
    }

    private func counterSelectionAction(at point: CGPoint, counter: CounterObject) -> SelectionAction? {
        if counterDeleteButtonRect(for: counter).contains(point) {
            return .delete
        }
        if counterStepButtonRect(for: counter, increment: false).contains(point) {
            return .decrementCounter
        }
        if counterStepButtonRect(for: counter, increment: true).contains(point) {
            return .incrementCounter
        }
        return nil
    }

    private func liveTextHandleCenters(boxFrame: CGRect) -> [(ResizeHandle, CGPoint)] {
        [
            (.topLeft, CGPoint(x: boxFrame.minX, y: boxFrame.minY)),
            (.topRight, CGPoint(x: boxFrame.maxX, y: boxFrame.minY)),
            (.bottomLeft, CGPoint(x: boxFrame.minX, y: boxFrame.maxY)),
            (.bottomRight, CGPoint(x: boxFrame.maxX, y: boxFrame.maxY)),
        ]
    }

    private func liveTextHandleHitTest(pointInView: CGPoint) -> ResizeHandle? {
        guard let editor = textEditor else { return nil }
        let hitRadius: CGFloat = 12
        for (handle, center) in liveTextHandleCenters(boxFrame: editor.viewBoxFrame) {
            if hypot(pointInView.x - center.x, pointInView.y - center.y) <= hitRadius {
                return handle
            }
        }
        return nil
    }

    /// The start and end of a creation drag after Shift / center-lock
    /// constraints. Both the live preview and the committed object go through
    /// this, so a centered square preview can never commit as a corner square.
    private func constrainedCreationDrag(
        from start: CGPoint,
        to end: CGPoint
    ) -> (start: CGPoint, end: CGPoint) {
        guard squareLock else { return (start: start, end: end) }
        return AnnotationDragConstraint.constrainedDrag(
            from: start,
            to: end,
            tool: currentTool,
            centerLock: centerLockKeyHeld
        )
    }

    /// The endpoint the in-progress preview is drawn to: the live pointer
    /// position with the active tool's Shift constraint applied. Internal so
    /// interaction tests can assert on what the user sees mid-drag.
    var previewDrag: (start: CGPoint, end: CGPoint)? {
        guard let start = dragStart, let current = dragCurrent else { return nil }
        return constrainedCreationDrag(from: start, to: current)
    }

    var previewDragStart: CGPoint? { previewDrag?.start }

    var previewDragEnd: CGPoint? { previewDrag?.end }

    /// The loupe being drawn, shown live with its enlarged content.
    private var previewLoupe: LoupeObject? {
        guard currentTool == .loupe, isDragging, activeResizeHandle == nil, let drag = previewDrag else { return nil }
        return makeLoupe(from: drag.start, to: drag.end)
    }

    /// A loupe centered where the drag began and reaching to the pointer. A click, or a drag
    /// too short to give a usable circle, makes one of a comfortable size instead.
    private func makeLoupe(from start: CGPoint, to end: CGPoint) -> LoupeObject {
        let dragged = hypot(end.x - start.x, end.y - start.y)
        let isTooSmall = dragged < max(LoupeObject.minimumRadius, 12 / max(zoomScale, 0.1))
        return LoupeObject(
            center: start,
            radius: isTooSmall ? 60 / max(zoomScale, 0.1) : dragged,
            magnification: loupeMagnification,
            style: currentStyle
        )
    }

    private func drawPreview(ctx: CGContext, from start: CGPoint, to end: CGPoint) {
        ctx.saveGState()
        ctx.setStrokeColor(currentStyle.color.cgColor)
        ctx.setLineWidth(currentStyle.lineWidth)
        ctx.setAlpha(0.6)

        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))

        switch currentTool {
        case .arrow, .line: ctx.move(to: start); ctx.addLine(to: end); ctx.strokePath()
        case .rectangle, .spotlight: ctx.stroke(rect)
        case .ellipse: ctx.strokeEllipse(in: rect)
        case .pixelate: ctx.setFillColor(CGColor(gray: 0.5, alpha: 0.3)); ctx.fill(rect)
        case .counter:
            let tip = counterTip(from: start, to: end, radius: currentStyle.lineWidth)
            CounterObject(center: start, tip: tip, number: nextCounterNumber(), radius: currentStyle.lineWidth, style: currentStyle)
                .render(in: ctx)
        default: break
        }
        ctx.restoreGState()
    }

    private func counterTip(from start: CGPoint, to end: CGPoint, radius: CGFloat) -> CGPoint? {
        let distance = hypot(end.x - start.x, end.y - start.y)
        return distance >= radius + CounterObject.arrowClearance ? end : nil
    }

    // MARK: - Mouse Handling

    override func mouseDown(with event: NSEvent) {
        // If we're currently editing a text object, any click *outside* the
        // editor commits the edit; clicks inside are forwarded to the editor.
        if let editor = textEditor {
            let pointInSelf = convert(event.locationInWindow, from: nil)
            if let handle = liveTextHandleHitTest(pointInView: pointInSelf) {
                isResizingTextEditor = true
                isDragging = true
                textEditorResizeHandle = handle
                textEditorResizeStart = toImagePoint(pointInSelf)
                textEditorOriginalBounds = CGRect(origin: editor.imageOrigin, size: editor.boxSize)
                cursorForHandle(handle).set()
                needsDisplay = true
                return
            }
            if editor.containsCanvasPoint(pointInSelf) {
                editor.focusTextView()
                return
            } else {
                let wasEditingWithTextTool = currentTool == .text
                commitTextEditing()
                if wasEditingWithTextTool {
                    // Clicking outside while using the sticky Text tool commits
                    // the active box without immediately spawning an empty box
                    // on the same click. The tool stays `.text` so the next
                    // click starts a fresh text annotation.
                    window?.makeKey()
                    return
                }
                // Fall through for non-text tools (e.g. double-click re-edit
                // in `.select` mode, or after switching tools mid-edit) so the
                // click still selects or starts drawing immediately.
            }
        }

        // Make sure we own keyboard focus so subsequent keyDown events
        // (Delete, etc.) actually reach us. Safe to call even if we already are.
        window?.makeKey()
        window?.makeFirstResponder(self)

        guard let doc = document else { return }
        let point = toImagePoint(convert(event.locationInWindow, from: nil))
        dragStart = point
        dragCurrent = point
        squareLock = event.modifierFlags.contains(.shift)
        centerLockKeyHeld = event.modifierFlags.intersection([.command, .option, .control]).isEmpty
            && isCenterLockKeyPressed(squareCenterLockShortcut)
        isDragging = true
        copyDrag = nil
        activeResizeHandle = nil
        resizeOriginalTextFontSize = nil
        resizeOriginalFreehandPoints = nil
        resizeOriginalEndpoints = nil
        resizeOriginalLineControlPoint = nil

        if let selected = doc.selectedObject,
           let handle = handleHitTest(point: point, object: selected) {
            activeResizeHandle = handle
            resizeOriginalBounds = selected.bounds
            resizeOriginalFreehandPoints = (selected as? FreehandObject)?.points
            if let arrow = selected as? ArrowObject {
                resizeOriginalEndpoints = (arrow.start, arrow.end)
                resizeOriginalLineControlPoint = arrow.controlPoint ?? pathMidpoint(arrow)
            } else if let line = selected as? LineObject {
                resizeOriginalEndpoints = (line.start, line.end)
                resizeOriginalLineControlPoint = line.controlPoint ?? pathMidpoint(line)
            }
            if let text = selected as? TextObject {
                resizeOriginalTextFontSize = text.fontSize
            }
            dragObjectID = selected.id
            doc.beginDrag()
            cursorForHandle(handle).set()
            needsDisplay = true
            return
        }

        if let selected = doc.selectedObject as? CounterObject,
           let action = counterSelectionAction(at: point, counter: selected) {
            isDragging = false
            dragStart = nil
            dragCurrent = nil
            switch action {
            case .delete:
                doc.removeSelected()
            case .incrementCounter:
                doc.beginDrag()
                selected.number += 1
            case .decrementCounter:
                guard selected.number > 1 else {
                    needsDisplay = true
                    return
                }
                doc.beginDrag()
                selected.number -= 1
            }
            needsDisplay = true
            onDocumentChanged?()
            return
        }

        if currentTool == .select {
            // Double-click a TextObject → enter inline edit mode.
            if event.clickCount == 2, let obj = doc.objectAt(point: point),
               let text = obj as? TextObject {
                isDragging = false
                beginTextEditing(at: text.origin, existing: text)
                return
            }

            // Then check object body for move
            if let obj = doc.objectAt(point: point) {
                doc.selectObject(id: obj.id)
                dragObjectID = obj.id
                if optionOnly(event.modifierFlags) {
                    copyDrag = .pending
                    NSCursor.dragCopy.set()
                } else {
                    doc.beginDrag()
                    NSCursor.closedHand.set()
                }
            } else {
                doc.clearSelection()
                dragObjectID = nil
            }
        } else if currentTool == .freehand || currentTool == .highlighter {
            // Smart highlighter: if starting on a text line, snap to it.
            highlighterSnapRect = nil
            if currentTool == .highlighter {
                // Use a slightly expanded region for easier hit detection
                for region in textRegions {
                    let expanded = region.insetBy(dx: 0, dy: -region.height * 0.3)
                    if expanded.contains(point) {
                        highlighterSnapRect = region
                        break
                    }
                }
            }
            if let snap = highlighterSnapRect {
                let snappedY = snap.midY
                let snappedPoint = CGPoint(x: point.x, y: snappedY)
                activeFreehand = FreehandObject(points: [snappedPoint], style: currentStyle)
            } else {
                activeFreehand = FreehandObject(points: [point], style: currentStyle)
            }
        }

        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = toImagePoint(convert(event.locationInWindow, from: nil))
        dragCurrent = point
        squareLock = event.modifierFlags.contains(.shift)

        if isResizingTextEditor,
           let editor = textEditor,
           let handle = textEditorResizeHandle?.textResizeHandle,
           let start = textEditorResizeStart,
           let originalBounds = textEditorOriginalBounds {
            let delta = CGSize(width: point.x - start.x, height: point.y - start.y)
            let rect = TextResizeGeometry.rect(
                originalBounds: originalBounds,
                handle: handle,
                dragDelta: delta,
                minSize: CGSize(width: 60, height: max(28, editor.fontSize + 12))
            )
            editor.resizeBox(to: rect)
            needsDisplay = true
            return
        }

        if let handle = activeResizeHandle, let objID = dragObjectID,
           let origBounds = resizeOriginalBounds, let start = dragStart {
            // Resize handles remain active even while a drawing tool is selected.
            resizeObject(id: objID, handle: handle, originalBounds: origBounds,
                         dragStart: start, dragCurrent: point)
        } else if currentTool == .select {
            if let objID = dragObjectID, let start = dragStart {
                if copyDrag != nil { NSCursor.dragCopy.set() }
                let delta = CGSize(width: point.x - start.x, height: point.y - start.y)
                if copyDrag == .pending {
                    guard hypot(delta.width, delta.height) > 3 / zoomScale,
                          let document, document.selectedObjectID == objID,
                          document.duplicateSelected(by: delta) else { return }
                    dragObjectID = document.selectedObjectID
                    copyDrag = .dragging
                } else {
                    document?.moveObject(id: objID, by: delta)
                }
                dragStart = point
            }
        } else if currentTool == .freehand || currentTool == .highlighter {
            if let snap = highlighterSnapRect {
                // Constrain to horizontal line at the text's vertical center
                let snappedPoint = CGPoint(x: point.x, y: snap.midY)
                activeFreehand?.addPoint(snappedPoint)
            } else {
                activeFreehand?.addPoint(point)
            }
        }

        needsDisplay = true
    }

    private func resizeObject(id: ObjectID, handle: ResizeHandle,
                              originalBounds: CGRect, dragStart: CGPoint, dragCurrent: CGPoint) {
        let dx = dragCurrent.x - dragStart.x
        let dy = dragCurrent.y - dragStart.y

        guard let obj = document?.objects.first(where: { $0.id == id }) else { return }
        if let counter = obj as? CounterObject, handle == .counterTip {
            counter.tip = counterTip(from: counter.center, to: dragCurrent, radius: counter.radius)
            return
        }

        if let pathObject = obj as? any PathEditableAnnotation {
            guard let endpoints = resizeOriginalEndpoints else { return }
            switch handle {
            case .pathStart:
                pathObject.start = CGPoint(x: endpoints.start.x + dx, y: endpoints.start.y + dy)
            case .pathEnd:
                pathObject.end = CGPoint(x: endpoints.end.x + dx, y: endpoints.end.y + dy)
            case .pathControl:
                let original = resizeOriginalLineControlPoint ?? CGPoint(
                    x: (endpoints.start.x + endpoints.end.x) / 2,
                    y: (endpoints.start.y + endpoints.end.y) / 2
                )
                pathObject.controlPoint = CGPoint(x: original.x + dx, y: original.y + dy)
            default:
                break
            }
            return
        }

        if let loupe = obj as? LoupeObject {
            // Resized around its center, so it keeps showing the same spot.
            let outward: CGFloat
            switch handle {
            case .topLeft: outward = -dx - dy
            case .topRight: outward = dx - dy
            case .bottomLeft: outward = dy - dx
            case .bottomRight: outward = dx + dy
            case .pathStart, .pathEnd, .pathControl, .counterTip: return
            }
            loupe.radius = (originalBounds.width - loupe.style.lineWidth) / 2 + outward / 2.0.squareRoot()
            return
        }

        var newRect = originalBounds
        switch handle {
        case .topLeft:
            newRect.origin.x = originalBounds.minX + dx
            newRect.origin.y = originalBounds.minY + dy
            newRect.size.width = originalBounds.width - dx
            newRect.size.height = originalBounds.height - dy
        case .topRight:
            newRect.origin.y = originalBounds.minY + dy
            newRect.size.width = originalBounds.width + dx
            newRect.size.height = originalBounds.height - dy
        case .bottomLeft:
            newRect.origin.x = originalBounds.minX + dx
            newRect.size.width = originalBounds.width - dx
            newRect.size.height = originalBounds.height + dy
        case .bottomRight:
            newRect.size.width = originalBounds.width + dx
            newRect.size.height = originalBounds.height + dy
        case .pathStart, .pathEnd, .pathControl, .counterTip:
            return
        }

        // Enforce minimum size
        if newRect.width < 10 { newRect.size.width = 10 }
        if newRect.height < 10 { newRect.size.height = 10 }

        // Apply to the object
        if let rect = obj as? RectangleObject { rect.rect = newRect }
        else if let spotlight = obj as? SpotlightObject { spotlight.rect = newRect }
        else if let ellipse = obj as? EllipseObject { ellipse.rect = newRect }
        else if let pixelate = obj as? PixelateObject { pixelate.rect = newRect }
        else if let text = obj as? TextObject {
            if text.boxSize != nil, let textHandle = handle.textResizeHandle {
                let rect = TextResizeGeometry.rect(
                    originalBounds: originalBounds,
                    handle: textHandle,
                    dragDelta: CGSize(width: dx, height: dy),
                    minSize: CGSize(width: 60, height: max(28, text.fontSize + 12))
                )
                text.origin = rect.origin
                text.boxSize = rect.size
                return
            }

            // Text has intrinsic bounds derived from fontSize, so we scale fontSize
            // uniformly and then reposition origin so the corner opposite the dragged
            // handle stays fixed.
            guard let origFontSize = resizeOriginalTextFontSize,
                  let textHandle = handle.textResizeHandle else { return }
            text.fontSize = TextResizeGeometry.fontSize(
                originalBounds: originalBounds,
                originalFontSize: origFontSize,
                handle: textHandle,
                dragDelta: CGSize(width: dx, height: dy)
            )

            // Intrinsic size after fontSize change.
            text.origin = TextResizeGeometry.origin(
                originalBounds: originalBounds,
                resizedSize: text.bounds.size,
                handle: textHandle
            )
        }
        else if let arrow = obj as? ArrowObject {
            guard let endpoints = resizeOriginalEndpoints else { return }
            arrow.start = scaledPoint(endpoints.start, from: originalBounds, to: newRect)
            arrow.end = scaledPoint(endpoints.end, from: originalBounds, to: newRect)
        } else if let line = obj as? LineObject {
            guard let endpoints = resizeOriginalEndpoints else { return }
            line.start = scaledPoint(endpoints.start, from: originalBounds, to: newRect)
            line.end = scaledPoint(endpoints.end, from: originalBounds, to: newRect)
        } else if let freehand = obj as? FreehandObject {
            // Scale all points from original bounds to new bounds
            guard originalBounds.width > 0, originalBounds.height > 0,
                  let originalPoints = resizeOriginalFreehandPoints else { return }
            let scaleX = newRect.width / originalBounds.width
            let scaleY = newRect.height / originalBounds.height
            for i in 0..<min(freehand.points.count, originalPoints.count) {
                freehand.points[i].x = newRect.origin.x + (originalPoints[i].x - originalBounds.origin.x) * scaleX
                freehand.points[i].y = newRect.origin.y + (originalPoints[i].y - originalBounds.origin.y) * scaleY
            }
            freehand.invalidateCache()
        }
    }

    private func scaledPoint(_ point: CGPoint, from originalBounds: CGRect, to newRect: CGRect) -> CGPoint {
        guard originalBounds.width > 0, originalBounds.height > 0 else { return point }
        return CGPoint(
            x: newRect.origin.x + (point.x - originalBounds.origin.x) * (newRect.width / originalBounds.width),
            y: newRect.origin.y + (point.y - originalBounds.origin.y) * (newRect.height / originalBounds.height)
        )
    }

    override func mouseUp(with event: NSEvent) {
        if isResizingTextEditor {
            isResizingTextEditor = false
            isDragging = false
            textEditorResizeHandle = nil
            textEditorResizeStart = nil
            textEditorOriginalBounds = nil
            textEditor?.focusTextView()
            needsDisplay = true
            return
        }

        guard let doc = document, let origin = dragStart else {
            isDragging = false; return
        }
        squareLock = event.modifierFlags.contains(.shift)
        let drag = constrainedCreationDrag(
            from: origin,
            to: toImagePoint(convert(event.locationInWindow, from: nil))
        )
        let start = drag.start
        let end = drag.end

        if activeResizeHandle != nil {
            dragObjectID = nil
            activeResizeHandle = nil
            resizeOriginalBounds = nil
            resizeOriginalTextFontSize = nil
            resizeOriginalFreehandPoints = nil
            resizeOriginalEndpoints = nil
            resizeOriginalLineControlPoint = nil
            isDragging = false
            dragStart = nil
            dragCurrent = nil
            needsDisplay = true
            onDocumentChanged?()
            return
        }

        if currentTool == .select {
            dragObjectID = nil
            activeResizeHandle = nil
            resizeOriginalBounds = nil
            resizeOriginalTextFontSize = nil
            resizeOriginalFreehandPoints = nil
            resizeOriginalEndpoints = nil
            resizeOriginalLineControlPoint = nil
        } else {
            switch currentTool {
            case .arrow:
                if hypot(end.x - start.x, end.y - start.y) > 5 / zoomScale {
                    doc.addObject(ArrowObject(start: start, end: end, style: currentStyle))
                }
            case .line:
                if hypot(end.x - start.x, end.y - start.y) > 5 / zoomScale {
                    doc.addObject(LineObject(start: start, end: end, style: currentStyle))
                }
            case .rectangle:
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(end.x - start.x), height: abs(end.y - start.y))
                if rect.width > 3 / zoomScale && rect.height > 3 / zoomScale {
                    doc.addObject(RectangleObject(rect: rect, style: currentStyle))
                }
            case .spotlight:
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(end.x - start.x), height: abs(end.y - start.y))
                if rect.width > 3 / zoomScale && rect.height > 3 / zoomScale {
                    doc.addObject(SpotlightObject(rect: rect, style: currentStyle))
                }
            case .ellipse:
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(end.x - start.x), height: abs(end.y - start.y))
                if rect.width > 3 / zoomScale && rect.height > 3 / zoomScale {
                    doc.addObject(EllipseObject(rect: rect, style: currentStyle))
                }
            case .text:
                // Inline editor replaces the old NSAlert popup. Spawn at the
                // click point; commit happens on Esc or outside-click.
                beginTextEditing(at: end, existing: nil)
                // Skip the normal post-create path — creation is deferred to
                // commitTextEditing, and we do NOT want to switch back to
                // select tool yet (user hasn't typed anything).
                isDragging = false
                dragStart = nil
                dragCurrent = nil
                needsDisplay = true
                return
            case .freehand, .highlighter:
                if let freehand = activeFreehand, freehand.points.count > 1 {
                    doc.addObject(freehand)
                }
                activeFreehand = nil
                highlighterSnapRect = nil
            case .pixelate:
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(end.x - start.x), height: abs(end.y - start.y))
                if rect.width > 5 / zoomScale && rect.height > 5 / zoomScale {
                    let redaction = PixelateObject(
                        rect: rect,
                        blockSize: currentStyle.lineWidth,
                        mode: redactionMode
                    )
                    redaction.style = currentStyle
                    doc.addObject(redaction)
                }
            case .counter:
                let number = nextCounterNumber()
                let tip = counterTip(from: start, to: end, radius: currentStyle.lineWidth)
                let counter = CounterObject(center: start, tip: tip, number: number, radius: currentStyle.lineWidth, style: currentStyle)
                doc.addObject(counter)
            case .loupe:
                doc.addObject(makeLoupe(from: start, to: end))
            case .select:
                break
            }
        }

        isDragging = false
        dragStart = nil
        dragCurrent = nil
        needsDisplay = true
        if let copyDrag {
            self.copyDrag = nil
            updateCursor(at: convert(event.locationInWindow, from: nil), flags: event.modifierFlags)
            if copyDrag == .pending { return }
        }
        onDocumentChanged?()

        if currentTool != .select {
            onObjectCreated?()
        }
    }

    /// Holding or releasing Shift mid-drag re-runs the constraint against the
    /// last pointer location, so the preview locks and unlocks live. The preview
    /// is rebuilt from `dragStart`/`dragCurrent` on every draw, so a redraw is
    /// all this needs.
    override func flagsChanged(with event: NSEvent) {
        let nextSquareLock = event.modifierFlags.contains(.shift)
        if nextSquareLock != squareLock {
            squareLock = nextSquareLock
            if isDragging, AnnotationDragConstraint.kind(for: currentTool) != .none {
                needsDisplay = true
            }
        }
        if currentTool == .select, !isDragging, !isEditingText, let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if visibleRect.contains(point) {
                updateCursor(at: point, flags: event.modifierFlags)
            }
        }
        super.flagsChanged(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleCenterLockKeyEvent(event) {
            return
        }
        if performAnnotationClipboardShortcut(with: event) {
            return
        }
        if nudgeSelectedObject(with: event) {
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            document?.removeSelected()
            needsDisplay = true
            onDocumentChanged?()
        } else {
            super.keyDown(with: event)
        }
    }

    /// Arrow keys move the selected object by 1 pt on screen, or 10 pt with Shift, and by at
    /// least one image pixel. Each press is one undo step.
    private func nudgeSelectedObject(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers.isEmpty || modifiers == .shift,
              textEditor == nil, let document, let id = document.selectedObjectID else { return false }

        let step = max(1, (modifiers == .shift ? 10 : 1) / max(zoomScale, 0.01))
        let delta: CGSize
        switch event.keyCode {
        case 123: delta = CGSize(width: -step, height: 0)
        case 124: delta = CGSize(width: step, height: 0)
        case 125: delta = CGSize(width: 0, height: step)
        case 126: delta = CGSize(width: 0, height: -step)
        default: return false
        }
        // A drag in progress already has its own undo step.
        guard !isDragging else { return true }
        document.beginDrag()
        document.moveObject(id: id, by: delta)
        needsDisplay = true
        onDocumentChanged?()
        return true
    }

    override func keyUp(with event: NSEvent) {
        if handleCenterLockKeyEvent(event) {
            return
        }
        super.keyUp(with: event)
    }

    /// Shared entry for key-down/up so center lock toggles live. Returns `true`
    /// when the extra key was handled and should not propagate.
    @discardableResult
    func handleCenterLockKeyEvent(_ event: NSEvent) -> Bool {
        guard event.keyCode == squareCenterLockShortcut.keyCode, !event.isARepeat else {
            return false
        }

        if event.type == .keyUp {
            centerLockKeyHeld = false
        } else if event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            centerLockKeyHeld = true
        } else {
            return false
        }

        if isDragging, AnnotationDragConstraint.kind(for: currentTool) != .none {
            needsDisplay = true
        }
        return true
    }

    /// Handles annotation-object shortcuts (⌘C / ⌘V / ⌘D / ⌘Z / ⇧⌘Z).
    ///
    /// - Returns: `true` when the event was consumed as an annotation action.
    ///   For ⌘C, returns `true` only when a selected object was actually copied
    ///   so callers can fall back to copy-image-and-close when nothing is selected.
    ///   ⌘V / ⌘D always consume the chord while the canvas is active (even if
    ///   the pasteboard/selection is empty), matching standard editor behavior.
    func performAnnotationClipboardShortcut(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard textEditor == nil, let document else { return false }

        if event.keyCode == 6, modifiers == .command || modifiers == [.command, .shift] {
            guard !isDragging else { return true }
            if modifiers.contains(.shift) {
                document.redo()
            } else {
                document.undo()
            }
            needsDisplay = true
            onDocumentChanged?()
            return true
        }

        guard modifiers == .command else { return false }

        let scale = zoomScale > 0 ? zoomScale : 1
        let offset = CGSize(width: 12 / scale, height: 12 / scale)
        let changed: Bool

        switch event.keyCode {
        case 8: // C — only consume when a selection was copied; otherwise let callers fall back
            return annotationClipboard.copySelection(from: document)
        case 9: // V
            changed = annotationClipboard.paste(into: document, offset: offset)
        case 2: // D
            changed = document.duplicateSelected(by: offset)
        default:
            return false
        }

        if changed {
            needsDisplay = true
            onDocumentChanged?()
        }
        return true
    }

    // MARK: - Inline text editing

    /// Begin an inline text edit at `imagePoint` (image coordinates).
    /// Pass an `existing` TextObject for double-click re-edit; pass `nil` for
    /// a fresh text creation.
    private func beginTextEditing(at imagePoint: CGPoint, existing: TextObject?) {
        // If one is already up, finish it before opening a new one.
        if textEditor != nil { commitTextEditing() }

        let editor = AnnotationTextEditor(frame: .zero)
        editor.editorDelegate = self
        editor.zoomScale = zoomScale
        editor.imageOrigin = imagePoint
        addSubview(editor)
        textEditor = editor

        if let existing {
            editor.fontSize = existing.fontSize
            editor.fontName = existing.fontName
            editor.textColor = existing.style.color.nsColor
                .withAlphaComponent(existing.style.opacity)
            editor.boxSize = existing.boxSize ?? existing.bounds.size
            editor.fillColor = existing.fillColor?.nsColor.withAlphaComponent(0.5)
            editor.boxOutlineColor = existing.outlineColor?.nsColor
            editor.glyphStrokeColor = existing.glyphStrokeColor?.nsColor
            editor.beginEditing(initialText: existing.text)
            editingOriginalObject = existing
        } else {
            document?.clearSelection()
            editor.fontSize = currentTextFontSize
            editor.textColor = currentStyle.color.nsColor
                .withAlphaComponent(currentStyle.opacity)
            editor.fillColor = currentTextFillColor?.nsColor.withAlphaComponent(0.5)
            editor.boxOutlineColor = currentTextOutlineColor?.nsColor
            editor.glyphStrokeColor = currentTextGlyphStrokeColor?.nsColor
            editor.beginEditing(initialText: "")
            editingOriginalObject = nil
        }

        repositionEditor()
        editor.focusTextView()
        needsDisplay = true

        // Notify SwiftUI so the toolbar can flip into font-size mode and
        // — for re-edits — sync the slider to the object's fontSize.
        onTextEditingStarted?(
            editor.fontSize,
            editor.fillColor != nil,
            editor.boxOutlineColor != nil,
            editor.glyphStrokeColor != nil
        )
    }

    /// Position the editor's frame based on its `imageOrigin` and the current
    /// zoom. Called on create, on zoom change, and on content resize.
    private func repositionEditor() {
        guard let editor = textEditor else { return }
        let viewOrigin = CGPoint(
            x: editor.imageOrigin.x * zoomScale,
            y: editor.imageOrigin.y * zoomScale
        )
        editor.setFrameOrigin(viewOrigin)
    }

    /// Finalize the edit: create / mutate / delete a TextObject depending on
    /// the combination of (editingOriginalObject, text) and tear down the
    /// inline editor.
    private func commitTextEditing() {
        guard let editor = textEditor, let doc = document else { return }

        let finalText = editor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = editor.imageOrigin
        let boxSize = editor.boxSize
        let editorFillColor = editor.fillColor.map(AnnotationColor.init(nsColor:))
        let editorOutlineColor = editor.boxOutlineColor.map(AnnotationColor.init(nsColor:))
        let editorGlyphStrokeColor = editor.glyphStrokeColor.map(AnnotationColor.init(nsColor:))

        if let existing = editingOriginalObject {
            if finalText.isEmpty {
                // Edited to empty → delete the original.
                doc.removeObject(id: existing.id)
            } else if finalText != existing.text
                || editor.fontSize != existing.fontSize
                || boxSize != existing.boxSize
                || editorFillColor != existing.fillColor
                || editorOutlineColor != existing.outlineColor
                || editorGlyphStrokeColor != existing.glyphStrokeColor {
                // Mutated text or fontSize — push one undo step, then update.
                doc.beginDrag()
                existing.text = finalText
                existing.boxSize = boxSize
                existing.fontSize = editor.fontSize
                existing.fillColor = editorFillColor
                existing.outlineColor = editorOutlineColor
                existing.glyphStrokeColor = editorGlyphStrokeColor
            }
        } else if !finalText.isEmpty {
            // Fresh edit with content → create a new TextObject using the
            // editor's current style (which reflects live toolbar changes).
            let newObj = TextObject(
                text: finalText,
                origin: origin,
                boxSize: boxSize,
                fontSize: editor.fontSize,
                fillColor: editorFillColor,
                outlineColor: editorOutlineColor,
                glyphStrokeColor: editorGlyphStrokeColor,
                style: currentStyle
            )
            doc.addObject(newObj)
        }
        // else: fresh edit with empty text → just discard.

        // Tear down the editor.
        editor.removeFromSuperview()
        textEditor = nil
        editingOriginalObject = nil

        needsDisplay = true
        window?.makeFirstResponder(self)
        onDocumentChanged?()
        onTextEditingEnded?()

        // Notify the canvas wrapper so non-sticky tools can switch back to select.
        if currentTool == .text {
            onObjectCreated?()
        }
    }

    /// When `currentStyle` changes (toolbar color / opacity) and we're mid-edit,
    /// push the new color into the editor so the typed text re-renders live.
    private func syncEditorStyle() {
        guard let editor = textEditor else { return }
        editor.textColor = currentStyle.color.nsColor
            .withAlphaComponent(currentStyle.opacity)
    }
}

// MARK: - AnnotationTextEditorDelegate

extension AnnotationCanvasNSView: AnnotationTextEditorDelegate {
    func textEditor(_ editor: AnnotationTextEditor, didCommitText text: String) {
        // Editor is asking us to finalize (Esc pressed). Outside-click commits
        // are handled directly in mouseDown.
        commitTextEditing()
    }
}
