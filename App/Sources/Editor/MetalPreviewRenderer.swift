import AVFoundation
import CoreImage
import CoreVideo
import Metal
import MetalKit
@preconcurrency import EditorKit

/// Real-time Metal-backed preview renderer for the recording editor.
///
/// Implements `MTKViewDelegate` to drive frame compositing on every display-refresh tick.
/// The pipeline is:
///   `AVPlayerItemVideoOutput → CVPixelBuffer → CIImage → FrameCompositor (+ Preview Spotlight/Crop/HTML Overlays) → CIContext → MTKView drawable`
///
/// Because `MTKViewDelegate` methods are `nonisolated` protocol requirements but MTKView
/// always calls `draw(in:)` on the main thread, we use `MainActor.assumeIsolated` inside
/// that method to safely access `@MainActor`-isolated state without a suspension point.
@MainActor
final class MetalPreviewRenderer: NSObject {

    // MARK: - Metal / CI infrastructure

    private static let deviceRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let ciContext: CIContext

    /// Test-only hook invoked on the active `MTLCommandBuffer` right after
    /// Core Image renders into the drawable texture and before `present(_:)`.
    var onRenderedTextureForTesting: ((MTLTexture, MTLCommandBuffer) -> Void)?

    func waitUntilRenderedForTesting() {
        guard let barrier = commandQueue.makeCommandBuffer() else { return }
        barrier.commit()
        barrier.waitUntilCompleted()
    }

    // MARK: - Playback sources

    private let player: AVPlayer
    private let videoOutput: AVPlayerItemVideoOutput
    private let camera: (player: AVPlayer, output: AVPlayerItemVideoOutput)?

    // MARK: - Preview scale quantization

    static let minPreviewOutputScale: CGFloat = 0.25
    static let maxPreviewOutputScale: CGFloat = 1.0
    static let previewOutputScaleStep: CGFloat = 0.125
    /// Hysteresis around step boundaries avoids rebuilding `FrameCompositor`
    /// when a user jitters a window edge across a bucket threshold.
    static let previewOutputScaleHysteresis: CGFloat = 0.03

    /// Derives a quantized preview `outputScale` in `[0.25, 1.0]` from `drawableSize`
    /// and `sourceSize` (accounting for optional background padding).
    /// Quantizing to `0.125` steps with hysteresis keeps rounded-corner masks and
    /// drop-shadow caches stable during interactive window resizes.
    static func previewOutputScale(
        sourceSize: CGSize,
        drawableSize: CGSize,
        backgroundStyle: EditorKit.BackgroundStyle? = nil,
        currentScale: CGFloat? = nil
    ) -> CGFloat {
        guard sourceSize.width > 0, sourceSize.height > 0,
              drawableSize.width > 0, drawableSize.height > 0 else {
            return currentScale ?? maxPreviewOutputScale
        }

        let padding = (backgroundStyle?.enabled == true) ? CGFloat(backgroundStyle?.padding ?? 0) : 0
        let contentWidth = sourceSize.width + 2 * padding
        let contentHeight = sourceSize.height + 2 * padding
        guard contentWidth > 0, contentHeight > 0 else {
            return maxPreviewOutputScale
        }

        let fitRatio = min(drawableSize.width / contentWidth, drawableSize.height / contentHeight)
        let clampedRatio = min(maxPreviewOutputScale, max(minPreviewOutputScale, fitRatio))

        if let currentScale,
           currentScale >= minPreviewOutputScale,
           currentScale <= maxPreviewOutputScale {
            let lowerKeep = currentScale - previewOutputScaleStep - previewOutputScaleHysteresis
            let upperKeep = currentScale + previewOutputScaleHysteresis
            if fitRatio > lowerKeep && fitRatio <= upperKeep {
                return currentScale
            }
        }

        let steps = ceil((clampedRatio - 1e-4) / previewOutputScaleStep)
        return min(maxPreviewOutputScale, max(minPreviewOutputScale, steps * previewOutputScaleStep))
    }

    // MARK: - Orientation helpers (AVFoundation top-left -> Core Image bottom-left)

    nonisolated private static func snapUnitMatrixComponent(_ value: CGFloat) -> CGFloat {
        if abs(value) < 1e-5 { return 0 }
        if abs(value - 1) < 1e-5 { return 1 }
        if abs(value + 1) < 1e-5 { return -1 }
        return value
    }

    nonisolated private static func sanitizedTransform(_ transform: CGAffineTransform) -> CGAffineTransform {
        CGAffineTransform(
            a: snapUnitMatrixComponent(transform.a),
            b: snapUnitMatrixComponent(transform.b),
            c: snapUnitMatrixComponent(transform.c),
            d: snapUnitMatrixComponent(transform.d),
            tx: abs(transform.tx) < 1e-5 ? 0 : transform.tx,
            ty: abs(transform.ty) < 1e-5 ? 0 : transform.ty
        )
    }

    nonisolated private static func isEffectivelyIdentity(_ transform: CGAffineTransform) -> Bool {
        abs(transform.a - 1) < 1e-5 &&
            abs(transform.b) < 1e-5 &&
            abs(transform.c) < 1e-5 &&
            abs(transform.d - 1) < 1e-5
    }

    /// Computes display-oriented video dimensions after applying a video track's
    /// AVFoundation `preferredTransform`, falling back to `naturalSize` when empty.
    nonisolated static func orientedVideoSize(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform
    ) -> CGSize {
        guard naturalSize.width > 0, naturalSize.height > 0 else { return naturalSize }
        let t = sanitizedTransform(preferredTransform)
        guard !isEffectivelyIdentity(t) else { return naturalSize }
        let oriented = CGRect(origin: .zero, size: naturalSize)
            .applying(t)
            .standardized
            .size
        guard oriented.width > 0, oriented.height > 0 else { return naturalSize }
        return oriented
    }

    /// Applies an AVFoundation top-left `preferredTransform` to a raw `CIImage` (bottom-left
    /// Y-up coordinates) and normalizes its extent cleanly to `(0, 0, W, H)`.
    nonisolated static func orientRawFrame(
        _ raw: CIImage,
        preferredTransform: CGAffineTransform
    ) -> CIImage {
        let extent = raw.extent
        guard extent.width > 0, extent.height > 0 else { return raw }
        let t = sanitizedTransform(preferredTransform)
        guard !isEffectivelyIdentity(t) else { return raw }

        let normalizedRaw: CIImage
        if extent.origin.x != 0 || extent.origin.y != 0 {
            normalizedRaw = raw.transformed(
                by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y)
            )
        } else {
            normalizedRaw = raw
        }

        let w = extent.width
        let h = extent.height
        let avOriginRect = CGRect(origin: .zero, size: CGSize(width: w, height: h))
            .applying(t)
            .standardized
        guard avOriginRect.width > 0, avOriginRect.height > 0 else { return raw }

        // Map CI bottom-left -> AV top-left, apply track preferredTransform and normalize
        // its oriented top-left origin to (0, 0), then map AV top-left -> CI bottom-left.
        let flipIn = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        let normalizeAV = CGAffineTransform(
            translationX: -avOriginRect.origin.x,
            y: -avOriginRect.origin.y
        )
        let flipOut = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: avOriginRect.height)
        let ciTransform = flipIn
            .concatenating(t)
            .concatenating(normalizeAV)
            .concatenating(flipOut)

        let targetRect = CGRect(origin: .zero, size: avOriginRect.size)
        return normalizedRaw.transformed(by: ciTransform).cropped(to: targetRect)
    }

    /// Computes the live preview `MTKView.preferredFramesPerSecond` target from the source
    /// video's nominal frame rate and whether smooth 60Hz overlays (cursor/zoom/effects) are active.
    static func preferredPreviewFrameRate(
        nominalFrameRate: Double,
        hasTimeVaryingOverlays: Bool = false
    ) -> Int {
        if hasTimeVaryingOverlays {
            return 60
        }
        guard nominalFrameRate.isFinite, nominalFrameRate > 0 else {
            return 60
        }
        return max(30, min(60, Int(nominalFrameRate.rounded())))
    }

    // MARK: - Compositing state (mutated only on MainActor)

    private var videoPreferredTransform: CGAffineTransform
    private var videoPreferredTransformIsIdentity: Bool
    private var nominalFrameRate: Double = 60.0
    private var compositor: FrameCompositor?
    private var lastSourceSize: CGSize = .zero
    private var lastBackgroundStyle: EditorKit.BackgroundStyle?
    private var lastCropRect: NormalizedRect?
    private var lastAspectRatio: CanvasAspectRatio = .auto
    private var lastDeviceFrame: DeviceFrameStyle = .none
    private var lastOutputScale: CGFloat = 1.0
    private var currentDrawableSize: CGSize = .zero
    private var zoomInterpolator: ZoomInterpolator?
    private var zoomSegments: [ZoomSegment] = []
    private var lastZoomSegmentsRevision: UInt64?
    private var zoomFrameSize: CGSize = .zero
    private var followPathCache: [ZoomInterpolator.FollowPathCacheKey: CursorFollowPath] = [:]
    private var allEffects: [RecordingEffectSegment] = []
    private var lastEffectSegmentsRevision: UInt64?
    private var partitionedEffects = FrameCompositor.PartitionedEffects()
    private var htmlOverlayEffects: [RecordingEffectSegment] = []
    private var subtitleCues: [SubtitleCue] = []
    private var subtitleIndex = SubtitleTimelineIndex(cues: [])
    private var subtitleCursor = SubtitleTimelineIndex.Cursor()
    private var subtitleStyle: SubtitleStyle = .default
    private var lastSubtitleTimingRevision: UInt64?
    private var lastSubtitleTextRevision: UInt64?
    private var cursorTimeline: SmoothedCursorTimeline?
    private var cursorTimelineRevision: Int = -1
    private var cursorCIImage: CIImage?
    private var cursorSpriteBank: CursorSpriteBank?
    private var cursorOverlayProvider: CursorOverlayProvider?
    private var motionBlur: MotionBlurLevel = .off
    private var sourceFPS: Double = 30
    private var cameraOverlay = CameraOverlayStyle.default
    private var keystrokeTimeline = KeystrokeTimeline(events: [])
    private var lastKeystrokeTimelineRevision: UInt64?
    private var keystrokeOverlay = KeystrokeOverlayStyle.default
    private var lastKeystrokeDisplay: ActiveKeystrokeDisplay?
    private var captionTimeline = CaptionTimeline(cues: [])
    private var lastCaptionTimelineRevision: UInt64?
    private var captionStyle = CaptionStyle.default
    private var lastCaptionText: String?
    /// The newest camera frame, kept for when the camera is paused or has ended.
    private var lastCameraFrame: CIImage?

    private static func sameArrayStorage<T>(_ lhs: [T], _ rhs: [T]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        return lhs.withUnsafeBufferPointer { lBuf in
            rhs.withUnsafeBufferPointer { rBuf in
                lBuf.baseAddress == rBuf.baseAddress
            }
        }
    }

    // MARK: - 30fps Throttled Async HTML Overlay Refresh State (W7/W9 ready)

    private struct CachedHTMLOverlayFrame: @unchecked Sendable {
        let id: UUID
        let image: CIImage
        let rect: NormalizedRect
    }

    private var htmlFrameRasterizer: (any HTMLFrameRasterizing)?
    private var cachedHTMLOverlays: [CachedHTMLOverlayFrame] = [] {
        didSet {
            cachedHTMLOverlayTuples = cachedHTMLOverlays.map { (image: $0.image, rect: $0.rect) }
        }
    }
    private var cachedHTMLOverlayTuples: [(image: CIImage, rect: NormalizedRect)] = []
    private var lastHTMLRefreshUptime: TimeInterval = 0
    private let htmlRefreshMinInterval: TimeInterval = 1.0 / 30.0
    private var isHTMLRefreshInFlight = false
    private var htmlRefreshGeneration: UInt64 = 0
    private var inFlightHTMLGeneration: UInt64 = 0
    private var inFlightHTMLTime: TimeInterval = .nan
    private var inFlightHTMLCanvasSize: CGSize = .zero
    /// Committed HTML snapshot key. Intentionally tracks `logicalOutputSize` (not quantized
    /// `effectiveScale`) so interactive/paused drawable resizes do not trigger redundant
    /// WKWebView viewport reflows at the same timestamp (see
    /// `testHTMLOverlayCanvasSizeRemainsLogicalOutputSizeAcrossPreviewDrawableResizes`);
    /// subsequent seeks or edits rasterize at the updated `effectiveScale`.
    private var lastCommittedHTMLGeneration: UInt64?
    private var lastCommittedHTMLTime: TimeInterval?
    private var lastCommittedHTMLCanvasSize: CGSize?
    private var needsTrailingHTMLRefresh = false
    private var pendingHTMLRefreshTime: TimeInterval?
    private var htmlRefreshTask: Task<Void, Never>?
    private var htmlThrottleTimerTask: Task<Void, Never>?

    /// Last raw (unprocessed) frame — kept so we can re-composite when settings change while paused.
    private var lastRawFrame: CIImage?
    /// Timestamp of `lastRawFrame` used when re-compositing while paused.
    private var lastFrameTime: TimeInterval = 0
    /// Materialized GPU-backed frame cached lazily during paused resizes so resize ticks
    /// do not re-execute the Core Image filter graph. Invalidated on any new frame or
    /// setting change.
    private var cachedRasterizedFrame: CIImage?
    /// Set to true when compositor/zoom/cursor/effect settings or the raw frame change.
    private var needsRecomposite = false
    /// Set to true when the drawable itself must be redrawn (resize or explicit display request).
    private var needsDrawableRedraw = false
    /// Last drawable size presented to screen; changes force a redraw.
    private var lastRenderedDrawableSize: CGSize = .zero

    /// Playback / frame-delivery state so `MTKView` can pause completely when idle.
    private var isPlaying = false
    private var hasRenderedInitialFrame = false
    private var isMediaNotificationArmed = false
    private weak var idleView: MTKView?
    /// Short bounded fallback countdown used only if `outputMediaDataWillChange` fires
    /// slightly before `hasNewPixelBuffer` becomes true.
    private var pendingFrameTicks = 0

    // MARK: - Diagnostics (internal for tests)

    private(set) var renderedFrameCount = 0
    private(set) var skippedDrawCount = 0
    private(set) var recompositeCount = 0
    private(set) var compositorRebuildCount = 0
    private(set) var htmlOverlayRefreshCount = 0
    private(set) var htmlOverlaySyncCacheHitCount = 0
    private(set) var subtitleIndexRebuildCount = 0
    var currentOutputScale: CGFloat { lastOutputScale }
    var currentCompositorOutputSize: CGSize? { compositor?.outputSize }
    var currentCompositorLogicalOutputSize: CGSize? { compositor?.logicalOutputSize }
    var debugLastFrameTime: TimeInterval { lastFrameTime }
    var debugCachedHTMLOverlayCount: Int { cachedHTMLOverlays.count }

    private var hasTimeVaryingOverlays: Bool {
        cursorTimeline != nil ||
            zoomInterpolator != nil ||
            !allEffects.isEmpty ||
            !htmlOverlayEffects.isEmpty ||
            (subtitleStyle.enabled && !subtitleCues.isEmpty) ||
            (camera != nil && cameraOverlay.enabled) ||
            (keystrokeOverlay.enabled && !keystrokeTimeline.events.isEmpty) ||
            (captionStyle.enabled && !captionTimeline.cues.isEmpty)
    }

    private static func resolvedTimeSeconds(_ primary: CMTime, fallback: CMTime?) -> TimeInterval? {
        if primary.isNumeric && primary.seconds.isFinite {
            return primary.seconds
        }
        if let fallback, fallback.isNumeric && fallback.seconds.isFinite {
            return fallback.seconds
        }
        return nil
    }

    // MARK: - Consolidated Render State

    struct RenderState {
        var videoPreferredTransform: CGAffineTransform = .identity
        var sourceSize: CGSize
        var backgroundStyle: EditorKit.BackgroundStyle
        var cropRect: NormalizedRect? = nil
        var aspectRatio: CanvasAspectRatio = .auto
        var deviceFrame: DeviceFrameStyle = .none
        var zoomSegments: [ZoomSegment] = []
        var zoomSegmentsRevision: UInt64? = nil
        var effectSegments: [RecordingEffectSegment] = []
        var effectSegmentsRevision: UInt64? = nil
        var subtitleCues: [SubtitleCue] = []
        var subtitleStyle: SubtitleStyle = .default
        var subtitleTimingRevision: UInt64? = nil
        var subtitleTextRevision: UInt64? = nil
        var htmlFrameRasterizer: (any HTMLFrameRasterizing)? = nil
        var cursorTimeline: SmoothedCursorTimeline? = nil
        var cursorTimelineRevision: Int = 0
        var cursorImage: CIImage? = nil
        var cursorSprites: CursorSpriteBank? = nil
        var cursorOverlayProvider: CursorOverlayProvider? = nil
        var motionBlur: MotionBlurLevel = .off
        var sourceFPS: Double = 30
        var cameraOverlay: CameraOverlayStyle = .default
        var keystrokeTimeline: KeystrokeTimeline = KeystrokeTimeline(events: [])
        var keystrokeTimelineRevision: UInt64? = nil
        var keystrokeOverlay: KeystrokeOverlayStyle = .default
        var captionTimeline: CaptionTimeline = CaptionTimeline(cues: [])
        var captionTimelineRevision: UInt64? = nil
        var captionStyle: CaptionStyle = .default
        var hasCamera: Bool = false
        var nominalFrameRate: Double = 60.0

        var hasTimeVaryingOverlays: Bool {
            cursorTimeline != nil
                || !zoomSegments.isEmpty
                || !effectSegments.isEmpty
                || (subtitleStyle.enabled && !subtitleCues.isEmpty)
                || (hasCamera && cameraOverlay.enabled)
                || (keystrokeOverlay.enabled && !keystrokeTimeline.events.isEmpty)
                || (captionStyle.enabled && !captionTimeline.cues.isEmpty)
        }
    }

    // MARK: - Init

    /// Returns `nil` when no Metal device is available (e.g., CI simulator).
    init?(
        player: AVPlayer,
        videoOutput: AVPlayerItemVideoOutput,
        camera: (player: AVPlayer, output: AVPlayerItemVideoOutput)? = nil,
        videoPreferredTransform: CGAffineTransform = .identity
    ) {
        guard
            let device = MTLCreateSystemDefaultDevice(),
            let commandQueue = device.makeCommandQueue()
        else { return nil }

        self.device = device
        self.commandQueue = commandQueue
        self.player = player
        self.videoOutput = videoOutput
        self.camera = camera
        self.videoPreferredTransform = videoPreferredTransform
        self.videoPreferredTransformIsIdentity = Self.isEffectivelyIdentity(Self.sanitizedTransform(videoPreferredTransform))

        // GPU-backed CIContext — shares the same Metal device as the MTKView so we can
        // render directly into the drawable texture without any extra copy.
        self.ciContext = CIContext(
            mtlDevice: device,
            options: [.cacheIntermediates: false]
        )
        super.init()
        videoOutput.setDelegate(self, queue: .main)
    }

    func teardown() {
        cancelHTMLRefreshTasks(clearCommittedKey: true, bumpGeneration: true)
        cachedHTMLOverlays.removeAll()
    }

    // MARK: - Public API

    /// Applies a consolidated preview `RenderState` snapshot in one pass, returning `true`
    /// when any compositing-relevant setting changed.
    @discardableResult
    func apply(_ state: RenderState) -> Bool {
        var changed = false
        if updateVideoPreferredTransform(state.videoPreferredTransform) { changed = true }
        if updateCompositor(
            sourceSize: state.sourceSize,
            backgroundStyle: state.backgroundStyle,
            cropRect: state.cropRect,
            aspectRatio: state.aspectRatio,
            deviceFrame: state.deviceFrame
        ) { changed = true }
        if updateZoom(
            segments: state.zoomSegments,
            frameSize: state.sourceSize,
            revision: state.zoomSegmentsRevision
        ) { changed = true }
        if updateEffects(state.effectSegments, revision: state.effectSegmentsRevision) { changed = true }
        if updateSubtitles(
            cues: state.subtitleCues,
            style: state.subtitleStyle,
            timingRevision: state.subtitleTimingRevision,
            textRevision: state.subtitleTextRevision
        ) { changed = true }
        if updateHTMLRasterizer(state.htmlFrameRasterizer) { changed = true }
        if updateCursorTimeline(state.cursorTimeline, revision: state.cursorTimelineRevision) { changed = true }
        if updateCursor(
            image: state.cursorImage,
            sprites: state.cursorSprites,
            provider: state.cursorOverlayProvider
        ) { changed = true }
        if updateMotionBlur(state.motionBlur, sourceFPS: state.sourceFPS) { changed = true }
        if updateCameraOverlay(state.cameraOverlay) { changed = true }
        if updateKeystrokes(
            timeline: state.keystrokeTimeline,
            style: state.keystrokeOverlay,
            revision: state.keystrokeTimelineRevision
        ) { changed = true }
        if updateCaptions(
            timeline: state.captionTimeline,
            style: state.captionStyle,
            revision: state.captionTimelineRevision
        ) { changed = true }
        nominalFrameRate = state.nominalFrameRate
        return changed
    }

    /// Updates the source video track's AVFoundation `preferredTransform` applied before compositing.
    @discardableResult
    func updateVideoPreferredTransform(_ transform: CGAffineTransform) -> Bool {
        guard videoPreferredTransform != transform else { return false }
        videoPreferredTransform = transform
        videoPreferredTransformIsIdentity = Self.isEffectivelyIdentity(Self.sanitizedTransform(transform))
        markCompositingDirty()
        return true
    }

    /// Creates (or recreates) the `FrameCompositor` when source size, background,
    /// crop, aspect ratio, device frame, or quantized drawable preview scale changes.
    @discardableResult
    func updateCompositor(
        sourceSize: CGSize,
        backgroundStyle: EditorKit.BackgroundStyle,
        cropRect: NormalizedRect? = nil,
        aspectRatio: CanvasAspectRatio = .auto,
        deviceFrame: DeviceFrameStyle = .none
    ) -> Bool {
        let cropChanged = lastCropRect != cropRect
        let configChanged = lastSourceSize != sourceSize ||
            lastBackgroundStyle != backgroundStyle ||
            cropChanged ||
            lastAspectRatio != aspectRatio ||
            lastDeviceFrame != deviceFrame
        lastSourceSize = sourceSize
        lastBackgroundStyle = backgroundStyle
        lastCropRect = cropRect
        lastAspectRatio = aspectRatio
        lastDeviceFrame = deviceFrame

        if cropChanged {
            rebuildZoomInterpolator()
        }

        if let viewSize = idleView?.drawableSize, viewSize.width > 0, viewSize.height > 0 {
            currentDrawableSize = viewSize
        }

        // Wait until a real drawableSize is known before rasterizing masks/shadows,
        // avoiding a throwaway full-4K compositor during initial view construction.
        guard currentDrawableSize.width > 0, currentDrawableSize.height > 0 else {
            if configChanged {
                compositor = nil
                markCompositingDirty()
                return true
            }
            return false
        }

        let targetScale = Self.previewOutputScale(
            sourceSize: sourceSize,
            drawableSize: currentDrawableSize,
            backgroundStyle: backgroundStyle,
            currentScale: configChanged ? nil : lastOutputScale
        )
        if !configChanged, compositor != nil, lastOutputScale == targetScale {
            return false
        }
        rebuildCompositor(sourceSize: sourceSize, backgroundStyle: backgroundStyle, outputScale: targetScale)
        return true
    }

    private func rebuildCompositor(
        sourceSize: CGSize,
        backgroundStyle: EditorKit.BackgroundStyle,
        outputScale: CGFloat
    ) {
        lastOutputScale = outputScale
        compositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: backgroundStyle,
            outputScale: outputScale,
            cropRect: lastCropRect,
            aspectRatio: lastAspectRatio,
            deviceFrame: lastDeviceFrame,
            prefersGPULiveShadow: true
        )
        compositorRebuildCount += 1
        markCompositingDirty()
    }

    @discardableResult
    private func syncCompositorScaleIfNeeded(for drawableSize: CGSize) -> Bool {
        guard drawableSize.width > 0, drawableSize.height > 0 else { return false }
        currentDrawableSize = drawableSize
        guard let backgroundStyle = lastBackgroundStyle,
              lastSourceSize.width > 0, lastSourceSize.height > 0 else {
            return false
        }
        let targetScale = Self.previewOutputScale(
            sourceSize: lastSourceSize,
            drawableSize: drawableSize,
            backgroundStyle: backgroundStyle,
            currentScale: compositor != nil ? lastOutputScale : nil
        )
        guard compositor == nil || targetScale != lastOutputScale else {
            return false
        }
        rebuildCompositor(
            sourceSize: lastSourceSize,
            backgroundStyle: backgroundStyle,
            outputScale: targetScale
        )
        return true
    }

    /// Rebuilds the zoom interpolator when segments or frame size change.
    @discardableResult
    func updateZoom(segments: [ZoomSegment], frameSize: CGSize, revision: UInt64? = nil) -> Bool {
        if let revision,
           lastZoomSegmentsRevision == revision,
           zoomFrameSize == frameSize {
            return false
        }
        if zoomFrameSize == frameSize,
           (Self.sameArrayStorage(zoomSegments, segments) || zoomSegments == segments) {
            lastZoomSegmentsRevision = revision
            return false
        }
        zoomSegments = segments
        zoomFrameSize = frameSize
        lastZoomSegmentsRevision = revision
        rebuildZoomInterpolator()
        return true
    }

    private func rebuildZoomInterpolator() {
        if zoomSegments.isEmpty {
            zoomInterpolator = nil
            followPathCache.removeAll(keepingCapacity: true)
        } else {
            zoomInterpolator = ZoomInterpolator(
                segments: zoomSegments,
                frameSize: zoomFrameSize,
                cursorTimeline: cursorTimeline,
                cropRect: lastCropRect,
                cursorTimelineRevision: cursorTimelineRevision,
                followPathCache: &followPathCache
            )
        }
        markCompositingDirty()
    }

    @discardableResult
    func updateEffects(_ effects: [RecordingEffectSegment], revision: UInt64? = nil) -> Bool {
        if let revision, lastEffectSegmentsRevision == revision {
            return false
        }
        if effects.isEmpty && allEffects.isEmpty && htmlOverlayEffects.isEmpty {
            lastEffectSegmentsRevision = revision
            return false
        }

        var nextCompositorEffects: [RecordingEffectSegment] = []
        var nextMotion3D: [RecordingEffectSegment] = []
        var nextBlur: [RecordingEffectSegment] = []
        var nextSpotlight: [RecordingEffectSegment] = []
        var nextSticker: [RecordingEffectSegment] = []
        var nextHTMLEffects: [RecordingEffectSegment] = []

        for effect in effects {
            switch effect.kind {
            case .motion3d:
                nextCompositorEffects.append(effect)
                nextMotion3D.append(effect)
            case .blur:
                nextCompositorEffects.append(effect)
                nextBlur.append(effect)
            case .spotlight:
                nextCompositorEffects.append(effect)
                nextSpotlight.append(effect)
            case .sticker:
                nextCompositorEffects.append(effect)
                nextSticker.append(effect)
            case .htmlOverlay:
                nextHTMLEffects.append(effect)
            case .zoom, .speed:
                break
            }
        }

        let changed = allEffects != nextCompositorEffects ||
            htmlOverlayEffects != nextHTMLEffects
        lastEffectSegmentsRevision = revision
        guard changed else { return false }

        let htmlChanged = htmlOverlayEffects != nextHTMLEffects
        allEffects = nextCompositorEffects
        partitionedEffects = FrameCompositor.PartitionedEffects(
            motion3D: nextMotion3D,
            blur: nextBlur,
            spotlight: nextSpotlight,
            sticker: nextSticker
        )
        htmlOverlayEffects = nextHTMLEffects

        if htmlChanged {
            let activeIDs = Set(nextHTMLEffects.map(\.id))
            cachedHTMLOverlays.removeAll { !activeIDs.contains($0.id) }
            htmlRefreshGeneration &+= 1
            lastHTMLRefreshUptime = 0
            if nextHTMLEffects.isEmpty {
                needsTrailingHTMLRefresh = false
                pendingHTMLRefreshTime = nil
                htmlThrottleTimerTask?.cancel()
                htmlThrottleTimerTask = nil
                clearCommittedHTMLSnapshotKey()
            } else if isHTMLRefreshInFlight {
                needsTrailingHTMLRefresh = true
                pendingHTMLRefreshTime = pendingHTMLRefreshTime ?? lastFrameTime
            } else if let view = idleView {
                scheduleHTMLOverlayRefreshIfNeeded(at: lastFrameTime, in: view)
            }
        }
        markCompositingDirty()
        return true
    }

    @discardableResult
    func updateSubtitles(
        cues: [SubtitleCue],
        style: SubtitleStyle,
        timingRevision: UInt64? = nil,
        textRevision: UInt64? = nil
    ) -> Bool {
        let styleChanged = subtitleStyle != style
        if let timingRevision, let textRevision {
            let timingChanged = lastSubtitleTimingRevision != timingRevision || subtitleCues.count != cues.count
            let textChanged = lastSubtitleTextRevision != textRevision
            guard timingChanged || textChanged || styleChanged else { return false }

            if timingChanged {
                subtitleCues = cues
                subtitleIndex = SubtitleTimelineIndex(cues: cues)
                subtitleIndexRebuildCount += 1
                subtitleCursor.reset()
            } else if textChanged {
                subtitleCues = cues
                subtitleIndex = subtitleIndex.replacingCuesPreservingTiming(cues)
            }
            lastSubtitleTimingRevision = timingRevision
            lastSubtitleTextRevision = textRevision
            subtitleStyle = style
            markCompositingDirty()
            return true
        }

        guard subtitleCues != cues || styleChanged else { return false }
        if subtitleCues != cues {
            let timingOrIDsChanged = subtitleCues.count != cues.count || zip(subtitleCues, cues).contains {
                $0.id != $1.id || $0.startTime != $1.startTime || $0.endTime != $1.endTime
            }
            subtitleCues = cues
            if timingOrIDsChanged {
                subtitleIndex = SubtitleTimelineIndex(cues: cues)
                subtitleIndexRebuildCount += 1
                subtitleCursor.reset()
            } else {
                subtitleIndex = subtitleIndex.replacingCuesPreservingTiming(cues)
            }
        }
        lastSubtitleTimingRevision = nil
        lastSubtitleTextRevision = nil
        subtitleStyle = style
        markCompositingDirty()
        return true
    }

    @discardableResult
    func updateHTMLRasterizer(_ rasterizer: (any HTMLFrameRasterizing)?) -> Bool {
        if htmlFrameRasterizer == nil && rasterizer == nil {
            return false
        }
        if let lhs = htmlFrameRasterizer,
           let rhs = rasterizer,
           (lhs as AnyObject) === (rhs as AnyObject) {
            return false
        }

        htmlFrameRasterizer = rasterizer
        htmlRefreshGeneration &+= 1
        htmlThrottleTimerTask?.cancel()
        htmlThrottleTimerTask = nil
        clearCommittedHTMLSnapshotKey()
        lastHTMLRefreshUptime = 0

        if rasterizer == nil {
            cancelHTMLRefreshTasks(clearCommittedKey: false, bumpGeneration: false)
            cachedHTMLOverlays.removeAll()
            markCompositingDirty()
        } else if isHTMLRefreshInFlight {
            needsTrailingHTMLRefresh = true
            pendingHTMLRefreshTime = pendingHTMLRefreshTime ?? lastFrameTime
        } else if !htmlOverlayEffects.isEmpty, let view = idleView {
            scheduleHTMLOverlayRefreshIfNeeded(at: lastFrameTime, in: view)
        }
        return true
    }

    /// Replaces the cursor timeline used to composite cursor overlays.
    @discardableResult
    func updateCursorTimeline(_ timeline: SmoothedCursorTimeline?, revision: Int) -> Bool {
        if cursorTimelineRevision == revision && (cursorTimeline == nil) == (timeline == nil) {
            return false
        }
        cursorTimelineRevision = revision
        cursorTimeline = timeline
        rebuildZoomInterpolator()
        markCompositingDirty()
        return true
    }

    /// Updates the sprites and the provider of shapes, click squeeze and idle fade used for
    /// cursor rendering. `image` is used when there are no sprites.
    @discardableResult
    func updateCursor(
        image: CIImage?,
        sprites: CursorSpriteBank? = nil,
        provider: CursorOverlayProvider?
    ) -> Bool {
        if cursorCIImage === image,
           cursorSpriteBank?.targetHeight == sprites?.targetHeight,
           cursorOverlayProvider === provider {
            return false
        }
        self.cursorCIImage = image
        self.cursorSpriteBank = sprites
        self.cursorOverlayProvider = provider
        markCompositingDirty()
        return true
    }

    private func markCompositingDirty() {
        needsRecomposite = true
        cachedRasterizedFrame = nil
    }

    private func clearCommittedHTMLSnapshotKey() {
        lastCommittedHTMLGeneration = nil
        lastCommittedHTMLTime = nil
        lastCommittedHTMLCanvasSize = nil
    }

    private func cancelHTMLRefreshTasks(clearCommittedKey: Bool, bumpGeneration: Bool) {
        htmlRefreshTask?.cancel()
        htmlRefreshTask = nil
        htmlThrottleTimerTask?.cancel()
        htmlThrottleTimerTask = nil
        isHTMLRefreshInFlight = false
        inFlightHTMLTime = .nan
        inFlightHTMLCanvasSize = .zero
        needsTrailingHTMLRefresh = false
        pendingHTMLRefreshTime = nil
        if clearCommittedKey {
            clearCommittedHTMLSnapshotKey()
        }
        if bumpGeneration {
            htmlRefreshGeneration &+= 1
        }
    }

    private func commitHTMLOverlayCacheHit(
        _ resolved: [CachedHTMLOverlayFrame],
        at time: TimeInterval,
        canvasSize: CGSize,
        in view: MTKView,
        allowPausedDraw: Bool
    ) {
        cachedHTMLOverlays = resolved
        lastCommittedHTMLGeneration = htmlRefreshGeneration
        lastCommittedHTMLTime = time
        lastCommittedHTMLCanvasSize = canvasSize
        lastHTMLRefreshUptime = ProcessInfo.processInfo.systemUptime
        htmlOverlayRefreshCount += 1
        htmlOverlaySyncCacheHitCount += 1
        markCompositingDirty()
        needsDrawableRedraw = true
        if allowPausedDraw, !isPlaying {
            requestPausedDraw(in: view)
        }
    }

    private func currentHTMLCanvasSize(for view: MTKView) -> CGSize {
        compositor?.logicalOutputSize ?? (lastSourceSize.width > 0 ? lastSourceSize : view.drawableSize)
    }

    /// Synchronously resolves all active HTML overlay frames from the rasterizer's lock-guarded
    /// cache when every active segment is already cached, avoiding `async` hops, `Task` allocation,
    /// and 30fps throttle lag during live playback and scrubbing.
    private func tryApplyCachedHTMLOverlaysSynchronously(
        at time: TimeInterval,
        canvasSize: CGSize,
        in view: MTKView,
        allowPausedDraw: Bool
    ) -> Bool {
        guard let rasterizer = htmlFrameRasterizer,
              canvasSize.width > 0,
              canvasSize.height > 0 else {
            return false
        }

        let htmlOutputScale = compositor?.layout.effectiveScale ?? lastOutputScale
        var resolved: [CachedHTMLOverlayFrame] = []

        for seg in htmlOverlayEffects where seg.contains(time) {
            guard case .htmlOverlay(let payload) = seg.payload else { continue }
            let localTime = max(0, time - seg.startTime)
            let duration = max(0.01, seg.duration)
            guard let cachedImage = rasterizer.cachedFrame(
                payload: payload,
                localTime: localTime,
                duration: duration,
                canvasSize: canvasSize,
                outputScale: htmlOutputScale
            ) else {
                return false
            }
            resolved.append(CachedHTMLOverlayFrame(id: seg.id, image: cachedImage, rect: payload.rect))
        }

        guard !resolved.isEmpty else { return false }

        let wasInFlight = isHTMLRefreshInFlight
        cancelHTMLRefreshTasks(clearCommittedKey: false, bumpGeneration: wasInFlight)
        commitHTMLOverlayCacheHit(
            resolved,
            at: time,
            canvasSize: canvasSize,
            in: view,
            allowPausedDraw: allowPausedDraw
        )
        return true
    }

    /// Schedules an HTML overlay rasterization pass. Checks the synchronous lock-guarded cache
    /// fast path first so cached frames update immediately on the hot render path without async
    /// hops or throttle lag; falls back to a 30fps-throttled async refresh on cache miss,
    /// coalescing edits or seeks that arrive while a snapshot is in flight or throttled.
    private func scheduleHTMLOverlayRefreshIfNeeded(
        at time: TimeInterval,
        in view: MTKView,
        allowPausedDraw: Bool = true
    ) {
        if idleView == nil {
            idleView = view
        }
        guard htmlFrameRasterizer != nil else { return }

        let hasActiveSegment = htmlOverlayEffects.contains { $0.contains(time) }
        if !hasActiveSegment {
            if isHTMLRefreshInFlight {
                htmlRefreshGeneration &+= 1
            }
            needsTrailingHTMLRefresh = false
            pendingHTMLRefreshTime = nil
            htmlThrottleTimerTask?.cancel()
            htmlThrottleTimerTask = nil
            clearCommittedHTMLSnapshotKey()
            if !cachedHTMLOverlays.isEmpty {
                cachedHTMLOverlays.removeAll()
                markCompositingDirty()
            }
            return
        }

        let currentCanvasSize = currentHTMLCanvasSize(for: view)
        if !isHTMLRefreshInFlight,
           !needsTrailingHTMLRefresh,
           lastCommittedHTMLGeneration == htmlRefreshGeneration,
           lastCommittedHTMLTime.map({ abs(time - $0) <= 1e-4 }) == true,
           lastCommittedHTMLCanvasSize == currentCanvasSize {
            return
        }

        if tryApplyCachedHTMLOverlaysSynchronously(
            at: time,
            canvasSize: currentCanvasSize,
            in: view,
            allowPausedDraw: allowPausedDraw
        ) {
            return
        }

        if isHTMLRefreshInFlight {
            let timeChanged = !inFlightHTMLTime.isFinite || abs(time - inFlightHTMLTime) > 1e-4
            let generationChanged = htmlRefreshGeneration != inFlightHTMLGeneration
            let canvasSizeChanged = inFlightHTMLCanvasSize != currentCanvasSize
            if timeChanged || generationChanged || canvasSizeChanged {
                needsTrailingHTMLRefresh = true
                pendingHTMLRefreshTime = time
            }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastHTMLRefreshUptime
        if elapsed < htmlRefreshMinInterval {
            needsTrailingHTMLRefresh = true
            pendingHTMLRefreshTime = time
            if htmlThrottleTimerTask == nil {
                let remaining = max(0.001, htmlRefreshMinInterval - elapsed)
                htmlThrottleTimerTask = Task { @MainActor [weak self, weak view] in
                    try? await Task.sleep(for: .seconds(remaining))
                    guard let self, !Task.isCancelled else { return }
                    self.htmlThrottleTimerTask = nil
                    guard !self.isHTMLRefreshInFlight, self.needsTrailingHTMLRefresh else { return }
                    let followUpTime = self.pendingHTMLRefreshTime ?? self.lastFrameTime
                    self.needsTrailingHTMLRefresh = false
                    self.pendingHTMLRefreshTime = nil
                    if let targetView = view ?? self.idleView {
                        self.startHTMLOverlayRefresh(at: followUpTime, in: targetView)
                    }
                }
            }
            return
        }

        needsTrailingHTMLRefresh = false
        pendingHTMLRefreshTime = nil
        startHTMLOverlayRefresh(at: time, in: view)
    }

    private func startHTMLOverlayRefresh(at time: TimeInterval, in view: MTKView) {
        htmlThrottleTimerTask?.cancel()
        htmlThrottleTimerTask = nil

        guard let rasterizer = htmlFrameRasterizer else { return }

        let activeSegments = htmlOverlayEffects.filter { $0.contains(time) }
        if activeSegments.isEmpty {
            clearCommittedHTMLSnapshotKey()
            if !cachedHTMLOverlays.isEmpty {
                cachedHTMLOverlays.removeAll()
                markCompositingDirty()
                needsDrawableRedraw = true
                if !isPlaying {
                    requestPausedDraw(in: view)
                }
            }
            return
        }

        let canvasSize = currentHTMLCanvasSize(for: view)
        guard canvasSize.width > 0, canvasSize.height > 0 else {
            return
        }
        let htmlOutputScale = compositor?.layout.effectiveScale ?? lastOutputScale

        struct HTMLRenderWorkItem: Sendable {
            let index: Int
            let id: UUID
            let payload: HTMLOverlayPayload
            let localTime: TimeInterval
            let duration: TimeInterval
        }

        var syncResolved: [(Int, CachedHTMLOverlayFrame)] = []
        var asyncMisses: [HTMLRenderWorkItem] = []
        for (index, seg) in activeSegments.enumerated() {
            guard case .htmlOverlay(let payload) = seg.payload else { continue }
            let localTime = max(0, time - seg.startTime)
            let duration = max(0.01, seg.duration)
            if let cachedImage = rasterizer.cachedFrame(
                payload: payload,
                localTime: localTime,
                duration: duration,
                canvasSize: canvasSize,
                outputScale: htmlOutputScale
            ) {
                syncResolved.append((index, CachedHTMLOverlayFrame(id: seg.id, image: cachedImage, rect: payload.rect)))
            } else {
                asyncMisses.append(HTMLRenderWorkItem(
                    index: index,
                    id: seg.id,
                    payload: payload,
                    localTime: localTime,
                    duration: duration
                ))
            }
        }

        if asyncMisses.isEmpty {
            commitHTMLOverlayCacheHit(
                syncResolved.map(\.1),
                at: time,
                canvasSize: canvasSize,
                in: view,
                allowPausedDraw: true
            )
            return
        }

        lastHTMLRefreshUptime = ProcessInfo.processInfo.systemUptime
        isHTMLRefreshInFlight = true
        let generation = htmlRefreshGeneration
        inFlightHTMLGeneration = generation
        inFlightHTMLTime = time
        inFlightHTMLCanvasSize = canvasSize
        let preResolved = syncResolved

        htmlRefreshTask = Task { @MainActor [weak self, weak view] in
            var indexedResults = preResolved
            indexedResults.reserveCapacity(preResolved.count + asyncMisses.count)

            if asyncMisses.count == 1, let item = asyncMisses.first {
                if !Task.isCancelled,
                   let image = try? await rasterizer.renderFrame(
                       payload: item.payload,
                       localTime: item.localTime,
                       duration: item.duration,
                       canvasSize: canvasSize,
                       outputScale: htmlOutputScale
                   ) {
                    indexedResults.append((item.index, CachedHTMLOverlayFrame(id: item.id, image: image, rect: item.payload.rect)))
                }
            } else {
                await withTaskGroup(of: (Int, CachedHTMLOverlayFrame?).self) { group in
                    for item in asyncMisses {
                        group.addTask {
                            guard !Task.isCancelled else { return (item.index, nil) }
                            guard let image = try? await rasterizer.renderFrame(
                                payload: item.payload,
                                localTime: item.localTime,
                                duration: item.duration,
                                canvasSize: canvasSize,
                                outputScale: htmlOutputScale
                            ) else {
                                return (item.index, nil)
                            }
                            return (item.index, CachedHTMLOverlayFrame(id: item.id, image: image, rect: item.payload.rect))
                        }
                    }
                    for await (idx, frame) in group {
                        if let frame {
                            indexedResults.append((idx, frame))
                        }
                    }
                }
            }
            indexedResults.sort { $0.0 < $1.0 }
            let rendered = indexedResults.map(\.1)

            guard let self, !Task.isCancelled else { return }
            self.isHTMLRefreshInFlight = false
            self.inFlightHTMLTime = .nan
            self.inFlightHTMLCanvasSize = .zero
            self.htmlRefreshTask = nil

            if self.htmlRefreshGeneration == generation {
                self.cachedHTMLOverlays = rendered
                self.lastCommittedHTMLGeneration = generation
                self.lastCommittedHTMLTime = time
                self.lastCommittedHTMLCanvasSize = canvasSize
                self.htmlOverlayRefreshCount += 1
                self.markCompositingDirty()
                self.needsDrawableRedraw = true
                if let targetView = view ?? self.idleView, !self.isPlaying {
                    self.requestPausedDraw(in: targetView)
                }
            }

            if self.needsTrailingHTMLRefresh {
                let followUpTime = self.pendingHTMLRefreshTime ?? self.lastFrameTime
                self.needsTrailingHTMLRefresh = false
                self.pendingHTMLRefreshTime = nil
                if let targetView = view ?? self.idleView {
                    self.startHTMLOverlayRefresh(at: followUpTime, in: targetView)
                }
            }
        }
    }

    /// Updates `MTKView.preferredFramesPerSecond` to match the video's nominal frame rate
    /// (up to 60fps, or 60fps when smooth cursor/zoom/effect overlays are active).
    func updatePreferredFrameRate(nominalFrameRate: Double, in view: MTKView) {
        self.nominalFrameRate = nominalFrameRate
        let targetFPS = Self.preferredPreviewFrameRate(
            nominalFrameRate: nominalFrameRate,
            hasTimeVaryingOverlays: hasTimeVaryingOverlays
        )
        if view.preferredFramesPerSecond != targetFPS {
            view.preferredFramesPerSecond = targetFPS
        }
    }

    /// Synchronizes `MTKView` pause/event-driven mode with playback and seek state.
    func syncPlaybackState(isPlaying: Bool, didSeek: Bool, settingsChanged: Bool, in view: MTKView) {
        self.isPlaying = isPlaying
        self.idleView = view
        let targetFPS = Self.preferredPreviewFrameRate(
            nominalFrameRate: nominalFrameRate,
            hasTimeVaryingOverlays: hasTimeVaryingOverlays
        )
        if view.preferredFramesPerSecond != targetFPS {
            view.preferredFramesPerSecond = targetFPS
        }
        let scaleChanged = syncCompositorScaleIfNeeded(for: view.drawableSize)
        let effectiveSettingsChanged = settingsChanged || scaleChanged

        if isPlaying {
            pendingFrameTicks = 0
            cachedRasterizedFrame = nil
            setContinuousRendering(true, in: view)
            return
        }

        if effectiveSettingsChanged {
            needsDrawableRedraw = true
        }

        if didSeek || !hasRenderedInitialFrame {
            let currentTime = player.currentTime()
            let resolvedTime = Self.resolvedTimeSeconds(currentTime, fallback: nil)
            let timeChanged = resolvedTime.map { abs($0 - lastFrameTime) > 1e-4 } ?? false
            if didSeek, let resolvedTime {
                lastFrameTime = resolvedTime
                if timeChanged, !htmlOverlayEffects.isEmpty {
                    scheduleHTMLOverlayRefreshIfNeeded(at: resolvedTime, in: view, allowPausedDraw: false)
                }
            }

            if videoOutput.hasNewPixelBuffer(forItemTime: currentTime) {
                pendingFrameTicks = 0
                setContinuousRendering(false, in: view)
                requestPausedDraw(in: view)
                return
            }

            if pendingFrameTicks == 0 {
                setContinuousRendering(false, in: view)
            }

            let needsOverlaySeekRedraw = didSeek && lastRawFrame != nil && hasTimeVaryingOverlays && timeChanged
            if needsOverlaySeekRedraw {
                markCompositingDirty()
                needsDrawableRedraw = true
            }

            if (effectiveSettingsChanged || needsOverlaySeekRedraw), lastRawFrame != nil, pendingFrameTicks == 0 {
                requestPausedDraw(in: view)
            }
            return
        }

        if pendingFrameTicks == 0 {
            setContinuousRendering(false, in: view)
        }
        if effectiveSettingsChanged {
            view.setNeedsDisplay(view.bounds)
        }
    }

    private func requestPausedDraw(in view: MTKView) {
        if view.window?.isVisible == true {
            view.setNeedsDisplay(view.bounds)
        } else if view.drawableSize.width > 0, view.drawableSize.height > 0 {
            view.draw()
            if !isPlaying, view.isPaused, !isMediaNotificationArmed {
                armMediaDataNotification(for: view)
            }
        } else {
            view.setNeedsDisplay(view.bounds)
        }
    }

    private func wakeBrieflyForPendingFrame(in view: MTKView) {
        pendingFrameTicks = max(pendingFrameTicks, 4)
        setContinuousRendering(true, in: view)
    }

    private func armMediaDataNotification(for view: MTKView) {
        idleView = view
        isMediaNotificationArmed = true
        videoOutput.requestNotificationOfMediaDataChange(withAdvanceInterval: 0)
    }

    private func setContinuousRendering(_ continuous: Bool, in view: MTKView) {
        let shouldPause = !continuous
        if shouldPause {
            armMediaDataNotification(for: view)
        }
        if view.isPaused != shouldPause {
            view.isPaused = shouldPause
        }
        if view.enableSetNeedsDisplay != shouldPause {
            view.enableSetNeedsDisplay = shouldPause
        }
    }

    private func finishPausedPollTick(in view: MTKView, receivedNewFrame: Bool) {
        guard !isPlaying else { return }
        if view.isPaused {
            if receivedNewFrame || !hasRenderedInitialFrame || !isMediaNotificationArmed {
                armMediaDataNotification(for: view)
            }
            return
        }
        if receivedNewFrame {
            pendingFrameTicks = 0
            setContinuousRendering(false, in: view)
            return
        }
        if pendingFrameTicks > 0 {
            pendingFrameTicks -= 1
        }
        if pendingFrameTicks == 0 {
            setContinuousRendering(false, in: view)
        }
    }

    /// `sourceFPS` sets how far back the previous frame lies when measuring movement.
    @discardableResult
    func updateMotionBlur(_ level: MotionBlurLevel, sourceFPS: Double) -> Bool {
        guard level != motionBlur || sourceFPS != self.sourceFPS else { return false }
        motionBlur = level
        self.sourceFPS = sourceFPS
        markCompositingDirty()
        return true
    }

    @discardableResult
    func updateCameraOverlay(_ style: CameraOverlayStyle) -> Bool {
        guard style != cameraOverlay else { return false }
        cameraOverlay = style
        markCompositingDirty()
        return true
    }

    private func updateRevisionedOverlay<Timeline: Equatable, Element, Style: Equatable>(
        timeline: Timeline,
        elements: KeyPath<Timeline, [Element]>,
        storedTimeline: inout Timeline,
        lastRevision: inout UInt64?,
        revision: UInt64?,
        style: Style,
        storedStyle: inout Style
    ) -> Bool {
        let styleChanged = style != storedStyle
        if let revision, lastRevision == revision {
            guard styleChanged else { return false }
            storedStyle = style
            markCompositingDirty()
            return true
        }
        let timelineChanged = !Self.sameArrayStorage(timeline[keyPath: elements], storedTimeline[keyPath: elements])
            && timeline != storedTimeline
        lastRevision = revision
        guard timelineChanged || styleChanged else { return false }
        if timelineChanged {
            storedTimeline = timeline
        }
        storedStyle = style
        markCompositingDirty()
        return true
    }

    @discardableResult
    func updateKeystrokes(
        timeline: KeystrokeTimeline,
        style: KeystrokeOverlayStyle,
        revision: UInt64? = nil
    ) -> Bool {
        updateRevisionedOverlay(
            timeline: timeline,
            elements: \.events,
            storedTimeline: &keystrokeTimeline,
            lastRevision: &lastKeystrokeTimelineRevision,
            revision: revision,
            style: style,
            storedStyle: &keystrokeOverlay
        )
    }

    @discardableResult
    func updateCaptions(
        timeline: CaptionTimeline,
        style: CaptionStyle,
        revision: UInt64? = nil
    ) -> Bool {
        updateRevisionedOverlay(
            timeline: timeline,
            elements: \.cues,
            storedTimeline: &captionTimeline,
            lastRevision: &lastCaptionTimelineRevision,
            revision: revision,
            style: style,
            storedStyle: &captionStyle
        )
    }

    internal func activeCaptionText(at time: TimeInterval) -> String? {
        captionTimeline.activeCue(at: time)?.text
    }

    // MARK: - Frame rendering

    /// Click squeeze and idle fade are baked into the image; `nil` when the cursor is hidden.
    private func cursor(at time: TimeInterval) -> (image: CIImage, hotspot: CGPoint?)? {
        if let cursorSpriteBank, let cursorOverlayProvider {
            return cursorOverlayProvider.styledCursor(at: time, sprites: cursorSpriteBank)
                .map { ($0.image, $0.hotspot) }
        }
        guard let cursorCIImage else { return nil }
        guard let cursorOverlayProvider else { return (cursorCIImage, nil) }
        return cursorOverlayProvider.styledCursor(cursorCIImage, at: time).map { ($0, nil) }
    }

    private func pullCameraFrame() {
        guard let camera else { return }
        let time = camera.player.currentTime()
        guard camera.output.hasNewPixelBuffer(forItemTime: time),
              let pixelBuffer = camera.output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
        else { return }
        lastCameraFrame = CIImage(cvPixelBuffer: pixelBuffer)
        if cameraOverlay.enabled { markCompositingDirty() }
    }

    /// Core rendering work — pulls a pixel buffer, composites it, and blits it to the drawable.
    /// Must be called on the main thread.
    private func renderFrame(in view: MTKView) {
        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else {
            skippedDrawCount += 1
            finishPausedPollTick(in: view, receivedNewFrame: false)
            return
        }

        syncCompositorScaleIfNeeded(for: drawableSize)

        pullCameraFrame()
        let currentTime = player.currentTime()
        let currentTimeSeconds = Self.resolvedTimeSeconds(currentTime, fallback: nil)
        let overlayTime = currentTimeSeconds ?? lastFrameTime
        let keystrokeDisplay = keystrokeOverlay.enabled
            ? keystrokeTimeline.activeDisplay(at: overlayTime, shortcutsOnly: keystrokeOverlay.shortcutsOnly)
            : nil
        if keystrokeDisplay != lastKeystrokeDisplay {
            lastKeystrokeDisplay = keystrokeDisplay
            markCompositingDirty()
        }
        let captionText = captionStyle.enabled ? captionTimeline.activeCue(at: overlayTime)?.text : nil
        if captionText != lastCaptionText {
            lastCaptionText = captionText
            markCompositingDirty()
        }

        var gotNewPixelBuffer = false
        if videoOutput.hasNewPixelBuffer(forItemTime: currentTime) {
            var displayTime = CMTime.invalid
            if let pixelBuffer = videoOutput.copyPixelBuffer(
                forItemTime: currentTime,
                itemTimeForDisplay: &displayTime
            ) {
                lastRawFrame = CIImage(cvPixelBuffer: pixelBuffer)
                if let resolvedTime = Self.resolvedTimeSeconds(currentTime, fallback: displayTime) {
                    lastFrameTime = resolvedTime
                }
                hasRenderedInitialFrame = true
                gotNewPixelBuffer = true
                needsRecomposite = true
                cachedRasterizedFrame = nil
            }
        } else if let currentTimeSeconds,
                  lastRawFrame != nil,
                  hasTimeVaryingOverlays,
                  abs(currentTimeSeconds - lastFrameTime) > 1e-4 {
            lastFrameTime = currentTimeSeconds
            markCompositingDirty()
        }

        if !htmlOverlayEffects.isEmpty {
            scheduleHTMLOverlayRefreshIfNeeded(at: lastFrameTime, in: view, allowPausedDraw: false)
        }

        let drawableSizeChanged = drawableSize != lastRenderedDrawableSize
        let shouldRender = gotNewPixelBuffer || needsRecomposite || needsDrawableRedraw || drawableSizeChanged

        guard shouldRender, let rawFrame = lastRawFrame else {
            skippedDrawCount += 1
            finishPausedPollTick(in: view, receivedNewFrame: gotNewPixelBuffer)
            return
        }

        guard
            let drawable = view.currentDrawable,
            let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }

        let frameImage: CIImage
        if !needsRecomposite, let cached = cachedRasterizedFrame {
            frameImage = cached
        } else {
            let wasResizeOnly = !isPlaying && !gotNewPixelBuffer && !needsRecomposite && drawableSizeChanged
            let reuseOverlayLookups = abs(lastFrameTime - overlayTime) <= 1e-6
            let composited = composeFrame(
                rawFrame,
                at: lastFrameTime,
                precomputedKeystroke: reuseOverlayLookups ? .some(keystrokeDisplay) : nil,
                precomputedCaption: reuseOverlayLookups ? .some(captionText) : nil
            )
            recompositeCount += 1
            needsRecomposite = false

            if wasResizeOnly,
               let rasterized = rasterizeToTexture(composited, commandBuffer: commandBuffer) {
                cachedRasterizedFrame = rasterized
                frameImage = rasterized
            } else {
                frameImage = composited
            }
        }

        let src = frameImage.extent
        let dst = CGRect(origin: .zero, size: drawableSize)

        guard src.width > 0, src.height > 0 else {
            commandBuffer.commit()
            finishPausedPollTick(in: view, receivedNewFrame: gotNewPixelBuffer)
            return
        }

        let scale = min(dst.width / src.width, dst.height / src.height)
        let scaledW = src.width  * scale
        let scaledH = src.height * scale
        let tx = dst.midX - scaledW / 2 - src.origin.x * scale
        let ty = dst.midY - scaledH / 2 - src.origin.y * scale

        let aspectFit = frameImage
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: tx, y: ty))

        let texture = drawable.texture
        ciContext.render(
            aspectFit,
            to: texture,
            commandBuffer: commandBuffer,
            bounds: dst,
            colorSpace: Self.deviceRGBColorSpace
        )
        onRenderedTextureForTesting?(texture, commandBuffer)

        commandBuffer.present(drawable)
        commandBuffer.commit()

        needsDrawableRedraw = false
        lastRenderedDrawableSize = drawableSize
        renderedFrameCount += 1

        finishPausedPollTick(in: view, receivedNewFrame: gotNewPixelBuffer)
    }

    private func composeFrame(
        _ raw: CIImage,
        at time: TimeInterval,
        precomputedKeystroke: ActiveKeystrokeDisplay?? = nil,
        precomputedCaption: String?? = nil
    ) -> CIImage {
        let orientedRaw = videoPreferredTransformIsIdentity
            ? raw
            : Self.orientRawFrame(raw, preferredTransform: videoPreferredTransform)
        guard let comp = compositor else { return orientedRaw }

        var cursorPos: CGPoint? = nil
        if let timeline = cursorTimeline {
            let pos = timeline.position(at: time)
            cursorPos = CGPoint(x: pos.x, y: pos.y)
        }

        let zoomTransform: FrameTransform
        var blurParams = MotionBlurParameters.none
        if let interp = zoomInterpolator {
            let cursorTuple = cursorPos.map { (x: Double($0.x), y: Double($0.y)) }
            zoomTransform = interp.transform(at: time, cursorPosition: cursorTuple)
            if motionBlur != .off {
                let prevTime = max(0, time - 1.0 / max(1, sourceFPS))
                let prevCursor = cursorTimeline?.position(at: prevTime)
                blurParams = .compute(
                    from: interp.transform(at: prevTime, cursorPosition: prevCursor.map { (x: $0.x, y: $0.y) }),
                    to: zoomTransform,
                    frameSize: zoomFrameSize,
                    level: motionBlur
                )
            }
        } else {
            zoomTransform = .identity
        }

        let resolvedCursor = cursor(at: time)

        let clickRipple: CIImage? = (cursorSpriteBank?.targetHeight ?? cursorCIImage?.extent.height).flatMap { height in
            guard let provider = cursorOverlayProvider else { return nil }
            if provider.styleConfig.clickRippleRadius > 0 {
                return provider.rippleImage(at: time)
            }
            return provider.rippleImage(at: time, fullRadius: height * 1.3)
        }

        let activeCue: SubtitleCue? = subtitleStyle.enabled
            ? subtitleIndex.cue(at: time, cursor: &subtitleCursor)
            : nil

        let overlays = cachedHTMLOverlayTuples
        let keystrokeDisplay: ActiveKeystrokeDisplay?
        if let precomputedKeystroke {
            keystrokeDisplay = precomputedKeystroke
        } else {
            keystrokeDisplay = keystrokeOverlay.enabled
                ? keystrokeTimeline.activeDisplay(at: time, shortcutsOnly: keystrokeOverlay.shortcutsOnly)
                : nil
        }
        let captionText: String?
        if let precomputedCaption {
            captionText = precomputedCaption
        } else {
            captionText = captionStyle.enabled ? captionTimeline.activeCue(at: time)?.text : nil
        }

        return comp.compose(
            frame: orientedRaw,
            zoomTransform: zoomTransform,
            cursorPosition: cursorPos,
            cursorImage: resolvedCursor?.image,
            cursorHotspot: resolvedCursor?.hotspot,
            clickRipple: clickRipple,
            time: time,
            partitionedEffects: partitionedEffects,
            motionBlur: blurParams,
            cameraFrame: lastCameraFrame,
            cameraOverlay: cameraOverlay,
            keystrokeDisplay: keystrokeDisplay,
            keystrokeStyle: keystrokeOverlay,
            captionText: captionText,
            captionStyle: captionStyle,
            subtitleCue: activeCue,
            subtitleStyle: subtitleStyle,
            htmlOverlays: overlays
        )
    }

    private func rasterizeToTexture(
        _ image: CIImage,
        commandBuffer: MTLCommandBuffer
    ) -> CIImage? {
        let extent = image.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else { return nil }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }

        let normalized = (extent.origin.x != 0 || extent.origin.y != 0)
            ? image.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            : image
        let targetBounds = CGRect(x: 0, y: 0, width: width, height: height)
        ciContext.render(
            normalized,
            to: texture,
            commandBuffer: commandBuffer,
            bounds: targetBounds,
            colorSpace: Self.deviceRGBColorSpace
        )
        return CIImage(mtlTexture: texture, options: [.colorSpace: Self.deviceRGBColorSpace])
    }
}

extension MetalPreviewRenderer: AVPlayerItemOutputPullDelegate {
    nonisolated func outputMediaDataWillChange(_ sender: AVPlayerItemOutput) {
        MainActor.assumeIsolated {
            isMediaNotificationArmed = false
            guard let view = idleView, view.delegate === self else { return }
            guard !isPlaying else { return }

            if videoOutput.hasNewPixelBuffer(forItemTime: player.currentTime()),
               view.drawableSize.width > 0, view.drawableSize.height > 0 {
                requestPausedDraw(in: view)
            } else {
                wakeBrieflyForPendingFrame(in: view)
            }
        }
    }
}

// MARK: - MTKViewDelegate

extension MetalPreviewRenderer: MTKViewDelegate {

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        MainActor.assumeIsolated {
            syncCompositorScaleIfNeeded(for: size)
            needsDrawableRedraw = true
            if !hasRenderedInitialFrame {
                armMediaDataNotification(for: view)
            }
            if view.isPaused {
                view.setNeedsDisplay(view.bounds)
            }
        }
    }

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated {
            renderFrame(in: view)
        }
    }
}
