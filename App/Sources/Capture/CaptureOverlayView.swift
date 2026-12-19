// App/Sources/Capture/CaptureOverlayView.swift
import AppKit
import CaptureKit
import SharedKit

// MARK: - Notification extensions

extension Notification.Name {
    static let openPreferencesTab = Notification.Name("openPreferencesTab")
    static let openScreenshotSettings = Notification.Name("openScreenshotSettings")
    static let capturePresetChanged = Notification.Name("capturePresetChanged")
    /// Syncs multi-window selection across per-screen capture overlays.
    /// `userInfo["windowIDs"]` is `[NSNumber]` of `CGWindowID` values.
    static let multiWindowSelectionChanged = Notification.Name("multiWindowSelectionChanged")
    /// Posted by PreferencesWindow when the window is already open and the
    /// caller wants the visible Preferences UI to switch to a specific tab.
    /// Only PreferencesView observes this — NOT AppDelegate (which would cause
    /// infinite recursion through show(tab:) → post → observer → show(tab:)).
    static let preferencesSwitchTab = Notification.Name("preferencesSwitchTab")
}

enum CaptureOverlayMode {
    case area
    case windowSelection([WindowInfo])
}

@MainActor
final class CaptureOverlayView: NSView {
    var onSelectionComplete: ((CGRect) -> Void)?
    var onWindowSelected: ((CGWindowID) -> Void)?
    /// Fired when Shift is released with two or more windows selected.
    var onWindowsSelected: (([CGWindowID]) -> Void)?
    var onCancel: (() -> Void)?
    var onSpaceToggle: (() -> Void)?
    /// Fired after ⌘C copies the color under the cursor.
    var onColorPicked: ((String, NSColor) -> Void)?
    var pasteboard: NSPasteboard = .general

    private let settings: AppSettings
    private let safeAreaTopInset: CGFloat
    /// When true, preset features (badge, R-key, right-click menu, ratio lock) are disabled.
    /// Used by OCR and Recording overlays which always use freeform selection.
    private let presetsDisabled: Bool
    /// Screenshot window capture supports Shift multi-select; recording keeps
    /// its existing single-window behavior even though it shares this view.
    private let allowsMultiWindowSelection: Bool

    private(set) var mode: CaptureOverlayMode = .area
    private(set) var isDragging = false
    private var dragStart: NSPoint = .zero
    private var dragEnd: NSPoint = .zero
    /// Whether Shift is currently held, locking the area drag to a 1:1 square.
    private var squareLock = false
    /// Whether the configurable extra key (default C) is held. Center lock is
    /// `squareLock && centerLockKeyHeld`.
    private var centerLockKeyHeld = false
    /// Last raw (unconstrained) pointer location during an area drag, so a live
    /// Shift toggle can recompute the constrained corner.
    private var lastRawEnd: NSPoint = .zero
    private var currentMouseLocation: NSPoint?
    private var isPointerOverPanel = false

    /// The currently active capture preset. Starts from settings and can be
    /// changed at runtime via R-key cycling or the right-click context menu.
    private var activePreset: CapturePreset

    // Window selection state
    private var hoveredWindowID: CGWindowID?
    private var hoveredWindowFrame: CGRect = .zero
    private var hoveredWindowName: String = ""
    private var availableWindows: [WindowInfo] = []
    /// Ordered by selection time; capture reorders to front-to-back z-order.
    private var selectedWindowIDs: [CGWindowID] = []
    private var isShiftHeld = false

    // Window snapping for the All-in-One overlay: hovering a window highlights
    // it and a plain click snaps the selection to its frame. Only an area
    // overlay that explicitly receives candidates uses this; every other area
    // capture gets an empty list and behaves exactly as before.
    private var windowSnapCandidates: [WindowInfo] = []
    private var snapPressWindow: WindowInfo?
    private var snapPressPoint: NSPoint = .zero
    private var snapDragExceeded = false
    private static let snapDragThreshold: CGFloat = 3

    private var cursorHidden = false

    /// Pre-captured screenshot of this display. The freeze window below draws
    /// it; here it is the pixel source for the magnifier.
    var frozenBackground: CGImage?

    // Overlay appearance
    var dimAreaSelection = true
    private let overlayColor = NSColor.black.withAlphaComponent(0.3)
    private let selectionBorderColor = NSColor.white
    // Use a neutral gray glass tint instead of pure white so the selected
    // region still reads against bright backgrounds while remaining soft on
    // dark ones.
    private let selectionFillColor = NSColor(white: 0.78, alpha: 0.20)
    private let selectionInnerStrokeColor = NSColor.white.withAlphaComponent(0.30)
    private let windowHighlightColor = NSColor.systemBlue.withAlphaComponent(0.3)
    private let windowBorderColor = NSColor.systemBlue
    private let dimensionFont = NSFont.safeMonospacedSystemFont(ofSize: 12, weight: .medium)
    private let dimensionBgColor = NSColor.black.withAlphaComponent(0.7)
    private let dimensionTextColor = NSColor.white

    // MARK: - Context menu

    /// Maps NSMenuItem tag values to presets for the right-click menu.
    private var presetMenuMap: [Int: CapturePreset] = [:]

    nonisolated(unsafe) private var presetObserver: Any?
    nonisolated(unsafe) private var multiWindowSelectionObserver: Any?

    init(
        frame: NSRect,
        settings: AppSettings,
        safeAreaTopInset: CGFloat,
        presetsDisabled: Bool = false,
        allowsMultiWindowSelection: Bool = true
    ) {
        self.settings = settings
        self.safeAreaTopInset = safeAreaTopInset
        // Presets are disabled when explicitly requested (OCR/Recording) or when
        // the user has turned off the feature in Settings.
        self.presetsDisabled = presetsDisabled || !settings.capturePresetsEnabled
        self.allowsMultiWindowSelection = allowsMultiWindowSelection
        self.activePreset = self.presetsDisabled ? .freeform : settings.capturePreset
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))

        if allowsMultiWindowSelection {
            multiWindowSelectionObserver = NotificationCenter.default.addObserver(
                forName: .multiWindowSelectionChanged,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let ids: [CGWindowID] = (note.userInfo?["windowIDs"] as? [NSNumber])?
                    .map { CGWindowID(truncating: $0) } ?? []
                let isFromSelf = note.object as AnyObject? === self
                MainActor.assumeIsolated {
                    guard let self, !isFromSelf else { return }
                    self.selectedWindowIDs = ids
                    self.needsDisplay = true
                }
            }
        }

        // Listen for preset changes from other overlay views (multi-screen sync)
        guard !self.presetsDisabled else { return }
        presetObserver = NotificationCenter.default.addObserver(
            forName: .capturePresetChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let newPreset = self.settings.capturePreset
                guard newPreset != self.activePreset else { return }
                self.activePreset = newPreset

                if self.activePreset.isFixedSize {
                    self.restoreCursorIfNeeded()
                } else if !self.cursorHidden, case .area = self.mode {
                    NSCursor.hide()
                    self.cursorHidden = true
                }

                self.setNeedsDisplay(self.bounds)
                self.display()
            }
        }
    }

    deinit {
        if let presetObserver {
            NotificationCenter.default.removeObserver(presetObserver)
        }
        if let multiWindowSelectionObserver {
            NotificationCenter.default.removeObserver(multiWindowSelectionObserver)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func resetSelection() {
        isDragging = false
        dragStart = .zero
        dragEnd = .zero
        hoveredWindowID = nil
        currentMouseLocation = nil
        selectedWindowIDs = []
        isShiftHeld = false
        centerLockKeyHeld = false
        snapPressWindow = nil
        snapDragExceeded = false
        needsDisplay = true
    }

    /// Windows the area overlay can snap to. All-in-One calls this so a window
    /// can be picked without leaving the first overlay for a separate Window
    /// mode pass.
    func setWindowSnapCandidates(_ windows: [WindowInfo]) {
        windowSnapCandidates = windows
        // The list arrives asynchronously, often with the pointer already
        // resting somewhere: resolve the hover immediately so the highlight
        // shows up without requiring a mouse move.
        refreshWindowSnapHover()
        needsDisplay = true
    }

    /// Prepare the overlay after the window is on-screen and key so the
    /// cursor/reticle are initialized from the current mouse position instead
    /// of waiting for the first mouse-moved event.
    func prepareForPresentation() {
        syncCurrentMouseLocation()

        // Only hide cursor in area mode — we draw our own crosshair reticle.
        // In window selection mode, keep the normal cursor visible so
        // the user can see where they're pointing.
        if case .area = mode {
            if activePreset.isFixedSize {
                // Fixed-size mode: keep system cursor visible (the rectangle replaces the reticle)
                restoreCursorIfNeeded()
            } else if !cursorHidden {
                NSCursor.hide()
                cursorHidden = true
            }
        } else {
            restoreCursorIfNeeded()
            refreshWindowHover()
        }

        window?.invalidateCursorRects(for: self)
        needsDisplay = true
        displayIfNeeded()
    }

    /// Restore cursor if hidden — safe to call multiple times
    func restoreCursorIfNeeded() {
        if cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
    }

    /// The reticle is drawn underneath panels above the overlay (like the
    /// recording mode rail), so show the system cursor while over them.
    func setPointerOverPanel(_ isOver: Bool) {
        isPointerOverPanel = isOver
        guard case .area = mode, !isDragging else { return }
        if isOver {
            restoreCursorIfNeeded()
            currentMouseLocation = nil
            needsDisplay = true
        } else if !activePreset.isFixedSize, !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        }
    }

    private func restoreCursor() {
        restoreCursorIfNeeded()
    }

    /// Seed the reticle from the current pointer location so area capture
    /// starts with the crosshair under the cursor even before the first
    /// mouse-moved event arrives.
    private func syncCurrentMouseLocation() {
        guard let window else {
            currentMouseLocation = nil
            return
        }

        let screenLocation = NSEvent.mouseLocation
        guard let screenFrame = window.screen?.frame,
              screenFrame.contains(screenLocation) else {
            currentMouseLocation = nil
            return
        }

        let windowPoint = window.convertPoint(fromScreen: screenLocation)
        currentMouseLocation = convert(windowPoint, from: nil)
    }

    func setMode(_ mode: CaptureOverlayMode) {
        self.mode = mode
        switch mode {
        case .windowSelection(let windows):
            self.availableWindows = windows
        case .area:
            self.availableWindows = []
        }
        needsDisplay = true
    }

    // MARK: - Preset Cycling

    /// Cycle through visible presets. `forward == true` means +1, `false` means -1.
    private func cyclePreset(forward: Bool) {
        let presets = settings.visiblePresets
        guard !presets.isEmpty else { return }

        let currentIndex = presets.firstIndex(of: activePreset) ?? 0
        let count = presets.count
        let newIndex = forward
            ? (currentIndex + 1) % count
            : (currentIndex - 1 + count) % count

        activePreset = presets[newIndex]
        settings.capturePreset = activePreset

        // Update cursor visibility: fixed-size shows system cursor, others hide it
        if activePreset.isFixedSize {
            restoreCursorIfNeeded()
        } else if !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        }

        // Force synchronous redraw — needsDisplay alone may not flush
        // at .screenSaver window level without a mouse event to drive the run loop
        setNeedsDisplay(bounds)
        display()

        // Notify other overlay views (multi-screen) to sync their preset
        NotificationCenter.default.post(name: .capturePresetChanged, object: self)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        switch mode {
        case .area:
            drawAreaMode(in: context)
        case .windowSelection:
            drawWindowSelectionMode(in: context)
        }
    }

    private func drawAreaMode(in context: CGContext) {
        if isDragging {
            let selectionRect = self.selectionRect

            drawDimmedBackdrop(clearing: selectionRect, in: context)

            // Inner edge to help the fill read on bright backgrounds.
            context.saveGState()
            context.setStrokeColor(selectionInnerStrokeColor.cgColor)
            context.setLineWidth(1.0)
            context.stroke(selectionRect.insetBy(dx: 1, dy: 1))
            context.restoreGState()

            // Selection border with shadow glow — visible on any background.
            // Dark shadow makes it clear on light backgrounds,
            // white border makes it clear on dark backgrounds.
            context.saveGState()
            context.setShadow(
                offset: .zero,
                blur: 10,
                color: NSColor.black.withAlphaComponent(0.5).cgColor
            )
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
            context.setLineWidth(1.5)
            context.stroke(selectionRect)
            context.restoreGState()

            drawDimensionLabel(for: selectionRect, in: context)
            if let currentMouseLocation {
                drawReticle(at: currentMouseLocation, in: context)
                drawMagnifier(at: currentMouseLocation, in: context)
            }
        } else {
            // Before dragging: either fixed-size rectangle preview or crosshair

            if let fixedSize = activePreset.fixedPixelSize {
                // Fixed-size mode: draw a centered rectangle at cursor position
                if let loc = currentMouseLocation {
                    let fixedRect = CGRect(
                        x: loc.x - CGFloat(fixedSize.width) / 2,
                        y: loc.y - CGFloat(fixedSize.height) / 2,
                        width: CGFloat(fixedSize.width),
                        height: CGFloat(fixedSize.height)
                    )

                    drawDimmedBackdrop(clearing: fixedRect, in: context)

                    context.saveGState()
                    context.setStrokeColor(selectionInnerStrokeColor.cgColor)
                    context.setLineWidth(1.0)
                    context.stroke(fixedRect.insetBy(dx: 1, dy: 1))
                    context.restoreGState()

                    context.saveGState()
                    context.setShadow(
                        offset: .zero,
                        blur: 10,
                        color: NSColor.black.withAlphaComponent(0.5).cgColor
                    )
                    context.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
                    context.setLineWidth(1.5)
                    context.stroke(fixedRect)
                    context.restoreGState()

                    drawDimensionLabel(for: fixedRect, in: context)
                }
                // Still draw badge even without a mouse location
                drawPresetBadge(in: context)
                if let currentMouseLocation {
                    drawMagnifier(at: currentMouseLocation, in: context)
                }
            } else {
                drawDimmedBackdrop(clearing: nil, in: context)
                // Hovering a window punches it out of the dim and outlines it,
                // using the same visual language as the dedicated Window mode.
                if hoveredWindowID != nil {
                    context.saveGState()
                    context.clip(to: bounds)
                    highlightWindow(
                        frame: hoveredWindowFrame,
                        name: hoveredWindowName,
                        showLabel: true,
                        in: context
                    )
                    context.restoreGState()
                }
                // Freeform or aspect-ratio mode: standard crosshair
                if let currentMouseLocation {
                    drawReticle(at: currentMouseLocation, in: context)
                    if hoveredWindowID == nil, !isMagnifierEnabled {
                        drawCoordinateLabel(at: currentMouseLocation, in: context)
                    }
                }
                drawPresetBadge(in: context)
                if let currentMouseLocation {
                    drawMagnifier(at: currentMouseLocation, in: context)
                }
            }
        }
    }

    private func drawDimmedBackdrop(clearing clearRect: CGRect?, in context: CGContext) {
        context.saveGState()
        // Keep a hit-testable surface on the transparent selection panel.
        let alpha: CGFloat = dimAreaSelection ? 0.38 : 1.0 / 255
        context.setFillColor(NSColor.black.withAlphaComponent(alpha).cgColor)
        context.fill(bounds)
        if let clearRect {
            context.setBlendMode(.clear)
            context.fill(clearRect)
        }
        context.restoreGState()
    }

    // MARK: - Preset Badge

    /// Draw a centered badge at the top of the screen showing the active
    /// preset and a hint to press R to change it.
    private func drawPresetBadge(in context: CGContext) {
        guard !presetsDisabled else { return }

        let presetName = activePreset.displayName
        let hintText = "   R to change"
        let fullText = "\(presetName)\(hintText)"

        let presetFont = NSFont.safeSystemFont(ofSize: 12, weight: .semibold)
        let hintFont = NSFont.safeSystemFont(ofSize: 12, weight: .regular)

        let presetAttrs: [NSAttributedString.Key: Any] = [
            .font: presetFont,
            .foregroundColor: NSColor.white
        ]
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: hintFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.6)
        ]

        let presetStr = NSAttributedString(string: presetName, attributes: presetAttrs)
        let hintStr = NSAttributedString(string: hintText, attributes: hintAttrs)
        let combined = NSMutableAttributedString(attributedString: presetStr)
        combined.append(hintStr)

        let textSize = combined.size()
        let hPadding: CGFloat = 14
        let vPadding: CGFloat = 7
        let badgeWidth = textSize.width + hPadding * 2
        let badgeHeight = textSize.height + vPadding * 2

        let badgeX = (bounds.width - badgeWidth) / 2
        let badgeY = CaptureDisplayGeometry.presetBadgeY(
            viewHeight: bounds.height,
            badgeHeight: badgeHeight,
            safeAreaTopInset: safeAreaTopInset
        )

        let bgRect = CGRect(x: badgeX, y: badgeY, width: badgeWidth, height: badgeHeight)
        let pillRadius = badgeHeight / 2

        // Dark pill background
        context.saveGState()
        context.setFillColor(NSColor.black.withAlphaComponent(0.75).cgColor)
        let pillPath = CGPath(roundedRect: bgRect, cornerWidth: pillRadius, cornerHeight: pillRadius, transform: nil)
        context.addPath(pillPath)
        context.fillPath()
        context.restoreGState()

        // Draw text
        let textX = badgeX + hPadding
        let textY = badgeY + (badgeHeight - textSize.height) / 2
        combined.draw(at: NSPoint(x: textX, y: textY))
    }

    private func drawWindowSelectionMode(in context: CGContext) {
        // Fill entire screen with dim overlay
        context.setFillColor(overlayColor.cgColor)
        context.fill(bounds)

        let selectedSet = Set(selectedWindowIDs)

        // Keep multi-selected windows punched out and highlighted.
        for window in availableWindows where selectedSet.contains(window.id) {
            highlightWindow(
                frame: window.frame,
                name: displayName(for: window),
                showLabel: false,
                in: context
            )
        }

        // Hover highlight (and label) for the window under the cursor.
        if let hoveredID = hoveredWindowID {
            if selectedSet.contains(hoveredID) {
                let viewRect = screenRectToViewRect(hoveredWindowFrame)
                drawWindowLabel(name: hoveredWindowName, for: viewRect, in: context)
            } else {
                highlightWindow(
                    frame: hoveredWindowFrame,
                    name: hoveredWindowName,
                    showLabel: true,
                    in: context
                )
            }
        }

        if allowsMultiWindowSelection {
            if selectedWindowIDs.count >= 1 {
                drawMultiWindowCountBadge(count: selectedWindowIDs.count, in: context)
            } else {
                drawWindowSelectionHintBadge(in: context)
            }
        }
    }

    private func highlightWindow(
        frame: CGRect,
        name: String,
        showLabel: Bool,
        in context: CGContext
    ) {
        let viewRect = screenRectToViewRect(frame)
        let cornerRadius: CGFloat = 10
        let roundedPath = CGPath(
            roundedRect: viewRect,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )

        context.setBlendMode(.clear)
        context.addPath(roundedPath)
        context.fillPath()
        context.setBlendMode(.normal)

        context.setStrokeColor(windowBorderColor.cgColor)
        context.setLineWidth(3.0)
        context.addPath(roundedPath)
        context.strokePath()

        context.setFillColor(windowHighlightColor.cgColor)
        context.addPath(roundedPath)
        context.fillPath()

        if showLabel {
            drawWindowLabel(name: name, for: viewRect, in: context)
        }
    }

    private func displayName(for window: WindowInfo) -> String {
        if window.appName.isEmpty || window.title == window.appName {
            return window.title
        }
        return "\(window.appName) — \(window.title)"
    }

    private func drawWindowSelectionHintBadge(in context: CGContext) {
        drawBottomHintBadge(
            text: String(localized: "Hold ⇧ and click to select multiple windows"),
            in: context
        )
    }

    private func drawMultiWindowCountBadge(count: Int, in context: CGContext) {
        drawBottomHintBadge(
            text: String(localized: "\(count) windows selected — release ⇧ to capture"),
            in: context
        )
    }

    private func drawBottomHintBadge(text: String, in context: CGContext) {
        let font = NSFont.safeSystemFont(ofSize: 13, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: dimensionTextColor
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let paddingH: CGFloat = 12
        let paddingV: CGFloat = 8
        let badgeWidth = size.width + paddingH * 2
        let badgeHeight = size.height + paddingV * 2

        let visibleRect = visibleScreenRectInViewCoordinates()
        let badgeX = visibleRect.midX - badgeWidth / 2
        let badgeY = visibleRect.minY + 24
        let bgRect = CGRect(x: badgeX, y: badgeY, width: badgeWidth, height: badgeHeight)

        context.setFillColor(dimensionBgColor.cgColor)
        let path = CGPath(roundedRect: bgRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        context.addPath(path)
        context.fillPath()

        let textPoint = NSPoint(
            x: badgeX + paddingH,
            y: badgeY + (badgeHeight - size.height) / 2
        )
        (text as NSString).draw(at: textPoint, withAttributes: attributes)
    }

    private func drawWindowLabel(name: String, for rect: CGRect, in context: CGContext) {
        let font = NSFont.safeSystemFont(ofSize: 13, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: dimensionTextColor
        ]
        let size = (name as NSString).size(withAttributes: attributes)
        let padding: CGFloat = 8
        let labelWidth = size.width + padding * 2
        let labelHeight = size.height + padding

        let visibleRect = visibleScreenRectInViewCoordinates()
        let minLabelX = visibleRect.minX + 8
        let maxLabelX = max(minLabelX, visibleRect.maxX - labelWidth - 8)
        let labelX = min(max(rect.midX - labelWidth / 2, minLabelX), maxLabelX)

        let minLabelY = visibleRect.minY + 8
        let maxLabelY = max(minLabelY, visibleRect.maxY - labelHeight - 8)
        let preferredAboveY = rect.maxY + 8
        let preferredBelowY = rect.minY - labelHeight - 8
        let labelY: CGFloat
        if preferredAboveY <= maxLabelY {
            labelY = preferredAboveY
        } else if preferredBelowY >= minLabelY {
            labelY = preferredBelowY
        } else {
            labelY = min(max(preferredAboveY, minLabelY), maxLabelY)
        }

        let bgRect = CGRect(x: labelX, y: labelY, width: labelWidth, height: labelHeight)
        context.setFillColor(dimensionBgColor.cgColor)
        let path = CGPath(roundedRect: bgRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        context.addPath(path)
        context.fillPath()

        let textPoint = NSPoint(x: labelX + padding, y: labelY + (labelHeight - size.height) / 2)
        (name as NSString).draw(at: textPoint, withAttributes: attributes)
    }

    private func visibleScreenRectInViewCoordinates() -> CGRect {
        guard let screen = window?.screen else { return bounds }
        let screenFrame = screen.frame
        let visibleFrame = screen.visibleFrame
        return CGRect(
            x: visibleFrame.minX - screenFrame.minX,
            y: visibleFrame.minY - screenFrame.minY,
            width: visibleFrame.width,
            height: visibleFrame.height
        )
    }

    /// Convert ScreenCaptureKit global top-left coordinates to view-local
    /// bottom-left coordinates for the overlay's display.
    private func screenRectToViewRect(_ screenRect: CGRect) -> CGRect {
        guard let screen = window?.screen else { return screenRect }
        let displayBounds = CGDisplayBounds(screen.displayID)
        let localTopLeftY = screenRect.origin.y - displayBounds.origin.y
        let viewY = displayBounds.height - localTopLeftY - screenRect.height
        return CGRect(
            x: screenRect.origin.x - displayBounds.origin.x,
            y: viewY,
            width: screenRect.width,
            height: screenRect.height
        )
    }

    /// The live selection built from the drag anchors. Internal so interaction
    /// tests can assert mid-drag state.
    var selectionRect: CGRect {
        if isCenterLocked {
            return CaptureSelectionGeometry.rect(
                from: dragStart,
                to: lastRawEnd,
                in: bounds,
                minSize: .zero,
                aspectRatio: 1,
                centered: true
            )
        }
        let x = min(dragStart.x, dragEnd.x)
        let y = min(dragStart.y, dragEnd.y)
        let w = abs(dragEnd.x - dragStart.x)
        let h = abs(dragEnd.y - dragStart.y)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private var isCenterLocked: Bool {
        squareLock && centerLockKeyHeld
    }

    /// Frame of the size label, including the preset badge, below `rect`.
    func dimensionLabelFrame(for rect: CGRect) -> CGRect {
        let text = "\(Int(rect.width)) x \(Int(rect.height))"
        let size = (text as NSString).size(withAttributes: [.font: dimensionFont])
        var width = size.width + 12
        if let badge = activePreset.badgeText {
            let badgeFont = NSFont.safeMonospacedSystemFont(ofSize: 10, weight: .semibold)
            width += 6 + (badge as NSString).size(withAttributes: [.font: badgeFont]).width + 8
        }
        let height = size.height + 6
        return CGRect(x: rect.midX - width / 2, y: rect.minY - height - 8, width: width, height: height)
    }

    private func drawDimensionLabel(for rect: CGRect, in context: CGContext) {
        let text = "\(Int(rect.width)) x \(Int(rect.height))"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: dimensionFont,
            .foregroundColor: dimensionTextColor
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let padding: CGFloat = 6
        let textLabelWidth = size.width + padding * 2
        let labelHeight = size.height + padding

        // Calculate badge dimensions if needed
        var badgeWidth: CGFloat = 0
        var badgeText: String? = nil
        var badgeColor: NSColor = .systemBlue

        if let badge = activePreset.badgeText {
            badgeText = badge
            badgeColor = activePreset.isFixedSize ? .systemGreen : .systemBlue
            let badgeFont = NSFont.safeMonospacedSystemFont(ofSize: 10, weight: .semibold)
            let badgeAttrs: [NSAttributedString.Key: Any] = [.font: badgeFont]
            let badgeSize = (badge as NSString).size(withAttributes: badgeAttrs)
            badgeWidth = badgeSize.width + 8
        }

        let gap: CGFloat = badgeText != nil ? 6 : 0
        let labelX = dimensionLabelFrame(for: rect).minX
        let labelY = dimensionLabelFrame(for: rect).minY

        // Draw main dimension pill
        let bgRect = CGRect(x: labelX, y: labelY, width: textLabelWidth, height: labelHeight)
        context.setFillColor(dimensionBgColor.cgColor)
        let path = CGPath(roundedRect: bgRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        context.addPath(path)
        context.fillPath()

        let textPoint = NSPoint(x: labelX + padding, y: labelY + (labelHeight - size.height) / 2)
        (text as NSString).draw(at: textPoint, withAttributes: attributes)

        // Draw preset badge pill
        if let badge = badgeText {
            let badgeFont = NSFont.safeMonospacedSystemFont(ofSize: 10, weight: .semibold)
            let badgeTextAttrs: [NSAttributedString.Key: Any] = [
                .font: badgeFont,
                .foregroundColor: NSColor.white
            ]
            let badgeX = labelX + textLabelWidth + gap
            let bRect = CGRect(x: badgeX, y: labelY, width: badgeWidth, height: labelHeight)
            context.setFillColor(badgeColor.cgColor)
            let bPath = CGPath(roundedRect: bRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
            context.addPath(bPath)
            context.fillPath()

            let badgeTextSize = (badge as NSString).size(withAttributes: badgeTextAttrs)
            let btPoint = NSPoint(
                x: badgeX + (badgeWidth - badgeTextSize.width) / 2,
                y: labelY + (labelHeight - badgeTextSize.height) / 2
            )
            (badge as NSString).draw(at: btPoint, withAttributes: badgeTextAttrs)
        }
    }

    /// Draw a small crosshair reticle at the cursor position.
    /// Short arms (~12px) with a gap in the center — no full-screen lines.
    private func drawReticle(at point: NSPoint, in context: CGContext) {
        let armLength: CGFloat = 12
        let gap: CGFloat = 2.5

        // Draw each arm with dark outline + white fill for visibility on any background
        let arms: [(CGPoint, CGPoint)] = [
            (CGPoint(x: point.x, y: point.y + gap), CGPoint(x: point.x, y: point.y + gap + armLength)),
            (CGPoint(x: point.x, y: point.y - gap), CGPoint(x: point.x, y: point.y - gap - armLength)),
            (CGPoint(x: point.x + gap, y: point.y), CGPoint(x: point.x + gap + armLength, y: point.y)),
            (CGPoint(x: point.x - gap, y: point.y), CGPoint(x: point.x - gap - armLength, y: point.y)),
        ]

        // Dark outline (draw first, thicker)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.5).cgColor)
        context.setLineWidth(2.5)
        for (start, end) in arms {
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
        }

        // White fill (draw on top, thinner)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.25)
        for (start, end) in arms {
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
        }
    }

    /// Draw coordinate label near the cursor (before dragging starts).
    private func drawCoordinateLabel(at point: NSPoint, in context: CGContext) {
        let x = Int(point.x)
        let y = Int(bounds.height - point.y) // flip to screen coordinates
        let text = "\(x), \(y)"
        let font = NSFont.safeMonospacedSystemFont(ofSize: 11, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white.withAlphaComponent(0.8)
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let padding: CGFloat = 4
        let labelWidth = size.width + padding * 2
        let labelHeight = size.height + padding

        // Position to the bottom-right of the cursor
        let labelX = point.x + 24
        let labelY = point.y - labelHeight - 8

        // Background pill
        let bgRect = CGRect(x: labelX, y: labelY, width: labelWidth, height: labelHeight)
        context.setFillColor(dimensionBgColor.cgColor)
        let path = CGPath(roundedRect: bgRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        context.addPath(path)
        context.fillPath()

        // Text
        let textPoint = NSPoint(x: labelX + padding, y: labelY + (labelHeight - size.height) / 2)
        (text as NSString).draw(at: textPoint, withAttributes: attributes)
    }

    // MARK: - Magnifier

    private var isMagnifierEnabled: Bool {
        guard case .area = mode else { return false }
        return settings.showMagnifier && frozenBackground != nil
    }

    private var magnifierColorFormat: MagnifierColorFormat {
        MagnifierColorFormat(rawValue: settings.magnifierColorFormat) ?? .hex
    }

    private func magnifierPixel(at point: NSPoint) -> (x: Int, y: Int, sample: MagnifierPixelSample)? {
        guard let image = frozenBackground,
              let pixel = CaptureMagnifier.pixelCoordinate(
                  viewPoint: point,
                  viewBounds: bounds,
                  imageSize: CGSize(width: image.width, height: image.height)
              ),
              let sample = CaptureMagnifier.samplePixel(in: image, x: pixel.x, y: pixel.y) else { return nil }
        return (pixel.x, pixel.y, sample)
    }

    /// Tab switches the color format and ⌘C (or ⇧⌘C) copies the color under
    /// the cursor, while aiming. Returns `true` when the key was used.
    func handleMagnifierKeyEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, isMagnifierEnabled, !isDragging, let currentMouseLocation else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])

        if event.keyCode == 48, modifiers.isEmpty {
            if !event.isARepeat {
                settings.magnifierColorFormat = magnifierColorFormat.toggled.rawValue
                needsDisplay = true
            }
            return true
        }

        guard event.keyCode == 8, modifiers == .command || modifiers == [.command, .shift] else { return false }
        if event.isARepeat || event.isInjectedCopyShortcut { return true }
        guard let sample = magnifierPixel(at: currentMouseLocation)?.sample else { return false }
        let value = sample.formatted(as: magnifierColorFormat)
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
        restoreCursorIfNeeded()
        onColorPicked?(value, sample.color)
        return true
    }

    private static let magnifierCell: CGFloat = 10
    private static let magnifierPadding: CGFloat = 7
    private static let magnifierRowHeight: CGFloat = 16
    private static let magnifierGridLength = CGFloat(CaptureMagnifier.defaultGridSize) * magnifierCell

    /// Near the cursor while aiming; outside the selection and clear of its
    /// size label while dragging, as long as the display has room there.
    func magnifierFrame(at point: NSPoint) -> CGRect {
        let rowCount: CGFloat = isDragging ? 2 : 3
        let size = CGSize(
            width: Self.magnifierGridLength + Self.magnifierPadding * 2,
            height: Self.magnifierPadding + Self.magnifierGridLength + 5 + Self.magnifierRowHeight * rowCount + 5
        )
        var offset = CGPoint(x: 20, y: 20)
        var preferLeft = false
        var preferAbove = false
        if isDragging {
            let selection = selectionRect
            let label = dimensionLabelFrame(for: selection)
            preferLeft = point.x < selection.midX
            preferAbove = point.y > selection.midY
            // The label can be wider than the selection, and lies right below it.
            offset.x = max(offset.x, selection.minX - label.minX + 8)
            if !preferAbove { offset.y = selection.minY - label.minY + 8 }
        }
        var frame = CaptureMagnifier.loupeFrame(
            around: point, in: bounds, size: size, offset: offset, margin: 8,
            preferLeft: preferLeft, preferAbove: preferAbove
        )
        // Whole points keep the cells and hairlines sharp.
        frame.origin = CGPoint(x: frame.minX.rounded(), y: frame.minY.rounded())
        return frame
    }

    private func drawMagnifier(at point: NSPoint, in context: CGContext) {
        guard isMagnifierEnabled, let image = frozenBackground, let pixel = magnifierPixel(at: point) else { return }

        let cell = Self.magnifierCell
        let gridLength = Self.magnifierGridLength
        let padding = Self.magnifierPadding
        let rowHeight = Self.magnifierRowHeight
        let card = magnifierFrame(at: point)

        context.saveGState()
        defer { context.restoreGState() }

        let cardPath = CGPath(roundedRect: card, cornerWidth: 10, cornerHeight: 10, transform: nil)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -3), blur: 12, color: NSColor.black.withAlphaComponent(0.4).cgColor)
        context.setFillColor(NSColor(srgbRed: 22 / 255, green: 22 / 255, blue: 26 / 255, alpha: 0.92).cgColor)
        context.addPath(cardPath)
        context.fillPath()
        context.restoreGState()
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.22).cgColor)
        context.setLineWidth(0.5)
        context.addPath(cardPath)
        context.strokePath()

        let grid = CGRect(
            x: card.minX + padding,
            y: card.maxY - padding - gridLength,
            width: gridLength,
            height: gridLength
        )
        drawMagnifierGrid(image: image, pixel: pixel, in: grid, cell: cell, context: context)

        var rowY = grid.minY - 5 - rowHeight
        let valueFont = NSFont.safeMonospacedSystemFont(ofSize: 10.5, weight: .medium)
        let coordinates = "\(Int(point.x)), \(Int(bounds.height - point.y))"
        drawMagnifierText(
            coordinates, font: valueFont, color: .white.withAlphaComponent(0.7),
            in: CGRect(x: grid.minX, y: rowY, width: gridLength, height: rowHeight)
        )

        rowY -= rowHeight
        let swatch = CGRect(x: grid.minX + 0.5, y: rowY + (rowHeight - 10) / 2, width: 10, height: 10)
        context.setFillColor(pixel.sample.color.cgColor)
        context.fillEllipse(in: swatch)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.7).cgColor)
        context.setLineWidth(1)
        context.strokeEllipse(in: swatch)
        drawMagnifierText(
            pixel.sample.formatted(as: magnifierColorFormat), font: valueFont, color: .white,
            in: CGRect(x: swatch.maxX + 5, y: rowY, width: grid.maxX - swatch.maxX - 5, height: rowHeight)
        )

        if !isDragging {
            rowY -= rowHeight
            drawMagnifierText(
                String(localized: "⌘C Copy · ⇥ Format"),
                font: NSFont.safeSystemFont(ofSize: 9.5, weight: .regular), color: .white.withAlphaComponent(0.55),
                in: CGRect(x: grid.minX, y: rowY, width: gridLength, height: rowHeight)
            )
        }
    }

    private func drawMagnifierGrid(
        image: CGImage,
        pixel: (x: Int, y: Int, sample: MagnifierPixelSample),
        in grid: CGRect,
        cell: CGFloat,
        context: CGContext
    ) {
        let gridSize = CaptureMagnifier.defaultGridSize
        context.saveGState()
        context.addPath(CGPath(roundedRect: grid, cornerWidth: 5, cornerHeight: 5, transform: nil))
        context.clip()

        // Checkerboard for cells past the edge of the display.
        context.setFillColor(NSColor(white: 0.10, alpha: 1).cgColor)
        context.fill(grid)
        context.setFillColor(NSColor(white: 0.16, alpha: 1).cgColor)
        for row in 0..<gridSize {
            for column in 0..<gridSize where (row + column).isMultiple(of: 2) {
                context.fill(CGRect(
                    x: grid.minX + CGFloat(column) * cell, y: grid.minY + CGFloat(row) * cell,
                    width: cell, height: cell
                ))
            }
        }

        let region = CaptureMagnifier.cropRegion(
            centerX: pixel.x, centerY: pixel.y, imageSize: CGSize(width: image.width, height: image.height)
        )
        let offset = CaptureMagnifier.cropOffset(of: region, centerX: pixel.x, centerY: pixel.y)
        if let pixels = image.cropping(to: region) {
            context.interpolationQuality = .none
            context.draw(pixels, in: CGRect(
                x: grid.minX + offset.x * cell,
                y: grid.maxY - (offset.y + region.height) * cell,
                width: region.width * cell,
                height: region.height * cell
            ))
        }

        context.setStrokeColor(NSColor.white.withAlphaComponent(0.08).cgColor)
        context.setLineWidth(0.5)
        for index in 1..<gridSize {
            let position = CGFloat(index) * cell
            context.move(to: CGPoint(x: grid.minX + position, y: grid.minY))
            context.addLine(to: CGPoint(x: grid.minX + position, y: grid.maxY))
            context.move(to: CGPoint(x: grid.minX, y: grid.minY + position))
            context.addLine(to: CGPoint(x: grid.maxX, y: grid.minY + position))
        }
        context.strokePath()

        let center = CGRect(x: grid.midX - cell / 2, y: grid.midY - cell / 2, width: cell, height: cell)
        let inner: NSColor = pixel.sample.isDark ? .white : .black
        let outer: NSColor = pixel.sample.isDark ? .black : .white
        context.setLineWidth(1)
        context.setStrokeColor(outer.withAlphaComponent(0.8).cgColor)
        context.stroke(center.insetBy(dx: -1.5, dy: -1.5))
        context.setStrokeColor(inner.cgColor)
        context.stroke(center.insetBy(dx: -0.5, dy: -0.5))
        context.restoreGState()
    }

    /// Draws one line, shrinking text that is wider than its row.
    private func drawMagnifierText(_ text: String, font: NSFont, color: NSColor, in rect: CGRect) {
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        var size = (text as NSString).size(withAttributes: attributes)
        if size.width > rect.width {
            attributes[.font] = font.withSize(font.pointSize * rect.width / size.width)
            size = (text as NSString).size(withAttributes: attributes)
        }
        (text as NSString).draw(at: NSPoint(x: rect.minX, y: rect.midY - size.height / 2), withAttributes: attributes)
    }

    // MARK: - Window Hit Testing

    /// Find which window contains the given screen-coordinate point.
    private func windowUnderCursor(at screenPoint: CGPoint) -> WindowInfo? {
        // Windows are in z-order from front to back; return the first (topmost) match
        for window in hitTestWindows {
            if window.frame.contains(screenPoint) {
                return window
            }
        }
        return nil
    }

    /// Windows that participate in hit testing for the current mode: the
    /// selectable list in Window mode, the snap candidates in area mode.
    private var hitTestWindows: [WindowInfo] {
        if case .windowSelection = mode { return availableWindows }
        return windowSnapCandidates
    }

    private func windowAtViewPoint(_ point: NSPoint) -> WindowInfo? {
        guard !windowSnapCandidates.isEmpty else { return nil }
        return windowUnderCursor(at: viewPointToScreenPoint(point))
    }

    /// Recompute the hovered window from the current pointer. Fixed-size
    /// presets capture immediately on press, so they never snap.
    private func refreshWindowSnapHover() {
        guard case .area = mode else { return }
        guard !windowSnapCandidates.isEmpty,
              !isDragging,
              activePreset.fixedPixelSize == nil,
              let currentMouseLocation,
              let window = windowAtViewPoint(currentMouseLocation) else {
            hoveredWindowID = nil
            return
        }
        hoveredWindowID = window.id
        hoveredWindowFrame = window.frame
        hoveredWindowName = displayName(for: window)
    }

    /// The view-local selection rect for a snapped window, clipped to this
    /// display so the resulting capture rect is always on-screen.
    private func snappedSelectionRect(for window: WindowInfo) -> CGRect? {
        let clipped = screenRectToViewRect(window.frame).intersection(bounds)
        guard !clipped.isNull, clipped.width >= 2, clipped.height >= 2 else { return nil }
        return clipped
    }

    /// Convert view-local bottom-left coordinates to ScreenCaptureKit global
    /// top-left coordinates.
    private func viewPointToScreenPoint(_ viewPoint: NSPoint) -> CGPoint {
        guard let screen = window?.screen else { return viewPoint }
        let displayBounds = CGDisplayBounds(screen.displayID)
        let screenX = viewPoint.x + displayBounds.origin.x
        let screenY = displayBounds.origin.y + displayBounds.height - viewPoint.y
        return CGPoint(x: screenX, y: screenY)
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        switch mode {
        case .area:
            let loc = convert(event.locationInWindow, from: nil)
            // Seed the pointer and Shift state before any early return so a
            // Shift press that lands before the first mouseDragged recomputes
            // from this press point instead of `.zero` or the previous drag's
            // endpoint.
            lastRawEnd = loc
            squareLock = event.modifierFlags.contains(.shift)
            centerLockKeyHeld = isCenterLockKeyPressed(alongside: event)

            // Remember what the press landed on. A drag past the threshold
            // cancels the snap so freeform selection still wins when the user
            // actually drags.
            snapPressPoint = loc
            snapDragExceeded = false
            snapPressWindow = windowAtViewPoint(loc)

            // Fixed-size: no drag — capture immediately centered on cursor
            if let fixedSize = activePreset.fixedPixelSize {
                let fixedRect = CGRect(
                    x: loc.x - CGFloat(fixedSize.width) / 2,
                    y: loc.y - CGFloat(fixedSize.height) / 2,
                    width: CGFloat(fixedSize.width),
                    height: CGFloat(fixedSize.height)
                )
                restoreCursorIfNeeded()
                onSelectionComplete?(fixedRect)
                return
            }

            isDragging = true
            dragStart = loc
            dragEnd = dragStart
            needsDisplay = true

        case .windowSelection:
            if let windowID = hoveredWindowID {
                handleWindowClick(windowID, modifierFlags: event.modifierFlags)
            }
        }
    }

    func handleWindowClick(
        _ windowID: CGWindowID,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        if allowsMultiWindowSelection, modifierFlags.contains(.shift) {
            toggleWindowSelection(windowID)
        } else {
            restoreCursor()
            onWindowSelected?(windowID)
        }
    }

    /// Apply aspect-ratio constraint to a raw drag endpoint, clamped to view bounds.
    private func constrainedDragEnd(rawEnd: NSPoint) -> NSPoint {
        let resolvedRatio = CaptureSelectionGeometry.selectionAspectRatio(
            presetRatio: activePreset.isFixedSize ? nil : activePreset.ratio,
            squareLock: squareLock
        )
        guard let ratio = resolvedRatio else {
            return rawEnd
        }

        let dx = rawEnd.x - dragStart.x
        let dy = rawEnd.y - dragStart.y

        var endX: CGFloat
        var endY: CGFloat

        // Use the axis with the larger absolute delta as the controlling axis
        if abs(dx) >= abs(dy) {
            let constrainedH = abs(dx) / ratio
            endX = dragStart.x + dx
            endY = dragStart.y + (dy >= 0 ? constrainedH : -constrainedH)
        } else {
            let constrainedW = abs(dy) * ratio
            endX = dragStart.x + (dx >= 0 ? constrainedW : -constrainedW)
            endY = dragStart.y + dy
        }

        // Clamp to view bounds while maintaining the aspect ratio.
        // If either axis goes out of bounds, shrink back along both axes.
        let minX: CGFloat = 0
        let minY: CGFloat = 0
        let maxX = bounds.width
        let maxY = bounds.height

        if endX < minX {
            let clampedWidth = dragStart.x - minX
            let clampedHeight = clampedWidth / ratio
            endX = minX
            endY = dragStart.y + (endY >= dragStart.y ? clampedHeight : -clampedHeight)
        } else if endX > maxX {
            let clampedWidth = maxX - dragStart.x
            let clampedHeight = clampedWidth / ratio
            endX = maxX
            endY = dragStart.y + (endY >= dragStart.y ? clampedHeight : -clampedHeight)
        }

        if endY < minY {
            let clampedHeight = dragStart.y - minY
            let clampedWidth = clampedHeight * ratio
            endY = minY
            endX = dragStart.x + (endX >= dragStart.x ? clampedWidth : -clampedWidth)
        } else if endY > maxY {
            let clampedHeight = maxY - dragStart.y
            let clampedWidth = clampedHeight * ratio
            endY = maxY
            endX = dragStart.x + (endX >= dragStart.x ? clampedWidth : -clampedWidth)
        }

        return NSPoint(x: endX, y: endY)
    }

    override func mouseDragged(with event: NSEvent) {
        guard case .area = mode else { return }
        let rawEnd = convert(event.locationInWindow, from: nil)
        if !snapDragExceeded,
           hypot(rawEnd.x - snapPressPoint.x, rawEnd.y - snapPressPoint.y) > Self.snapDragThreshold {
            snapDragExceeded = true
            snapPressWindow = nil
        }
        lastRawEnd = rawEnd
        squareLock = event.modifierFlags.contains(.shift)
        dragEnd = constrainedDragEnd(rawEnd: rawEnd)
        // Reticle tracks the constrained corner so it stays on the selection edge
        currentMouseLocation = reticlePoint

        // Ensure cursor stays hidden during drag (it can reappear on screen edges)
        if !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        }

        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard case .area = mode else { return }
        // Fixed-size mode already captured in mouseDown — skip mouseUp
        guard !activePreset.isFixedSize else { return }
        let rawEnd = convert(event.locationInWindow, from: nil)
        squareLock = event.modifierFlags.contains(.shift)
        dragEnd = constrainedDragEnd(rawEnd: rawEnd)
        isDragging = false

        let rect = selectionRect
        // A click (no meaningful drag) on a window snaps the selection to that
        // window instead of starting a zero-size area capture.
        if rect.width <= 5 || rect.height <= 5 {
            if !snapDragExceeded,
               let window = snapPressWindow,
               let snapped = snappedSelectionRect(for: window) {
                restoreCursorIfNeeded()
                onSelectionComplete?(snapped)
                needsDisplay = true
                return
            }
        }
        if rect.width > 5 && rect.height > 5 {
            restoreCursorIfNeeded()
            onSelectionComplete?(rect)
        }
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        // The panel's transparent margin still passes moves through to us.
        currentMouseLocation = isPointerOverPanel ? nil : convert(event.locationInWindow, from: nil)

        switch mode {
        case .area:
            // Hover-to-select window, so All-in-One needs one click instead of
            // a trip through the separate Window mode.
            refreshWindowSnapHover()
        case .windowSelection:
            refreshWindowHover()
        }

        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        // Without this the magnifier would stay behind when the pointer moves
        // to another display, and both overlays would claim Tab and ⌘C.
        guard isMagnifierEnabled, !isDragging else { return }
        if let screen = window?.screen, NSMouseInRect(NSEvent.mouseLocation, screen.frame, false) { return }
        currentMouseLocation = nil
        refreshWindowSnapHover()
        needsDisplay = true
    }

    private func refreshWindowHover() {
        guard let currentMouseLocation,
              let window = windowUnderCursor(at: viewPointToScreenPoint(currentMouseLocation)) else {
            hoveredWindowID = nil
            return
        }
        hoveredWindowID = window.id
        hoveredWindowFrame = window.frame
        hoveredWindowName = displayName(for: window)
    }

    override func rightMouseDown(with event: NSEvent) {
        switch mode {
        case .area:
            if isDragging {
                cancelCurrentSelection()
            } else if !presetsDisabled {
                // Show preset picker instead of cancelling
                let loc = convert(event.locationInWindow, from: nil)
                showPresetMenu(at: loc)
            } else {
                cancelOverlay()
            }

        case .windowSelection:
            cancelOverlay()
        }
    }

    override func keyDown(with event: NSEvent) {
        if handleMagnifierKeyEvent(event) {
            return
        }
        if handleCenterLockKeyEvent(event) {
            return
        }
        if event.keyCode == 53 { // ESC
            if !handleEscapeKey() {
                cancelOverlay()
            }
        } else if event.keyCode == 49, !event.isARepeat { // Space
            requestSpaceToggle()
        } else if event.keyCode == 15 { // R key
            guard case .area = mode, !isDragging, !presetsDisabled else { return }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let backward = flags.contains(.shift)
            cyclePreset(forward: !backward)
        }
    }

    override func keyUp(with event: NSEvent) {
        if handleCenterLockKeyEvent(event) {
            return
        }
        super.keyUp(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        handleFlagsChanged(event)
        super.flagsChanged(with: event)
    }

    /// Toggling Shift mid-drag re-runs the constraint against the last pointer
    /// location so the 1:1 square lock engages/releases live.
    private func updateSquareLockDuringDrag(with event: NSEvent) {
        guard case .area = mode, isDragging else { return }
        let shiftNow = event.modifierFlags.contains(.shift)
        guard shiftNow != squareLock else { return }
        squareLock = shiftNow
        recomputeConstrainedSelection()
    }

    /// Shared entry for key-down/up from the view and the window's local
    /// monitor so center lock toggles live even when this view is not first
    /// responder. Returns `true` when the extra key was handled and should
    /// not propagate (for example to ⌘C).
    @discardableResult
    func handleCenterLockKeyEvent(_ event: NSEvent) -> Bool {
        let shortcut = settings.squareCenterLockShortcut
        guard event.keyCode == shortcut.keyCode, !event.isARepeat else { return false }

        if event.type == .keyUp {
            centerLockKeyHeld = false
        } else if event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            centerLockKeyHeld = true
        } else {
            return false
        }

        recomputeConstrainedSelection()
        return true
    }

    private func isCenterLockKeyPressed(alongside event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .option, .control]).isEmpty
            && settings.squareCenterLockShortcut.isHardwareKeyPressed
    }

    private func recomputeConstrainedSelection() {
        guard case .area = mode, isDragging else { return }
        dragEnd = constrainedDragEnd(rawEnd: lastRawEnd)
        currentMouseLocation = reticlePoint
        needsDisplay = true
    }

    private var reticlePoint: NSPoint {
        guard isCenterLocked else { return dragEnd }
        let rect = selectionRect
        return NSPoint(
            x: lastRawEnd.x >= dragStart.x ? rect.maxX : rect.minX,
            y: lastRawEnd.y >= dragStart.y ? rect.maxY : rect.minY
        )
    }

    /// Shared entry for both the view's `flagsChanged` and the window's local
    /// flags monitor so Shift-release confirmation and the live square lock stay
    /// reliable even when the dragging view is not first responder.
    func handleFlagsChanged(_ event: NSEvent, allowsNonKeyConfirmation: Bool = false) {
        updateSquareLockDuringDrag(with: event)
        guard allowsMultiWindowSelection else { return }
        let shiftNow = event.modifierFlags.contains(.shift)
        if (isShiftHeld || allowsNonKeyConfirmation) && !shiftNow {
            confirmMultiWindowSelectionIfNeeded(allowsNonKeyConfirmation: allowsNonKeyConfirmation)
        }
        isShiftHeld = shiftNow
    }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func requestSpaceToggle() {
        guard !isDragging, onSpaceToggle != nil else { return }
        onSpaceToggle?()
    }

    /// Returns `true` when Esc cleared a multi-window selection instead of cancelling.
    @discardableResult
    func handleEscapeKey() -> Bool {
        guard allowsMultiWindowSelection,
              case .windowSelection = mode,
              !selectedWindowIDs.isEmpty else {
            return false
        }
        clearMultiWindowSelection()
        return true
    }

    private func toggleWindowSelection(_ windowID: CGWindowID) {
        if let index = selectedWindowIDs.firstIndex(of: windowID) {
            selectedWindowIDs.remove(at: index)
        } else {
            selectedWindowIDs.append(windowID)
        }
        // Keep Shift-held tracking in sync even if flagsChanged hasn't fired yet.
        isShiftHeld = true
        broadcastMultiWindowSelection()
        needsDisplay = true
    }

    private func clearMultiWindowSelection() {
        guard !selectedWindowIDs.isEmpty else { return }
        selectedWindowIDs = []
        broadcastMultiWindowSelection()
        needsDisplay = true
    }

    private func broadcastMultiWindowSelection() {
        NotificationCenter.default.post(
            name: .multiWindowSelectionChanged,
            object: self,
            userInfo: [
                "windowIDs": selectedWindowIDs.map { NSNumber(value: $0) }
            ]
        )
    }

    /// Confirm multi-window capture when Shift is released with a non-empty set.
    /// IDs are reordered to match `availableWindows` front-to-back z-order.
    private func confirmMultiWindowSelectionIfNeeded(allowsNonKeyConfirmation: Bool = false) {
        guard case .windowSelection = mode, !selectedWindowIDs.isEmpty else { return }
        // Multi-screen overlays each install a flags monitor; only the key
        // window should fire the local callback. The single global monitor
        // owner may confirm when the app is frontmost elsewhere and none is key.
        if !allowsNonKeyConfirmation, let window, !window.isKeyWindow { return }

        let selectedSet = Set(selectedWindowIDs)
        var ordered = availableWindows.map(\.id).filter { selectedSet.contains($0) }
        for id in selectedWindowIDs where !ordered.contains(id) {
            ordered.append(id)
        }

        // Clear first so a second flags delivery (view + monitor) is a no-op.
        selectedWindowIDs = []
        broadcastMultiWindowSelection()
        restoreCursor()
        if ordered.count == 1, let windowID = ordered.first {
            onWindowSelected?(windowID)
        } else {
            onWindowsSelected?(ordered)
        }
    }

    private func cancelCurrentSelection() {
        isDragging = false
        let currentLocation = currentMouseLocation ?? .zero
        dragStart = currentLocation
        dragEnd = currentLocation
        needsDisplay = true
    }

    private func cancelOverlay() {
        restoreCursorIfNeeded()
        onCancel?()
    }

    // MARK: - Right-click Preset Menu

    private func showPresetMenu(at location: NSPoint) {
        let menu = NSMenu(title: "")
        presetMenuMap.removeAll()
        var tagCounter = 1

        let presets = settings.visiblePresets

        // Collect visible ratios (freeform + aspect ratios) and fixed sizes
        let ratioPresets = presets.filter {
            if case .fixedSize = $0 { return false }
            return true
        }
        let fixedPresets = presets.filter {
            if case .fixedSize = $0 { return true }
            return false
        }

        // --- Aspect Ratios section ---
        if !ratioPresets.isEmpty {
            let ratioHeader = makeHeaderItem(String(localized: "ASPECT RATIOS"))
            menu.addItem(ratioHeader)

            for preset in ratioPresets {
                let item = NSMenuItem(
                    title: preset.displayName,
                    action: #selector(presetMenuItemSelected(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.tag = tagCounter
                if preset == activePreset {
                    item.state = .on
                }
                presetMenuMap[tagCounter] = preset
                tagCounter += 1
                menu.addItem(item)
            }
        }

        // --- Fixed Sizes section ---
        if !fixedPresets.isEmpty {
            menu.addItem(.separator())
            let fixedHeader = makeHeaderItem(String(localized: "FIXED SIZES"))
            menu.addItem(fixedHeader)

            for preset in fixedPresets {
                let item = NSMenuItem(
                    title: preset.displayName,
                    action: #selector(presetMenuItemSelected(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.tag = tagCounter
                if preset == activePreset {
                    item.state = .on
                }
                presetMenuMap[tagCounter] = preset
                tagCounter += 1
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let manageItem = NSMenuItem(
            title: String(localized: "Manage Presets\u{2026}"),
            action: #selector(openPresetSettings),
            keyEquivalent: ""
        )
        manageItem.target = self
        menu.addItem(manageItem)

        menu.popUp(positioning: nil, at: location, in: self)
    }

    /// Create a non-interactive section header menu item.
    private func makeHeaderItem(_ title: String) -> NSMenuItem {
        let font = NSFont.safeSystemFont(ofSize: 10, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let attributed = NSAttributedString(string: title.uppercased(), attributes: attrs)
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.attributedTitle = attributed
        item.isEnabled = false
        return item
    }

    @objc private func presetMenuItemSelected(_ sender: NSMenuItem) {
        guard let preset = presetMenuMap[sender.tag] else { return }
        activePreset = preset
        settings.capturePreset = preset

        // Update cursor visibility after preset change
        if activePreset.isFixedSize {
            restoreCursorIfNeeded()
        } else if !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        }

        setNeedsDisplay(bounds)
        display()

        // Notify other overlay views (multi-screen) to sync their preset
        NotificationCenter.default.post(name: .capturePresetChanged, object: self)
    }

    @objc private func openPresetSettings() {
        // Cancel the overlay first so Settings isn't hidden behind the .screenSaver level window
        cancelOverlay()
        // Delay slightly to let the overlay dismiss before opening Settings
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NotificationCenter.default.post(name: .openScreenshotSettings, object: nil)
        }
    }
}

private extension MagnifierPixelSample {
    var color: NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
}
