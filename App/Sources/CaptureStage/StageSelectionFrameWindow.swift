import AppKit
import CaptureKit
import QuartzCore
import SharedKit

/// Shared selection-frame `NSPanel` that transitions in place across:
/// - `.liveInteractive` (hollow `0.02`-alpha rim + 8 resize handles; interior/exterior click- & scroll-through)
/// - `.livePassive` (static white selection frame without handles for window-target pre-recording staging)
/// - `.marchingAntsPassive` (animated blue dashed border strictly outside `selectionRect` for active long capture)
/// - `.countdownPassive` (clean 2pt white border strictly outside `selectionRect` for Self-Timer & Recording countdowns)
/// - `.hidden`
///
/// Always configures `sharingType = .none` and `canBecomeKey = false` so live snapshots
/// (`CGDisplayCreateImage`) and ScreenCaptureKit never capture the frame, and clicks never steal focus.
@MainActor
final class StageSelectionFrameWindow: NSPanel {
    enum Presentation: Equatable {
        case hidden
        case liveInteractive(selectionRect: CGRect)
        case livePassive(selectionRect: CGRect)
        case marchingAntsPassive(selectionRect: CGRect)
        case countdownPassive(selectionRect: CGRect)
    }

    nonisolated static let marchingAntsLineWidth: CGFloat = 2.5
    nonisolated static let marchingAntsOuterMargin: CGFloat = 0.5
    nonisolated static let countdownLineWidth: CGFloat = 2.0
    nonisolated static let countdownOuterMargin: CGFloat = 4.0

    private var dragBounds: CGRect
    private(set) var presentation: Presentation = .hidden
    private var currentSelectionRect: CGRect = .zero
    private let frameContentView: StageSelectionFrameView

    var onSelectionRectChanged: ((CGRect) -> Void)?
    var onSelectionRectChangeEnded: ((CGRect) -> Void)?
    var isDragging: Bool { frameContentView.isDragging }
    var strokeRectForTesting: CGRect { frameContentView.strokeRectForTesting }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(
        screen: NSScreen,
        dragBounds: CGRect? = nil,
        inwardHitSlop: CGFloat = SelectionBorderGeometry.rimHitSlop,
        level: NSWindow.Level = OverlayWindowLevel.stageFrame
    ) {
        self.dragBounds = dragBounds ?? screen.frame
        let view = StageSelectionFrameView(frame: .zero, inwardHitSlop: inwardHitSlop)
        self.frameContentView = view

        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = level
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.sharingType = .none
        self.animationBehavior = .none
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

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

    /// Applies `presentation` in place without destroying or recreating the window.
    /// `selectionRect` inside `presentation` is in global AppKit screen coordinates (bottom-left origin).
    func apply(_ presentation: Presentation, dragBounds: CGRect? = nil) {
        if let dragBounds {
            self.dragBounds = dragBounds
        }
        self.presentation = presentation

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        switch presentation {
        case .hidden:
            ignoresMouseEvents = true
            acceptsMouseMovedEvents = false
            frameContentView.applyStyle(.hidden)
            orderOut(nil)

        case .liveInteractive(let rect):
            currentSelectionRect = rect
            let targetFrame = SelectionBorderGeometry.windowFrame(for: rect)
            ignoresMouseEvents = false
            acceptsMouseMovedEvents = true
            applyWindowFrame(targetFrame)
            frameContentView.applyStyle(.interactiveBorder(padding: SelectionBorderGeometry.padding))
            orderFrontRegardless()

        case .livePassive(let rect):
            currentSelectionRect = rect
            let targetFrame = SelectionBorderGeometry.windowFrame(for: rect)
            ignoresMouseEvents = true
            acceptsMouseMovedEvents = false
            applyWindowFrame(targetFrame)
            frameContentView.applyStyle(.passiveBorder(padding: SelectionBorderGeometry.padding))
            orderFrontRegardless()

        case .marchingAntsPassive(let rect):
            applyPassiveStroke(
                selectionRect: rect,
                lineWidth: Self.marchingAntsLineWidth,
                outerMargin: Self.marchingAntsOuterMargin,
                style: .marchingAnts(
                    lineWidth: Self.marchingAntsLineWidth,
                    outerMargin: Self.marchingAntsOuterMargin
                )
            )

        case .countdownPassive(let rect):
            applyPassiveStroke(
                selectionRect: rect,
                lineWidth: Self.countdownLineWidth,
                outerMargin: Self.countdownOuterMargin,
                style: .countdown(
                    lineWidth: Self.countdownLineWidth,
                    outerMargin: Self.countdownOuterMargin
                )
            )
        }

        CATransaction.commit()
    }

    private func applyPassiveStroke(
        selectionRect rect: CGRect,
        lineWidth: CGFloat,
        outerMargin: CGFloat,
        style: StageSelectionFrameView.Style
    ) {
        currentSelectionRect = rect
        let layout = ScrollCaptureGeometry.borderLayout(
            selectionRect: rect,
            lineWidth: lineWidth,
            outerMargin: outerMargin
        )
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = false
        applyWindowFrame(layout.windowFrame)
        frameContentView.applyStyle(style)
        displayIfNeeded()
        orderFrontRegardless()
    }

    func updateSelectionRect(_ newGlobalRect: CGRect) {
        switch presentation {
        case .liveInteractive:
            apply(.liveInteractive(selectionRect: newGlobalRect))
        case .livePassive:
            apply(.livePassive(selectionRect: newGlobalRect))
        case .marchingAntsPassive:
            apply(.marchingAntsPassive(selectionRect: newGlobalRect))
        case .countdownPassive:
            apply(.countdownPassive(selectionRect: newGlobalRect))
        case .hidden:
            currentSelectionRect = newGlobalRect
        }
    }

    private func applyWindowFrame(_ targetFrame: CGRect) {
        if targetFrame != frame {
            if targetFrame.size == frame.size {
                setFrameOrigin(targetFrame.origin)
            } else {
                setFrame(targetFrame, display: false)
                frameContentView.frame = CGRect(origin: .zero, size: targetFrame.size)
            }
        } else if frameContentView.frame.size != targetFrame.size {
            frameContentView.frame = CGRect(origin: .zero, size: targetFrame.size)
        }
    }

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
            bounds: dragBounds,
            lockAspectRatio: lockAspectRatio
        )
        guard updated != currentSelectionRect else { return }
        updateSelectionRect(updated)
        onSelectionRectChanged?(updated)
    }
}

private final class StageSelectionFrameView: NSView {
    enum Style: Equatable {
        case hidden
        case interactiveBorder(padding: CGFloat)
        case passiveBorder(padding: CGFloat)
        case marchingAnts(lineWidth: CGFloat, outerMargin: CGFloat)
        case countdown(lineWidth: CGFloat, outerMargin: CGFloat)
    }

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
        "sublayers": NSNull(),
        "path": NSNull(),
        "strokeColor": NSNull(),
        "lineWidth": NSNull(),
    ]

    private let inwardHitSlop: CGFloat
    private var style: Style = .hidden
    private(set) var strokeRectForTesting: CGRect = .zero

    var currentGlobalSelectionRectProvider: (() -> CGRect)?
    var onDragUpdated: ((SelectionBorderHitTarget, CGPoint, CGPoint, CGRect, Bool) -> Void)?
    var onDragEnded: (() -> Void)?
    var isDragging: Bool { activeDragTarget != nil }

    private var activeDragTarget: SelectionBorderHitTarget?
    private var dragStartScreenPoint: CGPoint = .zero
    private var dragInitialSelectionRect: CGRect = .zero
    private var hoveredTarget: SelectionBorderHitTarget?
    private var lastAppliedCursor: NSCursor?

    private let rimStripLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    private let borderLayer = CALayer()
    private let handleBarLayers: [CALayer] = (0..<12).map { _ in CALayer() }
    private let strokeShapeLayer = CAShapeLayer()
    private var layersConfigured = false

    private var isInteractive: Bool {
        if case .interactiveBorder = style { return true }
        return false
    }

    private var interactivePadding: CGFloat {
        if case .interactiveBorder(let padding) = style { return padding }
        return SelectionBorderGeometry.padding
    }

    init(frame: NSRect, inwardHitSlop: CGFloat) {
        self.inwardHitSlop = max(0, inwardHitSlop)
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        setupLayerTree()
    }

    required init?(coder: NSCoder) { nil }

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

    func applyStyle(_ newStyle: Style) {
        let wasInteractive = isInteractive
        style = newStyle
        if !isInteractive {
            activeDragTarget = nil
            hoveredTarget = nil
            if wasInteractive, lastAppliedCursor !== NSCursor.arrow {
                lastAppliedCursor = nil
                NSCursor.arrow.set()
            }
        }
        updateTrackingAreas()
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
            strip.isHidden = true
            rootLayer.addSublayer(strip)
        }

        borderLayer.actions = Self.disabledLayerActions
        borderLayer.backgroundColor = nil
        borderLayer.borderWidth = 1.0
        borderLayer.isHidden = true
        rootLayer.addSublayer(borderLayer)

        for bar in handleBarLayers {
            bar.actions = Self.disabledLayerActions
            bar.isHidden = true
            rootLayer.addSublayer(bar)
        }

        strokeShapeLayer.actions = Self.disabledLayerActions
        strokeShapeLayer.fillColor = nil
        strokeShapeLayer.isHidden = true
        rootLayer.addSublayer(strokeShapeLayer)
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
        let selectionRect = bounds.insetBy(dx: interactivePadding, dy: interactivePadding)
        guard SelectionBorderGeometry.hitTarget(
            at: localPoint,
            selectionRect: selectionRect,
            inwardHitSlop: inwardHitSlop
        ) != nil else {
            return nil
        }
        return self
    }

    override func mouseMoved(with event: NSEvent) {
        guard isInteractive, activeDragTarget == nil else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        let selectionRect = bounds.insetBy(dx: interactivePadding, dy: interactivePadding)
        let target = SelectionBorderGeometry.hitTarget(
            at: localPoint,
            selectionRect: selectionRect,
            inwardHitSlop: inwardHitSlop
        )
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
        let selectionRect = bounds.insetBy(dx: interactivePadding, dy: interactivePadding)
        guard let target = SelectionBorderGeometry.hitTarget(
            at: localPoint,
            selectionRect: selectionRect,
            inwardHitSlop: inwardHitSlop
        ) else {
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
        if isInteractive {
            applyCursor(cursor(for: finishedTarget, isDragging: false))
        }
        syncLayers()
    }

    func syncLayers() {
        if !layersConfigured {
            setupLayerTree()
        }
        guard layersConfigured else { return }

        let scale = max(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, 1.0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        layer?.contentsScale = scale

        switch style {
        case .hidden:
            hideBorderLayers()
            hideStrokeLayer()
            strokeRectForTesting = .zero

        case .interactiveBorder(let padding):
            hideStrokeLayer()
            strokeRectForTesting = .zero
            syncBorderLayers(padding: padding, interactive: true, scale: scale)

        case .passiveBorder(let padding):
            hideStrokeLayer()
            strokeRectForTesting = .zero
            syncBorderLayers(padding: padding, interactive: false, scale: scale)

        case .marchingAnts(let lineWidth, let outerMargin):
            hideBorderLayers()
            let strokeRect = ScrollCaptureGeometry.borderStrokeRect(
                in: bounds,
                lineWidth: lineWidth,
                outerMargin: outerMargin
            )
            strokeRectForTesting = strokeRect
            strokeShapeLayer.isHidden = false
            strokeShapeLayer.frame = bounds
            strokeShapeLayer.contentsScale = scale
            strokeShapeLayer.strokeColor = NSColor.systemBlue.withAlphaComponent(0.8).cgColor
            strokeShapeLayer.lineWidth = lineWidth
            strokeShapeLayer.lineDashPattern = [6, 4]
            strokeShapeLayer.shadowOpacity = 0
            strokeShapeLayer.path = CGPath(rect: strokeRect, transform: nil)
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                if strokeShapeLayer.animation(forKey: "marchingAnts") == nil {
                    let dashAnimation = CABasicAnimation(keyPath: "lineDashPhase")
                    dashAnimation.fromValue = 0
                    dashAnimation.toValue = -10
                    dashAnimation.duration = 0.75
                    dashAnimation.repeatCount = .infinity
                    dashAnimation.isRemovedOnCompletion = false
                    strokeShapeLayer.add(dashAnimation, forKey: "marchingAnts")
                }
            } else {
                strokeShapeLayer.removeAnimation(forKey: "marchingAnts")
            }

        case .countdown(let lineWidth, let outerMargin):
            hideBorderLayers()
            let strokeRect = ScrollCaptureGeometry.borderStrokeRect(
                in: bounds,
                lineWidth: lineWidth,
                outerMargin: outerMargin
            )
            strokeRectForTesting = strokeRect
            strokeShapeLayer.removeAnimation(forKey: "marchingAnts")
            strokeShapeLayer.isHidden = false
            strokeShapeLayer.frame = bounds
            strokeShapeLayer.contentsScale = scale
            strokeShapeLayer.strokeColor = NSColor.white.withAlphaComponent(0.92).cgColor
            strokeShapeLayer.lineWidth = lineWidth
            strokeShapeLayer.lineDashPattern = nil
            strokeShapeLayer.shadowColor = NSColor.black.cgColor
            strokeShapeLayer.shadowOpacity = 0.45
            strokeShapeLayer.shadowRadius = 2.0
            strokeShapeLayer.shadowOffset = .zero
            strokeShapeLayer.path = CGPath(rect: strokeRect, transform: nil)
        }
    }

    private func hideBorderLayers() {
        for strip in rimStripLayers { strip.isHidden = true }
        borderLayer.isHidden = true
        for bar in handleBarLayers { bar.isHidden = true }
    }

    private func hideStrokeLayer() {
        strokeShapeLayer.isHidden = true
        strokeShapeLayer.removeAnimation(forKey: "marchingAnts")
    }

    private func syncBorderLayers(padding: CGFloat, interactive: Bool, scale: CGFloat) {
        let selectionRect = bounds.insetBy(dx: padding, dy: padding)
        let isActive = interactive && (activeDragTarget != nil || hoveredTarget != nil)
        let handleColor = NSColor.white.withAlphaComponent(isActive ? 0.95 : 0.85).cgColor
        let thinBorderColor = NSColor.white.withAlphaComponent(isActive ? 0.65 : 0.4).cgColor
        let handleLength: CGFloat = 16
        let midHandleLength: CGFloat = 8
        let lineWidth: CGFloat = isActive ? 3.0 : 2.5
        let halfLine = lineWidth / 2

        if interactive {
            let outerSlop = SelectionBorderGeometry.rimHitSlop
            let innerSlop = inwardHitSlop
            let bandThickness = outerSlop + innerSlop
            let sideHeight = max(0, selectionRect.height - innerSlop * 2)
            let rimRects: [CGRect] = [
                // Top rim
                CGRect(x: selectionRect.minX - outerSlop, y: selectionRect.maxY - innerSlop, width: selectionRect.width + outerSlop * 2, height: bandThickness),
                // Bottom rim
                CGRect(x: selectionRect.minX - outerSlop, y: selectionRect.minY - outerSlop, width: selectionRect.width + outerSlop * 2, height: bandThickness),
                // Left rim
                CGRect(x: selectionRect.minX - outerSlop, y: selectionRect.minY + innerSlop, width: bandThickness, height: sideHeight),
                // Right rim
                CGRect(x: selectionRect.maxX - innerSlop, y: selectionRect.minY + innerSlop, width: bandThickness, height: sideHeight),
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
            for strip in rimStripLayers { strip.isHidden = true }
        }

        borderLayer.isHidden = false
        let borderFrame = selectionRect.insetBy(dx: -0.5, dy: -0.5)
        if borderLayer.frame != borderFrame {
            borderLayer.frame = borderFrame
        }
        borderLayer.borderColor = thinBorderColor
        borderLayer.contentsScale = scale

        guard interactive else {
            for bar in handleBarLayers { bar.isHidden = true }
            return
        }

        let minX = selectionRect.minX
        let maxX = selectionRect.maxX
        let minY = selectionRect.minY
        let maxY = selectionRect.maxY
        let midX = selectionRect.midX
        let midY = selectionRect.midY

        // When `inwardHitSlop == 0`, draw corner/edge handles flush on the outward side
        // of the border so zero opaque pixels cover interior subtitle-band handles.
        let outOffset: CGFloat = inwardHitSlop == 0 ? 0 : -halfLine
        let inOffset: CGFloat = inwardHitSlop == 0 ? -lineWidth : -halfLine

        let barRects: [CGRect] = [
            // Top-left corner
            CGRect(x: minX + inOffset, y: maxY + outOffset, width: handleLength + lineWidth, height: lineWidth),
            CGRect(x: minX + inOffset, y: maxY - handleLength + outOffset, width: lineWidth, height: handleLength + lineWidth),
            // Top-right corner
            CGRect(x: maxX - handleLength + outOffset, y: maxY + outOffset, width: handleLength + lineWidth, height: lineWidth),
            CGRect(x: maxX + outOffset, y: maxY - handleLength + outOffset, width: lineWidth, height: handleLength + lineWidth),
            // Bottom-left corner
            CGRect(x: minX + inOffset, y: minY + inOffset, width: handleLength + lineWidth, height: lineWidth),
            CGRect(x: minX + inOffset, y: minY + inOffset, width: lineWidth, height: handleLength + lineWidth),
            // Bottom-right corner
            CGRect(x: maxX - handleLength + outOffset, y: minY + inOffset, width: handleLength + lineWidth, height: lineWidth),
            CGRect(x: maxX + outOffset, y: minY + inOffset, width: lineWidth, height: handleLength + lineWidth),
            // Edge midpoint handles
            CGRect(x: midX - midHandleLength - halfLine, y: maxY + outOffset, width: midHandleLength * 2 + lineWidth, height: lineWidth),
            CGRect(x: midX - midHandleLength - halfLine, y: minY + inOffset, width: midHandleLength * 2 + lineWidth, height: lineWidth),
            CGRect(x: minX + inOffset, y: midY - midHandleLength - halfLine, width: lineWidth, height: midHandleLength * 2 + lineWidth),
            CGRect(x: maxX + outOffset, y: midY - midHandleLength - halfLine, width: lineWidth, height: midHandleLength * 2 + lineWidth),
        ]

        for (bar, rect) in zip(handleBarLayers, barRects) {
            bar.isHidden = false
            if bar.frame != rect { bar.frame = rect }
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
            case .left, .right: return .resizeLeftRight
            case .top, .bottom: return .resizeUpDown
            case .topLeft, .bottomRight, .topRight, .bottomLeft: return .crosshair
            }
        }
    }
}
