import SwiftUI
import AVFoundation
import MetalKit
@preconcurrency import EditorKit

/// A SwiftUI view that wraps an `MTKView` to display a Metal-composited video preview.
///
/// Unlike `AVPlayerView`, this view runs every frame through `FrameCompositor`, which
/// applies timeline effects, background styles, and cursor overlays in real time via
/// Core Image and Metal.
struct MetalPreviewView: NSViewRepresentable {

    // MARK: - Properties

    let player: AVPlayer
    let playerItem: AVPlayerItem
    let backgroundStyle: EditorKit.BackgroundStyle
    let zoomSegments: [ZoomSegment]
    var zoomSegmentsRevision: UInt64? = nil
    let effectSegments: [RecordingEffectSegment]
    var effectSegmentsRevision: UInt64? = nil
    let videoSize: CGSize
    var videoPreferredTransform: CGAffineTransform = .identity
    let cursorTimeline: SmoothedCursorTimeline?
    let cursorTimelineRevision: Int
    /// Drawn for every shape when there is no `cursorSpriteBank`.
    let cursorCIImage: CIImage?
    var cursorSpriteBank: CursorSpriteBank?
    let cursorOverlayProvider: CursorOverlayProvider?
    let isPlaying: Bool
    var nominalFrameRate: Double = 60.0
    /// Monotonic token incremented when an explicit seek settles, avoiding
    /// 30Hz SwiftUI/updateNSView churn from `currentTime` during playback.
    let seekRevision: Int
    var motionBlur: MotionBlurLevel = .off
    var sourceFPS: Double = 30
    var cameraPlayer: AVPlayer?
    var cameraOverlay: CameraOverlayStyle = .default
    var keystrokeTimeline = KeystrokeTimeline(events: [])
    var keystrokeTimelineRevision: UInt64? = nil
    var keystrokeOverlay: KeystrokeOverlayStyle = .default
    var captionTimeline = CaptionTimeline(cues: [])
    var captionTimelineRevision: UInt64? = nil
    var captionStyle: CaptionStyle = .default
    /// Corner radius applied directly to the MTKView's CALayer so the
    /// Metal texture itself is clipped evenly on all four sides. SwiftUI's
    /// `.clipShape` on an `NSViewRepresentable` backed by `CAMetalLayer`
    /// can leave one or two edges un-clipped — the layer-level fix uses
    /// `cornerCurve = .continuous` to keep the squircle shape.
    var cornerRadius: CGFloat = 0
    var cropRect: NormalizedRect? = nil
    var aspectRatio: CanvasAspectRatio = .auto
    var deviceFrame: DeviceFrameStyle = .none
    var subtitleCues: [SubtitleCue] = []
    var subtitleStyle: SubtitleStyle = .default
    var subtitleTimingRevision: UInt64? = nil
    var subtitleTextRevision: UInt64? = nil
    var htmlFrameRasterizer: (any HTMLFrameRasterizing)? = nil

    // MARK: - Coordinator

    @MainActor
    final class Coordinator {
        var renderer: MetalPreviewRenderer?
        var videoOutput: AVPlayerItemVideoOutput?
        weak var playerItem: AVPlayerItem?
        var cameraVideoOutput: AVPlayerItemVideoOutput?
        weak var cameraPlayerItem: AVPlayerItem?
        weak var mtkView: MTKView?
        var lastSeekRevision: Int = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    // MARK: - NSViewRepresentable

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = cornerRadius
        container.layer?.masksToBounds = true
        container.layer?.isOpaque = false

        let view = MTKView()
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = false
        view.layer?.isOpaque = false
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = MetalPreviewRenderer.preferredPreviewFrameRate(
            nominalFrameRate: nominalFrameRate,
            hasTimeVaryingOverlays: cursorTimeline != nil || !zoomSegments.isEmpty || !effectSegments.isEmpty || (subtitleStyle.enabled && !subtitleCues.isEmpty)
        )

        let pixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: pixelBufferAttributes)
        playerItem.add(videoOutput)
        context.coordinator.videoOutput = videoOutput
        context.coordinator.playerItem = playerItem
        context.coordinator.lastSeekRevision = seekRevision

        var camera: (player: AVPlayer, output: AVPlayerItemVideoOutput)?
        if let cameraPlayer, let cameraItem = cameraPlayer.currentItem {
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: pixelBufferAttributes)
            cameraItem.add(output)
            context.coordinator.cameraVideoOutput = output
            context.coordinator.cameraPlayerItem = cameraItem
            camera = (cameraPlayer, output)
        }

        if let renderer = MetalPreviewRenderer(
            player: player,
            videoOutput: videoOutput,
            camera: camera,
            videoPreferredTransform: videoPreferredTransform
        ) {
            renderer.updateCompositor(
                sourceSize: videoSize,
                backgroundStyle: backgroundStyle,
                cropRect: cropRect,
                aspectRatio: aspectRatio,
                deviceFrame: deviceFrame
            )
            renderer.updateZoom(segments: zoomSegments, frameSize: videoSize, revision: zoomSegmentsRevision)
            renderer.updateEffects(effectSegments, revision: effectSegmentsRevision)
            renderer.updateSubtitles(
                cues: subtitleCues,
                style: subtitleStyle,
                timingRevision: subtitleTimingRevision,
                textRevision: subtitleTextRevision
            )
            renderer.updateHTMLRasterizer(htmlFrameRasterizer)
            renderer.updateCursorTimeline(cursorTimeline, revision: cursorTimelineRevision)
            renderer.updateCursor(image: cursorCIImage, sprites: cursorSpriteBank, provider: cursorOverlayProvider)
            renderer.updateMotionBlur(motionBlur, sourceFPS: sourceFPS)
            renderer.updateCameraOverlay(cameraOverlay)
            renderer.updateKeystrokes(timeline: keystrokeTimeline, style: keystrokeOverlay, revision: keystrokeTimelineRevision)
            renderer.updateCaptions(timeline: captionTimeline, style: captionStyle, revision: captionTimelineRevision)
            renderer.updatePreferredFrameRate(nominalFrameRate: nominalFrameRate, in: view)
            renderer.syncPlaybackState(isPlaying: isPlaying, didSeek: false, settingsChanged: false, in: view)
            view.device = renderer.device
            view.delegate = renderer
            context.coordinator.renderer = renderer
        }

        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        context.coordinator.mtkView = view

        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let renderer = context.coordinator.renderer,
              let mtkView = context.coordinator.mtkView else { return }

        var settingsChanged = false
        if renderer.updateVideoPreferredTransform(videoPreferredTransform) {
            settingsChanged = true
        }
        if renderer.updateCompositor(
            sourceSize: videoSize,
            backgroundStyle: backgroundStyle,
            cropRect: cropRect,
            aspectRatio: aspectRatio,
            deviceFrame: deviceFrame
        ) {
            settingsChanged = true
        }
        if renderer.updateZoom(segments: zoomSegments, frameSize: videoSize, revision: zoomSegmentsRevision) {
            settingsChanged = true
        }
        if renderer.updateEffects(effectSegments, revision: effectSegmentsRevision) {
            settingsChanged = true
        }
        if renderer.updateSubtitles(
            cues: subtitleCues,
            style: subtitleStyle,
            timingRevision: subtitleTimingRevision,
            textRevision: subtitleTextRevision
        ) {
            settingsChanged = true
        }
        renderer.updateHTMLRasterizer(htmlFrameRasterizer)
        if renderer.updateCursorTimeline(cursorTimeline, revision: cursorTimelineRevision) {
            settingsChanged = true
        }
        if renderer.updateCursor(image: cursorCIImage, sprites: cursorSpriteBank, provider: cursorOverlayProvider) {
            settingsChanged = true
        }
        if renderer.updateMotionBlur(motionBlur, sourceFPS: sourceFPS) {
            settingsChanged = true
        }
        if renderer.updateCameraOverlay(cameraOverlay) {
            settingsChanged = true
        }
        if renderer.updateKeystrokes(timeline: keystrokeTimeline, style: keystrokeOverlay, revision: keystrokeTimelineRevision) {
            settingsChanged = true
        }
        if renderer.updateCaptions(timeline: captionTimeline, style: captionStyle, revision: captionTimelineRevision) {
            settingsChanged = true
        }

        let didSeek = !isPlaying && context.coordinator.lastSeekRevision != seekRevision
        context.coordinator.lastSeekRevision = seekRevision
        renderer.updatePreferredFrameRate(nominalFrameRate: nominalFrameRate, in: mtkView)
        renderer.syncPlaybackState(
            isPlaying: isPlaying,
            didSeek: didSeek,
            settingsChanged: settingsChanged,
            in: mtkView
        )

        if nsView.layer?.cornerRadius != cornerRadius {
            nsView.layer?.cornerRadius = cornerRadius
        }
        if nsView.layer?.masksToBounds != true {
            nsView.layer?.masksToBounds = true
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.mtkView?.isPaused = true
        coordinator.mtkView?.delegate = nil
        coordinator.renderer?.teardown()
        if let videoOutput = coordinator.videoOutput {
            videoOutput.setDelegate(nil, queue: nil)
            coordinator.playerItem?.remove(videoOutput)
        }
        if let cameraVideoOutput = coordinator.cameraVideoOutput {
            coordinator.cameraPlayerItem?.remove(cameraVideoOutput)
        }
        coordinator.videoOutput = nil
        coordinator.playerItem = nil
        coordinator.cameraVideoOutput = nil
        coordinator.cameraPlayerItem = nil
        coordinator.renderer = nil
    }
}
