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

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let ciContext: CIContext

    // MARK: - Playback sources

    private let player: AVPlayer
    private let videoOutput: AVPlayerItemVideoOutput
    private let camera: (player: AVPlayer, output: AVPlayerItemVideoOutput)?

    // MARK: - Compositing state (mutated only on MainActor)

    private var compositor: FrameCompositor?
    private var compositorSize: CGSize = .zero
    private var compositorPixelsPerPoint: CGFloat = 1
    private var compositorStyle: EditorKit.BackgroundStyle?
    private var zoomInterpolator: ZoomInterpolator?
    private var zoomSegments: [ZoomSegment] = []
    private var zoomFrameSize: CGSize = .zero
    private var cuts: [TrimRegion] = []
    private var speedLabels = SpeedLabelTimeline()
    private var annotations: [VideoAnnotation] = []
    private var blurSelection: (UUID, BlurFollowSession)?
    private var blurEffects: [RecordingEffectSegment] = []
    private var cursorTimeline: SmoothedCursorTimeline?
    private var cursorCIImage: CIImage?
    private var cursorSpriteBank: CursorSpriteBank?
    private var cursorOverlayProvider: CursorOverlayProvider?
    private var motionBlur: MotionBlurLevel = .off
    private var sourceFPS: Double = 30
    private var cameraOverlay = CameraOverlayStyle.default
    private var keystrokeTimeline = KeystrokeTimeline(events: [])
    private var keystrokeOverlay = KeystrokeOverlayStyle.default
    private var lastKeystrokeDisplay: ActiveKeystrokeDisplay?
    private var captionTimeline = CaptionTimeline(cues: [])
    private var captionStyle = CaptionStyle.default
    private var lastMotionBlur = MotionBlurParameters.none
    private var lastPointer: PointerFrame?
    private var lastCompositedTime: TimeInterval = 0
    private var lastSampleTime: TimeInterval = 0
    private var lastCaptionText: String?
    /// The newest camera frame, kept for when the camera is paused or has ended.
    private var lastCameraFrame: CIImage?

    /// Last raw (unprocessed) frame — kept so we can re-composite when settings change while paused.
    private weak var displayedItem: AVPlayerItem?
    private var lastRawFrame: CIImage?
    private var displayedSourceTime: TimeInterval?
    /// Last composited frame — displayed when paused and settings haven't changed.
    private var lastCompositedFrame: CIImage?
    /// Set to true when compositor/zoom/cursor settings change, forcing a re-composite of lastRawFrame.
    private var needsRecomposite = false

    // MARK: - Init

    /// Returns `nil` when no Metal device is available (e.g., CI simulator).
    init?(
        player: AVPlayer,
        videoOutput: AVPlayerItemVideoOutput,
        camera: (player: AVPlayer, output: AVPlayerItemVideoOutput)? = nil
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

        // GPU-backed CIContext — shares the same Metal device as the MTKView so we can
        // render directly into the drawable texture without any extra copy.
        self.ciContext = CIContext(
            mtlDevice: device,
            options: [.workingColorSpace: CGColorSpaceCreateDeviceRGB()]
        )
    }

    // MARK: - Public API

    /// Creates (or recreates) the `FrameCompositor` when source size or background changes.
    func updateCompositor(sourceSize: CGSize, backgroundStyle: EditorKit.BackgroundStyle,
                          annotationPixelsPerPoint: CGFloat) {
        guard compositorSize != sourceSize || compositorStyle != backgroundStyle
            || compositorPixelsPerPoint != annotationPixelsPerPoint else { return }
        compositorPixelsPerPoint = annotationPixelsPerPoint
        compositorSize = sourceSize
        compositorStyle = backgroundStyle
        compositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: backgroundStyle,
            outputScale: 1.0,
            annotationPixelsPerPoint: annotationPixelsPerPoint
        )
        needsRecomposite = true
    }

    /// Rebuilds the zoom interpolator when segments or frame size change.
    func updateZoom(segments: [ZoomSegment], frameSize: CGSize) {
        zoomSegments = segments
        zoomFrameSize = frameSize
        rebuildZoomInterpolator()
    }

    private func rebuildZoomInterpolator() {
        zoomInterpolator = zoomSegments.isEmpty
            ? nil
            : ZoomInterpolator(segments: zoomSegments, frameSize: zoomFrameSize, cursorTimeline: cursorTimeline)
        needsRecomposite = true
    }

    func updateEffects(_ effects: [RecordingEffectSegment], annotations: [VideoAnnotation],
                       speedLabels: SpeedLabelTimeline, cuts: [TrimRegion],
                       selection: (UUID, BlurFollowSession)? = nil) {
        blurSelection = selection
        self.speedLabels = speedLabels
        self.annotations = annotations
        self.cuts = cuts.sorted { $0.startTime < $1.startTime }
        blurEffects = effects.filter { $0.kind == .blur }
        needsRecomposite = true
    }

    /// Replaces the cursor timeline used to composite cursor overlays.
    func updateCursorTimeline(_ timeline: SmoothedCursorTimeline?) {
        cursorTimeline = timeline
        rebuildZoomInterpolator()
        needsRecomposite = true
    }

    /// Updates the sprites and the provider of shapes, click squeeze and idle fade used for
    /// cursor rendering. `image` is used when there are no sprites.
    func updateCursor(image: CIImage?, sprites: CursorSpriteBank?, provider: CursorOverlayProvider?) {
        self.cursorCIImage = image
        self.cursorSpriteBank = sprites
        self.cursorOverlayProvider = provider
        needsRecomposite = true
    }

    /// `sourceFPS` sets how far back the previous frame lies when measuring movement.
    func updateMotionBlur(_ level: MotionBlurLevel, sourceFPS: Double) {
        motionBlur = level
        self.sourceFPS = sourceFPS
        needsRecomposite = true
    }

    func updateCameraOverlay(_ style: CameraOverlayStyle) {
        guard style != cameraOverlay else { return }
        cameraOverlay = style
        needsRecomposite = true
    }

    func updateKeystrokes(timeline: KeystrokeTimeline, style: KeystrokeOverlayStyle) {
        guard timeline != keystrokeTimeline || style != keystrokeOverlay else { return }
        keystrokeTimeline = timeline
        keystrokeOverlay = style
        needsRecomposite = true
    }

    func updateCaptions(timeline: CaptionTimeline, style: CaptionStyle) {
        guard timeline != captionTimeline || style != captionStyle else { return }
        captionTimeline = timeline
        captionStyle = style
        needsRecomposite = true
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
        guard let camera, (camera.player as? PreviewPlayer)?.isSwitchingItem != true else { return }
        let time = camera.player.currentTime()
        guard camera.output.hasNewPixelBuffer(forItemTime: time),
              let pixelBuffer = camera.output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
        else { return }
        lastCameraFrame = CIImage(cvPixelBuffer: pixelBuffer)
        if cameraOverlay.enabled { needsRecomposite = true }
    }

    /// Core rendering work — pulls a pixel buffer, composites it, and blits it to the drawable.
    /// Must be called on the main thread.
    private func renderFrame(in view: MTKView) {
        guard (player as? PreviewPlayer)?.isSwitchingItem != true else { return }
        // 1. Obtain a drawable. Bail early if Metal isn't ready.
        guard
            let drawable = view.currentDrawable,
            let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }

        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }

        // 2. Pull a fresh CVPixelBuffer from the video output, if one is available.
        pullCameraFrame()
        let clock = player.currentTime()
        guard clock.isNumeric, let item = player.currentItem else { return }
        let edited = item as? EditedPlayback
        let sampleTime = edited?.timeline.sourceTime(forCompositionTime: clock.seconds) ?? clock.seconds
        let time = edited == nil ? TrimRegion.playbackTime(sampleTime, skipping: cuts) : sampleTime
        let frameTime = time == sampleTime ? clock : CMTime(seconds: time, preferredTimescale: 600)
        var displayed = CMTime.invalid
        if videoOutput.hasNewPixelBuffer(forItemTime: frameTime),
           let pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: frameTime, itemTimeForDisplay: &displayed) {
            // Keep the actual PTS with the cached pixels through holds and seeks.
            displayedSourceTime = displayed.isNumeric
                ? (edited?.timeline.sourceTime(forCompositionTime: displayed.seconds) ?? displayed.seconds)
                : .nan
            lastRawFrame = CIImage(cvPixelBuffer: pixelBuffer)
            displayedItem = item
            needsRecomposite = true
        }
        // The replacement item's clock can briefly be zero. Keep the previous
        // drawable, including its effects, until the replacement supplies a frame.
        guard displayedItem === item else { return }

        // Keystrokes and captions also come and go while the recording has no new frames.
        let keystrokeDisplay = keystrokeOverlay.enabled
            ? keystrokeTimeline.activeDisplay(at: time, shortcutsOnly: keystrokeOverlay.shortcutsOnly)
            : nil
        if keystrokeDisplay != lastKeystrokeDisplay {
            lastKeystrokeDisplay = keystrokeDisplay
            needsRecomposite = true
        }
        let captionText = captionStyle.enabled ? captionTimeline.activeCue(at: time)?.text : nil
        if captionText != lastCaptionText {
            lastCaptionText = captionText
            needsRecomposite = true
        }

        // Remember what was drawn even when a fresh screen sample triggered the draw.
        let pointer = PointerFrame(
            at: time, timeline: cursorTimeline, overlay: cursorOverlayProvider, zoom: zoomInterpolator
        )
        var blurParams = MotionBlurParameters.none
        if motionBlur != .off, let interp = zoomInterpolator {
            let frameDuration = 1.0 / max(1, sourceFPS)
            let prevTime = edited?.timeline.previousSourceTime(forCompositionTime: clock.seconds, frameDuration: frameDuration)
                ?? TrimRegion.playbackTime(max(0, time - frameDuration), skipping: cuts)
            blurParams = .compute(
                from: interp.transform(at: prevTime, cursorPosition: cursorTimeline?.position(at: prevTime)),
                to: pointer.zoom,
                frameSize: zoomFrameSize,
                level: motionBlur
            )
        }

        let frameImage: CIImage
        if let raw = lastRawFrame, needsRecomposite || lastPointer != pointer || lastMotionBlur != blurParams
            || speedLabels.active(at: lastCompositedTime) != speedLabels.active(at: time)
            || annotations.contains(where: { $0.opacity(at: lastCompositedTime) != $0.opacity(at: time) })
            || blurEffects.blurChanges(from: lastCompositedTime, to: time)
            || ((time != sampleTime || lastSampleTime != lastCompositedTime)
                && blurEffects.blurChanges(from: lastSampleTime, to: sampleTime)) {
            lastSampleTime = sampleTime
            lastCompositedTime = time
            lastPointer = pointer
            lastMotionBlur = blurParams
            if let (id, session) = blurSelection,
               let effect = blurEffects.first(where: { $0.id == id }), let track = effect.blurTrack {
                let active = effect.contains(time) || effect.contains(sampleTime) || displayedSourceTime.map(effect.contains) == true
                let rect = active ? track.rect(at: time, sampleTime: sampleTime, displayTime: displayedSourceTime) : nil
                if session.previewRect != rect { session.previewRect = rect }
                if session.previewZoom != pointer.zoom { session.previewZoom = pointer.zoom }
            }
            if let comp = compositor {
                let cursor = cursor(at: time)
                let ripple = (cursorSpriteBank?.targetHeight ?? cursorCIImage?.extent.height).flatMap {
                    cursorOverlayProvider?.rippleImage(at: time, fullRadius: $0 * 1.3)
                }

                frameImage = comp.compose(
                    frame: raw,
                    zoomTransform: pointer.zoom,
                    cursorPosition: pointer.position,
                    cursorImage: cursor?.image,
                    cursorHotspot: cursor?.hotspot,
                    clickRipple: ripple,
                    blurEffects: blurEffects,
                    annotations: annotations,
                    speedLabel: speedLabels.active(at: time),
                    time: time,
                    sampleTime: sampleTime,
                    displayTime: displayedSourceTime,
                    motionBlur: blurParams,
                    cameraFrame: lastCameraFrame,
                    cameraOverlay: cameraOverlay,
                    keystrokeDisplay: keystrokeDisplay,
                    keystrokeStyle: keystrokeOverlay,
                    captionText: captionText,
                    captionStyle: captionStyle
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
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

// MARK: - MTKViewDelegate

extension MetalPreviewRenderer: MTKViewDelegate {

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // No stored size — drawableSize is read fresh each frame from view.drawableSize.
    }

    nonisolated func draw(in view: MTKView) {
        // MTKView calls this on the main thread when isPaused == false.
        // MainActor.assumeIsolated lets us access @MainActor state without an async hop.
        MainActor.assumeIsolated {
            renderFrame(in: view)
        }
    }
}
