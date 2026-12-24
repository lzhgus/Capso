// App/Sources/Recording/SelectionBorderWindow.swift
import AppKit
import QuartzCore
import RecordingKit
import SharedKit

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
            setFrame(paddedRect, display: false)
            borderView.frame = NSRect(origin: .zero, size: paddedRect.size)
            borderView.syncLayers()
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
    private static let disabledLayerActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "cornerRadius": NSNull(),
        "borderColor": NSNull(),
        "borderWidth": NSNull(),
        "backgroundColor": NSNull(),
        "contentsScale": NSNull(),
        "sublayers": NSNull()
    ]

    private let padding: CGFloat
    private let isInteractive: Bool

    var currentGlobalSelectionRectProvider: (() -> CGRect)?
    var onDragUpdated: ((SelectionBorderHitTarget, CGPoint, CGPoint, CGRect, Bool) -> Void)?
    var onDragEnded: (() -> Void)?

    private var activeDragTarget: SelectionBorderHitTarget?
    private var dragStartScreenPoint: CGPoint = .zero
    private var dragInitialSelectionRect: CGRect = .zero
    private var hoveredTarget: SelectionBorderHitTarget?
    private var lastAppliedCursor: NSCursor?

    // GPU CALayer tree replacing per-resize CPU draw(_:).
    private let rimStripLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    private let borderLayer = CALayer()
    private let handleBarLayers: [CALayer] = (0..<12).map { _ in CALayer() }
    private var layersConfigured = false

    init(frame: NSRect, padding: CGFloat, isInteractive: Bool) {
        self.padding = padding
        self.isInteractive = isInteractive
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        setupLayerTree()
        syncLayers()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func makeBackingLayer() -> CALayer {
        let rootLayer = CALayer()
        rootLayer.actions = Self.disabledLayerActions
        return rootLayer
    }

    override func updateLayer() {
        syncLayers()
    }

    override func layout() {
        super.layout()
        syncLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncLayers()
    }

    private func setupLayerTree() {
        guard !layersConfigured, let rootLayer = self.layer else { return }
        layersConfigured = true
        rootLayer.actions = Self.disabledLayerActions

        let rimColor = NSColor.white.withAlphaComponent(0.02).cgColor
        for strip in rimStripLayers {
            strip.actions = Self.disabledLayerActions
            strip.backgroundColor = rimColor
            strip.isHidden = !isInteractive
            rootLayer.addSublayer(strip)
        }

        borderLayer.actions = Self.disabledLayerActions
        borderLayer.backgroundColor = nil
        borderLayer.borderWidth = 1.0
        rootLayer.addSublayer(borderLayer)

        for bar in handleBarLayers {
            bar.actions = Self.disabledLayerActions
            rootLayer.addSublayer(bar)
        }
    }

    private func applyCursor(_ cursor: NSCursor) {
        guard cursor !== lastAppliedCursor else { return }
        lastAppliedCursor = cursor
        cursor.set()
    }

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
            syncLayers()
        }
        applyCursor(cursor(for: target, isDragging: false))
    }

    override func mouseExited(with event: NSEvent) {
        guard activeDragTarget == nil else { return }
        if hoveredTarget != nil {
            hoveredTarget = nil
            syncLayers()
        }
        let shouldReset = lastAppliedCursor !== NSCursor.arrow
        lastAppliedCursor = nil
        if shouldReset {
            NSCursor.arrow.set()
        }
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
        syncLayers()
        applyCursor(cursor(for: target, isDragging: true))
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
        applyCursor(cursor(for: target, isDragging: true))
    }

    override func mouseUp(with event: NSEvent) {
        guard activeDragTarget != nil else { return }
        let finishedTarget = activeDragTarget
        activeDragTarget = nil
        onDragEnded?()
        applyCursor(cursor(for: finishedTarget, isDragging: false))
        syncLayers()
    }

    func syncLayers() {
        if !layersConfigured {
            setupLayerTree()
        }
        guard layersConfigured else { return }

        let selectionRect = bounds.insetBy(dx: padding, dy: padding)
        let scale = max(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, 1.0)
        let isActive = activeDragTarget != nil || hoveredTarget != nil
        let handleColor = NSColor.white.withAlphaComponent(isActive ? 0.95 : 0.8).cgColor
        let thinBorderColor = NSColor.white.withAlphaComponent(isActive ? 0.55 : 0.3).cgColor
        let handleLength: CGFloat = 16
        let midHandleLength: CGFloat = 8
        let lineWidth: CGFloat = isActive ? 3.0 : 2.5
        let halfLine = lineWidth / 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        layer?.contentsScale = scale

        // Paint a nearly invisible alpha strip along the interactive rim and handles
        // so WindowServer routes border/handle pointer events here while leaving the
        // completely transparent interior click-through to underlying apps.
        if isInteractive {
            let slop = SelectionBorderGeometry.rimHitSlop
            let rimThickness = slop * 2
            let sideHeight = max(0, selectionRect.height - rimThickness)
            let rimRects: [CGRect] = [
                CGRect(x: selectionRect.minX - slop, y: selectionRect.maxY - slop, width: selectionRect.width + rimThickness, height: rimThickness),
                CGRect(x: selectionRect.minX - slop, y: selectionRect.minY - slop, width: selectionRect.width + rimThickness, height: rimThickness),
                CGRect(x: selectionRect.minX - slop, y: selectionRect.minY + slop, width: rimThickness, height: sideHeight),
                CGRect(x: selectionRect.maxX - slop, y: selectionRect.minY + slop, width: rimThickness, height: sideHeight)
            ]
            for (strip, rect) in zip(rimStripLayers, rimRects) {
                if rect.width > 0 && rect.height > 0 {
                    strip.isHidden = false
                    if strip.frame != rect { strip.frame = rect }
                } else {
                    strip.isHidden = true
                }
            }
        } else {
            for strip in rimStripLayers {
                strip.isHidden = true
            }
        }

        // Thin selection border centered on selectionRect
        let borderFrame = selectionRect.insetBy(dx: -0.5, dy: -0.5)
        if borderLayer.frame != borderFrame {
            borderLayer.frame = borderFrame
        }
        borderLayer.borderColor = thinBorderColor
        borderLayer.contentsScale = scale

        let minX = selectionRect.minX
        let maxX = selectionRect.maxX
        let minY = selectionRect.minY
        let maxY = selectionRect.maxY
        let midX = selectionRect.midX
        let midY = selectionRect.midY

        let barRects: [CGRect] = [
            // Top-left corner (horizontal + vertical)
            CGRect(x: minX - halfLine, y: maxY - halfLine, width: handleLength + lineWidth, height: lineWidth),
            CGRect(x: minX - halfLine, y: maxY - handleLength - halfLine, width: lineWidth, height: handleLength + lineWidth),
            // Top-right corner
            CGRect(x: maxX - handleLength - halfLine, y: maxY - halfLine, width: handleLength + lineWidth, height: lineWidth),
            CGRect(x: maxX - halfLine, y: maxY - handleLength - halfLine, width: lineWidth, height: handleLength + lineWidth),
            // Bottom-left corner
            CGRect(x: minX - halfLine, y: minY - halfLine, width: handleLength + lineWidth, height: lineWidth),
            CGRect(x: minX - halfLine, y: minY - halfLine, width: lineWidth, height: handleLength + lineWidth),
            // Bottom-right corner
            CGRect(x: maxX - handleLength - halfLine, y: minY - halfLine, width: handleLength + lineWidth, height: lineWidth),
            CGRect(x: maxX - halfLine, y: minY - halfLine, width: lineWidth, height: handleLength + lineWidth),
            // Edge midpoint handles (top, bottom, left, right)
            CGRect(x: midX - midHandleLength - halfLine, y: maxY - halfLine, width: midHandleLength * 2 + lineWidth, height: lineWidth),
            CGRect(x: midX - midHandleLength - halfLine, y: minY - halfLine, width: midHandleLength * 2 + lineWidth, height: lineWidth),
            CGRect(x: minX - halfLine, y: midY - midHandleLength - halfLine, width: lineWidth, height: midHandleLength * 2 + lineWidth),
            CGRect(x: maxX - halfLine, y: midY - midHandleLength - halfLine, width: lineWidth, height: midHandleLength * 2 + lineWidth)
        ]

        for (bar, rect) in zip(handleBarLayers, barRects) {
            if bar.frame != rect {
                bar.frame = rect
            }
            bar.cornerRadius = halfLine
            bar.backgroundColor = handleColor
            bar.contentsScale = scale
        }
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
