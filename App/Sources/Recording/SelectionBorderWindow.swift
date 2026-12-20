// App/Sources/Recording/SelectionBorderWindow.swift
import AppKit
import RecordingKit

/// Shows the selected recording area with interactive corner/edge resize handles and a draggable rim.
/// Keeps the interior click-through so underlying apps remain visible and accessible.
/// Persists while the pre-recording toolbar is visible.
@MainActor
final class SelectionBorderWindow: NSPanel {
    private let boundaryScreen: NSScreen
    private let isInteractive: Bool
    private var currentSelectionRect: CGRect
    private let borderView: SelectionBorderView

    var selectionRect: CGRect { currentSelectionRect }
    var onSelectionRectChanged: ((CGRect) -> Void)?
    var onSelectionRectChangeEnded: ((CGRect) -> Void)?

    init(
        selectionRect: CGRect,
        screen: NSScreen,
        isInteractive: Bool = true,
        onSelectionRectChanged: ((CGRect) -> Void)? = nil,
        onSelectionRectChangeEnded: ((CGRect) -> Void)? = nil
    ) {
        self.boundaryScreen = screen
        self.isInteractive = isInteractive
        self.currentSelectionRect = selectionRect
        self.onSelectionRectChanged = onSelectionRectChanged
        self.onSelectionRectChangeEnded = onSelectionRectChangeEnded

        let paddedRect = SelectionBorderGeometry.windowFrame(for: selectionRect)
        let view = SelectionBorderView(
            frame: NSRect(origin: .zero, size: paddedRect.size),
            padding: SelectionBorderGeometry.padding,
            isInteractive: isInteractive
        )
        self.borderView = view

        super.init(
            contentRect: paddedRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .screenSaver
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = !isInteractive
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.hidesOnDeactivate = false
        self.acceptsMouseMovedEvents = isInteractive

        view.onDragUpdated = { [weak self] target, startScreenPoint, currentScreenPoint, initialRect, lockAspect in
            self?.handleDrag(
                target: target,
                initialRect: initialRect,
                startScreenPoint: startScreenPoint,
                currentScreenPoint: currentScreenPoint,
                lockAspectRatio: lockAspect
            )
        }
        view.onDragEnded = { [weak self] in
            guard let self else { return }
            self.onSelectionRectChangeEnded?(self.currentSelectionRect)
        }
        view.currentGlobalSelectionRectProvider = { [weak self] in
            self?.currentSelectionRect ?? .zero
        }
        self.contentView = view
    }

    func updateSelectionRect(_ newRect: CGRect) {
        currentSelectionRect = newRect
        let paddedRect = SelectionBorderGeometry.windowFrame(for: newRect)
        guard paddedRect != frame else { return }
        if paddedRect.size == frame.size {
            setFrameOrigin(paddedRect.origin)
        } else {
            setFrame(paddedRect, display: true)
            borderView.frame = NSRect(origin: .zero, size: paddedRect.size)
            borderView.needsDisplay = true
        }
    }

    func show() { orderFrontRegardless() }

    private func handleDrag(
        target: SelectionBorderHitTarget,
        initialRect: CGRect,
        startScreenPoint: CGPoint,
        currentScreenPoint: CGPoint,
        lockAspectRatio: Bool
    ) {
        let updated = SelectionBorderGeometry.applyDrag(
            target: target,
            initialRect: initialRect,
            startPoint: startScreenPoint,
            currentPoint: currentScreenPoint,
            bounds: boundaryScreen.frame,
            lockAspectRatio: lockAspectRatio
        )
        guard updated != currentSelectionRect else { return }
        updateSelectionRect(updated)
        onSelectionRectChanged?(updated)
    }
}

private final class SelectionBorderView: NSView {
    private let padding: CGFloat
    private let isInteractive: Bool

    var currentGlobalSelectionRectProvider: (() -> CGRect)?
    var onDragUpdated: ((SelectionBorderHitTarget, CGPoint, CGPoint, CGRect, Bool) -> Void)?
    var onDragEnded: (() -> Void)?

    private var activeDragTarget: SelectionBorderHitTarget?
    private var dragStartScreenPoint: CGPoint = .zero
    private var dragInitialSelectionRect: CGRect = .zero
    private var hoveredTarget: SelectionBorderHitTarget?

    init(frame: NSRect, padding: CGFloat, isInteractive: Bool) {
        self.padding = padding
        self.isInteractive = isInteractive
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        isInteractive
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        guard isInteractive else { return }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive else { return nil }
        let localPoint = convert(point, from: superview)
        let selectionRect = bounds.insetBy(dx: padding, dy: padding)
        guard SelectionBorderGeometry.hitTarget(at: localPoint, selectionRect: selectionRect) != nil else {
            return nil
        }
        return self
    }

    override func mouseMoved(with event: NSEvent) {
        guard isInteractive, activeDragTarget == nil else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        let selectionRect = bounds.insetBy(dx: padding, dy: padding)
        let target = SelectionBorderGeometry.hitTarget(at: localPoint, selectionRect: selectionRect)
        if target != hoveredTarget {
            hoveredTarget = target
            needsDisplay = true
        }
        cursor(for: target, isDragging: false).set()
    }

    override func mouseExited(with event: NSEvent) {
        guard activeDragTarget == nil else { return }
        if hoveredTarget != nil {
            hoveredTarget = nil
            needsDisplay = true
        }
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        let selectionRect = bounds.insetBy(dx: padding, dy: padding)
        guard let target = SelectionBorderGeometry.hitTarget(at: localPoint, selectionRect: selectionRect) else {
            return
        }
        activeDragTarget = target
        dragStartScreenPoint = NSEvent.mouseLocation
        dragInitialSelectionRect = currentGlobalSelectionRectProvider?() ?? .zero
        hoveredTarget = target
        needsDisplay = true
        cursor(for: target, isDragging: true).set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isInteractive, let target = activeDragTarget else { return }
        let lockAspect = event.modifierFlags.contains(.shift)
        onDragUpdated?(
            target,
            dragStartScreenPoint,
            NSEvent.mouseLocation,
            dragInitialSelectionRect,
            lockAspect
        )
        cursor(for: target, isDragging: true).set()
    }

    override func mouseUp(with event: NSEvent) {
        guard activeDragTarget != nil else { return }
        let finishedTarget = activeDragTarget
        activeDragTarget = nil
        onDragEnded?()
        cursor(for: finishedTarget, isDragging: false).set()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        let selectionRect = bounds.insetBy(dx: padding, dy: padding)

        // Paint a nearly invisible alpha strip along the interactive rim and handles
        // so WindowServer routes border/handle pointer events here while leaving the
        // completely transparent interior click-through to underlying apps.
        if isInteractive {
            let rimWidth = SelectionBorderGeometry.rimHitSlop * 2
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.02).cgColor)
            context.setLineWidth(rimWidth)
            context.stroke(selectionRect)
        }

        let isActive = activeDragTarget != nil || hoveredTarget != nil
        let borderColor = NSColor.white.withAlphaComponent(isActive ? 0.95 : 0.8).cgColor
        let handleLength: CGFloat = 16
        let lineWidth: CGFloat = isActive ? 3.0 : 2.5

        // Draw selection border (thin, subtle)
        context.setStrokeColor(NSColor.white.withAlphaComponent(isActive ? 0.55 : 0.3).cgColor)
        context.setLineWidth(1.0)
        context.stroke(selectionRect)

        // Draw corner handles (L-shaped).
        context.setStrokeColor(borderColor)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)

        let minX = selectionRect.minX
        let maxX = selectionRect.maxX
        let minY = selectionRect.minY
        let maxY = selectionRect.maxY

        // Top-left corner
        drawCorner(context: context, x: minX, y: maxY, dx: handleLength, dy: -handleLength)
        // Top-right corner
        drawCorner(context: context, x: maxX, y: maxY, dx: -handleLength, dy: -handleLength)
        // Bottom-left corner
        drawCorner(context: context, x: minX, y: minY, dx: handleLength, dy: handleLength)
        // Bottom-right corner
        drawCorner(context: context, x: maxX, y: minY, dx: -handleLength, dy: handleLength)

        // Draw edge midpoint handles (small lines)
        let midHandleLength: CGFloat = 8

        // Top edge center
        let topMidX = selectionRect.midX
        context.move(to: CGPoint(x: topMidX - midHandleLength, y: maxY))
        context.addLine(to: CGPoint(x: topMidX + midHandleLength, y: maxY))
        context.strokePath()

        // Bottom edge center
        context.move(to: CGPoint(x: topMidX - midHandleLength, y: minY))
        context.addLine(to: CGPoint(x: topMidX + midHandleLength, y: minY))
        context.strokePath()

        // Left edge center
        let leftMidY = selectionRect.midY
        context.move(to: CGPoint(x: minX, y: leftMidY - midHandleLength))
        context.addLine(to: CGPoint(x: minX, y: leftMidY + midHandleLength))
        context.strokePath()

        // Right edge center
        context.move(to: CGPoint(x: maxX, y: leftMidY - midHandleLength))
        context.addLine(to: CGPoint(x: maxX, y: leftMidY + midHandleLength))
        context.strokePath()
    }

    private func drawCorner(context: CGContext, x: CGFloat, y: CGFloat, dx: CGFloat, dy: CGFloat) {
        // Horizontal arm
        context.move(to: CGPoint(x: x, y: y))
        context.addLine(to: CGPoint(x: x + dx, y: y))
        context.strokePath()

        // Vertical arm
        context.move(to: CGPoint(x: x, y: y))
        context.addLine(to: CGPoint(x: x, y: y + dy))
        context.strokePath()
    }

    private func cursor(for target: SelectionBorderHitTarget?, isDragging: Bool) -> NSCursor {
        guard let target else { return .arrow }
        switch target {
        case .move:
            return isDragging ? .closedHand : .openHand
        case .resize(let handle):
            switch handle {
            case .left, .right:
                return .resizeLeftRight
            case .top, .bottom:
                return .resizeUpDown
            case .topLeft, .bottomRight:
                return .crosshair
            case .topRight, .bottomLeft:
                return .crosshair
            }
        }
    }
}
