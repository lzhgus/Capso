// App/Sources/AnnotationEditor/Crop/CropAreaNSView.swift
import AppKit
import AnnotationKit
import SharedKit

final class CropAreaNSView: NSView {
    var cropRect: CGRect = .zero {
        didSet {
            guard cropRect != oldValue else { return }
            needsDisplay = true
        }
    }
    var imageSize: CGSize = .zero
    var zoomScale: CGFloat = 1.0 {
        didSet {
            guard zoomScale != oldValue else { return }
            needsDisplay = true
        }
    }
    /// When true (e.g. while a background rotate/flip transform is running),
    /// freezes pointer drag/resize/create gestures and Return commit while
    /// leaving Escape cancellation active.
    var isInteractionDisabled: Bool = false {
        didSet {
            guard isInteractionDisabled != oldValue else { return }
            if isInteractionDisabled {
                activeHandle = nil
                dragStartImagePoint = nil
                dragStartRect = nil
                needsDisplay = true
            }
        }
    }
    /// Aspect ratio (width/height) to enforce during resize; nil for freeform.
    var aspectRatio: CGFloat?
    /// When true, snap to image edges unless ⌘ is held during the event.
    var snapEnabled: Bool = true
    /// Called whenever cropRect changes due to user interaction.
    var onCropRectChanged: ((CGRect) -> Void)?
    /// Called once when a drag/resize gesture ends, with the rect value at
    /// the moment before this drag began. Used by the editor to push a
    /// discrete undo entry per gesture (rather than per mouseDragged tick).
    var onDragEnded: ((CGRect) -> Void)?
    /// Return / Enter pressed while the crop area has focus.
    var onCommitRequested: (() -> Void)?
    /// Escape pressed while the crop area has focus.
    var onCancelRequested: (() -> Void)?

    private enum ActiveHandle {
        case topLeft, top, topRight
        case left, right
        case bottomLeft, bottom, bottomRight
        case move
        /// Dragging out a brand-new rect from the mouse-down point.
        case create
    }

    private var activeHandle: ActiveHandle?
    private var dragStartImagePoint: CGPoint?
    private var dragStartRect: CGRect?

    /// True while a mouse drag/resize/create gesture is actively in progress.
    /// Used by `CropAreaView.updateNSView` to avoid overwriting live drag state
    /// with stale asynchronous SwiftUI binding updates.
    var isDragging: Bool { activeHandle != nil }

    private var isDiscardConfirmationActive: Bool {
        (window as? AnnotationEditorWindow)?.closePromptState.isShowingDiscardConfirmation == true
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !isDiscardConfirmationActive }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let viewRect = viewRectForCrop()

        drawDimMask(ctx: ctx, cropViewRect: viewRect)
        drawRuleOfThirds(ctx: ctx, cropViewRect: viewRect)
        drawBorder(ctx: ctx, cropViewRect: viewRect)
        drawHandles(ctx: ctx, cropViewRect: viewRect)
        if activeHandle != nil {
            drawDimensionBadge(ctx: ctx, cropViewRect: viewRect)
        }
    }

    private static let badgeAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.safeMonospacedSystemFont(ofSize: 11, weight: .semibold),
        .foregroundColor: NSColor.white,
    ]
    private static let badgeFillColor = CGColor(gray: 0, alpha: 0.78)
    private static let dimMaskColor = CGColor(gray: 0, alpha: 0.45)
    private static let ruleOfThirdsColor = CGColor(gray: 1, alpha: 0.35)
    private static let borderColor = CGColor(gray: 1, alpha: 0.9)
    private static let handleColor = CGColor(gray: 1, alpha: 1.0)

    private func drawDimensionBadge(ctx: CGContext, cropViewRect: CGRect) {
        let text = "\(Int(cropRect.width)) × \(Int(cropRect.height)) px"
        let attrs = Self.badgeAttributes
        let textSize = (text as NSString).size(withAttributes: attrs)
        let hPad: CGFloat = 7
        let vPad: CGFloat = 3
        let badgeW = textSize.width + hPad * 2
        let badgeH = textSize.height + vPad * 2

        // Prefer below the crop; fall back to above if too close to the bottom.
        let gap: CGFloat = 6
        let belowY = cropViewRect.maxY + gap
        let aboveY = cropViewRect.minY - gap - badgeH
        let badgeY = (belowY + badgeH <= bounds.maxY) ? belowY : max(aboveY, 2)

        var badgeX = cropViewRect.midX - badgeW / 2
        badgeX = max(2, min(badgeX, bounds.maxX - badgeW - 2))

        let badgeRect = CGRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)

        ctx.saveGState()
        ctx.setFillColor(Self.badgeFillColor)
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()

        let textPoint = NSPoint(x: badgeX + hPad, y: badgeY + vPad)
        (text as NSString).draw(at: textPoint, withAttributes: attrs)
    }

    private func drawDimMask(ctx: CGContext, cropViewRect: CGRect) {
        ctx.saveGState()
        ctx.setFillColor(Self.dimMaskColor)
        ctx.fill(bounds)
        ctx.setBlendMode(.clear)
        ctx.fill(cropViewRect)
        ctx.restoreGState()
    }

    private func drawRuleOfThirds(ctx: CGContext, cropViewRect: CGRect) {
        ctx.saveGState()
        ctx.setStrokeColor(Self.ruleOfThirdsColor)
        ctx.setLineWidth(0.5)
        let third = cropViewRect.width / 3
        let thirdY = cropViewRect.height / 3
        for i in 1...2 {
            let x = cropViewRect.minX + CGFloat(i) * third
            ctx.move(to: CGPoint(x: x, y: cropViewRect.minY))
            ctx.addLine(to: CGPoint(x: x, y: cropViewRect.maxY))
            let y = cropViewRect.minY + CGFloat(i) * thirdY
            ctx.move(to: CGPoint(x: cropViewRect.minX, y: y))
            ctx.addLine(to: CGPoint(x: cropViewRect.maxX, y: y))
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawBorder(ctx: CGContext, cropViewRect: CGRect) {
        ctx.saveGState()
        ctx.setStrokeColor(Self.borderColor)
        ctx.setLineWidth(1.0)
        ctx.stroke(cropViewRect)
        ctx.restoreGState()
    }

    private func drawHandles(ctx: CGContext, cropViewRect: CGRect) {
        let bracket: CGFloat = 18
        let thickness: CGFloat = 3
        ctx.saveGState()
        ctx.setStrokeColor(Self.handleColor)
        ctx.setLineWidth(thickness)
        ctx.setLineCap(.square)

        let r = cropViewRect
        // Corners: two lines forming an L, pointing outward
        // Top-left
        ctx.move(to: CGPoint(x: r.minX, y: r.minY + bracket)); ctx.addLine(to: CGPoint(x: r.minX, y: r.minY))
        ctx.addLine(to: CGPoint(x: r.minX + bracket, y: r.minY))
        // Top-right
        ctx.move(to: CGPoint(x: r.maxX - bracket, y: r.minY)); ctx.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        ctx.addLine(to: CGPoint(x: r.maxX, y: r.minY + bracket))
        // Bottom-right
        ctx.move(to: CGPoint(x: r.maxX, y: r.maxY - bracket)); ctx.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        ctx.addLine(to: CGPoint(x: r.maxX - bracket, y: r.maxY))
        // Bottom-left
        ctx.move(to: CGPoint(x: r.minX + bracket, y: r.maxY)); ctx.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        ctx.addLine(to: CGPoint(x: r.minX, y: r.maxY - bracket))

        // Edge midpoints: short perpendicular dash
        let edge: CGFloat = 22
        ctx.move(to: CGPoint(x: r.midX - edge / 2, y: r.minY)); ctx.addLine(to: CGPoint(x: r.midX + edge / 2, y: r.minY))
        ctx.move(to: CGPoint(x: r.midX - edge / 2, y: r.maxY)); ctx.addLine(to: CGPoint(x: r.midX + edge / 2, y: r.maxY))
        ctx.move(to: CGPoint(x: r.minX, y: r.midY - edge / 2)); ctx.addLine(to: CGPoint(x: r.minX, y: r.midY + edge / 2))
        ctx.move(to: CGPoint(x: r.maxX, y: r.midY - edge / 2)); ctx.addLine(to: CGPoint(x: r.maxX, y: r.midY + edge / 2))

        ctx.strokePath()
        ctx.restoreGState()
    }

    // MARK: - Coordinate conversion

    private func viewRectForCrop() -> CGRect {
        CGRect(
            x: cropRect.minX * zoomScale,
            y: cropRect.minY * zoomScale,
            width: cropRect.width * zoomScale,
            height: cropRect.height * zoomScale
        )
    }

    private func imagePoint(from viewPoint: CGPoint) -> CGPoint {
        CGPoint(x: viewPoint.x / zoomScale, y: viewPoint.y / zoomScale)
    }

    // MARK: - Hit testing

    private func handle(at viewPoint: CGPoint) -> ActiveHandle? {
        let r = viewRectForCrop()
        let hit: CGFloat = 14  // half-side of the handle hit square
        func near(_ a: CGPoint, _ b: CGPoint) -> Bool {
            abs(a.x - b.x) <= hit && abs(a.y - b.y) <= hit
        }
        if near(viewPoint, CGPoint(x: r.minX, y: r.minY)) { return .topLeft }
        if near(viewPoint, CGPoint(x: r.maxX, y: r.minY)) { return .topRight }
        if near(viewPoint, CGPoint(x: r.minX, y: r.maxY)) { return .bottomLeft }
        if near(viewPoint, CGPoint(x: r.maxX, y: r.maxY)) { return .bottomRight }
        if near(viewPoint, CGPoint(x: r.midX, y: r.minY)) { return .top }
        if near(viewPoint, CGPoint(x: r.midX, y: r.maxY)) { return .bottom }
        if near(viewPoint, CGPoint(x: r.minX, y: r.midY)) { return .left }
        if near(viewPoint, CGPoint(x: r.maxX, y: r.midY)) { return .right }
        if r.contains(viewPoint) { return .move }
        return nil
    }

    // MARK: - Mouse

    /// True while the crop still covers the whole image — the state right
    /// after entering crop mode, where "move" would be a no-op.
    private var isIdentityCrop: Bool {
        abs(cropRect.minX) < 0.5 && abs(cropRect.minY) < 0.5
            && abs(cropRect.width - imageSize.width) < 0.5
            && abs(cropRect.height - imageSize.height) < 0.5
    }

    /// Normalised rect between two image points, kept inside `bounds` and
    /// optionally forced to `aspectRatio` (width / height) with the start point as the anchor.
    static func creationRect(from start: CGPoint, to end: CGPoint, aspectRatio: CGFloat?, in bounds: CGSize) -> CGRect {
        let start = CGPoint(x: min(max(start.x, 0), bounds.width), y: min(max(start.y, 0), bounds.height))
        var width = min(max(end.x, 0), bounds.width) - start.x
        var height = min(max(end.y, 0), bounds.height) - start.y
        if let aspectRatio, aspectRatio > 0 {
            // Width is the user's intent; shrink it if the derived height would leave the image.
            let roomY = end.y < start.y ? start.y : bounds.height - start.y
            let w = min(abs(width), roomY * aspectRatio)
            width = width < 0 ? -w : w
            height = end.y < start.y ? -w / aspectRatio : w / aspectRatio
        }
        return CGRect(
            x: min(start.x, start.x + width),
            y: min(start.y, start.y + height),
            width: abs(width),
            height: abs(height)
        )
    }

    override func mouseDown(with event: NSEvent) {
        guard !isInteractionDisabled, !isDiscardConfirmationActive else { return }
        window?.makeFirstResponder(self)
        let viewPoint = convert(event.locationInWindow, from: nil)
        let hit = handle(at: viewPoint)
        // Outside the crop, or anywhere while the crop is still the whole
        // image: drag out a new rect instead of moving/resizing.
        if hit == nil || (hit == .move && isIdentityCrop) {
            activeHandle = .create
        } else {
            activeHandle = hit
        }
        dragStartImagePoint = imagePoint(from: viewPoint)
        dragStartRect = cropRect
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: // Return, keypad Enter
            guard !event.isARepeat, !isInteractionDisabled, !isDiscardConfirmationActive else { return }
            onCommitRequested?()
        case 53: // Escape
            guard !event.isARepeat else { return }
            if let editorWindow = window as? AnnotationEditorWindow,
               editorWindow.closePromptState.isShowingDiscardConfirmation {
                editorWindow.closePromptState.isShowingDiscardConfirmation = false
                return
            }
            onCancelRequested?()
        default:
            super.keyDown(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isInteractionDisabled,
              let handle = activeHandle,
              let startPoint = dragStartImagePoint,
              let startRect = dragStartRect else { return }

        let viewPoint = convert(event.locationInWindow, from: nil)
        let currentPoint = imagePoint(from: viewPoint)
        let dx = currentPoint.x - startPoint.x
        let dy = currentPoint.y - startPoint.y
        let softSnap = snapEnabled && !event.modifierFlags.contains(.command)

        let newRect: CGRect
        switch handle {
        case .create:
            newRect = Self.creationRect(from: startPoint, to: currentPoint, aspectRatio: aspectRatio, in: imageSize)
        case .move:
            newRect = moveRect(startRect, by: CGSize(width: dx, height: dy))
        case .topLeft, .top, .topRight, .left, .right, .bottomLeft, .bottom, .bottomRight:
            newRect = resizeRect(startRect, handle: handle, dx: dx, dy: dy)
        }

        // Snapping moves edges independently, which would break a fixed ratio.
        let keepsRatio = handle == .create && aspectRatio != nil
        let snapped = softSnap && !keepsRatio
            ? CropSnap.snapRect(newRect, to: imageSize, threshold: 6 / zoomScale)
            : newRect
        // Whole pixels, so the size shown is the size exported.
        let clamped = clampToImage(snapped)
        let minX = clamped.minX.rounded(), minY = clamped.minY.rounded()
        let pixelRect = CGRect(x: minX, y: minY, width: clamped.maxX.rounded() - minX, height: clamped.maxY.rounded() - minY)
        guard pixelRect != cropRect else { return }
        cropRect = pixelRect
        onCropRectChanged?(pixelRect)
    }

    override func mouseUp(with event: NSEvent) {
        guard !isInteractionDisabled else {
            activeHandle = nil
            dragStartImagePoint = nil
            dragStartRect = nil
            return
        }
        // Emit the starting rect so the controller can record an undo entry
        // that reverses this gesture (not the per-tick intermediate states).
        if let startRect = dragStartRect, activeHandle != nil, startRect != cropRect {
            onDragEnded?(startRect)
        }
        activeHandle = nil
        dragStartImagePoint = nil
        dragStartRect = nil
        needsDisplay = true
    }

    // MARK: - Rect math

    private func moveRect(_ rect: CGRect, by delta: CGSize) -> CGRect {
        var r = rect.offsetBy(dx: delta.width, dy: delta.height)
        if r.minX < 0 { r.origin.x = 0 }
        if r.minY < 0 { r.origin.y = 0 }
        if r.maxX > imageSize.width { r.origin.x = imageSize.width - r.width }
        if r.maxY > imageSize.height { r.origin.y = imageSize.height - r.height }
        return r
    }

    private func resizeRect(_ start: CGRect, handle: ActiveHandle, dx: CGFloat, dy: CGFloat) -> CGRect {
        var minX = start.minX
        var minY = start.minY
        var maxX = start.maxX
        var maxY = start.maxY

        switch handle {
        case .topLeft: minX += dx; minY += dy
        case .top: minY += dy
        case .topRight: maxX += dx; minY += dy
        case .left: minX += dx
        case .right: maxX += dx
        case .bottomLeft: minX += dx; maxY += dy
        case .bottom: maxY += dy
        case .bottomRight: maxX += dx; maxY += dy
        case .move, .create: break
        }

        // Prevent inverted rects
        if minX > maxX { swap(&minX, &maxX) }
        if minY > maxY { swap(&minY, &maxY) }

        var result = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)

        if let ratio = aspectRatio {
            result = enforceRatio(result, handle: handle, anchor: anchor(for: handle, on: start), ratio: ratio)
        }

        return result
    }

    private func anchor(for handle: ActiveHandle, on rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .top: return CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.maxX, y: rect.midY)
        case .right: return CGPoint(x: rect.minX, y: rect.midY)
        case .bottomLeft: return CGPoint(x: rect.maxX, y: rect.minY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.minY)
        case .bottomRight: return CGPoint(x: rect.minX, y: rect.minY)
        case .move, .create: return CGPoint(x: rect.midX, y: rect.midY)
        }
    }

    private func enforceRatio(_ rect: CGRect, handle: ActiveHandle, anchor: CGPoint, ratio: CGFloat) -> CGRect {
        let w = rect.width
        let h = rect.height

        let newW: CGFloat
        let newH: CGFloat

        switch handle {
        case .left, .right:
            // Horizontal edge drag: width is user intent, derive height.
            newW = w
            newH = w / ratio
        case .top, .bottom:
            // Vertical edge drag: height is user intent, derive width.
            newH = h
            newW = h * ratio
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            // Corner drag: pick dominant axis by which dimension drifted most from ratio.
            let derivedWFromH = h * ratio
            let derivedHFromW = w / ratio
            let useWidth = abs(w - derivedWFromH) > abs(h - derivedHFromW)
            newW = useWidth ? w : derivedWFromH
            newH = useWidth ? derivedHFromW : h
        case .move, .create:
            return rect
        }

        // Anchor at the fixed corner/edge
        let originX: CGFloat
        if abs(anchor.x - rect.maxX) < 1 { originX = anchor.x - newW }
        else if abs(anchor.x - rect.minX) < 1 { originX = anchor.x }
        else { originX = anchor.x - newW / 2 }

        let originY: CGFloat
        if abs(anchor.y - rect.maxY) < 1 { originY = anchor.y - newH }
        else if abs(anchor.y - rect.minY) < 1 { originY = anchor.y }
        else { originY = anchor.y - newH / 2 }

        return CGRect(x: originX, y: originY, width: newW, height: newH)
    }

    private func clampToImage(_ rect: CGRect) -> CGRect {
        let rawMinX = max(0, rect.minX)
        let rawMinY = max(0, rect.minY)
        let rawMaxX = min(imageSize.width, rect.maxX)
        let rawMaxY = min(imageSize.height, rect.maxY)
        let w = max(10, rawMaxX - rawMinX)
        let h = max(10, rawMaxY - rawMinY)
        // Pull the origin back so minimum size never overflows the image.
        let minX = max(0, min(rawMinX, imageSize.width - w))
        let minY = max(0, min(rawMinY, imageSize.height - h))
        return CGRect(x: minX, y: minY, width: w, height: h)
    }
}
