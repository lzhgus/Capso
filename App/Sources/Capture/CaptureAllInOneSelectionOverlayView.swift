import AppKit
import CaptureKit
import SharedKit

/// Internal rather than file-private so interaction tests can drive its
/// mouse/flags handling directly.
final class AllInOneSelectionOverlayView: NSView {
    var onSelectionPreviewChanged: ((CGRect) -> Void)?
    var onSelectionChanged: ((CGRect) -> Void)?
    var passesThroughSelectionBody = false {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    private enum DragOperation {
        case none
        case move(startRect: CGRect, startPoint: CGPoint)
        case resize(handle: CaptureSelectionResizeHandle, startRect: CGRect)
        case create(startPoint: CGPoint)
    }

    private var selectionRect: CGRect {
        didSet {
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
            updateAccessibilityValue(postNotification: true)
        }
    }
    private let minSelectionSize: CGSize
    private var activePreset: CapturePreset
    private let hitSlop: CGFloat = 26
    /// Resize hot-zone reach while annotating (`passesThroughSelectionBody`).
    /// The inner reach stays thin so a drag starting near—but inside—the edge
    /// begins an annotation instead of a resize; it still covers the 3.5pt
    /// inner radius of the drawn handle dots so clicking a visible handle
    /// always resizes. The outer reach stays generous because nothing outside
    /// the selection competes for those points.
    private let annotationInnerHitSlop: CGFloat = 4
    private let annotationOuterHitSlop: CGFloat = 12
    private var dragOperation: DragOperation = .none
    /// Holding Space lets a drag inside the selection move it, even while annotating.
    var isSpaceHeld = false {
        didSet {
            guard isSpaceHeld != oldValue else { return }
            window?.invalidateCursorRects(for: self)
            if let window {
                updateCursor(for: convert(window.mouseLocationOutsideOfEventStream, from: nil))
            }
        }
    }
    private var trackingArea: NSTrackingArea?
    /// Whether Shift is currently held, locking the drag to a 1:1 square.
    private var squareLock = false
    /// Whether the configurable extra key (default C) is held.
    private var centerLockKeyHeld = false
    /// Extra key that, with Shift, grows a create-drag from the click center.
    var squareCenterLockShortcut = SquareCenterLockShortcut.default
    /// Last pointer location during a drag, so a live Shift toggle can recompute.
    private var lastDragPoint: CGPoint = .zero

    init(
        frame: CGRect,
        selectionRect: CGRect,
        minSelectionSize: CGSize,
        activePreset: CapturePreset
    ) {
        self.selectionRect = selectionRect.standardized
        self.minSelectionSize = minSelectionSize
        self.activePreset = activePreset
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Selection size")
        updateAccessibilityValue(postNotification: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if passesThroughSelectionBody,
           !wantsMouseEvents(at: point) {
            return nil
        }

        return super.hitTest(point)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    func setSelectionRect(_ selectionRect: CGRect) {
        self.selectionRect = selectionRect.standardized
    }

    private func updateAccessibilityValue(postNotification: Bool) {
        setAccessibilityValue(CaptureSelectionChromeLayout.dimensionText(for: selectionRect.size))
        if postNotification {
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }

    func setActivePreset(_ preset: CapturePreset) {
        activePreset = preset
        window?.invalidateCursorRects(for: self)
    }

    override func updateTrackingAreas() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }

        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        self.trackingArea = trackingArea

        super.updateTrackingAreas()
    }

    override func resetCursorRects() {
        super.resetCursorRects()

        let rect = selectionRect.standardized
        guard rect.width > 0, rect.height > 0 else { return }

        if activePreset.isFixedSize {
            addCursorRect(rect, cursor: .openHand)
            return
        }

        // Match `hitTarget(at:)`: while annotating, the resize zones stay thin
        // inside the selection so they don't overlap the annotation area.
        let innerSlop = passesThroughSelectionBody ? annotationInnerHitSlop : hitSlop
        let outerSlop = passesThroughSelectionBody ? annotationOuterHitSlop : hitSlop
        let bandWidth = innerSlop + outerSlop
        let horizontalEdgeWidth = max(0, rect.width - innerSlop * 2)
        let verticalEdgeHeight = max(0, rect.height - innerSlop * 2)

        addCursorRect(
            CGRect(x: rect.minX - outerSlop, y: rect.maxY - innerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.topLeft
        )
        addCursorRect(
            CGRect(x: rect.maxX - innerSlop, y: rect.maxY - innerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.topRight
        )
        addCursorRect(
            CGRect(x: rect.maxX - innerSlop, y: rect.minY - outerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.bottomRight
        )
        addCursorRect(
            CGRect(x: rect.minX - outerSlop, y: rect.minY - outerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.bottomLeft
        )

        if horizontalEdgeWidth > 0 {
            addCursorRect(
                CGRect(x: rect.minX + innerSlop, y: rect.maxY - innerSlop, width: horizontalEdgeWidth, height: bandWidth),
                cursor: AllInOneResizeCursor.vertical
            )
            addCursorRect(
                CGRect(x: rect.minX + innerSlop, y: rect.minY - outerSlop, width: horizontalEdgeWidth, height: bandWidth),
                cursor: AllInOneResizeCursor.vertical
            )
        }

        if verticalEdgeHeight > 0 {
            addCursorRect(
                CGRect(x: rect.minX - outerSlop, y: rect.minY + innerSlop, width: bandWidth, height: verticalEdgeHeight),
                cursor: AllInOneResizeCursor.horizontal
            )
            addCursorRect(
                CGRect(x: rect.maxX - innerSlop, y: rect.minY + innerSlop, width: bandWidth, height: verticalEdgeHeight),
                cursor: AllInOneResizeCursor.horizontal
            )
        }

        if !passesThroughSelectionBody || isSpaceHeld {
            let bodyRect = rect.insetBy(dx: innerSlop, dy: innerSlop)
            if bodyRect.width > 0, bodyRect.height > 0 {
                addCursorRect(bodyRect, cursor: .openHand)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)

        let point = convert(event.locationInWindow, from: nil)
        // Seed the pointer and Shift state before any early return (including
        // the fixed-size move path) so a Shift press that lands before the first
        // mouseDragged recomputes from this press point instead of `.zero` or the
        // previous drag's endpoint.
        lastDragPoint = point
        squareLock = event.modifierFlags.contains(.shift)
        centerLockKeyHeld = isCenterLockKeyPressed(alongside: event)

        if let fixedSize = activePreset.fixedPixelSize {
            if hitTarget(at: point) != nil {
                dragOperation = .move(startRect: selectionRect, startPoint: point)
                NSCursor.closedHand.set()
                return
            }

            let fixedRect = CaptureSelectionGeometry.fixedSize(
                CGSize(width: fixedSize.width, height: fixedSize.height),
                centeredAt: point,
                in: bounds
            )
            selectionRect = fixedRect
            dragOperation = .move(startRect: fixedRect, startPoint: point)
            onSelectionPreviewChanged?(selectionRect)
            NSCursor.closedHand.set()
            return
        }

        switch hitTarget(at: point) {
        case .resize(let handle):
            dragOperation = .resize(handle: handle, startRect: selectionRect)
            cursor(for: .resize(handle), at: point).set()
        case .move:
            dragOperation = .move(startRect: selectionRect, startPoint: point)
            NSCursor.closedHand.set()
        case nil:
            dragOperation = .create(startPoint: point)
            NSCursor.crosshair.set()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        lastDragPoint = point
        squareLock = event.modifierFlags.contains(.shift)
        updateSelectionForDrag(to: point)
    }

    override func flagsChanged(with event: NSEvent) {
        handleFlagsChanged(event)
        super.flagsChanged(with: event)
    }

    /// Holding or releasing Shift mid-drag re-runs the current drag against the
    /// last pointer location so the square lock engages/releases live. Shared
    /// entry for the view's `flagsChanged` and the window's local flags monitor,
    /// so the toggle lands even when this view is not first responder.
    func handleFlagsChanged(_ event: NSEvent) {
        let nextSquareLock = event.modifierFlags.contains(.shift)
        guard nextSquareLock != squareLock else { return }
        squareLock = nextSquareLock
        if case .none = dragOperation { return }
        updateSelectionForDrag(to: lastDragPoint)
    }

    /// Shared entry for key-down/up from the view and the window's local
    /// monitor. Returns `true` when the extra key was handled and should not
    /// propagate (so ⌘⇧C can still copy).
    @discardableResult
    func handleCenterLockKeyEvent(_ event: NSEvent) -> Bool {
        guard event.keyCode == squareCenterLockShortcut.keyCode, !event.isARepeat else {
            return false
        }

        if event.type == .keyUp {
            centerLockKeyHeld = false
            if case .create = dragOperation {
                updateSelectionForDrag(to: lastDragPoint)
            }
            return event.modifierFlags.contains(.shift) || isCreateDrag
        }

        if !event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            return false
        }

        let shouldConsume = event.modifierFlags.contains(.shift) || isCreateDrag
        guard shouldConsume else { return false }

        centerLockKeyHeld = true
        if case .create = dragOperation {
            updateSelectionForDrag(to: lastDragPoint)
        }
        return true
    }

    private var isCreateDrag: Bool {
        if case .create = dragOperation { return true }
        return false
    }

    private func isCenterLockKeyPressed(alongside event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .option, .control]).isEmpty
            && squareCenterLockShortcut.isHardwareKeyPressed
    }

    private var isCenterLocked: Bool {
        squareLock && centerLockKeyHeld
    }

    /// Applies the active drag operation for a pointer location, honoring the
    /// resolved aspect ratio (Shift locks to 1:1, otherwise the preset ratio).
    private func updateSelectionForDrag(to point: CGPoint) {
        let ratio = CaptureSelectionGeometry.selectionAspectRatio(
            presetRatio: activePreset.isFixedSize ? nil : activePreset.ratio,
            squareLock: squareLock
        )

        switch dragOperation {
        case .none:
            return
        case let .move(startRect, startPoint):
            selectionRect = CaptureSelectionGeometry.move(
                startRect,
                by: CGVector(dx: point.x - startPoint.x, dy: point.y - startPoint.y),
                in: bounds
            )
        case let .resize(handle, startRect):
            if let ratio {
                selectionRect = CaptureSelectionGeometry.resize(
                    startRect,
                    handle: handle,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize,
                    aspectRatio: ratio
                )
            } else {
                selectionRect = CaptureSelectionGeometry.resize(
                    startRect,
                    handle: handle,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize
                )
            }
        case let .create(startPoint):
            if let ratio {
                selectionRect = CaptureSelectionGeometry.rect(
                    from: startPoint,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize,
                    aspectRatio: ratio,
                    centered: isCenterLocked
                )
            } else {
                selectionRect = CaptureSelectionGeometry.rect(
                    from: startPoint,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize
                )
            }
        }

        onSelectionPreviewChanged?(selectionRect)
    }

    override func mouseUp(with event: NSEvent) {
        guard case .none = dragOperation else {
            dragOperation = .none
            onSelectionChanged?(selectionRect)
            updateCursor(for: convert(event.locationInWindow, from: nil))
            return
        }
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(for: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func keyDown(with event: NSEvent) {
        if handleCenterLockKeyEvent(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if handleCenterLockKeyEvent(event) {
            return
        }
        super.keyUp(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = selectionRect.standardized

        context.saveGState()
        context.setFillColor(NSColor.black.withAlphaComponent(0.32).cgColor)
        context.fill(bounds)
        context.setBlendMode(.clear)
        context.fill(rect)
        context.restoreGState()

        drawSelectionBorder(in: context, rect: rect)
        drawDimensionHUD(in: context, selectionRect: rect)
        drawSelectionHandles(in: context, rect: rect)
    }

    private func updateCursor(for point: CGPoint) {
        guard wantsMouseEvents(at: point) else { return }

        if activePreset.isFixedSize {
            if selectionRect.contains(point) {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
            return
        }

        cursor(
            for: hitTarget(at: point),
            at: point,
        ).set()
    }

    /// Hit test used by mouse handling, cursor feedback, and event pass-through.
    /// While annotating (`passesThroughSelectionBody`), the resize hot zone
    /// reaches only a few points inside the selection so near-edge drags can
    /// start an annotation; during initial selection the full `hitSlop` applies.
    private func hitTarget(at point: CGPoint) -> CaptureSelectionHitTarget? {
        if passesThroughSelectionBody {
            return CaptureSelectionGeometry.hitTarget(
                at: point,
                selectionRect: selectionRect,
                innerSlop: annotationInnerHitSlop,
                outerSlop: annotationOuterHitSlop
            )
        }
        return CaptureSelectionGeometry.hitTarget(
            at: point,
            selectionRect: selectionRect,
            hitSlop: hitSlop
        )
    }

    func wantsMouseEvents(at point: CGPoint) -> Bool {
        guard passesThroughSelectionBody else { return true }
        // Keep capturing for the whole gesture once a drag starts: the window's
        // ignoresMouseEvents is re-evaluated on every event, so without this a
        // pointer that strays from the edge mid-resize (min-size clamping,
        // aspect ratio, fast movement) would flip the window to click-through
        // and the drag would lose its mouseUp.
        if case .none = dragOperation {} else { return true }

        switch hitTarget(at: point) {
        case .resize:
            return true
        case .move:
            return isSpaceHeld
        case nil:
            return true
        }
    }

    private func cursor(for target: CaptureSelectionHitTarget?, at point: CGPoint) -> NSCursor {
        switch target {
        case .move:
            return .openHand
        case .resize(.left), .resize(.right):
            return AllInOneResizeCursor.horizontal
        case .resize(.top), .resize(.bottom):
            return AllInOneResizeCursor.vertical
        case .resize(.topLeft):
            return AllInOneResizeCursor.topLeft
        case .resize(.topRight):
            return AllInOneResizeCursor.topRight
        case .resize(.bottomRight):
            return AllInOneResizeCursor.bottomRight
        case .resize(.bottomLeft):
            return AllInOneResizeCursor.bottomLeft
        case nil:
            return .arrow
        }
    }

    private func drawSelectionBorder(in context: CGContext, rect: CGRect) {
        context.saveGState()
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.55).cgColor)
        context.setLineWidth(3)
        context.stroke(rect)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.5)
        context.stroke(rect)
        context.restoreGState()
    }

    private func drawSelectionHandles(in context: CGContext, rect: CGRect) {
        let handles = CaptureSelectionChromeLayout.visibleHandles(
            for: rect.size,
            isFixedSize: activePreset.isFixedSize
        )
        for handle in handles {
            let center = point(for: handle, in: rect)
            let handleRect = CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7)

            context.saveGState()
            context.setShadow(
                offset: .zero,
                blur: 4,
                color: NSColor.black.withAlphaComponent(0.55).cgColor
            )
            context.setFillColor(NSColor.white.cgColor)
            context.setStrokeColor(NSColor.black.withAlphaComponent(0.65).cgColor)
            context.setLineWidth(1)
            context.addEllipse(in: handleRect)
            context.drawPath(using: .fillStroke)
            context.restoreGState()
        }
    }

    private func point(for handle: CaptureSelectionResizeHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft:
            return CGPoint(x: rect.minX, y: rect.maxY)
        case .top:
            return CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight:
            return CGPoint(x: rect.maxX, y: rect.maxY)
        case .right:
            return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight:
            return CGPoint(x: rect.maxX, y: rect.minY)
        case .bottom:
            return CGPoint(x: rect.midX, y: rect.minY)
        case .bottomLeft:
            return CGPoint(x: rect.minX, y: rect.minY)
        case .left:
            return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func drawDimensionHUD(in context: CGContext, selectionRect: CGRect) {
        let text = CaptureSelectionChromeLayout.dimensionText(for: selectionRect.size) as NSString
        let font = NSFont.safeMonospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let textSize = text.size(withAttributes: attributes)
        let horizontalPadding: CGFloat = 8
        let verticalPadding: CGFloat = 5
        let hudSize = CGSize(
            width: textSize.width + horizontalPadding * 2,
            height: textSize.height + verticalPadding * 2
        )
        let origin = CaptureSelectionChromeLayout.dimensionHUDOrigin(
            selectionRect: selectionRect,
            hudSize: hudSize,
            in: bounds
        )
        let hudRect = CGRect(origin: origin, size: hudSize)
        let hudPath = CGPath(
            roundedRect: hudRect,
            cornerWidth: 6,
            cornerHeight: 6,
            transform: nil
        )

        context.saveGState()
        context.setFillColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        context.addPath(hudPath)
        context.fillPath()
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        context.setLineWidth(0.5)
        context.addPath(hudPath)
        context.strokePath()
        context.restoreGState()

        text.draw(
            at: CGPoint(x: origin.x + horizontalPadding, y: origin.y + verticalPadding),
            withAttributes: attributes
        )
    }
}

@MainActor
private enum AllInOneResizeCursor {
    static let vertical = makeCursor(axis: CGVector(dx: 0, dy: 1))
    static let horizontal = makeCursor(axis: CGVector(dx: 1, dy: 0))
    static let topLeft = makeCursor(axis: CGVector(dx: -1, dy: 1))
    static let topRight = makeCursor(axis: CGVector(dx: 1, dy: 1))
    static let bottomRight = makeCursor(axis: CGVector(dx: 1, dy: -1))
    static let bottomLeft = makeCursor(axis: CGVector(dx: -1, dy: -1))

    private static func makeCursor(axis: CGVector) -> NSCursor {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()

        drawCursorTriangles(
            center: CGPoint(x: size.width / 2, y: size.height / 2),
            axis: axis,
            color: NSColor.black.withAlphaComponent(0.70),
            lineWidth: 2.8
        )
        drawCursorTriangles(
            center: CGPoint(x: size.width / 2, y: size.height / 2),
            axis: axis,
            color: .white,
            lineWidth: 1.25
        )

        image.unlockFocus()
        return NSCursor(image: image, hotSpot: CGPoint(x: size.width / 2, y: size.height / 2))
    }

    private static func drawCursorTriangles(
        center: CGPoint,
        axis: CGVector,
        color: NSColor,
        lineWidth: CGFloat
    ) {
        let length = max(1, hypot(axis.dx, axis.dy))
        let ux = axis.dx / length
        let uy = axis.dy / length
        let px = -uy
        let py = ux
        let tipOffset: CGFloat = 6.2
        let baseOffset: CGFloat = 2.2
        let halfBase: CGFloat = 3.1
        let forward = CGPoint(x: center.x + ux * tipOffset, y: center.y + uy * tipOffset)
        let forwardBase = CGPoint(x: center.x + ux * baseOffset, y: center.y + uy * baseOffset)
        let backward = CGPoint(x: center.x - ux * tipOffset, y: center.y - uy * tipOffset)
        let backwardBase = CGPoint(x: center.x - ux * baseOffset, y: center.y - uy * baseOffset)

        color.setStroke()

        let path = NSBezierPath()
        path.lineJoinStyle = .round
        path.lineWidth = lineWidth

        path.move(to: forward)
        path.line(to: CGPoint(x: forwardBase.x + px * halfBase, y: forwardBase.y + py * halfBase))
        path.move(to: forward)
        path.line(to: CGPoint(x: forwardBase.x - px * halfBase, y: forwardBase.y - py * halfBase))
        path.move(to: backward)
        path.line(to: CGPoint(x: backwardBase.x + px * halfBase, y: backwardBase.y + py * halfBase))
        path.move(to: backward)
        path.line(to: CGPoint(x: backwardBase.x - px * halfBase, y: backwardBase.y - py * halfBase))
        path.stroke()
    }
}
