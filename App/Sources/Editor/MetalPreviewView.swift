import SwiftUI
import AVFoundation
import MetalKit
@preconcurrency import EditorKit

/// A SwiftUI view that wraps an `MTKView` to display a Metal-composited video preview.
///
/// Unlike `AVPlayerView`, this view runs every frame through `FrameCompositor`, which
/// applies timeline effects, background styles, and cursor overlays in real time via
/// Core Image and Metal.
///
/// Usage: swap `EditorPreviewView` for `MetalPreviewView` in `RecordingEditorView`.
struct MetalPreviewView: NSViewRepresentable {

    // MARK: - Properties

    let player: AVPlayer
    let playerItem: AVPlayerItem
    let backgroundStyle: EditorKit.BackgroundStyle
    let zoomSegments: [ZoomSegment]
    let effectSegments: [RecordingEffectSegment]
    var annotations: [VideoAnnotation] = []
    var annotationPixelsPerPoint: CGFloat = 1
    var speedLabels = SpeedLabelTimeline()
    let videoSize: CGSize
    let cursorTimeline: SmoothedCursorTimeline?
    /// Drawn for every shape when there is no `cursorSpriteBank`.
    let cursorCIImage: CIImage?
    var cursorSpriteBank: CursorSpriteBank?
    let cursorOverlayProvider: CursorOverlayProvider?
    var cuts: [TrimRegion] = []
    var motionBlur: MotionBlurLevel = .off
    var sourceFPS: Double = 30
    var cameraPlayer: AVPlayer?
    var cameraOverlay: CameraOverlayStyle = .default
    var keystrokeTimeline = KeystrokeTimeline(events: [])
    var keystrokeOverlay: KeystrokeOverlayStyle = .default
    var captionTimeline = CaptionTimeline(cues: [])
    var captionStyle: CaptionStyle = .default
    /// Corner radius applied directly to the MTKView's CALayer so the
    /// Metal texture itself is clipped evenly on all four sides. SwiftUI's
    /// `.clipShape` on an `NSViewRepresentable` backed by `CAMetalLayer`
    /// can leave one or two edges un-clipped — the layer-level fix uses
    /// `cornerCurve = .continuous` to keep the squircle shape.
    var cornerRadius: CGFloat = 0
    var selection: (UUID, BlurFollowSession)?

    // MARK: - Coordinator

    @MainActor
    final class Coordinator {
        var renderer: MetalPreviewRenderer?
        var videoOutput: AVPlayerItemVideoOutput?
        weak var mtkView: MTKView?
    }

    /// Both the main view and the blurred backdrop may have an output.
    static func replaceItem(on player: AVPlayer, with item: AVPlayerItem) {
        let previous = player.currentItem
        guard previous !== item else { return }
        let outputs = previous?.outputs.compactMap { $0 as? AVPlayerItemVideoOutput } ?? []
        for output in outputs {
            previous?.remove(output)
            item.add(output)
        }
        player.replaceCurrentItem(with: item)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    // MARK: - NSViewRepresentable

    func makeNSView(context: Context) -> NSView {
        // Container NSView holds the rounded-corner mask. SwiftUI's
        // `.clipShape` on a Metal-backed view leaks on some edges, so we
        // clip on the container's vanilla CALayer instead. Classic circular
        // corners (the default cornerCurve) match the Annotate tool's
        // look — that's the reference the user settled on.
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = cornerRadius
        container.layer?.masksToBounds = true
        container.layer?.isOpaque = false

        let view = MTKView()

        // Pixel format must match what CIContext expects when rendering to the texture.
        view.colorPixelFormat = .bgra8Unorm

        // CIContext.render(_:to:commandBuffer:...) requires write access to the texture,
        // which is blocked when framebufferOnly == true.
        view.framebufferOnly = false

        // Transparent background so letterbox areas show the window material, not black
        view.layer?.isOpaque = false
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        // Continuous rendering at ~30 fps — smooth enough for a preview without hammering GPU.
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 30

        // Build the AVPlayerItemVideoOutput that the renderer will poll each frame.
        let pixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: pixelBufferAttributes)
        playerItem.add(videoOutput)
        context.coordinator.videoOutput = videoOutput

        var camera: (player: AVPlayer, output: AVPlayerItemVideoOutput)?
        if let cameraPlayer, let cameraItem = cameraPlayer.currentItem {
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: pixelBufferAttributes)
            cameraItem.add(output)
            camera = (cameraPlayer, output)
        }

        // Create the renderer; if Metal is unavailable, leave delegate nil (black view).
        if let renderer = MetalPreviewRenderer(player: player, videoOutput: videoOutput, camera: camera) {
            renderer.updateCompositor(sourceSize: videoSize, backgroundStyle: backgroundStyle,
                                      annotationPixelsPerPoint: annotationPixelsPerPoint)
            renderer.updateZoom(segments: zoomSegments, frameSize: videoSize)
            renderer.updateEffects(effectSegments, annotations: annotations, speedLabels: speedLabels, cuts: cuts, selection: selection)
            renderer.updateCursorTimeline(cursorTimeline)
            renderer.updateCursor(image: cursorCIImage, sprites: cursorSpriteBank, provider: cursorOverlayProvider)
            renderer.updateMotionBlur(motionBlur, sourceFPS: sourceFPS)
            renderer.updateCameraOverlay(cameraOverlay)
            renderer.updateKeystrokes(timeline: keystrokeTimeline, style: keystrokeOverlay)
            renderer.updateCaptions(timeline: captionTimeline, style: captionStyle)
            view.device = MTLCreateSystemDefaultDevice()
            view.delegate = renderer
            context.coordinator.renderer = renderer
        }

        // Fill the container with the MTKView. The container's masksToBounds
        // handles the squircle clipping for us.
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
        guard let renderer = context.coordinator.renderer else { return }
        renderer.updateCompositor(sourceSize: videoSize, backgroundStyle: backgroundStyle,
                                  annotationPixelsPerPoint: annotationPixelsPerPoint)
        renderer.updateZoom(segments: zoomSegments, frameSize: videoSize)
        renderer.updateEffects(effectSegments, annotations: annotations, speedLabels: speedLabels, cuts: cuts, selection: selection)
        renderer.updateCursorTimeline(cursorTimeline)
        renderer.updateCursor(image: cursorCIImage, sprites: cursorSpriteBank, provider: cursorOverlayProvider)
        renderer.updateMotionBlur(motionBlur, sourceFPS: sourceFPS)
        renderer.updateCameraOverlay(cameraOverlay)
        renderer.updateKeystrokes(timeline: keystrokeTimeline, style: keystrokeOverlay)
        renderer.updateCaptions(timeline: captionTimeline, style: captionStyle)
        // Keep container-level rounding in sync with the slider value.
        nsView.layer?.cornerRadius = cornerRadius
        nsView.layer?.masksToBounds = true
    }
}
