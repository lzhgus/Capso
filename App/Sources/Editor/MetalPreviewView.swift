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
    let videoSize: CGSize
    let cursorTimeline: SmoothedCursorTimeline?
    let cursorTimelineRevision: Int
    let cursorCIImage: CIImage?
    let cursorOverlayProvider: CursorOverlayProvider?
    let isPlaying: Bool
    /// Monotonic token incremented when an explicit seek settles, avoiding
    /// 30Hz SwiftUI/updateNSView churn from `currentTime` during playback.
    let seekRevision: Int
    /// Corner radius applied directly to the MTKView's CALayer so the
    /// Metal texture itself is clipped evenly on all four sides. SwiftUI's
    /// `.clipShape` on an `NSViewRepresentable` backed by `CAMetalLayer`
    /// can leave one or two edges un-clipped — the layer-level fix uses
    /// `cornerCurve = .continuous` to keep the squircle shape.
    var cornerRadius: CGFloat = 0

    // MARK: - Coordinator

    @MainActor
    final class Coordinator {
        var renderer: MetalPreviewRenderer?
        var videoOutput: AVPlayerItemVideoOutput?
        weak var playerItem: AVPlayerItem?
        weak var mtkView: MTKView?
        var lastSeekRevision: Int = 0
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

        // Start unpaused briefly so the initial frame renders once AVPlayerItem is ready;
        // MetalPreviewRenderer automatically pauses into event-driven mode when idle.
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 30

        // Build the AVPlayerItemVideoOutput that the renderer will poll each frame.
        let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        playerItem.add(videoOutput)
        context.coordinator.videoOutput = videoOutput
        context.coordinator.playerItem = playerItem
        context.coordinator.lastSeekRevision = seekRevision

        // Create the renderer; if Metal is unavailable, leave delegate nil (black view).
        if let renderer = MetalPreviewRenderer(player: player, videoOutput: videoOutput) {
            renderer.updateCompositor(sourceSize: videoSize, backgroundStyle: backgroundStyle)
            renderer.updateZoom(segments: zoomSegments, frameSize: videoSize)
            renderer.updateEffects(effectSegments)
            renderer.updateCursorTimeline(cursorTimeline, revision: cursorTimelineRevision)
            renderer.updateCursor(image: cursorCIImage, provider: cursorOverlayProvider)
            renderer.syncPlaybackState(isPlaying: isPlaying, didSeek: false, settingsChanged: false, in: view)
            view.device = renderer.device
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
        guard let renderer = context.coordinator.renderer,
              let mtkView = context.coordinator.mtkView else { return }

        var settingsChanged = false
        if renderer.updateCompositor(sourceSize: videoSize, backgroundStyle: backgroundStyle) {
            settingsChanged = true
        }
        if renderer.updateZoom(segments: zoomSegments, frameSize: videoSize) {
            settingsChanged = true
        }
        if renderer.updateEffects(effectSegments) {
            settingsChanged = true
        }
        if renderer.updateCursorTimeline(cursorTimeline, revision: cursorTimelineRevision) {
            settingsChanged = true
        }
        if renderer.updateCursor(image: cursorCIImage, provider: cursorOverlayProvider) {
            settingsChanged = true
        }

        let didSeek = !isPlaying && context.coordinator.lastSeekRevision != seekRevision
        context.coordinator.lastSeekRevision = seekRevision
        renderer.syncPlaybackState(
            isPlaying: isPlaying,
            didSeek: didSeek,
            settingsChanged: settingsChanged,
            in: mtkView
        )

        // Keep container-level rounding in sync with the slider value.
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
        if let videoOutput = coordinator.videoOutput {
            videoOutput.setDelegate(nil, queue: nil)
            coordinator.playerItem?.remove(videoOutput)
        }
        coordinator.videoOutput = nil
        coordinator.playerItem = nil
        coordinator.renderer = nil
    }
}
