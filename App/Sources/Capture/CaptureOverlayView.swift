// App/Sources/Capture/CaptureOverlayView.swift
import AppKit
import CaptureKit
import QuartzCore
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
    let smartSelection: SmartSelection?

    private(set) var mode: CaptureOverlayMode = .area
    private(set) var isDragging = false
    private var dragStart: NSPoint = .zero
    private var dragEnd: NSPoint = .zero
    /// Whether Shift is currently held, locking the area drag to a 1:1 square.
    private var squareLock = false
    /// Tracks whether the configurable extra key (default C) is held. Center lock is
    /// `squareLock && centerLockTracker.isHeld`.
    private var centerLockTracker = CenterLockKeyTracker()
    /// Last raw (unconstrained) pointer location during an area drag, so a live
    /// Shift toggle can recompute the constrained corner.
    private var lastRawEnd: NSPoint = .zero
    private var currentMouseLocation: NSPoint?
    private var isPointerOverPanel = false

    /// The currently active capture preset. Starts from settings and can be
    /// changed at runtime via R-key cycling or the right-click context menu.
    private var activeChoice: CapturePreset.Choice
    private var activePreset: CapturePreset { activeChoice.preset }

    // Window selection state
    private var hoveredWindowID: CGWindowID?
    private var hoveredWindowFrame: CGRect = .zero
    private var hoveredWindowName: String = ""
    private var availableWindows: [WindowInfo] = []
    /// Ordered by selection time; capture reorders to front-to-back z-order.
    private var selectedWindowIDs: [CGWindowID] = []
    private var isShiftHeld = false

    // In smart selection, hovering a window highlights
    // it and a plain click snaps the selection to its frame. Only an area
    // overlay that explicitly receives candidates uses this; every other area
    // capture gets an empty list and behaves exactly as before.
    private var windowSnapCandidates: [WindowInfo] = []
    private var snapPressWindow: WindowInfo?
    private var snapPressPoint: NSPoint = .zero
    private var snapDragExceeded = false
    private static let snapDragThreshold: CGFloat = 3
    /// Keeps the committed selection cutout & border frozen while an async
    /// handoff (e.g. Timestamp/Beautify transform before inline annotation or
    /// pin) defers overlay dismissal, preventing a dark+crosshair idle flash.
    private(set) var committedSelectionRect: CGRect?

    private var cursorHidden = false

    /// Pre-captured screenshot of this display. The freeze window below draws
    /// it; here it is the pixel source for the magnifier.
    var frozenBackground: CGImage? {
        didSet {
            // Invalidate lazily — MagnifierPixelSampler is only constructed on
            // first magnifier pixel sample for this display (avoids eager
            // CGDataProviderCopyData on non-hovered displays or when disabled).
            magnifierPixelSampler = nil
            cachedMagnifierPixelKey = nil
            if layersConfigured && window?.isVisible == true {
                syncLayers()
            } else if frozenBackground == nil && layersConfigured {
                hideMagnifier()
            }
        }
    }

    // Overlay appearance
    var dimAreaSelection = true {
        didSet {
            guard dimAreaSelection != oldValue, layersConfigured else { return }
            syncLayers()
        }
    }
    private let areaBackdropAlpha: CGFloat = 0.38
    private var effectiveAreaBackdropAlpha: CGFloat {
        dimAreaSelection ? areaBackdropAlpha : 0
    }
    private let windowSelectionBackdropAlpha: CGFloat = 0.30
    private let selectionInnerStrokeColor = NSColor.white.withAlphaComponent(0.30)
    private let selectionOuterStrokeColor = NSColor.white.withAlphaComponent(0.90)
    private let windowHighlightColor = NSColor.systemBlue.withAlphaComponent(0.3)
    private let windowBorderColor = NSColor.systemBlue
    private let dimensionBgColor = NSColor.black.withAlphaComponent(0.7)
    private let presetBadgeBgColor = NSColor.black.withAlphaComponent(0.75)

    private static let dimensionFont = NSFont.safeMonospacedSystemFont(ofSize: 12, weight: .medium)
    private static let dimensionBadgeFont = NSFont.safeMonospacedSystemFont(ofSize: 10, weight: .semibold)
    private static let coordinateFont = NSFont.safeMonospacedSystemFont(ofSize: 11, weight: .regular)
    private static let magnifierValueFont = NSFont.safeMonospacedSystemFont(ofSize: 10.5, weight: .medium)
    private static let magnifierHintFont = NSFont.safeSystemFont(ofSize: 9.5, weight: .regular)
    private static let deviceRGBColorSpace = CGColorSpaceCreateDeviceRGB()
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let presetBadgeNameAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.safeSystemFont(ofSize: 12, weight: .semibold),
        .foregroundColor: NSColor.white
    ]
    private static let presetBadgeHintAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.safeSystemFont(ofSize: 12, weight: .regular),
        .foregroundColor: NSColor.white.withAlphaComponent(0.6)
    ]
    private static let bottomHintAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.safeSystemFont(ofSize: 13, weight: .medium),
        .foregroundColor: NSColor.white
    ]
    private static let windowLabelAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.safeSystemFont(ofSize: 13, weight: .medium),
        .foregroundColor: NSColor.white
    ]
    private static let dimensionTextAttributes: [NSAttributedString.Key: Any] = [
        .font: dimensionFont,
        .foregroundColor: NSColor.white
    ]
    private static let dimensionBadgeAttributes: [NSAttributedString.Key: Any] = [
        .font: dimensionBadgeFont,
        .foregroundColor: NSColor.white
    ]
    private static let coordinateTextAttributes: [NSAttributedString.Key: Any] = [
        .font: coordinateFont,
        .foregroundColor: NSColor.white.withAlphaComponent(0.8)
    ]

    /// Disables CoreAnimation's 0.25s implicit animations on sublayer geometry/style updates.
    private static let disabledLayerActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "path": NSNull(),
        "shadowPath": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "contents": NSNull(),
        "contentsScale": NSNull(),
        "cornerRadius": NSNull(),
        "fillColor": NSNull(),
        "strokeColor": NSNull(),
        "borderColor": NSNull(),
        "borderWidth": NSNull(),
        "backgroundColor": NSNull(),
        "foregroundColor": NSNull(),
        "string": NSNull(),
        "mask": NSNull(),
        "sublayers": NSNull()
    ]

    // MARK: - GPU Layer Tree (internal for test inspection)

    let backdropLayer = CALayer()
    let windowHighlightsContainerLayer = CALayer()
    let selectionInnerBorderLayer = CALayer()
    let selectionFrameLayer = CALayer()
    let reticleLayer = CALayer()
    let dimensionLabelLayer = CALayer()
    let coordinateLabelLayer = CALayer()
    let windowLabelLayer = CALayer()
    let presetBadgeLayer = CALayer()
    let bottomHintBadgeLayer = CALayer()

    // Backdrop GPU sublayers: 4 solid strips + 4 tiny cached corner wedges + multi-window alpha mask.
    private let backdropTopStrip = CALayer()
    private let backdropBottomStrip = CALayer()
    private let backdropLeftStrip = CALayer()
    private let backdropRightStrip = CALayer()
    private let backdropTopLeftCorner = CAShapeLayer()
    private let backdropTopRightCorner = CAShapeLayer()
    private let backdropBottomLeftCorner = CAShapeLayer()
    private let backdropBottomRightCorner = CAShapeLayer()
    private let multiWindowBackdropLayer = CALayer()
    private let multiWindowMaskLayer = CALayer()
    var multiWindowMaskLayerForTesting: CALayer { multiWindowMaskLayer }

    // Static pill + CATextLayer sublayers for 60-120Hz HUDs (zero per-frame CGContext allocation).
    private let coordinateTextLayer = CATextLayer()
    private let dimensionPillLayer = CALayer()
    private let dimensionTextLayer = CATextLayer()
    private let dimensionBadgePillLayer = CALayer()
    private let dimensionBadgeTextLayer = CATextLayer()
    private let magnifierLayer = CALayer()
    private let magnifierGridContainerLayer = CALayer()
    private let magnifierPixelsLayer = CALayer()
    private let magnifierGridLinesLayer = CALayer()
    private let magnifierCenterOuterLayer = CALayer()
    private let magnifierCenterInnerLayer = CALayer()
    private let magnifierCoordsTextLayer = CATextLayer()
    private let magnifierSwatchLayer = CALayer()
    private let magnifierColorTextLayer = CATextLayer()
    private let magnifierHintTextLayer = CATextLayer()

    private var windowHighlightLayers: [CALayer] = []
    private var reticleArmLayers: [CALayer] = []
    private var layersConfigured = false
    private var lastAppliedBackingScale: CGFloat = 0

    internal var backdropStripLayers: [CALayer] {
        [backdropTopStrip, backdropBottomStrip, backdropLeftStrip, backdropRightStrip]
    }
    internal var backdropCornerLayers: [CAShapeLayer] {
        [backdropTopLeftCorner, backdropTopRightCorner, backdropBottomLeftCorner, backdropBottomRightCorner]
    }
    internal var windowHighlightSublayers: [CALayer] { windowHighlightLayers }

    // MARK: - Layer Content & Geometry Caches

    private enum BackdropCutout: Equatable {
        case none
        case rect(CGRect)
        case roundedRects([CGRect], cornerRadius: CGFloat)
    }

    private struct BackdropCacheKey: Equatable {
        let bounds: CGRect
        let alpha: CGFloat
        let cutout: BackdropCutout
    }

    private struct PresetBadgeCacheKey: Equatable {
        let preset: CapturePreset.Choice
        let scale: CGFloat
    }

    private enum BottomHintKind: Equatable {
        case smartQuickScreenshot
        case smartStandard
        case windowSelectionHint
        case multiWindowCount(Int)
    }

    private struct BottomHintCacheKey: Equatable {
        let kind: BottomHintKind
        let scale: CGFloat
    }

    private struct WindowLabelCacheKey: Hashable {
        let name: String
        let scale: CGFloat
    }

    private struct DimensionLabelCacheKey: Equatable {
        let width: Int
        let height: Int
        let badgeText: String?
        let isFixedSize: Bool
        let scale: CGFloat
    }

    private struct CoordinateLabelCacheKey: Equatable {
        let x: Int
        let y: Int
        let scale: CGFloat
    }

    private struct CornerWedgePaths {
        let topLeft: CGPath
        let topRight: CGPath
        let bottomLeft: CGPath
        let bottomRight: CGPath
    }

    private static var cornerWedgePathCache: [CGFloat: CornerWedgePaths] = [:]
    private static let maxWindowLabelCacheEntries = 24

    private var cachedBackdropKey: BackdropCacheKey?
    private var cachedCornerWedgeRadius: CGFloat = -1
    private var cachedWindowHighlightRects: [CGRect] = []
    private var cachedWindowHighlightBounds: CGRect = .zero
    private var cachedSelectionRect: CGRect?
    private var cachedSelectionShadowSize: CGSize?

    private var cachedPresetBadgeKey: PresetBadgeCacheKey?
    private var cachedPresetBadgeSize: CGSize = .zero
    private var cachedBottomHintKey: BottomHintCacheKey?
    private var cachedBottomHintSize: CGSize = .zero
    private var cachedWindowLabelKey: WindowLabelCacheKey?
    private var cachedWindowLabelSize: CGSize = .zero
    private var windowLabelCache: [WindowLabelCacheKey: (image: CGImage?, size: CGSize)] = [:]
    private var windowLabelCacheOrder: [WindowLabelCacheKey] = []
    private var cachedDimensionLabelKey: DimensionLabelCacheKey?
    private var cachedDimensionLabelSize: CGSize = .zero
    private var dimensionTextSizeByLength: [Int: CGSize] = [:]
    private var dimensionBadgeSizeByText: [String: CGSize] = [:]
    private var cachedCoordinateLabelKey: CoordinateLabelCacheKey?
    private var cachedCoordinateLabelSize: CGSize = .zero
    private var coordinateTextSizeByLength: [Int: CGSize] = [:]

    // Magnifier GPU layer & O(1) pixel sampler caches
    private struct MagnifierPixelCacheKey: Equatable {
        let imageID: ObjectIdentifier
        let x: Int
        let y: Int
    }
    private struct MagnifierColorCacheKey: Equatable {
        let sample: MagnifierPixelSample
        let format: MagnifierColorFormat
    }
    private static var magnifierCheckerboardCache: [CGFloat: CGImage] = [:]
    private static var magnifierGridLinesCache: [CGFloat: CGImage] = [:]
    private var magnifierPixelSampler: MagnifierPixelSampler?
    private var cachedMagnifierPixelKey: MagnifierPixelCacheKey?
    private var cachedMagnifierCardSize: CGSize?
    private var cachedMagnifierIsDragging: Bool?
    private var cachedMagnifierCoordText: (x: Int, y: Int)?
    private var cachedMagnifierColorKey: MagnifierColorCacheKey?
    private var cachedMagnifierIsDark: Bool?
    private var cachedMagnifierBackdropScale: CGFloat = 0
    private var magnifierTextWidthByLength: [Int: CGFloat] = [:]

    // O(1) spatial grid window hit-test index (rebuilt on candidate/display change)
    private var availableWindowIndex = WindowHitTestIndex()
    private var snapCandidateIndex = WindowHitTestIndex()

    private(set) var presetBadgeRenderCount = 0
    private(set) var bottomHintBadgeRenderCount = 0
    private(set) var dimensionLabelRenderCount = 0
    private(set) var windowLabelRenderCount = 0

    private var cachedScreenObjectID: ObjectIdentifier?
    private var cachedDisplayID: CGDirectDisplayID?
    private var cachedDisplayBounds: CGRect = .zero
    private var cachedVisibleScreenRect: CGRect?
    private var cachedVisibleScreenRectBounds: CGRect = .zero

    // MARK: - Context menu

    /// Maps NSMenuItem tag values to presets for the right-click menu.
    private var presetMenuMap: [Int: CapturePreset.Choice] = [:]

    nonisolated(unsafe) private var presetObserver: Any?
    nonisolated(unsafe) private var multiWindowSelectionObserver: Any?
    nonisolated(unsafe) private var screenParametersObserver: Any?

    init(
        frame: NSRect,
        settings: AppSettings,
        safeAreaTopInset: CGFloat,
        presetsDisabled: Bool = false,
        allowsMultiWindowSelection: Bool = true,
        smartSelection: SmartSelection? = nil
    ) {
        self.settings = settings
        self.smartSelection = smartSelection
        self.safeAreaTopInset = safeAreaTopInset
        // Presets are disabled when explicitly requested (OCR/Recording) or when
        // the user has turned off the feature in Settings.
        self.presetsDisabled = presetsDisabled || !settings.capturePresetsEnabled
        self.allowsMultiWindowSelection = allowsMultiWindowSelection
        self.activeChoice = self.presetsDisabled ? .freeform : settings.capturePresetChoice
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        setupLayerTree()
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
                    self.syncLayers()
                }
            }
        }

        // Listen for preset changes from other overlay views (multi-screen sync)
        if !self.presetsDisabled {
            presetObserver = NotificationCenter.default.addObserver(
                forName: .capturePresetChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let newChoice = self.settings.capturePresetChoice
                    guard newChoice != self.activeChoice else { return }
                    self.activeChoice = newChoice
                    guard self.window?.isVisible == true else { return }

                    if self.activePreset.isFixedSize {
                        self.restoreCursorIfNeeded()
                    } else if !self.cursorHidden, case .area = self.mode {
                        NSCursor.hide()
                        self.cursorHidden = true
                    }

                    self.syncLayers(flush: true)
                }
            }
        }

        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.invalidateScreenGeometryCaches()
            }
        }

        syncLayers()
    }

    deinit {
        if let presetObserver {
            NotificationCenter.default.removeObserver(presetObserver)
        }
        if let multiWindowSelectionObserver {
            NotificationCenter.default.removeObserver(multiWindowSelectionObserver)
        }
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func invalidateScreenGeometryCaches() {
        cachedScreenObjectID = nil
        cachedDisplayID = nil
        cachedVisibleScreenRect = nil
        rebuildWindowHitTestIndices()
    }

    func resetSelection() {
        isDragging = false
        dragStart = .zero
        dragEnd = .zero
        hoveredWindowID = nil
        currentMouseLocation = nil
        selectedWindowIDs = []
        isShiftHeld = false
        centerLockTracker.reset()
        snapPressWindow = nil
        snapDragExceeded = false
        committedSelectionRect = nil
        windowLabelCache.removeAll(keepingCapacity: true)
        windowLabelCacheOrder.removeAll(keepingCapacity: true)
        cachedWindowLabelKey = nil
        syncLayers()
    }

    /// Windows the area overlay can snap to. Both Smart Screenshot (All-in-One)
    /// and Smart Recording attach candidates so a window can be picked with one
    /// click without leaving the selection overlay.
    func setWindowSnapCandidates(_ windows: [WindowInfo], animated: Bool = false) {
        let previousHoveredID = hoveredWindowID
        windowSnapCandidates = windows
        snapCandidateIndex = WindowHitTestIndex(windows: windows, displayBounds: currentScreenDisplayBoundsForIndex())
        // The list can arrive asynchronously with the pointer already resting
        // somewhere: resolve the hover immediately so the highlight shows up
        // without requiring a mouse move.
        refreshWindowSnapHover()
        syncLayers()
        if animated, previousHoveredID == nil, hoveredWindowID != nil {
            animateWindowSnapHighlightFadeIn()
        }
    }

    private func animateWindowSnapHighlightFadeIn() {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 0.0
        animation.toValue = 1.0
        animation.duration = 0.06
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        if !windowHighlightsContainerLayer.isHidden {
            windowHighlightsContainerLayer.add(animation, forKey: "windowSnapFadeIn")
        }
        if !windowLabelLayer.isHidden {
            windowLabelLayer.add(animation, forKey: "windowSnapLabelFadeIn")
        }
    }

    /// Prepare the overlay so the cursor/reticle, fixed-size preview, and
    /// initial window hover are initialized from the current mouse position
    /// before the window orders front instead of waiting for the first
    /// mouse-moved event.
    func prepareForPresentation(flush: Bool = true) {
        syncCurrentMouseLocation()
        refreshHoveredWindowForCurrentMode()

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
        syncLayers(flush: flush)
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
            syncLayers()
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
        let screenFrame = window.screen?.frame ?? window.frame
        guard screenFrame.contains(screenLocation) else {
            currentMouseLocation = nil
            return
        }

        let windowPoint = window.convertPoint(fromScreen: screenLocation)
        currentMouseLocation = convert(windowPoint, from: nil)
    }

    func setMode(_ mode: CaptureOverlayMode) {
        self.mode = mode
        committedSelectionRect = nil
        switch mode {
        case .windowSelection(let windows):
            self.availableWindows = windows
            self.availableWindowIndex = WindowHitTestIndex(windows: windows, displayBounds: currentScreenDisplayBoundsForIndex())
        case .area:
            self.availableWindows = []
            self.availableWindowIndex = WindowHitTestIndex()
        }
        syncLayers()
    }

    // MARK: - Preset Cycling

    /// Cycle through visible presets. `forward == true` means +1, `false` means -1.
    private func cyclePreset(forward: Bool) {
        let presets = settings.visiblePresetChoices
        guard !presets.isEmpty else { return }

        let currentIndex = presets.firstIndex(of: activeChoice) ?? 0
        let count = presets.count
        let newIndex = forward
            ? (currentIndex + 1) % count
            : (currentIndex - 1 + count) % count

        activeChoice = presets[newIndex]
        settings.capturePresetChoice = activeChoice

        // Update cursor visibility: fixed-size shows system cursor, others hide it
        if activePreset.isFixedSize {
            restoreCursorIfNeeded()
        } else if !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        }

        // Flush synchronously — at .screenSaver window level CA commits may
        // otherwise wait for the next mouse event to drive the run loop.
        syncLayers(flush: true)

        // Notify other overlay views (multi-screen) to sync their preset
        NotificationCenter.default.post(name: .capturePresetChanged, object: self)
    }

    // MARK: - Layer Lifecycle

    override var wantsUpdateLayer: Bool { true }

    override func makeBackingLayer() -> CALayer {
        let rootLayer = CALayer()
        rootLayer.actions = Self.disabledLayerActions
        rootLayer.masksToBounds = true
        return rootLayer
    }

    override func viewWillDraw() {
        super.viewWillDraw()
        if layersConfigured && !isMagnifierEnabled && !magnifierLayer.isHidden {
            hideMagnifier()
        }
    }

    override func updateLayer() {
        syncLayers()
    }

    override func layout() {
        super.layout()
        syncLayers()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        cachedVisibleScreenRect = nil
        syncLayers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        invalidateScreenGeometryCaches()
        syncLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        invalidateScreenGeometryCaches()
        syncLayers()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
        syncLayers()
    }

    private var currentBackingScale: CGFloat {
        let scale = window?.backingScaleFactor
            ?? window?.screen?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        return max(scale, 1.0)
    }

    private func setupLayerTree() {
        guard !layersConfigured, let rootLayer = self.layer else { return }
        layersConfigured = true

        rootLayer.actions = Self.disabledLayerActions
        rootLayer.masksToBounds = true

        // 1. Backdrop dimming container (4 GPU strips + 4 tiny cached corner wedges + multi-window alpha mask)
        backdropLayer.actions = Self.disabledLayerActions
        backdropLayer.masksToBounds = true
        for strip in backdropStripLayers {
            strip.actions = Self.disabledLayerActions
            strip.isHidden = true
            backdropLayer.addSublayer(strip)
        }
        for corner in backdropCornerLayers {
            corner.actions = Self.disabledLayerActions
            corner.strokeColor = nil
            corner.isHidden = true
            backdropLayer.addSublayer(corner)
        }
        multiWindowBackdropLayer.actions = Self.disabledLayerActions
        multiWindowBackdropLayer.isHidden = true
        multiWindowMaskLayer.actions = Self.disabledLayerActions
        multiWindowMaskLayer.contentsGravity = .resize
        multiWindowBackdropLayer.mask = multiWindowMaskLayer
        backdropLayer.addSublayer(multiWindowBackdropLayer)

        // 2. Window highlight container (plain GPU CALayers sized to each window rect)
        windowHighlightsContainerLayer.actions = Self.disabledLayerActions
        windowHighlightsContainerLayer.masksToBounds = true

        // 3. Selection inner subtle white border
        selectionInnerBorderLayer.actions = Self.disabledLayerActions
        selectionInnerBorderLayer.backgroundColor = nil
        selectionInnerBorderLayer.borderWidth = 1.0
        selectionInnerBorderLayer.borderColor = selectionInnerStrokeColor.cgColor
        selectionInnerBorderLayer.isHidden = true

        // 4. Selection outer border + hardware GPU shadowPath (cached by size)
        selectionFrameLayer.actions = Self.disabledLayerActions
        selectionFrameLayer.backgroundColor = nil
        selectionFrameLayer.borderWidth = 1.5
        selectionFrameLayer.borderColor = selectionOuterStrokeColor.cgColor
        selectionFrameLayer.shadowColor = NSColor.black.cgColor
        selectionFrameLayer.shadowOpacity = 0.5
        selectionFrameLayer.shadowOffset = .zero
        selectionFrameLayer.shadowRadius = 5.0
        selectionFrameLayer.isHidden = true

        // 5. Static GPU pill + CATextLayer HUDs (dimension & coordinate) and cached badge layers
        dimensionLabelLayer.actions = Self.disabledLayerActions
        dimensionLabelLayer.isHidden = true
        dimensionPillLayer.actions = Self.disabledLayerActions
        dimensionPillLayer.backgroundColor = dimensionBgColor.cgColor
        dimensionPillLayer.cornerRadius = 4
        dimensionPillLayer.cornerCurve = .circular
        dimensionTextLayer.actions = Self.disabledLayerActions
        dimensionTextLayer.font = Self.dimensionFont
        dimensionTextLayer.fontSize = Self.dimensionFont.pointSize
        dimensionTextLayer.foregroundColor = NSColor.white.cgColor
        dimensionTextLayer.alignmentMode = .center
        dimensionTextLayer.isWrapped = false
        dimensionPillLayer.addSublayer(dimensionTextLayer)
        dimensionLabelLayer.addSublayer(dimensionPillLayer)

        dimensionBadgePillLayer.actions = Self.disabledLayerActions
        dimensionBadgePillLayer.cornerRadius = 4
        dimensionBadgePillLayer.cornerCurve = .circular
        dimensionBadgePillLayer.isHidden = true
        dimensionBadgeTextLayer.actions = Self.disabledLayerActions
        dimensionBadgeTextLayer.font = Self.dimensionBadgeFont
        dimensionBadgeTextLayer.fontSize = Self.dimensionBadgeFont.pointSize
        dimensionBadgeTextLayer.foregroundColor = NSColor.white.cgColor
        dimensionBadgeTextLayer.alignmentMode = .center
        dimensionBadgeTextLayer.isWrapped = false
        dimensionBadgePillLayer.addSublayer(dimensionBadgeTextLayer)
        dimensionLabelLayer.addSublayer(dimensionBadgePillLayer)

        coordinateLabelLayer.actions = Self.disabledLayerActions
        coordinateLabelLayer.backgroundColor = dimensionBgColor.cgColor
        coordinateLabelLayer.cornerRadius = 4
        coordinateLabelLayer.cornerCurve = .circular
        coordinateLabelLayer.masksToBounds = true
        coordinateLabelLayer.isHidden = true
        coordinateTextLayer.actions = Self.disabledLayerActions
        coordinateTextLayer.font = Self.coordinateFont
        coordinateTextLayer.fontSize = Self.coordinateFont.pointSize
        coordinateTextLayer.foregroundColor = NSColor.white.withAlphaComponent(0.8).cgColor
        coordinateTextLayer.alignmentMode = .center
        coordinateTextLayer.isWrapped = false
        coordinateLabelLayer.addSublayer(coordinateTextLayer)

        for layer in [
            windowLabelLayer,
            presetBadgeLayer,
            bottomHintBadgeLayer
        ] {
            layer.actions = Self.disabledLayerActions
            layer.contentsGravity = .resize
            layer.isHidden = true
        }

        // 6. Vector crosshair reticle built from thin CALayer arms
        configureReticleLayer()

        // Add in exact visual z-order (bottom to top)
        rootLayer.addSublayer(backdropLayer)
        rootLayer.addSublayer(windowHighlightsContainerLayer)
        rootLayer.addSublayer(selectionInnerBorderLayer)
        rootLayer.addSublayer(selectionFrameLayer)
        rootLayer.addSublayer(dimensionLabelLayer)
        rootLayer.addSublayer(windowLabelLayer)
        rootLayer.addSublayer(reticleLayer)
        rootLayer.addSublayer(coordinateLabelLayer)
        rootLayer.addSublayer(presetBadgeLayer)
        rootLayer.addSublayer(bottomHintBadgeLayer)
        configureMagnifierLayerTree()
        rootLayer.addSublayer(magnifierLayer)

        applyBackingScaleIfNeeded(currentBackingScale)
    }

    private func configureMagnifierLayerTree() {
        let cell = Self.magnifierCell
        let gridLength = Self.magnifierGridLength

        magnifierLayer.actions = Self.disabledLayerActions
        magnifierLayer.isHidden = true
        magnifierLayer.cornerRadius = 10
        magnifierLayer.cornerCurve = .circular
        magnifierLayer.backgroundColor = NSColor(srgbRed: 22 / 255, green: 22 / 255, blue: 26 / 255, alpha: 0.92).cgColor
        magnifierLayer.borderWidth = 0.5
        magnifierLayer.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        magnifierLayer.shadowColor = NSColor.black.cgColor
        magnifierLayer.shadowOpacity = 0.4
        magnifierLayer.shadowOffset = CGSize(width: 0, height: -3)
        magnifierLayer.shadowRadius = 12

        magnifierGridContainerLayer.actions = Self.disabledLayerActions
        magnifierGridContainerLayer.cornerRadius = 5
        magnifierGridContainerLayer.cornerCurve = .circular
        magnifierGridContainerLayer.masksToBounds = true
        magnifierGridContainerLayer.contentsGravity = .resize

        magnifierPixelsLayer.actions = Self.disabledLayerActions
        magnifierPixelsLayer.magnificationFilter = .nearest
        magnifierPixelsLayer.minificationFilter = .nearest
        magnifierPixelsLayer.contentsGravity = .resize

        magnifierGridLinesLayer.actions = Self.disabledLayerActions
        magnifierGridLinesLayer.frame = CGRect(x: 0, y: 0, width: gridLength, height: gridLength)
        magnifierGridLinesLayer.contentsGravity = .resize

        let centerCell = CGRect(
            x: gridLength / 2 - cell / 2,
            y: gridLength / 2 - cell / 2,
            width: cell,
            height: cell
        )
        magnifierCenterOuterLayer.actions = Self.disabledLayerActions
        magnifierCenterOuterLayer.backgroundColor = nil
        magnifierCenterOuterLayer.borderWidth = 1.0
        magnifierCenterOuterLayer.frame = centerCell.insetBy(dx: -2.0, dy: -2.0)

        magnifierCenterInnerLayer.actions = Self.disabledLayerActions
        magnifierCenterInnerLayer.backgroundColor = nil
        magnifierCenterInnerLayer.borderWidth = 1.0
        magnifierCenterInnerLayer.frame = centerCell.insetBy(dx: -1.0, dy: -1.0)

        magnifierGridContainerLayer.addSublayer(magnifierPixelsLayer)
        magnifierGridContainerLayer.addSublayer(magnifierGridLinesLayer)
        magnifierGridContainerLayer.addSublayer(magnifierCenterOuterLayer)
        magnifierGridContainerLayer.addSublayer(magnifierCenterInnerLayer)

        magnifierCoordsTextLayer.actions = Self.disabledLayerActions
        magnifierCoordsTextLayer.font = Self.magnifierValueFont
        magnifierCoordsTextLayer.fontSize = Self.magnifierValueFont.pointSize
        magnifierCoordsTextLayer.foregroundColor = NSColor.white.withAlphaComponent(0.7).cgColor
        magnifierCoordsTextLayer.alignmentMode = .left
        magnifierCoordsTextLayer.isWrapped = false

        magnifierSwatchLayer.actions = Self.disabledLayerActions
        magnifierSwatchLayer.cornerRadius = 5
        magnifierSwatchLayer.cornerCurve = .circular
        magnifierSwatchLayer.borderWidth = 1.0
        magnifierSwatchLayer.borderColor = NSColor.white.withAlphaComponent(0.7).cgColor

        magnifierColorTextLayer.actions = Self.disabledLayerActions
        magnifierColorTextLayer.font = Self.magnifierValueFont
        magnifierColorTextLayer.fontSize = Self.magnifierValueFont.pointSize
        magnifierColorTextLayer.foregroundColor = NSColor.white.cgColor
        magnifierColorTextLayer.alignmentMode = .left
        magnifierColorTextLayer.isWrapped = false

        magnifierHintTextLayer.actions = Self.disabledLayerActions
        magnifierHintTextLayer.font = Self.magnifierHintFont
        magnifierHintTextLayer.fontSize = Self.magnifierHintFont.pointSize
        magnifierHintTextLayer.foregroundColor = NSColor.white.withAlphaComponent(0.55).cgColor
        magnifierHintTextLayer.alignmentMode = .left
        magnifierHintTextLayer.isWrapped = false
        let hintString = String(localized: "⌘C Copy · ⇥ Format")
        let hintAttrs: [NSAttributedString.Key: Any] = [.font: Self.magnifierHintFont]
        let hintWidth = (hintString as NSString).size(withAttributes: hintAttrs).width
        if hintWidth > gridLength && hintWidth > 0 {
            magnifierHintTextLayer.fontSize = Self.magnifierHintFont.pointSize * gridLength / hintWidth
        }
        magnifierHintTextLayer.string = hintString

        magnifierLayer.addSublayer(magnifierGridContainerLayer)
        magnifierLayer.addSublayer(magnifierCoordsTextLayer)
        magnifierLayer.addSublayer(magnifierSwatchLayer)
        magnifierLayer.addSublayer(magnifierColorTextLayer)
        magnifierLayer.addSublayer(magnifierHintTextLayer)
    }

    private func configureReticleLayer() {
        let armLength: CGFloat = 12
        let gap: CGFloat = 2.5
        let halfExtent: CGFloat = 16
        let outlineWidth: CGFloat = 2.5
        let fillWidth: CGFloat = 1.25

        reticleLayer.actions = Self.disabledLayerActions
        reticleLayer.bounds = CGRect(x: 0, y: 0, width: halfExtent * 2, height: halfExtent * 2)
        reticleLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        reticleLayer.isHidden = true

        let outlineColor = NSColor.black.withAlphaComponent(0.5).cgColor
        let fillColor = NSColor.white.cgColor

        let outlineRects: [CGRect] = [
            CGRect(x: halfExtent - outlineWidth / 2, y: halfExtent + gap, width: outlineWidth, height: armLength),
            CGRect(x: halfExtent - outlineWidth / 2, y: halfExtent - gap - armLength, width: outlineWidth, height: armLength),
            CGRect(x: halfExtent + gap, y: halfExtent - outlineWidth / 2, width: armLength, height: outlineWidth),
            CGRect(x: halfExtent - gap - armLength, y: halfExtent - outlineWidth / 2, width: armLength, height: outlineWidth)
        ]
        let fillRects: [CGRect] = [
            CGRect(x: halfExtent - fillWidth / 2, y: halfExtent + gap, width: fillWidth, height: armLength),
            CGRect(x: halfExtent - fillWidth / 2, y: halfExtent - gap - armLength, width: fillWidth, height: armLength),
            CGRect(x: halfExtent + gap, y: halfExtent - fillWidth / 2, width: armLength, height: fillWidth),
            CGRect(x: halfExtent - gap - armLength, y: halfExtent - fillWidth / 2, width: armLength, height: fillWidth)
        ]

        reticleArmLayers.removeAll(keepingCapacity: true)
        for rect in outlineRects {
            let arm = CALayer()
            arm.actions = Self.disabledLayerActions
            arm.backgroundColor = outlineColor
            arm.frame = rect
            reticleLayer.addSublayer(arm)
            reticleArmLayers.append(arm)
        }
        for rect in fillRects {
            let arm = CALayer()
            arm.actions = Self.disabledLayerActions
            arm.backgroundColor = fillColor
            arm.frame = rect
            reticleLayer.addSublayer(arm)
            reticleArmLayers.append(arm)
        }
    }

    private func applyBackingScaleIfNeeded(_ scale: CGFloat) {
        guard scale != lastAppliedBackingScale else { return }
        lastAppliedBackingScale = scale
        cachedSelectionRect = nil
        cachedSelectionShadowSize = nil
        if !multiWindowBackdropLayer.isHidden {
            cachedBackdropKey = nil
        }

        layer?.contentsScale = scale
        backdropLayer.contentsScale = scale
        for strip in backdropStripLayers {
            strip.contentsScale = scale
        }
        for corner in backdropCornerLayers {
            corner.contentsScale = scale
        }
        multiWindowBackdropLayer.contentsScale = scale
        multiWindowMaskLayer.contentsScale = scale
        windowHighlightsContainerLayer.contentsScale = scale
        selectionInnerBorderLayer.contentsScale = scale
        selectionFrameLayer.contentsScale = scale
        reticleLayer.contentsScale = scale
        for arm in reticleArmLayers {
            arm.contentsScale = scale
        }
        for highlight in windowHighlightLayers {
            highlight.contentsScale = scale
        }
        dimensionLabelLayer.contentsScale = scale
        dimensionPillLayer.contentsScale = scale
        dimensionTextLayer.contentsScale = scale
        dimensionBadgePillLayer.contentsScale = scale
        dimensionBadgeTextLayer.contentsScale = scale
        coordinateLabelLayer.contentsScale = scale
        coordinateTextLayer.contentsScale = scale
        windowLabelLayer.contentsScale = scale
        presetBadgeLayer.contentsScale = scale
        bottomHintBadgeLayer.contentsScale = scale
        magnifierLayer.contentsScale = scale
        magnifierGridContainerLayer.contentsScale = scale
        magnifierPixelsLayer.contentsScale = scale
        magnifierGridLinesLayer.contentsScale = scale
        magnifierCenterOuterLayer.contentsScale = scale
        magnifierCenterInnerLayer.contentsScale = scale
        magnifierCoordsTextLayer.contentsScale = scale
        magnifierSwatchLayer.contentsScale = scale
        magnifierColorTextLayer.contentsScale = scale
        magnifierHintTextLayer.contentsScale = scale
    }

    private func refreshAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let highlightCG = windowHighlightColor.cgColor
            let borderCG = windowBorderColor.cgColor
            for layer in windowHighlightLayers {
                layer.backgroundColor = highlightCG
                layer.borderColor = borderCG
            }
            // Preset badge pill inside dimension label uses systemBlue / systemGreen.
            cachedDimensionLabelKey = nil
        }
    }

    // MARK: - GPU Layer Synchronization

    private func syncLayers(flush: Bool = false) {
        if !layersConfigured {
            setupLayerTree()
        }
        guard layersConfigured else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let scale = currentBackingScale
        applyBackingScaleIfNeeded(scale)

        if windowHighlightsContainerLayer.frame != bounds {
            windowHighlightsContainerLayer.frame = bounds
        }

        switch mode {
        case .area:
            syncAreaModeLayers(scale: scale)
        case .windowSelection:
            syncWindowSelectionModeLayers(scale: scale)
        }

        CATransaction.commit()
        if flush {
            CATransaction.flush()
        }
    }

    private var isPendingWindowSnap: Bool {
        snapPressWindow != nil && !snapDragExceeded
    }

    private func syncAreaModeLayers(scale: CGFloat) {
        if let committed = committedSelectionRect {
            updateBackdrop(alpha: effectiveAreaBackdropAlpha, cutout: .rect(committed))
            updateSelectionBox(for: committed)
            updateWindowHighlights(rects: [], scale: scale)
            hideWindowLabel()
            hideCoordinateLabel()
            hidePresetBadge()
            hideBottomHintBadge()
            hideReticle()
            hideMagnifier()
            updateDimensionLabel(for: committed, scale: scale)
            return
        }

        if isDragging && !isPendingWindowSnap {
            let rect = self.selectionRect
            updateBackdrop(alpha: effectiveAreaBackdropAlpha, cutout: .rect(rect))
            updateSelectionBox(for: rect)
            updateWindowHighlights(rects: [], scale: scale)
            hideWindowLabel()
            hideCoordinateLabel()
            hidePresetBadge()
            hideBottomHintBadge()

            updateDimensionLabel(for: rect, scale: scale)
            if let currentMouseLocation {
                updateReticle(at: currentMouseLocation)
                updateMagnifier(at: currentMouseLocation, scale: scale)
            } else {
                hideReticle()
                hideMagnifier()
            }
            return
        }

        // Before dragging: fixed-size rectangle preview or crosshair / window snap hover
        if let fixedSize = activePreset.fixedPointSize {
            updateWindowHighlights(rects: [], scale: scale)
            hideWindowLabel()
            hideReticle()
            hideCoordinateLabel()
            hideBottomHintBadge()

            if let loc = currentMouseLocation {
                let fixedRect = fixedSizeSelectionRect(fixedSize, centeredAt: loc, scale: scale)
                updateBackdrop(alpha: effectiveAreaBackdropAlpha, cutout: .rect(fixedRect))
                updateSelectionBox(for: fixedRect)
                updateDimensionLabel(for: fixedRect, scale: scale)
                updateMagnifier(at: loc, scale: scale)
            } else {
                updateBackdrop(alpha: effectiveAreaBackdropAlpha, cutout: .none)
                hideSelectionBox()
                hideDimensionLabel()
                hideMagnifier()
            }

            updatePresetBadge(scale: scale)
            return
        }

        // Freeform or aspect-ratio idle mode
        hideSelectionBox()
        hideDimensionLabel()

        if hoveredWindowID != nil {
            let viewRect = screenRectToViewRect(hoveredWindowFrame)
            updateBackdrop(alpha: effectiveAreaBackdropAlpha, cutout: .roundedRects([viewRect], cornerRadius: 10))
            updateWindowHighlights(rects: [viewRect], scale: scale)
            updateWindowLabel(name: hoveredWindowName, for: viewRect, scale: scale)
        } else {
            updateBackdrop(alpha: effectiveAreaBackdropAlpha, cutout: .none)
            updateWindowHighlights(rects: [], scale: scale)
            hideWindowLabel()
        }

        if let currentMouseLocation {
            updateReticle(at: currentMouseLocation)
            if hoveredWindowID == nil, !isMagnifierEnabled {
                updateCoordinateLabel(at: currentMouseLocation, scale: scale)
            } else {
                hideCoordinateLabel()
            }
            updateMagnifier(at: currentMouseLocation, scale: scale)
        } else {
            hideReticle()
            hideCoordinateLabel()
            hideMagnifier()
        }

        updatePresetBadge(scale: scale)

        if let smartSelection {
            let hintKind: BottomHintKind = (smartSelection == .screenshot && settings.quickScreenshot)
                ? .smartQuickScreenshot
                : .smartStandard
            updateBottomHintBadge(kind: hintKind, scale: scale)
        } else {
            hideBottomHintBadge()
        }
    }

    private func syncWindowSelectionModeLayers(scale: CGFloat) {
        hideSelectionBox()
        hideDimensionLabel()
        hideReticle()
        hideCoordinateLabel()
        hidePresetBadge()
        hideMagnifier()

        let selectedSet = Set(selectedWindowIDs)
        var highlightRects: [CGRect] = []
        highlightRects.reserveCapacity(selectedWindowIDs.count + 1)

        for window in availableWindows where selectedSet.contains(window.id) {
            highlightRects.append(screenRectToViewRect(window.frame))
        }

        if let hoveredID = hoveredWindowID {
            let hoveredViewRect = screenRectToViewRect(hoveredWindowFrame)
            if !selectedSet.contains(hoveredID) {
                highlightRects.append(hoveredViewRect)
            }
            updateWindowLabel(name: hoveredWindowName, for: hoveredViewRect, scale: scale)
        } else {
            hideWindowLabel()
        }

        let cutout: BackdropCutout = highlightRects.isEmpty
            ? .none
            : .roundedRects(highlightRects, cornerRadius: 10)
        updateBackdrop(alpha: windowSelectionBackdropAlpha, cutout: cutout)
        updateWindowHighlights(rects: highlightRects, scale: scale)

        if allowsMultiWindowSelection {
            let kind: BottomHintKind = selectedWindowIDs.count >= 1
                ? .multiWindowCount(selectedWindowIDs.count)
                : .windowSelectionHint
            updateBottomHintBadge(kind: kind, scale: scale)
        } else {
            hideBottomHintBadge()
        }
    }

    // MARK: - Backdrop, Selection Frame, Window Highlights & Reticle Helpers

    /// Returns whether `point` (in view coordinates) is covered by the dimmed
    /// backdrop under the current cutout geometry. Used by tests to verify
    /// visual cutout behavior independently of internal GPU strip layout.
    internal func isBackdropDimmed(at point: CGPoint) -> Bool {
        guard !backdropLayer.isHidden, bounds.contains(point) else { return false }
        guard let key = cachedBackdropKey else { return false }
        switch key.cutout {
        case .none:
            return true
        case .rect(let hole):
            guard !hole.isNull, hole.width > 0, hole.height > 0 else { return true }
            return !hole.contains(point)
        case .roundedRects(let rects, let cornerRadius):
            for rect in rects where !rect.isNull && rect.width > 0 && rect.height > 0 {
                if Self.roundedRect(rect, cornerRadius: cornerRadius, contains: point) {
                    return false
                }
            }
            return true
        }
    }

    private static func roundedRect(_ rect: CGRect, cornerRadius: CGFloat, contains point: CGPoint) -> Bool {
        guard rect.contains(point) else { return false }
        let radius = min(cornerRadius, rect.width / 2, rect.height / 2)
        guard radius > 0 else { return true }
        let innerMinX = rect.minX + radius
        let innerMaxX = rect.maxX - radius
        let innerMinY = rect.minY + radius
        let innerMaxY = rect.maxY - radius
        if point.x >= innerMinX && point.x <= innerMaxX { return true }
        if point.y >= innerMinY && point.y <= innerMaxY { return true }
        let cornerCenterX = point.x < innerMinX ? innerMinX : innerMaxX
        let cornerCenterY = point.y < innerMinY ? innerMinY : innerMaxY
        let dx = point.x - cornerCenterX
        let dy = point.y - cornerCenterY
        return (dx * dx + dy * dy) <= radius * radius
    }

    private static func cornerWedgePaths(for radius: CGFloat) -> CornerWedgePaths {
        if let cached = cornerWedgePathCache[radius] {
            return cached
        }
        let r = radius

        let tl = CGMutablePath()
        tl.move(to: CGPoint(x: 0, y: 0))
        tl.addLine(to: CGPoint(x: 0, y: r))
        tl.addLine(to: CGPoint(x: r, y: r))
        tl.addArc(center: CGPoint(x: r, y: 0), radius: r, startAngle: .pi / 2, endAngle: .pi, clockwise: false)
        tl.closeSubpath()

        let tr = CGMutablePath()
        tr.move(to: CGPoint(x: 0, y: r))
        tr.addLine(to: CGPoint(x: r, y: r))
        tr.addLine(to: CGPoint(x: r, y: 0))
        tr.addArc(center: CGPoint(x: 0, y: 0), radius: r, startAngle: 0, endAngle: .pi / 2, clockwise: false)
        tr.closeSubpath()

        let bl = CGMutablePath()
        bl.move(to: CGPoint(x: r, y: 0))
        bl.addLine(to: CGPoint(x: 0, y: 0))
        bl.addLine(to: CGPoint(x: 0, y: r))
        bl.addArc(center: CGPoint(x: r, y: r), radius: r, startAngle: .pi, endAngle: 3 * .pi / 2, clockwise: false)
        bl.closeSubpath()

        let br = CGMutablePath()
        br.move(to: CGPoint(x: r, y: r))
        br.addLine(to: CGPoint(x: r, y: 0))
        br.addLine(to: CGPoint(x: 0, y: 0))
        br.addArc(center: CGPoint(x: 0, y: r), radius: r, startAngle: 3 * .pi / 2, endAngle: 2 * .pi, clockwise: false)
        br.closeSubpath()

        let paths = CornerWedgePaths(topLeft: tl, topRight: tr, bottomLeft: bl, bottomRight: br)
        if cornerWedgePathCache.count >= 8 {
            cornerWedgePathCache.removeAll(keepingCapacity: true)
        }
        cornerWedgePathCache[radius] = paths
        return paths
    }

    private func layoutBackdropStrips(around hole: CGRect, dimColor: CGColor) {
        let clamped = hole.standardized.intersection(bounds)
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else {
            layoutFullBackdropStrip(dimColor: dimColor)
            return
        }

        let topRect = CGRect(
            x: bounds.minX,
            y: clamped.maxY,
            width: bounds.width,
            height: max(0, bounds.maxY - clamped.maxY)
        )
        let bottomRect = CGRect(
            x: bounds.minX,
            y: bounds.minY,
            width: bounds.width,
            height: max(0, clamped.minY - bounds.minY)
        )
        let leftRect = CGRect(
            x: bounds.minX,
            y: clamped.minY,
            width: max(0, clamped.minX - bounds.minX),
            height: clamped.height
        )
        let rightRect = CGRect(
            x: clamped.maxX,
            y: clamped.minY,
            width: max(0, bounds.maxX - clamped.maxX),
            height: clamped.height
        )

        let pairs: [(CALayer, CGRect)] = [
            (backdropTopStrip, topRect),
            (backdropBottomStrip, bottomRect),
            (backdropLeftStrip, leftRect),
            (backdropRightStrip, rightRect)
        ]
        for (strip, rect) in pairs {
            if rect.width > 0 && rect.height > 0 {
                strip.isHidden = false
                strip.backgroundColor = dimColor
                if strip.frame != rect {
                    strip.frame = rect
                }
            } else {
                strip.isHidden = true
            }
        }
    }

    private func layoutFullBackdropStrip(dimColor: CGColor) {
        backdropTopStrip.isHidden = false
        backdropTopStrip.backgroundColor = dimColor
        if backdropTopStrip.frame != bounds {
            backdropTopStrip.frame = bounds
        }
        backdropBottomStrip.isHidden = true
        backdropLeftStrip.isHidden = true
        backdropRightStrip.isHidden = true
    }

    private func hideBackdropCorners() {
        for corner in backdropCornerLayers {
            corner.isHidden = true
        }
    }

    private func hideMultiWindowBackdrop() {
        multiWindowBackdropLayer.isHidden = true
        multiWindowMaskLayer.contents = nil
    }

    private static func makeMultiWindowAlphaMask(
        unionBox: CGRect,
        rects: [CGRect],
        cornerRadius: CGFloat,
        scale: CGFloat
    ) -> CGImage? {
        let pixelWidth = max(1, Int(ceil(unionBox.width * scale)))
        let pixelHeight = max(1, Int(ceil(unionBox.height * scale)))
        // Use a standard RGBA premultipliedLast context for `CALayer.mask` (which reads only
        // the alpha channel); Quartz does not support pairing `.alphaOnly` with a grayscale space.
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.deviceRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(origin: .zero, size: unionBox.size))
        context.setBlendMode(.clear)
        for rect in rects {
            let localRect = rect.offsetBy(dx: -unionBox.origin.x, dy: -unionBox.origin.y)
            let radius = min(cornerRadius, localRect.width / 2, localRect.height / 2)
            let path = CGPath(
                roundedRect: localRect,
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            )
            context.addPath(path)
            context.fillPath()
        }
        return context.makeImage()
    }

    private func updateBackdrop(alpha: CGFloat, cutout: BackdropCutout) {
        // Keep a nearly-transparent hit-testable surface when dimming is off so
        // the borderless selection panel continues receiving mouse clicks.
        let effectiveAlpha = alpha > 0 ? alpha : (1.0 / 255.0)
        backdropLayer.isHidden = false
        let key = BackdropCacheKey(bounds: bounds, alpha: effectiveAlpha, cutout: cutout)
        guard key != cachedBackdropKey else { return }
        cachedBackdropKey = key

        if backdropLayer.frame != bounds {
            backdropLayer.frame = bounds
        }
        let dimColor = NSColor.black.withAlphaComponent(effectiveAlpha).cgColor

        switch cutout {
        case .none:
            hideBackdropCorners()
            hideMultiWindowBackdrop()
            layoutFullBackdropStrip(dimColor: dimColor)

        case .rect(let hole):
            hideBackdropCorners()
            hideMultiWindowBackdrop()
            if hole.isNull || hole.width <= 0 || hole.height <= 0 {
                layoutFullBackdropStrip(dimColor: dimColor)
            } else {
                layoutBackdropStrips(around: hole, dimColor: dimColor)
            }

        case .roundedRects(let rects, let cornerRadius):
            let validRects = rects.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
            if validRects.isEmpty {
                hideBackdropCorners()
                hideMultiWindowBackdrop()
                layoutFullBackdropStrip(dimColor: dimColor)
            } else if validRects.count == 1 {
                hideMultiWindowBackdrop()
                let rect = validRects[0]
                let clamped = rect.intersection(bounds)
                guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else {
                    hideBackdropCorners()
                    layoutFullBackdropStrip(dimColor: dimColor)
                    return
                }
                layoutBackdropStrips(around: clamped, dimColor: dimColor)

                let radius = min(cornerRadius, rect.width / 2, rect.height / 2)
                if radius > 0 {
                    if cachedCornerWedgeRadius != radius {
                        let paths = Self.cornerWedgePaths(for: radius)
                        backdropTopLeftCorner.path = paths.topLeft
                        backdropTopRightCorner.path = paths.topRight
                        backdropBottomLeftCorner.path = paths.bottomLeft
                        backdropBottomRightCorner.path = paths.bottomRight
                        cachedCornerWedgeRadius = radius
                    }
                    let cornerSize = CGSize(width: radius, height: radius)
                    let cornerFrames: [(CAShapeLayer, CGRect)] = [
                        (backdropTopLeftCorner, CGRect(x: rect.minX, y: rect.maxY - radius, width: cornerSize.width, height: cornerSize.height)),
                        (backdropTopRightCorner, CGRect(x: rect.maxX - radius, y: rect.maxY - radius, width: cornerSize.width, height: cornerSize.height)),
                        (backdropBottomLeftCorner, CGRect(x: rect.minX, y: rect.minY, width: cornerSize.width, height: cornerSize.height)),
                        (backdropBottomRightCorner, CGRect(x: rect.maxX - radius, y: rect.minY, width: cornerSize.width, height: cornerSize.height))
                    ]
                    for (corner, cornerFrame) in cornerFrames {
                        if cornerFrame.intersects(clamped) {
                            corner.isHidden = false
                            corner.fillColor = dimColor
                            if corner.frame != cornerFrame {
                                corner.frame = cornerFrame
                            }
                        } else {
                            corner.isHidden = true
                        }
                    }
                } else {
                    hideBackdropCorners()
                }
            } else {
                hideBackdropCorners()
                // Combine outer GPU strips with an alpha-only mask bounded strictly to the
                // union bounding box so overlapping windows stay cleanly punched out without
                // running CGPath.union / CGPath.subtracting on the main actor.
                var unionBox = validRects[0]
                for rect in validRects.dropFirst() {
                    unionBox = unionBox.union(rect)
                }
                let clampedUnion = unionBox.intersection(bounds)
                guard !clampedUnion.isNull, clampedUnion.width > 0, clampedUnion.height > 0 else {
                    hideMultiWindowBackdrop()
                    layoutFullBackdropStrip(dimColor: dimColor)
                    return
                }
                layoutBackdropStrips(around: clampedUnion, dimColor: dimColor)
                let scale = currentBackingScale
                multiWindowBackdropLayer.backgroundColor = dimColor
                multiWindowBackdropLayer.frame = clampedUnion
                multiWindowMaskLayer.frame = CGRect(origin: .zero, size: clampedUnion.size)
                multiWindowMaskLayer.contentsScale = scale
                multiWindowMaskLayer.contents = Self.makeMultiWindowAlphaMask(
                    unionBox: clampedUnion,
                    rects: validRects,
                    cornerRadius: cornerRadius,
                    scale: scale
                )
                multiWindowBackdropLayer.isHidden = false
            }
        }
    }

    private func hideSelectionBox() {
        selectionInnerBorderLayer.isHidden = true
        selectionFrameLayer.isHidden = true
        cachedSelectionRect = nil
        cachedSelectionShadowSize = nil
    }

    private func updateSelectionBox(for rect: CGRect) {
        if rect.isNull || rect.width <= 0 || rect.height <= 0 {
            hideSelectionBox()
            return
        }

        let scale = currentBackingScale
        let alignedRect = Self.pixelAlignedRect(rect, scale: scale)
        if alignedRect.width <= 0 || alignedRect.height <= 0 {
            hideSelectionBox()
            return
        }

        if cachedSelectionRect == alignedRect, !selectionFrameLayer.isHidden {
            return
        }
        cachedSelectionRect = alignedRect

        // Inner edge to help the border read on bright backgrounds.
        if alignedRect.width > 2 && alignedRect.height > 2 {
            let innerInset = max(1.0 / scale, Self.pixelAlign(0.5, scale: scale))
            selectionInnerBorderLayer.isHidden = false
            selectionInnerBorderLayer.frame = alignedRect.insetBy(dx: innerInset, dy: innerInset)
        } else {
            selectionInnerBorderLayer.isHidden = true
        }

        // Outer border + hardware shadow glow along the 1.5pt stroke strip.
        // Snap the outward expansion to backing pixels so the 1.5pt border
        // never shimmers across fractional sub-pixel positions during drag.
        // Cache shadowPath by size so fixed-size hovers and translations never
        // rebuild the blur path.
        let borderWidth: CGFloat = 1.5
        let outerOutset = Self.pixelAlign(borderWidth / 2, scale: scale)
        let outerFrame = alignedRect.insetBy(dx: -outerOutset, dy: -outerOutset)
        selectionFrameLayer.isHidden = false
        selectionFrameLayer.frame = outerFrame
        if cachedSelectionShadowSize != outerFrame.size {
            cachedSelectionShadowSize = outerFrame.size
            selectionFrameLayer.shadowPath = Self.hollowFrameShadowPath(
                for: CGRect(origin: .zero, size: outerFrame.size),
                borderWidth: borderWidth
            )
        }
    }

    internal static func hollowFrameShadowPath(for localBounds: CGRect, borderWidth: CGFloat) -> CGPath {
        let inner = localBounds.insetBy(dx: borderWidth, dy: borderWidth)
        if inner.width <= 0 || inner.height <= 0 {
            return CGPath(rect: localBounds, transform: nil)
        }

        let path = CGMutablePath()
        // Outer rect (CCW)
        path.move(to: CGPoint(x: localBounds.minX, y: localBounds.minY))
        path.addLine(to: CGPoint(x: localBounds.maxX, y: localBounds.minY))
        path.addLine(to: CGPoint(x: localBounds.maxX, y: localBounds.maxY))
        path.addLine(to: CGPoint(x: localBounds.minX, y: localBounds.maxY))
        path.closeSubpath()

        // Inner rect (CW) — cancels non-zero winding inside the selection box
        path.move(to: CGPoint(x: inner.minX, y: inner.minY))
        path.addLine(to: CGPoint(x: inner.minX, y: inner.maxY))
        path.addLine(to: CGPoint(x: inner.maxX, y: inner.maxY))
        path.addLine(to: CGPoint(x: inner.maxX, y: inner.minY))
        path.closeSubpath()

        return path
    }

    private func updateWindowHighlights(rects: [CGRect], scale: CGFloat) {
        if rects.isEmpty {
            if !cachedWindowHighlightRects.isEmpty {
                for layer in windowHighlightLayers {
                    layer.isHidden = true
                }
                cachedWindowHighlightRects = []
                cachedWindowHighlightBounds = bounds
            }
            windowHighlightsContainerLayer.isHidden = true
            return
        }

        windowHighlightsContainerLayer.isHidden = false
        guard rects != cachedWindowHighlightRects || bounds != cachedWindowHighlightBounds else {
            return
        }
        cachedWindowHighlightRects = rects
        cachedWindowHighlightBounds = bounds

        var highlightCG: CGColor = windowHighlightColor.cgColor
        var borderCG: CGColor = windowBorderColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            highlightCG = windowHighlightColor.cgColor
            borderCG = windowBorderColor.cgColor
        }

        while windowHighlightLayers.count < rects.count {
            let highlight = CALayer()
            highlight.actions = Self.disabledLayerActions
            highlight.backgroundColor = highlightCG
            highlight.borderColor = borderCG
            highlight.borderWidth = 3.0
            highlight.cornerCurve = .circular
            highlight.contentsScale = scale
            windowHighlightsContainerLayer.addSublayer(highlight)
            windowHighlightLayers.append(highlight)
        }

        for (index, rect) in rects.enumerated() {
            let layer = windowHighlightLayers[index]
            let valid = !rect.isNull && rect.width > 0 && rect.height > 0
            layer.isHidden = !valid
            guard valid else { continue }
            let radius = min(10, rect.width / 2, rect.height / 2)
            layer.frame = rect
            layer.cornerRadius = radius
            layer.backgroundColor = highlightCG
            layer.borderColor = borderCG
        }

        if windowHighlightLayers.count > rects.count {
            for index in rects.count..<windowHighlightLayers.count {
                windowHighlightLayers[index].isHidden = true
            }
        }
    }

    private func hideReticle() {
        reticleLayer.isHidden = true
    }

    private func updateReticle(at point: NSPoint) {
        reticleLayer.isHidden = false
        reticleLayer.position = point
    }

    // MARK: - Cached Small Pill / Badge Layers

    private static func renderLayerImage(
        pointSize: CGSize,
        scale: CGFloat,
        draw: (CGContext, CGRect) -> Void
    ) -> (image: CGImage?, snappedSize: CGSize) {
        let pixelWidth = max(1, Int(ceil(pointSize.width * scale)))
        let pixelHeight = max(1, Int(ceil(pointSize.height * scale)))
        let snappedSize = CGSize(
            width: CGFloat(pixelWidth) / scale,
            height: CGFloat(pixelHeight) / scale
        )
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.deviceRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return (nil, snappedSize)
        }
        context.scaleBy(x: scale, y: scale)
        let nsContext = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        draw(context, CGRect(origin: .zero, size: pointSize))
        NSGraphicsContext.restoreGraphicsState()
        return (context.makeImage(), snappedSize)
    }

    private static func pixelAlign(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        guard scale > 0 else { return value }
        return (value * scale).rounded() / scale
    }

    static func pixelAlignedRect(
        _ rect: CGRect,
        scale: CGFloat,
        clampedTo bounds: CGRect? = nil
    ) -> CGRect {
        guard !rect.isNull else { return rect }
        let standardized = rect.standardized
        guard scale > 0 else { return standardized }
        let minX = pixelAlign(standardized.minX, scale: scale)
        let minY = pixelAlign(standardized.minY, scale: scale)
        let maxX = pixelAlign(standardized.maxX, scale: scale)
        let maxY = pixelAlign(standardized.maxY, scale: scale)
        var aligned = CGRect(
            x: minX,
            y: minY,
            width: max(0, maxX - minX),
            height: max(0, maxY - minY)
        )
        if let bounds, !bounds.isEmpty {
            let clampedMinX = max(bounds.minX, min(aligned.minX, bounds.maxX))
            let clampedMinY = max(bounds.minY, min(aligned.minY, bounds.maxY))
            let clampedMaxX = max(clampedMinX, min(aligned.maxX, bounds.maxX))
            let clampedMaxY = max(clampedMinY, min(aligned.maxY, bounds.maxY))
            aligned = CGRect(
                x: clampedMinX,
                y: clampedMinY,
                width: clampedMaxX - clampedMinX,
                height: clampedMaxY - clampedMinY
            )
        }
        return aligned
    }

    private func fixedSizeSelectionRect(
        _ fixedSize: (width: Int, height: Int),
        centeredAt center: NSPoint,
        scale: CGFloat
    ) -> CGRect {
        let clamped = CaptureSelectionGeometry.fixedSize(
            CGSize(width: CGFloat(fixedSize.width), height: CGFloat(fixedSize.height)),
            centeredAt: center,
            in: bounds
        )
        let alignedOrigin = CGPoint(
            x: Self.pixelAlign(clamped.origin.x, scale: scale),
            y: Self.pixelAlign(clamped.origin.y, scale: scale)
        )
        return CaptureSelectionGeometry.move(
            CGRect(origin: alignedOrigin, size: clamped.size),
            by: .zero,
            in: bounds
        )
    }

    // MARK: - Preset Badge (Static Cached Layer)

    private func hidePresetBadge() {
        presetBadgeLayer.isHidden = true
    }

    /// Update the centered top badge showing the active preset and a hint to press R.
    /// Cached as an offscreen CGImage; only re-rendered when preset or DPI scale changes.
    private func updatePresetBadge(scale: CGFloat) {
        guard !presetsDisabled else {
            hidePresetBadge()
            return
        }

        let key = PresetBadgeCacheKey(preset: activeChoice, scale: scale)
        if cachedPresetBadgeKey != key {
            let presetName = activeChoice.localizedDisplayName
            let hintText = "   " + String(localized: "R to change")

            let combined = NSMutableAttributedString(
                string: presetName,
                attributes: Self.presetBadgeNameAttributes
            )
            combined.append(NSAttributedString(
                string: hintText,
                attributes: Self.presetBadgeHintAttributes
            ))

            let textSize = combined.size()
            let hPadding: CGFloat = 14
            let vPadding: CGFloat = 7
            let badgeWidth = textSize.width + hPadding * 2
            let badgeHeight = textSize.height + vPadding * 2
            let bgColor = presetBadgeBgColor.cgColor

            let rendered = Self.renderLayerImage(
                pointSize: CGSize(width: badgeWidth, height: badgeHeight),
                scale: scale
            ) { context, localRect in
                let pillRadius = localRect.height / 2
                context.setFillColor(bgColor)
                let pillPath = CGPath(
                    roundedRect: localRect,
                    cornerWidth: pillRadius,
                    cornerHeight: pillRadius,
                    transform: nil
                )
                context.addPath(pillPath)
                context.fillPath()

                let textPoint = NSPoint(
                    x: hPadding,
                    y: (localRect.height - textSize.height) / 2
                )
                combined.draw(at: textPoint)
            }

            presetBadgeLayer.contents = rendered.image
            presetBadgeLayer.contentsScale = scale
            cachedPresetBadgeSize = rendered.snappedSize
            cachedPresetBadgeKey = key
            presetBadgeRenderCount += 1
        }

        let badgeSize = cachedPresetBadgeSize
        let badgeX = Self.pixelAlign((bounds.width - badgeSize.width) / 2, scale: scale)
        let badgeY = Self.pixelAlign(
            CaptureDisplayGeometry.presetBadgeY(
                viewHeight: bounds.height,
                badgeHeight: badgeSize.height,
                safeAreaTopInset: safeAreaTopInset
            ),
            scale: scale
        )
        let targetFrame = CGRect(origin: CGPoint(x: badgeX, y: badgeY), size: badgeSize)
        if presetBadgeLayer.frame != targetFrame {
            presetBadgeLayer.frame = targetFrame
        }
        presetBadgeLayer.isHidden = false
    }

    private func displayName(for window: WindowInfo) -> String {
        if window.appName.isEmpty || window.title == window.appName {
            return window.title
        }
        return "\(window.appName) — \(window.title)"
    }

    // MARK: - Bottom Hint Badge (Static Cached Layer)

    private func hideBottomHintBadge() {
        bottomHintBadgeLayer.isHidden = true
    }

    private func localizedBottomHintText(for kind: BottomHintKind) -> String {
        switch kind {
        case .smartQuickScreenshot:
            return String(localized: "Click or drag to copy · Hold ⌘ for tools · F for full screen")
        case .smartStandard:
            return String(localized: "Click a window · Drag for an area · F for full screen · Esc to cancel")
        case .windowSelectionHint:
            return String(localized: "Hold ⇧ and click to select multiple windows")
        case .multiWindowCount(let count):
            return String(localized: "\(count) windows selected — release ⇧ to capture")
        }
    }

    private func updateBottomHintBadge(kind: BottomHintKind, scale: CGFloat) {
        let key = BottomHintCacheKey(kind: kind, scale: scale)
        if cachedBottomHintKey != key {
            let text = localizedBottomHintText(for: kind)
            let nsText = text as NSString
            let size = nsText.size(withAttributes: Self.bottomHintAttributes)
            let paddingH: CGFloat = 12
            let paddingV: CGFloat = 8
            let badgeWidth = size.width + paddingH * 2
            let badgeHeight = size.height + paddingV * 2
            let bgColor = dimensionBgColor.cgColor

            let rendered = Self.renderLayerImage(
                pointSize: CGSize(width: badgeWidth, height: badgeHeight),
                scale: scale
            ) { context, localRect in
                context.setFillColor(bgColor)
                let path = CGPath(roundedRect: localRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
                context.addPath(path)
                context.fillPath()

                let textPoint = NSPoint(
                    x: paddingH,
                    y: (localRect.height - size.height) / 2
                )
                nsText.draw(at: textPoint, withAttributes: Self.bottomHintAttributes)
            }

            bottomHintBadgeLayer.contents = rendered.image
            bottomHintBadgeLayer.contentsScale = scale
            cachedBottomHintSize = rendered.snappedSize
            cachedBottomHintKey = key
            bottomHintBadgeRenderCount += 1
        }

        let badgeSize = cachedBottomHintSize
        let visibleRect = visibleScreenRectInViewCoordinates()
        let badgeX = Self.pixelAlign(visibleRect.midX - badgeSize.width / 2, scale: scale)
        let badgeY = Self.pixelAlign(visibleRect.minY + 24, scale: scale)
        let targetFrame = CGRect(origin: CGPoint(x: badgeX, y: badgeY), size: badgeSize)
        if bottomHintBadgeLayer.frame != targetFrame {
            bottomHintBadgeLayer.frame = targetFrame
        }
        bottomHintBadgeLayer.isHidden = false
    }

    // MARK: - Window Label (Cached per Window Name)

    private func hideWindowLabel() {
        windowLabelLayer.isHidden = true
    }

    private func updateWindowLabel(name: String, for rect: CGRect, scale: CGFloat) {
        let key = WindowLabelCacheKey(name: name, scale: scale)
        if cachedWindowLabelKey != key {
            if let cached = windowLabelCache[key] {
                windowLabelLayer.contents = cached.image
                windowLabelLayer.contentsScale = scale
                cachedWindowLabelSize = cached.size
                cachedWindowLabelKey = key
            } else {
                let nsName = name as NSString
                let size = nsName.size(withAttributes: Self.windowLabelAttributes)
                let padding: CGFloat = 8
                let labelWidth = size.width + padding * 2
                let labelHeight = size.height + padding
                let bgColor = dimensionBgColor.cgColor

                let rendered = Self.renderLayerImage(
                    pointSize: CGSize(width: labelWidth, height: labelHeight),
                    scale: scale
                ) { context, localRect in
                    context.setFillColor(bgColor)
                    let path = CGPath(roundedRect: localRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
                    context.addPath(path)
                    context.fillPath()

                    let textPoint = NSPoint(
                        x: padding,
                        y: (localRect.height - size.height) / 2
                    )
                    nsName.draw(at: textPoint, withAttributes: Self.windowLabelAttributes)
                }

                if windowLabelCache.count >= Self.maxWindowLabelCacheEntries,
                   let evicted = windowLabelCacheOrder.first {
                    windowLabelCacheOrder.removeFirst()
                    windowLabelCache.removeValue(forKey: evicted)
                }
                windowLabelCache[key] = (rendered.image, rendered.snappedSize)
                windowLabelCacheOrder.append(key)

                windowLabelLayer.contents = rendered.image
                windowLabelLayer.contentsScale = scale
                cachedWindowLabelSize = rendered.snappedSize
                cachedWindowLabelKey = key
                windowLabelRenderCount += 1
            }
        }

        let labelSize = cachedWindowLabelSize
        let visibleRect = visibleScreenRectInViewCoordinates()
        let minLabelX = visibleRect.minX + 8
        let maxLabelX = max(minLabelX, visibleRect.maxX - labelSize.width - 8)
        let labelX = Self.pixelAlign(
            min(max(rect.midX - labelSize.width / 2, minLabelX), maxLabelX),
            scale: scale
        )

        let minLabelY = visibleRect.minY + 8
        let maxLabelY = max(minLabelY, visibleRect.maxY - labelSize.height - 8)
        let preferredAboveY = rect.maxY + 8
        let preferredBelowY = rect.minY - labelSize.height - 8
        let rawLabelY: CGFloat
        if preferredAboveY <= maxLabelY {
            rawLabelY = preferredAboveY
        } else if preferredBelowY >= minLabelY {
            rawLabelY = preferredBelowY
        } else {
            rawLabelY = min(max(preferredAboveY, minLabelY), maxLabelY)
        }
        let labelY = Self.pixelAlign(rawLabelY, scale: scale)

        let targetFrame = CGRect(origin: CGPoint(x: labelX, y: labelY), size: labelSize)
        if windowLabelLayer.frame != targetFrame {
            windowLabelLayer.frame = targetFrame
        }
        windowLabelLayer.isHidden = false
    }

    private func visibleScreenRectInViewCoordinates() -> CGRect {
        guard let screen = window?.screen else { return bounds }
        let screenObjectID = ObjectIdentifier(screen)
        if cachedScreenObjectID == screenObjectID,
           cachedVisibleScreenRectBounds == bounds,
           let cachedVisibleScreenRect {
            return cachedVisibleScreenRect
        }
        let screenFrame = screen.frame
        let visibleFrame = screen.visibleFrame
        let rect = CGRect(
            x: visibleFrame.minX - screenFrame.minX,
            y: visibleFrame.minY - screenFrame.minY,
            width: visibleFrame.width,
            height: visibleFrame.height
        )
        if cachedScreenObjectID != screenObjectID {
            cachedScreenObjectID = screenObjectID
            let displayID = screen.displayID
            cachedDisplayID = displayID
            cachedDisplayBounds = CGDisplayBounds(displayID)
        }
        cachedVisibleScreenRect = rect
        cachedVisibleScreenRectBounds = bounds
        return rect
    }

    private func currentDisplayBounds(for screen: NSScreen) -> CGRect {
        let screenObjectID = ObjectIdentifier(screen)
        if cachedScreenObjectID == screenObjectID, cachedDisplayID != nil {
            return cachedDisplayBounds
        }
        cachedScreenObjectID = screenObjectID
        let displayID = screen.displayID
        if cachedDisplayID != displayID {
            cachedDisplayID = displayID
            cachedDisplayBounds = CGDisplayBounds(displayID)
        }
        cachedVisibleScreenRect = nil
        return cachedDisplayBounds
    }

    /// Convert ScreenCaptureKit global top-left coordinates to view-local
    /// bottom-left coordinates for the overlay's display.
    private func screenRectToViewRect(_ screenRect: CGRect) -> CGRect {
        guard let screen = window?.screen else { return screenRect }
        let displayBounds = currentDisplayBounds(for: screen)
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
        let rawRect: CGRect
        if isCenterLocked {
            rawRect = CaptureSelectionGeometry.rect(
                from: dragStart,
                to: lastRawEnd,
                in: bounds,
                minSize: .zero,
                aspectRatio: 1,
                centered: true
            )
        } else {
            let x = min(dragStart.x, dragEnd.x)
            let y = min(dragStart.y, dragEnd.y)
            let w = abs(dragEnd.x - dragStart.x)
            let h = abs(dragEnd.y - dragStart.y)
            rawRect = CGRect(x: x, y: y, width: w, height: h)
        }
        return Self.pixelAlignedRect(rawRect, scale: currentBackingScale, clampedTo: bounds)
    }

    private var isCenterLocked: Bool {
        squareLock && centerLockTracker.isHeld
    }

    // MARK: - Dimension & Coordinate HUD Layers

    /// Frame of the size label, including the preset badge, below `rect`.
    func dimensionLabelFrame(for rect: CGRect) -> CGRect {
        let text = CaptureDimensions.selection(rect.size)
        let size = measuredDimensionTextSize(for: text)
        var width = ceil(size.width + 12)
        if let badge = activePreset.isFixedSize ? String(localized: "Fixed") : activePreset.badgeText {
            width += 6 + ceil(measuredDimensionBadgeSize(for: badge).width + 8)
        }
        let height = ceil(size.height + 6)
        return CGRect(x: rect.midX - width / 2, y: rect.minY - height - 8, width: width, height: height)
    }

    private func hideDimensionLabel() {
        dimensionLabelLayer.isHidden = true
    }

    private func measuredDimensionTextSize(for text: String) -> CGSize {
        let length = text.count
        if let cached = dimensionTextSizeByLength[length] {
            return cached
        }
        let size = (text as NSString).size(withAttributes: Self.dimensionTextAttributes)
        dimensionTextSizeByLength[length] = size
        return size
    }

    private func measuredDimensionBadgeSize(for badge: String) -> CGSize {
        if let cached = dimensionBadgeSizeByText[badge] {
            return cached
        }
        let size = (badge as NSString).size(withAttributes: Self.dimensionBadgeAttributes)
        dimensionBadgeSizeByText[badge] = size
        return size
    }

    private func measuredCoordinateTextSize(for text: String) -> CGSize {
        let length = text.count
        if let cached = coordinateTextSizeByLength[length] {
            return cached
        }
        let size = (text as NSString).size(withAttributes: Self.coordinateTextAttributes)
        coordinateTextSizeByLength[length] = size
        return size
    }

    private func updateDimensionLabel(for rect: CGRect, scale: CGFloat) {
        let widthInt = Int(rect.width.rounded())
        let heightInt = Int(rect.height.rounded())
        let badgeText = activePreset.isFixedSize ? String(localized: "Fixed") : activePreset.badgeText
        let isFixedSize = activePreset.isFixedSize

        let key = DimensionLabelCacheKey(
            width: widthInt,
            height: heightInt,
            badgeText: badgeText,
            isFixedSize: isFixedSize,
            scale: scale
        )

        if cachedDimensionLabelKey != key {
            let text = CaptureDimensions.selection(rect.size)
            let textSize = measuredDimensionTextSize(for: text)
            let padding: CGFloat = 6
            let textLabelWidth = ceil(textSize.width + padding * 2)
            let labelHeight = ceil(textSize.height + padding)

            var badgeWidth: CGFloat = 0
            var badgeTextSize: CGSize = .zero
            if let badge = badgeText {
                badgeTextSize = measuredDimensionBadgeSize(for: badge)
                badgeWidth = ceil(badgeTextSize.width + 8)
            }

            let gap: CGFloat = badgeText != nil ? 6 : 0
            let totalWidth = textLabelWidth + gap + badgeWidth

            dimensionPillLayer.frame = CGRect(x: 0, y: 0, width: textLabelWidth, height: labelHeight)
            dimensionTextLayer.string = text
            dimensionTextLayer.contentsScale = scale
            dimensionTextLayer.frame = CGRect(
                x: padding,
                y: floor((labelHeight - textSize.height) / 2),
                width: ceil(textSize.width),
                height: ceil(textSize.height)
            )

            if let badge = badgeText {
                var resolvedBadgeColor: CGColor = (isFixedSize ? NSColor.systemGreen : NSColor.systemBlue).cgColor
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    resolvedBadgeColor = (isFixedSize ? NSColor.systemGreen : NSColor.systemBlue).cgColor
                }
                let badgeX = textLabelWidth + gap
                dimensionBadgePillLayer.isHidden = false
                dimensionBadgePillLayer.backgroundColor = resolvedBadgeColor
                dimensionBadgePillLayer.frame = CGRect(x: badgeX, y: 0, width: badgeWidth, height: labelHeight)
                dimensionBadgeTextLayer.string = badge
                dimensionBadgeTextLayer.contentsScale = scale
                dimensionBadgeTextLayer.frame = CGRect(
                    x: floor((badgeWidth - badgeTextSize.width) / 2),
                    y: floor((labelHeight - badgeTextSize.height) / 2),
                    width: ceil(badgeTextSize.width),
                    height: ceil(badgeTextSize.height)
                )
            } else {
                dimensionBadgePillLayer.isHidden = true
            }

            cachedDimensionLabelSize = CGSize(width: totalWidth, height: labelHeight)
            cachedDimensionLabelKey = key
            dimensionLabelRenderCount += 1
        }

        let labelSize = cachedDimensionLabelSize
        let labelX = Self.pixelAlign(rect.midX - labelSize.width / 2, scale: scale)
        let labelY = Self.pixelAlign(rect.minY - labelSize.height - 8, scale: scale)
        let targetFrame = CGRect(origin: CGPoint(x: labelX, y: labelY), size: labelSize)
        if dimensionLabelLayer.frame != targetFrame {
            dimensionLabelLayer.frame = targetFrame
        }
        dimensionLabelLayer.isHidden = false
    }

    private func hideCoordinateLabel() {
        coordinateLabelLayer.isHidden = true
    }

    /// Update coordinate HUD near the cursor (before dragging starts).
    private func updateCoordinateLabel(at point: NSPoint, scale: CGFloat) {
        let x = Int(point.x)
        let y = Int(bounds.height - point.y) // flip to screen coordinates
        let key = CoordinateLabelCacheKey(x: x, y: y, scale: scale)

        if cachedCoordinateLabelKey != key {
            let text = "\(x), \(y)"
            let textSize = measuredCoordinateTextSize(for: text)
            let padding: CGFloat = 4
            let labelWidth = ceil(textSize.width + padding * 2)
            let labelHeight = ceil(textSize.height + padding)

            coordinateTextLayer.string = text
            coordinateTextLayer.contentsScale = scale
            coordinateTextLayer.frame = CGRect(
                x: padding,
                y: floor((labelHeight - textSize.height) / 2),
                width: ceil(textSize.width),
                height: ceil(textSize.height)
            )
            cachedCoordinateLabelSize = CGSize(width: labelWidth, height: labelHeight)
            cachedCoordinateLabelKey = key
        }

        let labelSize = cachedCoordinateLabelSize
        let labelX = Self.pixelAlign(point.x + 24, scale: scale)
        let labelY = Self.pixelAlign(point.y - labelSize.height - 8, scale: scale)
        let targetFrame = CGRect(origin: CGPoint(x: labelX, y: labelY), size: labelSize)
        if coordinateLabelLayer.frame != targetFrame {
            coordinateLabelLayer.frame = targetFrame
        }
        coordinateLabelLayer.isHidden = false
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
              ) else { return nil }
        if magnifierPixelSampler == nil {
            magnifierPixelSampler = MagnifierPixelSampler(image: image)
        }
        guard let sample = magnifierPixelSampler?.sample(x: pixel.x, y: pixel.y)
                ?? CaptureMagnifier.samplePixel(in: image, x: pixel.x, y: pixel.y) else {
            return nil
        }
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
                syncLayers()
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

    private func hideMagnifier() {
        magnifierLayer.isHidden = true
        magnifierPixelsLayer.contents = nil
        cachedMagnifierPixelKey = nil
    }

    private static func magnifierCheckerboardImage(scale: CGFloat) -> CGImage? {
        if let cached = magnifierCheckerboardCache[scale] {
            return cached
        }
        let gridSize = CaptureMagnifier.defaultGridSize
        let cell = Self.magnifierCell
        let gridLength = Self.magnifierGridLength
        let rendered = renderLayerImage(
            pointSize: CGSize(width: gridLength, height: gridLength),
            scale: scale
        ) { context, localRect in
            context.setFillColor(NSColor(white: 0.10, alpha: 1).cgColor)
            context.fill(localRect)
            context.setFillColor(NSColor(white: 0.16, alpha: 1).cgColor)
            for row in 0..<gridSize {
                for column in 0..<gridSize where (row + column).isMultiple(of: 2) {
                    context.fill(CGRect(
                        x: CGFloat(column) * cell,
                        y: CGFloat(row) * cell,
                        width: cell,
                        height: cell
                    ))
                }
            }
        }
        if let img = rendered.image {
            if magnifierCheckerboardCache.count >= 4 {
                magnifierCheckerboardCache.removeAll(keepingCapacity: true)
            }
            magnifierCheckerboardCache[scale] = img
        }
        return rendered.image
    }

    private static func magnifierGridLinesImage(scale: CGFloat) -> CGImage? {
        if let cached = magnifierGridLinesCache[scale] {
            return cached
        }
        let gridSize = CaptureMagnifier.defaultGridSize
        let cell = Self.magnifierCell
        let gridLength = Self.magnifierGridLength
        let rendered = renderLayerImage(
            pointSize: CGSize(width: gridLength, height: gridLength),
            scale: scale
        ) { context, localRect in
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.08).cgColor)
            context.setLineWidth(0.5)
            for index in 1..<gridSize {
                let position = CGFloat(index) * cell
                context.move(to: CGPoint(x: position, y: localRect.minY))
                context.addLine(to: CGPoint(x: position, y: localRect.maxY))
                context.move(to: CGPoint(x: localRect.minX, y: position))
                context.addLine(to: CGPoint(x: localRect.maxX, y: position))
            }
            context.strokePath()
        }
        if let img = rendered.image {
            if magnifierGridLinesCache.count >= 4 {
                magnifierGridLinesCache.removeAll(keepingCapacity: true)
            }
            magnifierGridLinesCache[scale] = img
        }
        return rendered.image
    }

    private func updateMagnifier(at point: NSPoint, scale: CGFloat) {
        guard isMagnifierEnabled,
              let image = frozenBackground,
              let pixel = magnifierPixel(at: point) else {
            hideMagnifier()
            return
        }

        let cell = Self.magnifierCell
        let gridLength = Self.magnifierGridLength
        let padding = Self.magnifierPadding
        let rowHeight = Self.magnifierRowHeight
        let card = magnifierFrame(at: point)

        if cachedMagnifierBackdropScale != scale {
            cachedMagnifierBackdropScale = scale
            magnifierGridContainerLayer.contents = Self.magnifierCheckerboardImage(scale: scale)
            magnifierGridLinesLayer.contents = Self.magnifierGridLinesImage(scale: scale)
        }

        if cachedMagnifierCardSize != card.size || cachedMagnifierIsDragging != isDragging {
            cachedMagnifierCardSize = card.size
            cachedMagnifierIsDragging = isDragging
            let localCardBounds = CGRect(origin: .zero, size: card.size)
            magnifierLayer.shadowPath = CGPath(
                roundedRect: localCardBounds,
                cornerWidth: 10,
                cornerHeight: 10,
                transform: nil
            )
            let gridFrame = CGRect(
                x: padding,
                y: card.height - padding - gridLength,
                width: gridLength,
                height: gridLength
            )
            magnifierGridContainerLayer.frame = gridFrame

            var rowY = gridFrame.minY - 5 - rowHeight
            let textHeight = ceil(Self.magnifierValueFont.ascender - Self.magnifierValueFont.descender + 2)
            let textYOffset = floor((rowHeight - textHeight) / 2)
            magnifierCoordsTextLayer.frame = CGRect(
                x: gridFrame.minX,
                y: rowY + textYOffset,
                width: gridLength,
                height: textHeight
            )

            rowY -= rowHeight
            magnifierSwatchLayer.frame = CGRect(
                x: gridFrame.minX + 0.5,
                y: rowY + (rowHeight - 10) / 2,
                width: 10,
                height: 10
            )
            let colorTextX = gridFrame.minX + 15.5
            magnifierColorTextLayer.frame = CGRect(
                x: colorTextX,
                y: rowY + textYOffset,
                width: gridFrame.maxX - colorTextX,
                height: textHeight
            )

            if !isDragging {
                rowY -= rowHeight
                let hintHeight = ceil(Self.magnifierHintFont.ascender - Self.magnifierHintFont.descender + 2)
                magnifierHintTextLayer.frame = CGRect(
                    x: gridFrame.minX,
                    y: rowY + floor((rowHeight - hintHeight) / 2),
                    width: gridLength,
                    height: hintHeight
                )
                magnifierHintTextLayer.isHidden = false
            } else {
                magnifierHintTextLayer.isHidden = true
            }
        }

        if magnifierLayer.frame != card {
            magnifierLayer.frame = card
        }

        let pixelKey = MagnifierPixelCacheKey(imageID: ObjectIdentifier(image), x: pixel.x, y: pixel.y)
        if cachedMagnifierPixelKey != pixelKey {
            cachedMagnifierPixelKey = pixelKey
            let imageSize = CGSize(width: image.width, height: image.height)
            let region = CaptureMagnifier.cropRegion(
                centerX: pixel.x,
                centerY: pixel.y,
                imageSize: imageSize
            )
            let offset = CaptureMagnifier.cropOffset(of: region, centerX: pixel.x, centerY: pixel.y)
            magnifierPixelsLayer.contents = image.cropping(to: region)
            magnifierPixelsLayer.frame = CGRect(
                x: offset.x * cell,
                y: gridLength - (offset.y + region.height) * cell,
                width: region.width * cell,
                height: region.height * cell
            )
        }

        let isDark = pixel.sample.isDark
        if cachedMagnifierIsDark != isDark {
            cachedMagnifierIsDark = isDark
            let inner: NSColor = isDark ? .white : .black
            let outer: NSColor = isDark ? .black : .white
            magnifierCenterOuterLayer.borderColor = outer.withAlphaComponent(0.8).cgColor
            magnifierCenterInnerLayer.borderColor = inner.cgColor
        }

        let coordX = Int(point.x)
        let coordY = Int(bounds.height - point.y)
        if cachedMagnifierCoordText?.x != coordX || cachedMagnifierCoordText?.y != coordY {
            cachedMagnifierCoordText = (coordX, coordY)
            magnifierCoordsTextLayer.string = "\(coordX), \(coordY)"
        }

        let format = magnifierColorFormat
        let colorKey = MagnifierColorCacheKey(sample: pixel.sample, format: format)
        if cachedMagnifierColorKey != colorKey {
            cachedMagnifierColorKey = colorKey
            magnifierSwatchLayer.backgroundColor = pixel.sample.color.cgColor
            let formatted = pixel.sample.formatted(as: format)
            let availableWidth = gridLength - 15.5
            let measuredWidth = measuredMagnifierValueWidth(for: formatted)
            let targetFontSize = (measuredWidth > availableWidth && measuredWidth > 0)
                ? Self.magnifierValueFont.pointSize * availableWidth / measuredWidth
                : Self.magnifierValueFont.pointSize
            if magnifierColorTextLayer.fontSize != targetFontSize {
                magnifierColorTextLayer.fontSize = targetFontSize
            }
            magnifierColorTextLayer.string = formatted
        }

        magnifierLayer.isHidden = false
    }

    private func measuredMagnifierValueWidth(for text: String) -> CGFloat {
        let len = text.count
        if let cached = magnifierTextWidthByLength[len] {
            return cached
        }
        let width = (text as NSString).size(withAttributes: [.font: Self.magnifierValueFont]).width
        magnifierTextWidthByLength[len] = width
        return width
    }

    // MARK: - Window Hit Testing

    private func currentScreenDisplayBoundsForIndex() -> CGRect? {
        guard let screen = window?.screen else { return nil }
        return currentDisplayBounds(for: screen)
    }

    private func rebuildWindowHitTestIndices() {
        let displayBounds = currentScreenDisplayBoundsForIndex()
        if !availableWindows.isEmpty {
            availableWindowIndex = WindowHitTestIndex(windows: availableWindows, displayBounds: displayBounds)
        }
        if !windowSnapCandidates.isEmpty {
            snapCandidateIndex = WindowHitTestIndex(windows: windowSnapCandidates, displayBounds: displayBounds)
        }
    }

    private var activeHitTestIndex: WindowHitTestIndex {
        if case .windowSelection = mode { return availableWindowIndex }
        return snapCandidateIndex
    }

    /// Find which window contains the given screen-coordinate point in O(1) via spatial grid.
    private func windowUnderCursor(at screenPoint: CGPoint) -> WindowInfo? {
        activeHitTestIndex.window(at: screenPoint)
    }

    /// Windows that participate in hit testing for the current mode: the
    /// selectable list in Window mode, the snap candidates in area mode.
    private var hitTestWindows: [WindowInfo] {
        if case .windowSelection = mode { return availableWindows }
        return windowSnapCandidates
    }

    func windowInfo(for id: CGWindowID) -> WindowInfo? {
        activeHitTestIndex.windowInfo(for: id)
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
              activePreset.fixedPointSize == nil,
              let currentMouseLocation,
              let window = windowAtViewPoint(currentMouseLocation) else {
            hoveredWindowID = nil
            return
        }
        if hoveredWindowID != window.id {
            hoveredWindowID = window.id
            hoveredWindowFrame = window.frame
            hoveredWindowName = displayName(for: window)
        } else if hoveredWindowFrame != window.frame {
            hoveredWindowFrame = window.frame
        }
    }

    private func refreshHoveredWindowForCurrentMode() {
        switch mode {
        case .area:
            refreshWindowSnapHover()
        case .windowSelection:
            guard let currentMouseLocation,
                  let window = windowUnderCursor(at: viewPointToScreenPoint(currentMouseLocation)) else {
                hoveredWindowID = nil
                return
            }
            if hoveredWindowID != window.id {
                hoveredWindowID = window.id
                hoveredWindowFrame = window.frame
                hoveredWindowName = displayName(for: window)
            } else if hoveredWindowFrame != window.frame {
                hoveredWindowFrame = window.frame
            }
        }
    }

    /// The view-local selection rect for a snapped window, clipped to this
    /// display so the resulting capture rect is always on-screen.
    private func snappedSelectionRect(for window: WindowInfo) -> CGRect? {
        let clipped = screenRectToViewRect(window.frame).intersection(bounds)
        let aligned = Self.pixelAlignedRect(clipped, scale: currentBackingScale, clampedTo: bounds)
        guard !aligned.isNull, aligned.width >= 2, aligned.height >= 2 else { return nil }
        return aligned
    }

    /// Convert view-local bottom-left coordinates to ScreenCaptureKit global
    /// top-left coordinates.
    private func viewPointToScreenPoint(_ viewPoint: NSPoint) -> CGPoint {
        guard let screen = window?.screen else { return viewPoint }
        let displayBounds = currentDisplayBounds(for: screen)
        let screenX = viewPoint.x + displayBounds.origin.x
        let screenY = displayBounds.origin.y + displayBounds.height - viewPoint.y
        return CGPoint(x: screenX, y: screenY)
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        switch mode {
        case .area:
            committedSelectionRect = nil
            let loc = convert(event.locationInWindow, from: nil)
            // Seed the pointer and Shift state before any early return so a
            // Shift press that lands before the first mouseDragged recomputes
            // from this press point instead of `.zero` or the previous drag's
            // endpoint.
            lastRawEnd = loc
            squareLock = event.modifierFlags.contains(.shift)
            centerLockTracker.syncOnMouseDown(
                modifiers: event.modifierFlags,
                shortcut: settings.squareCenterLockShortcut
            )

            // Remember what the press landed on. A drag past the threshold
            // cancels the snap so freeform selection still wins when the user
            // actually drags.
            snapPressPoint = loc
            snapDragExceeded = false
            snapPressWindow = windowAtViewPoint(loc)
            if let snapPressWindow {
                hoveredWindowID = snapPressWindow.id
                hoveredWindowFrame = snapPressWindow.frame
                hoveredWindowName = displayName(for: snapPressWindow)
            }

            // Fixed-size: no drag — capture immediately centered on cursor (clamped to bounds)
            if let fixedSize = activePreset.fixedPointSize {
                let fixedRect = fixedSizeSelectionRect(fixedSize, centeredAt: loc, scale: currentBackingScale)
                restoreCursorIfNeeded()
                if let onSelectionComplete {
                    committedSelectionRect = fixedRect
                    syncLayers()
                    onSelectionComplete(fixedRect)
                }
                return
            }

            isDragging = true
            dragStart = loc
            dragEnd = dragStart
            syncLayers()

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

        syncLayers()
    }

    override func mouseUp(with event: NSEvent) {
        guard case .area = mode else { return }
        // Fixed-size mode already captured in mouseDown — skip mouseUp
        guard !activePreset.isFixedSize else { return }
        let rawEnd = convert(event.locationInWindow, from: nil)
        lastRawEnd = rawEnd
        squareLock = event.modifierFlags.contains(.shift)
        dragEnd = constrainedDragEnd(rawEnd: rawEnd)
        isDragging = false

        let pendingSnapWindow = snapDragExceeded ? nil : snapPressWindow
        snapPressWindow = nil
        snapDragExceeded = false

        let rect = selectionRect
        // A click (no meaningful drag) on a window snaps the selection to that
        // window instead of starting a zero-size area capture.
        if rect.width <= 5 || rect.height <= 5 {
            if let window = pendingSnapWindow,
               let snapped = snappedSelectionRect(for: window) {
                restoreCursorIfNeeded()
                if smartSelection == .recording {
                    onWindowSelected?(window.id)
                } else if let onSelectionComplete {
                    committedSelectionRect = snapped
                    syncLayers()
                    onSelectionComplete(snapped)
                }
                syncLayers()
                return
            }
        }
        if rect.width > 5 && rect.height > 5 {
            restoreCursorIfNeeded()
            if let onSelectionComplete {
                committedSelectionRect = rect
                syncLayers()
                onSelectionComplete(rect)
            }
        }
        syncLayers()
    }

    override func mouseMoved(with event: NSEvent) {
        if committedSelectionRect != nil, window?.ignoresMouseEvents == true {
            return
        }
        let hadCommittedSelection = committedSelectionRect != nil
        committedSelectionRect = nil
        // The panel's transparent margin still passes moves through to us.
        currentMouseLocation = isPointerOverPanel ? nil : convert(event.locationInWindow, from: nil)

        switch mode {
        case .area:
            let previousID = hoveredWindowID
            let previousFrame = hoveredWindowFrame
            // Hover-to-select window for Smart Screenshot and Smart Recording so
            // picking a window needs one click instead of a separate mode pass.
            refreshWindowSnapHover()
            let scale = currentBackingScale
            if !isDragging,
               !hadCommittedSelection,
               activePreset.fixedPointSize == nil,
               layersConfigured,
               scale == lastAppliedBackingScale,
               hoveredWindowID == previousID,
               hoveredWindowFrame == previousFrame {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if let currentMouseLocation {
                    updateReticle(at: currentMouseLocation)
                    if hoveredWindowID == nil, !isMagnifierEnabled {
                        updateCoordinateLabel(at: currentMouseLocation, scale: scale)
                    } else {
                        hideCoordinateLabel()
                    }
                    updateMagnifier(at: currentMouseLocation, scale: scale)
                } else {
                    hideReticle()
                    hideCoordinateLabel()
                    hideMagnifier()
                }
                CATransaction.commit()
            } else {
                syncLayers()
            }
        case .windowSelection:
            let previousID = hoveredWindowID
            let previousFrame = hoveredWindowFrame
            refreshWindowHover()
            if hoveredWindowID != previousID || hoveredWindowFrame != previousFrame {
                syncLayers()
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        // Without this the magnifier would stay behind when the pointer moves
        // to another display, and both overlays would claim Tab and ⌘C.
        guard isMagnifierEnabled, !isDragging else { return }
        if let screen = window?.screen, NSMouseInRect(NSEvent.mouseLocation, screen.frame, false) { return }
        currentMouseLocation = nil
        refreshWindowSnapHover()
        syncLayers()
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
        let result = centerLockTracker.handle(event, shortcut: settings.squareCenterLockShortcut)
        if result.shouldUpdateGeometry {
            recomputeConstrainedSelection()
        }
        return result.consumed
    }

    private func recomputeConstrainedSelection() {
        guard case .area = mode, isDragging else { return }
        dragEnd = constrainedDragEnd(rawEnd: lastRawEnd)
        currentMouseLocation = reticlePoint
        syncLayers()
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
        syncLayers()
    }

    private func clearMultiWindowSelection() {
        guard !selectedWindowIDs.isEmpty else { return }
        selectedWindowIDs = []
        broadcastMultiWindowSelection()
        syncLayers()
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
        snapPressWindow = nil
        snapDragExceeded = false
        let currentLocation = currentMouseLocation ?? .zero
        dragStart = currentLocation
        dragEnd = currentLocation
        syncLayers()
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

        let presets = settings.visiblePresetChoices

        let ratioPresets = presets.filter { !$0.preset.isFixedSize }
        let fixedPresets = presets.filter { $0.preset.isFixedSize }

        // --- Aspect Ratios section ---
        if !ratioPresets.isEmpty {
            let ratioHeader = makeHeaderItem(String(localized: "ASPECT RATIOS"))
            menu.addItem(ratioHeader)

            for preset in ratioPresets {
                let item = NSMenuItem(
                    title: preset.localizedDisplayName,
                    action: #selector(presetMenuItemSelected(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.tag = tagCounter
                if preset == activeChoice {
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
                    title: preset.localizedDisplayName,
                    action: #selector(presetMenuItemSelected(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.tag = tagCounter
                if preset == activeChoice {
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
        activeChoice = preset
        settings.capturePresetChoice = preset

        // Update cursor visibility after preset change
        if activePreset.isFixedSize {
            restoreCursorIfNeeded()
        } else if !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        }

        syncLayers(flush: true)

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

/// O(1) pixel sampler bound to a single frozen `CGImage`:
/// - Direct byte read (~5 ns) for standard 8-bpc 32-bpp sRGB images
/// - Single reused 1×1 sRGB `CGContext` (zero per-move allocations) for Display P3 / wide-gamut images
/// - Last-pixel cache (0 ns) for repeated queries at the same pixel coordinate
@MainActor
private final class MagnifierPixelSampler {
    private enum DirectPixelLayout {
        case rgba(premultiplied: Bool)
        case bgra(premultiplied: Bool)
        case argb(premultiplied: Bool)
        case abgr(premultiplied: Bool)
        case rgbx
        case bgrx
        case xrgb
        case xbgr
    }

    private static let sRGBSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private let image: CGImage
    private let width: Int
    private let height: Int
    private let directData: CFData?
    private let directBytesPerRow: Int
    private let directLayout: DirectPixelLayout?

    private var singlePixelContext: CGContext?

    private var lastX: Int = -1
    private var lastY: Int = -1
    private var lastSample: MagnifierPixelSample?

    init(image: CGImage) {
        self.image = image
        self.width = image.width
        self.height = image.height

        if let layout = Self.directLayout(for: image),
           let data = image.dataProvider?.data,
           let expectedLength = image.bytesPerRow.multipliedReportingOverflow(by: image.height).overflow
               ? nil
               : (image.bytesPerRow * image.height),
           CFDataGetLength(data) == expectedLength {
            self.directData = data
            self.directBytesPerRow = image.bytesPerRow
            self.directLayout = layout
        } else {
            self.directData = nil
            self.directBytesPerRow = 0
            self.directLayout = nil
        }
    }

    func sample(x: Int, y: Int) -> MagnifierPixelSample? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        if x == lastX, y == lastY, let lastSample {
            return lastSample
        }

        let result: MagnifierPixelSample?
        if let directData, let directLayout, let basePtr = CFDataGetBytePtr(directData) {
            result = Self.readDirectPixel(
                basePtr: basePtr,
                offset: y * directBytesPerRow + x * 4,
                layout: directLayout
            )
        } else {
            result = sampleViaReusedContext(x: x, y: y)
        }

        if let result {
            lastX = x
            lastY = y
            lastSample = result
        }
        return result
    }

    private func sampleViaReusedContext(x: Int, y: Int) -> MagnifierPixelSample? {
        guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            return nil
        }
        if singlePixelContext == nil {
            let ctx = CGContext(
                data: nil,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: Self.sRGBSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            ctx?.setBlendMode(.copy)
            ctx?.interpolationQuality = .none
            singlePixelContext = ctx
        }
        guard let context = singlePixelContext else { return nil }
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let rawData = context.data else { return nil }
        let bytes = rawData.assumingMemoryBound(to: UInt8.self)
        let alpha = Int(bytes[3])
        func unpremultiply(_ index: Int) -> Int {
            alpha == 0 ? 0 : (Int(bytes[index]) * 255 + alpha / 2) / alpha
        }
        return MagnifierPixelSample(
            r: unpremultiply(0),
            g: unpremultiply(1),
            b: unpremultiply(2)
        )
    }

    private static func directLayout(for image: CGImage) -> DirectPixelLayout? {
        guard image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              image.colorSpace?.name == CGColorSpace.sRGB else {
            return nil
        }
        let byteOrder = image.bitmapInfo.intersection(.byteOrderMask)
        let isLittle = byteOrder == .byteOrder32Little
        let isBig = byteOrder == .byteOrder32Big || byteOrder == .byteOrderDefault
        guard isLittle || isBig else { return nil }

        switch image.alphaInfo {
        case .premultipliedLast:
            return isBig ? .rgba(premultiplied: true) : .abgr(premultiplied: true)
        case .last:
            return isBig ? .rgba(premultiplied: false) : .abgr(premultiplied: false)
        case .noneSkipLast:
            return isBig ? .rgbx : .xbgr
        case .premultipliedFirst:
            return isBig ? .argb(premultiplied: true) : .bgra(premultiplied: true)
        case .first:
            return isBig ? .argb(premultiplied: false) : .bgra(premultiplied: false)
        case .noneSkipFirst:
            return isBig ? .xrgb : .bgrx
        default:
            return nil
        }
    }

    private static func readDirectPixel(
        basePtr: UnsafePointer<UInt8>,
        offset: Int,
        layout: DirectPixelLayout
    ) -> MagnifierPixelSample {
        let b0 = Int(basePtr[offset])
        let b1 = Int(basePtr[offset + 1])
        let b2 = Int(basePtr[offset + 2])
        let b3 = Int(basePtr[offset + 3])

        @inline(__always)
        func unpremul(_ c: Int, _ a: Int) -> Int {
            a == 0 ? 0 : (c * 255 + a / 2) / a
        }

        switch layout {
        case .rgba(let premul):
            return premul
                ? MagnifierPixelSample(r: unpremul(b0, b3), g: unpremul(b1, b3), b: unpremul(b2, b3))
                : MagnifierPixelSample(r: b0, g: b1, b: b2)
        case .bgra(let premul):
            return premul
                ? MagnifierPixelSample(r: unpremul(b2, b3), g: unpremul(b1, b3), b: unpremul(b0, b3))
                : MagnifierPixelSample(r: b2, g: b1, b: b0)
        case .argb(let premul):
            return premul
                ? MagnifierPixelSample(r: unpremul(b1, b0), g: unpremul(b2, b0), b: unpremul(b3, b0))
                : MagnifierPixelSample(r: b1, g: b2, b: b3)
        case .abgr(let premul):
            return premul
                ? MagnifierPixelSample(r: unpremul(b3, b0), g: unpremul(b2, b0), b: unpremul(b1, b0))
                : MagnifierPixelSample(r: b3, g: b2, b: b1)
        case .rgbx:
            return MagnifierPixelSample(r: b0, g: b1, b: b2)
        case .bgrx:
            return MagnifierPixelSample(r: b2, g: b1, b: b0)
        case .xrgb:
            return MagnifierPixelSample(r: b1, g: b2, b: b3)
        case .xbgr:
            return MagnifierPixelSample(r: b3, g: b2, b: b1)
        }
    }
}

/// Flat CSR 16×16 display-scoped spatial grid for cache-friendly O(1) front-to-back window hit testing.
private struct WindowHitTestIndex {
    private static let gridCols = 16
    private static let gridRows = 16

    private let allWindows: [WindowInfo]
    private let frames: [CGRect]
    private let windowsByID: [CGWindowID: WindowInfo]
    private let gridMinX: CGFloat
    private let gridMinY: CGFloat
    private let gridMaxX: CGFloat
    private let gridMaxY: CGFloat
    private let invCellWidth: CGFloat
    private let invCellHeight: CGFloat
    private let cellOffsets: [Int32]
    private let cellEntries: [Int32]
    private let hasGrid: Bool

    init() {
        self.allWindows = []
        self.frames = []
        self.windowsByID = [:]
        self.gridMinX = 0
        self.gridMinY = 0
        self.gridMaxX = 0
        self.gridMaxY = 0
        self.invCellWidth = 0
        self.invCellHeight = 0
        self.cellOffsets = []
        self.cellEntries = []
        self.hasGrid = false
    }

    init(windows: [WindowInfo], displayBounds: CGRect?) {
        self.allWindows = windows
        var flatFrames: [CGRect] = []
        flatFrames.reserveCapacity(windows.count)
        var byID: [CGWindowID: WindowInfo] = [:]
        byID.reserveCapacity(windows.count)
        for w in windows {
            flatFrames.append(w.frame)
            byID[w.id] = w
        }
        self.frames = flatFrames
        self.windowsByID = byID

        guard let bounds = displayBounds, bounds.width > 0, bounds.height > 0, !windows.isEmpty else {
            self.gridMinX = 0
            self.gridMinY = 0
            self.gridMaxX = 0
            self.gridMaxY = 0
            self.invCellWidth = 0
            self.invCellHeight = 0
            self.cellOffsets = []
            self.cellEntries = []
            self.hasGrid = false
            return
        }

        let cols = Self.gridCols
        let rows = Self.gridRows
        let cellCount = cols * rows
        let invW = CGFloat(cols) / bounds.width
        let invH = CGFloat(rows) / bounds.height

        // Pass 1: count entries per cell
        var counts = Array(repeating: Int32(0), count: cellCount)
        var ranges: [(index: Int32, minCol: Int, maxCol: Int, minRow: Int, maxRow: Int)] = []
        ranges.reserveCapacity(windows.count)
        for (index, frame) in flatFrames.enumerated() {
            let clipped = frame.intersection(bounds)
            guard !clipped.isNull, !clipped.isEmpty else { continue }
            let minCol = max(0, min(cols - 1, Int((clipped.minX - bounds.minX) * invW)))
            let maxCol = max(0, min(cols - 1, Int((clipped.maxX - bounds.minX) * invW)))
            let minRow = max(0, min(rows - 1, Int((clipped.minY - bounds.minY) * invH)))
            let maxRow = max(0, min(rows - 1, Int((clipped.maxY - bounds.minY) * invH)))
            ranges.append((Int32(index), minCol, maxCol, minRow, maxRow))
            for row in minRow...maxRow {
                let rowOffset = row * cols
                for col in minCol...maxCol {
                    counts[rowOffset + col] &+= 1
                }
            }
        }

        // Prefix sums -> CSR offsets
        var offsets = Array(repeating: Int32(0), count: cellCount + 1)
        var total: Int32 = 0
        for i in 0..<cellCount {
            offsets[i] = total
            total &+= counts[i]
        }
        offsets[cellCount] = total

        // Pass 2: scatter window indices in exact front-to-back z-order
        var entries = Array(repeating: Int32(0), count: Int(total))
        var cursor = offsets
        for item in ranges {
            for row in item.minRow...item.maxRow {
                let rowOffset = row * cols
                for col in item.minCol...item.maxCol {
                    let cell = rowOffset + col
                    let pos = Int(cursor[cell])
                    entries[pos] = item.index
                    cursor[cell] &+= 1
                }
            }
        }

        self.gridMinX = bounds.minX
        self.gridMinY = bounds.minY
        self.gridMaxX = bounds.maxX
        self.gridMaxY = bounds.maxY
        self.invCellWidth = invW
        self.invCellHeight = invH
        self.cellOffsets = offsets
        self.cellEntries = entries
        self.hasGrid = true
    }

    func window(at screenPoint: CGPoint) -> WindowInfo? {
        let px = screenPoint.x
        let py = screenPoint.y
        if hasGrid && px >= gridMinX && px < gridMaxX && py >= gridMinY && py < gridMaxY {
            let col = min(Self.gridCols - 1, Int((px - gridMinX) * invCellWidth))
            let row = min(Self.gridRows - 1, Int((py - gridMinY) * invCellHeight))
            let cell = row * Self.gridCols + col
            let start = Int(cellOffsets[cell])
            let end = Int(cellOffsets[cell + 1])
            var i = start
            while i < end {
                let idx = Int(cellEntries[i])
                if frames[idx].contains(screenPoint) {
                    return allWindows[idx]
                }
                i &+= 1
            }
            return nil
        }
        for i in 0..<frames.count {
            if frames[i].contains(screenPoint) {
                return allWindows[i]
            }
        }
        return nil
    }

    func windowInfo(for id: CGWindowID) -> WindowInfo? {
        windowsByID[id]
    }
}
