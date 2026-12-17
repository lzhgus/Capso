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

    // MARK: - Playback sources

    private let player: AVPlayer
    private let videoOutput: AVPlayerItemVideoOutput

    // MARK: - Compositing state (mutated only on MainActor)

    private var compositor: FrameCompositor?
    private var lastSourceSize: CGSize = .zero
    private var lastBackgroundStyle: EditorKit.BackgroundStyle?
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
    /// Last composited frame — displayed when paused and settings haven't changed.
    private var lastCompositedFrame: CIImage?
    /// Set to true when compositor/zoom/cursor settings change, forcing a re-composite of lastRawFrame.
    private var needsRecomposite = false

    /// Playback / frame-delivery state so `MTKView` can pause completely when idle.
    private var isPlaying = false
    private var hasRenderedInitialFrame = false
    private weak var idleView: MTKView?
    /// Bounded countdown of ticks to stay unpaused while waiting for initial or post-seek video frames.
    private var pendingFrameTicks = 60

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

    /// Creates (or recreates) the `FrameCompositor` when source size or background changes.
    @discardableResult
    func updateCompositor(sourceSize: CGSize, backgroundStyle: EditorKit.BackgroundStyle) -> Bool {
        if compositor != nil, lastSourceSize == sourceSize, lastBackgroundStyle == backgroundStyle {
            return false
        }
        lastSourceSize = sourceSize
        lastBackgroundStyle = backgroundStyle
        compositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: backgroundStyle,
            outputScale: 1.0
        )
        needsRecomposite = true
        return true
    }

    /// Rebuilds the zoom interpolator when segments or frame size change.
    @discardableResult
    func updateZoom(segments: [ZoomSegment], frameSize: CGSize) -> Bool {
        if zoomFrameSize == frameSize, Self.zoomSegmentsEqual(zoomSegments, segments) {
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
        needsRecomposite = true
    }

    @discardableResult
    func updateEffects(_ effects: [RecordingEffectSegment]) -> Bool {
        let nextBlurEffects = effects.filter { $0.kind == .blur }
        if blurEffects == nextBlurEffects {
            return false
        }
        blurEffects = nextBlurEffects
        needsRecomposite = true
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
        needsRecomposite = true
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
        needsRecomposite = true
        return true
    }

    /// Synchronizes `MTKView` pause/event-driven mode with playback and seek state.
    func syncPlaybackState(isPlaying: Bool, didSeek: Bool, settingsChanged: Bool, in view: MTKView) {
        self.isPlaying = isPlaying
        if isPlaying {
            pendingFrameTicks = 0
            setContinuousRendering(true, in: view)
            return
        }

        if didSeek {
            resumeFramePolling(in: view)
            return
        }

        if !hasRenderedInitialFrame && pendingFrameTicks > 0 {
            setContinuousRendering(true, in: view)
            return
        }

        if pendingFrameTicks == 0 {
            setContinuousRendering(false, in: view)
        }
        if settingsChanged {
            view.setNeedsDisplay(view.bounds)
        }
    }

    private func resumeFramePolling(in view: MTKView) {
        pendingFrameTicks = max(pendingFrameTicks, 15)
        setContinuousRendering(true, in: view)
    }

    private func setContinuousRendering(_ continuous: Bool, in view: MTKView) {
        let shouldPause = !continuous
        if view.isPaused != shouldPause {
            idleView = shouldPause ? view : nil
            if shouldPause {
                // Arm the one-shot wakeup before stopping, even if the frame is still decoding.
                videoOutput.requestNotificationOfMediaDataChange(withAdvanceInterval: 0)
            }
            view.isPaused = shouldPause
        }
        if view.enableSetNeedsDisplay != shouldPause {
            view.enableSetNeedsDisplay = shouldPause
        }
    }

    private static func zoomSegmentsEqual(_ lhs: [ZoomSegment], _ rhs: [ZoomSegment]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.id != b.id ||
                a.startTime != b.startTime ||
                a.endTime != b.endTime ||
                a.zoomLevel != b.zoomLevel ||
                a.focusMode != b.focusMode ||
                a.source != b.source {
                return false
            }
        }
        return true
    }

    // MARK: - Frame rendering

    /// Core rendering work — pulls a pixel buffer, composites it, and blits it to the drawable.
    /// Must be called on the main thread.
    private func renderFrame(in view: MTKView) {
        // 1. Obtain a drawable. Bail early if Metal isn't ready.
        guard
            let drawable = view.currentDrawable,
            let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }

        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }

        // 2. Pull a fresh CVPixelBuffer from the video output, if one is available.
        let currentTime = player.currentTime()
        var rawFrame: CIImage?

        var gotNewPixelBuffer = false
        if videoOutput.hasNewPixelBuffer(forItemTime: currentTime),
           let pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: currentTime, itemTimeForDisplay: nil) {
            rawFrame = CIImage(cvPixelBuffer: pixelBuffer)
            lastRawFrame = rawFrame
            hasRenderedInitialFrame = true
            gotNewPixelBuffer = true
            needsRecomposite = true // new frame always needs compositing
        } else if needsRecomposite {
            // Settings changed while paused — re-composite from cached raw frame
            rawFrame = lastRawFrame
        }

        let frameImage: CIImage
        if let raw = rawFrame {
            // Composite via FrameCompositor
            if let comp = compositor {
                let time = currentTime.seconds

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

                // Cursor image with click squeeze and idle fade applied
                let scaledCursor: CIImage? = cursorCIImage.flatMap { cursorImg in
                    cursorOverlayProvider.map { $0.styledCursor(cursorImg, at: time) } ?? cursorImg
                }

                frameImage = comp.compose(
                    frame: raw,
                    zoomTransform: zoomTransform,
                    cursorPosition: cursorPos,
                    cursorImage: scaledCursor,
                    clickRipple: cursorCIImage.flatMap { cursorOverlayProvider?.rippleImage(at: time, fullRadius: $0.extent.height * 1.3) },
                    blurEffects: blurEffects,
                    time: time
                )
            } else {
                frameImage = raw
            }

            lastCompositedFrame = frameImage
            needsRecomposite = false
        } else if let cached = lastCompositedFrame {
            // Nothing changed — reuse last composited frame
            frameImage = cached
        } else {
            // Nothing to show yet
            commandBuffer.commit()
            if !isPlaying && !view.isPaused {
                if pendingFrameTicks > 0 {
                    pendingFrameTicks -= 1
                }
                if pendingFrameTicks == 0 {
                    setContinuousRendering(false, in: view)
                }
            }
            return
        }

        // 4. Aspect-fit the composited image into the drawable bounds.
        let src = frameImage.extent
        let dst = CGRect(origin: .zero, size: drawableSize)

        guard src.width > 0, src.height > 0 else {
            commandBuffer.commit()
            return
        }

        let scale = min(dst.width / src.width, dst.height / src.height)
        let scaledW = src.width  * scale
        let scaledH = src.height * scale
        let tx = dst.midX - scaledW / 2
        let ty = dst.midY - scaledH / 2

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

        commandBuffer.present(drawable)
        commandBuffer.commit()

        // Once paused and our target frame has landed (or safety budget exhausted),
        // switch back to event-driven mode so idle preview uses 0% GPU.
        if !isPlaying && !view.isPaused {
            if gotNewPixelBuffer {
                pendingFrameTicks = 0
                setContinuousRendering(false, in: view)
            } else if pendingFrameTicks > 0 {
                pendingFrameTicks -= 1
                if pendingFrameTicks == 0 {
                    setContinuousRendering(false, in: view)
                }
            } else {
                setContinuousRendering(false, in: view)
            }
        }
    }
}

extension MetalPreviewRenderer: AVPlayerItemOutputPullDelegate {
    nonisolated func outputMediaDataWillChange(_ sender: AVPlayerItemOutput) {
        MainActor.assumeIsolated {
            guard let view = idleView, view.delegate === self else { return }
            resumeFramePolling(in: view)
        }
    }
}

// MARK: - MTKViewDelegate

extension MetalPreviewRenderer: MTKViewDelegate {

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Redraw when resizing while paused in event-driven mode.
        MainActor.assumeIsolated {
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
