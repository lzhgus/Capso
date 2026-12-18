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
///   `AVPlayerItemVideoOutput → CVPixelBuffer → CIImage → FrameCompositor → CIContext → MTKView drawable`
///
/// Because `MTKViewDelegate` methods are `nonisolated` protocol requirements but MTKView
/// always calls `draw(in:)` on the main thread, we use `MainActor.assumeIsolated` inside
/// that method to safely access `@MainActor`-isolated state without a suspension point.
@MainActor
final class MetalPreviewRenderer: NSObject {

    // MARK: - Metal / CI infrastructure

    private static let deviceRGBColorSpace = CGColorSpaceCreateDeviceRGB()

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

    // MARK: - Compositing state (mutated only on MainActor)

    private var compositor: FrameCompositor?
    private var lastSourceSize: CGSize = .zero
    private var lastBackgroundStyle: EditorKit.BackgroundStyle?
    private var lastOutputScale: CGFloat = 1.0
    private var currentDrawableSize: CGSize = .zero
    private var zoomInterpolator: ZoomInterpolator?
    private var zoomSegments: [ZoomSegment] = []
    private var zoomFrameSize: CGSize = .zero
    private var blurEffects: [RecordingEffectSegment] = []
    private var cursorTimeline: SmoothedCursorTimeline?
    private var cursorTimelineRevision: Int = -1
    private var cursorCIImage: CIImage?
    private var cursorOverlayProvider: CursorOverlayProvider?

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
    var currentOutputScale: CGFloat { lastOutputScale }
    var currentCompositorOutputSize: CGSize? { compositor?.outputSize }
    var debugLastFrameTime: TimeInterval { lastFrameTime }

    private var hasTimeVaryingOverlays: Bool {
        cursorTimeline != nil || zoomInterpolator != nil || !blurEffects.isEmpty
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

    // MARK: - Init

    /// Returns `nil` when no Metal device is available (e.g., CI simulator).
    init?(player: AVPlayer, videoOutput: AVPlayerItemVideoOutput) {
        guard
            let device = MTLCreateSystemDefaultDevice(),
            let commandQueue = device.makeCommandQueue()
        else { return nil }

        self.device = device
        self.commandQueue = commandQueue
        self.player = player
        self.videoOutput = videoOutput

        // GPU-backed CIContext — shares the same Metal device as the MTKView so we can
        // render directly into the drawable texture without any extra copy.
        self.ciContext = CIContext(
            mtlDevice: device,
            options: [.workingColorSpace: Self.deviceRGBColorSpace]
        )
        super.init()
        videoOutput.setDelegate(self, queue: .main)
    }

    // MARK: - Public API

    /// Creates (or recreates) the `FrameCompositor` when source size, background, or
    /// quantized drawable preview scale changes.
    @discardableResult
    func updateCompositor(sourceSize: CGSize, backgroundStyle: EditorKit.BackgroundStyle) -> Bool {
        let sizeOrStyleChanged = lastSourceSize != sourceSize || lastBackgroundStyle != backgroundStyle
        lastSourceSize = sourceSize
        lastBackgroundStyle = backgroundStyle

        if let viewSize = idleView?.drawableSize, viewSize.width > 0, viewSize.height > 0 {
            currentDrawableSize = viewSize
        }

        // Wait until a real drawableSize is known before rasterizing masks/shadows,
        // avoiding a throwaway full-4K compositor during initial view construction.
        guard currentDrawableSize.width > 0, currentDrawableSize.height > 0 else {
            if sizeOrStyleChanged {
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
            currentScale: sizeOrStyleChanged ? nil : lastOutputScale
        )
        if !sizeOrStyleChanged, compositor != nil, lastOutputScale == targetScale {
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
            outputScale: outputScale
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
    func updateZoom(segments: [ZoomSegment], frameSize: CGSize) -> Bool {
        if zoomFrameSize == frameSize, zoomSegments == segments {
            return false
        }
        zoomSegments = segments
        zoomFrameSize = frameSize
        rebuildZoomInterpolator()
        return true
    }

    private func rebuildZoomInterpolator() {
        zoomInterpolator = zoomSegments.isEmpty
            ? nil
            : ZoomInterpolator(segments: zoomSegments, frameSize: zoomFrameSize, cursorTimeline: cursorTimeline)
        markCompositingDirty()
    }

    @discardableResult
    func updateEffects(_ effects: [RecordingEffectSegment]) -> Bool {
        let nextBlurEffects = effects.filter { $0.kind == .blur }
        if blurEffects == nextBlurEffects {
            return false
        }
        blurEffects = nextBlurEffects
        markCompositingDirty()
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

    /// Updates the cursor image and click-shrink provider used for cursor rendering.
    @discardableResult
    func updateCursor(image: CIImage?, provider: CursorOverlayProvider?) -> Bool {
        if cursorCIImage === image, cursorOverlayProvider === provider {
            return false
        }
        self.cursorCIImage = image
        self.cursorOverlayProvider = provider
        markCompositingDirty()
        return true
    }

    private func markCompositingDirty() {
        needsRecomposite = true
        cachedRasterizedFrame = nil
    }

    /// Synchronizes `MTKView` pause/event-driven mode with playback and seek state.
    func syncPlaybackState(isPlaying: Bool, didSeek: Bool, settingsChanged: Bool, in view: MTKView) {
        self.isPlaying = isPlaying
        self.idleView = view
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
            }

            if videoOutput.hasNewPixelBuffer(forItemTime: currentTime) {
                pendingFrameTicks = 0
                setContinuousRendering(false, in: view)
                requestPausedDraw(in: view)
                return
            }

            // Preserve any active short wakeup started by `outputMediaDataWillChange`
            // so a trailing `seekRevision` update cannot interrupt it mid-flight.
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

    // MARK: - Frame rendering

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

        // 1. Check for a fresh CVPixelBuffer BEFORE acquiring `view.currentDrawable` so
        //    no-op ticks never block the main thread on CAMetalLayer's drawable semaphore.
        let currentTime = player.currentTime()
        let currentTimeSeconds = Self.resolvedTimeSeconds(currentTime, fallback: nil)
        var gotNewPixelBuffer = false
        if videoOutput.hasNewPixelBuffer(forItemTime: currentTime) {
            var displayTime = CMTime.invalid
            if let pixelBuffer = videoOutput.copyPixelBuffer(
                forItemTime: currentTime,
                itemTimeForDisplay: &displayTime
            ) {
                lastRawFrame = CIImage(cvPixelBuffer: pixelBuffer)
                // Prefer `player.currentTime()` over `displayTime` so VFR static frames
                // (whose PTS can precede playback/seek time by seconds) keep cursor,
                // zoom, and blur overlays aligned with the timeline clock.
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

        let drawableSizeChanged = drawableSize != lastRenderedDrawableSize
        let shouldRender = gotNewPixelBuffer || needsRecomposite || needsDrawableRedraw || drawableSizeChanged

        guard shouldRender, let rawFrame = lastRawFrame else {
            skippedDrawCount += 1
            finishPausedPollTick(in: view, receivedNewFrame: gotNewPixelBuffer)
            return
        }

        // 2. Obtain a drawable only after confirming there is real frame work to present.
        guard
            let drawable = view.currentDrawable,
            let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }

        // 3. Reuse a rasterized GPU texture when resizing while paused with unchanged settings;
        //    otherwise composite directly from `rawFrame` (never reusing a lazy CIImage graph).
        let frameImage: CIImage
        if !needsRecomposite, let cached = cachedRasterizedFrame {
            frameImage = cached
        } else {
            let wasResizeOnly = !isPlaying && !gotNewPixelBuffer && !needsRecomposite && drawableSizeChanged
            let composited = composeFrame(rawFrame, at: lastFrameTime)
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

        // 4. Aspect-fit the composited image into the drawable bounds.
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

        // 5. Render to the Metal drawable texture. Zero-copy path — CIContext writes
        //    directly into the drawable's MTLTexture via the shared command buffer.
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

        // Once paused and our target frame has landed (or safety budget exhausted),
        // switch back to event-driven mode so idle preview uses 0% GPU.
        finishPausedPollTick(in: view, receivedNewFrame: gotNewPixelBuffer)
    }

    private func composeFrame(_ raw: CIImage, at time: TimeInterval) -> CIImage {
        guard let comp = compositor else { return raw }

        var cursorPos: CGPoint? = nil
        if let timeline = cursorTimeline {
            let pos = timeline.position(at: time)
            cursorPos = CGPoint(x: pos.x, y: pos.y)
        }

        let zoomTransform: FrameTransform
        if let interp = zoomInterpolator {
            let cursorTuple = cursorPos.map { (x: Double($0.x), y: Double($0.y)) }
            zoomTransform = interp.transform(at: time, cursorPosition: cursorTuple)
        } else {
            zoomTransform = .identity
        }

        let scaledCursor: CIImage? = cursorCIImage.flatMap { cursorImg in
            cursorOverlayProvider.map { $0.styledCursor(cursorImg, at: time) } ?? cursorImg
        }

        return comp.compose(
            frame: raw,
            zoomTransform: zoomTransform,
            cursorPosition: cursorPos,
            cursorImage: scaledCursor,
            clickRipple: cursorCIImage.flatMap { cursorOverlayProvider?.rippleImage(at: time, fullRadius: $0.extent.height * 1.3) },
            blurEffects: blurEffects,
            time: time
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
        // Redraw when resizing while paused in event-driven mode.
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
        // MTKView calls this on the main thread.
        // MainActor.assumeIsolated lets us access @MainActor state without an async hop.
        MainActor.assumeIsolated {
            renderFrame(in: view)
        }
    }
}
