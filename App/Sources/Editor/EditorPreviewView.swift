import SwiftUI
import AVKit
@preconcurrency import EditorKit

/// Video preview driven end-to-end by the unified `FrameCompositor` pipeline in Metal
/// (Crop, AspectRatio, Zoom, MotionBlur, Motion3D, Blur, Spotlight, CursorStyle, DeviceFrame,
/// Background, Camera Overlay, Keystrokes, Stickers, Subtitles, Captions, and HTML Overlays)
/// so live preview and export render identically.
struct EditorPreviewView: View {
    let coordinator: EditorCoordinator

    private var effectiveCropRect: NormalizedRect? {
        let canvas = coordinator.canvasSlice
        return canvas.isCropModeActive ? nil : canvas.cropRect
    }

    private func makePreviewLayout() -> FrameCompositor.Layout {
        let canvas = coordinator.canvasSlice
        return FrameCompositor.Layout(
            sourceSize: canvas.videoSize,
            backgroundStyle: canvas.backgroundStyle,
            outputScale: 1.0,
            cropRect: effectiveCropRect,
            aspectRatio: canvas.aspectRatio,
            deviceFrame: canvas.deviceFrame
        )
    }

    private func compositeAspectRatio(for layout: FrameCompositor.Layout) -> CGFloat {
        let outSize = layout.outputSize
        guard outSize.width > 0, outSize.height > 0 else {
            let size = coordinator.canvasSlice.videoSize
            return size.height > 0 ? size.width / size.height : 16.0 / 9.0
        }
        return outSize.width / outSize.height
    }

    var body: some View {
        let canvas = coordinator.canvasSlice
        let timeline = coordinator.timelineSlice
        let captions = coordinator.captionSlice
        let cursor = coordinator.cursorSlice
        let playback = coordinator.playbackSlice
        let layout = makePreviewLayout()
        ZStack {
            MetalPreviewView(
                player: coordinator.player,
                playerItem: coordinator.playerItem,
                cameraPlayer: coordinator.cameraPlayer,
                renderState: MetalPreviewRenderer.RenderState(
                    videoPreferredTransform: coordinator.videoPreferredTransform,
                    sourceSize: canvas.videoSize,
                    backgroundStyle: canvas.backgroundStyle,
                    cropRect: effectiveCropRect,
                    aspectRatio: canvas.aspectRatio,
                    deviceFrame: canvas.deviceFrame,
                    zoomSegments: timeline.cachedZoomSegments,
                    zoomSegmentsRevision: timeline.zoomSegmentsRevision,
                    effectSegments: timeline.effectSegments,
                    effectSegmentsRevision: timeline.effectSegmentsRevision,
                    subtitleCues: captions.subtitleCues,
                    subtitleStyle: captions.subtitleStyle,
                    subtitleTimingRevision: captions.subtitleTimingRevision,
                    subtitleTextRevision: captions.subtitleTextRevision,
                    htmlFrameRasterizer: coordinator.htmlFrameRasterizer,
                    cursorTimeline: cursor.cursorTimeline,
                    cursorTimelineRevision: cursor.cursorTimelineRevision,
                    cursorImage: cursor.cursorTimeline != nil ? coordinator.cursorCIImage : nil,
                    cursorSprites: cursor.cursorTimeline != nil ? coordinator.cursorSpriteBank : nil,
                    cursorOverlayProvider: cursor.cursorOverlayProvider,
                    motionBlur: canvas.motionBlur,
                    sourceFPS: coordinator.sourceFPS,
                    cameraOverlay: canvas.cameraOverlay,
                    keystrokeTimeline: coordinator.keystrokeTimeline,
                    keystrokeTimelineRevision: coordinator.keystrokeTimelineRevision,
                    keystrokeOverlay: canvas.keystrokeOverlay,
                    captionTimeline: captions.captionTimeline,
                    captionTimelineRevision: captions.captionTimelineRevision,
                    captionStyle: captions.captionStyle,
                    hasCamera: coordinator.cameraPlayer != nil,
                    nominalFrameRate: playback.nominalFrameRate
                ),
                isPlaying: playback.isPlaying,
                seekRevision: playback.seekRevision,
                cornerRadius: canvas.backgroundEnabled ? 0 : 4
            )

            RegionEffectOverlay(
                coordinator: coordinator,
                videoContentRect: layout.normalizedVideoContentRect
            )
        }
        .aspectRatio(compositeAspectRatio(for: layout), contentMode: .fit)
    }
}
