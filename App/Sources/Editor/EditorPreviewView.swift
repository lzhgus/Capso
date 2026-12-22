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
        coordinator.isCropModeActive ? nil : coordinator.project.cropRect
    }

    private func makePreviewLayout() -> FrameCompositor.Layout {
        FrameCompositor.Layout(
            sourceSize: coordinator.project.videoSize,
            backgroundStyle: coordinator.project.backgroundStyle,
            outputScale: 1.0,
            cropRect: effectiveCropRect,
            aspectRatio: coordinator.project.aspectRatio,
            deviceFrame: coordinator.project.deviceFrame
        )
    }

    private func compositeAspectRatio(for layout: FrameCompositor.Layout) -> CGFloat {
        let outSize = layout.outputSize
        guard outSize.width > 0, outSize.height > 0 else {
            let size = coordinator.project.videoSize
            return size.height > 0 ? size.width / size.height : 16.0 / 9.0
        }
        return outSize.width / outSize.height
    }

    var body: some View {
        let layout = makePreviewLayout()
        ZStack {
            MetalPreviewView(
                player: coordinator.player,
                playerItem: coordinator.playerItem,
                backgroundStyle: coordinator.project.backgroundStyle,
                zoomSegments: coordinator.cachedZoomSegments,
                zoomSegmentsRevision: coordinator.zoomSegmentsRevision,
                effectSegments: coordinator.project.effectSegments,
                effectSegmentsRevision: coordinator.effectSegmentsRevision,
                videoSize: coordinator.project.videoSize,
                videoPreferredTransform: coordinator.videoPreferredTransform,
                cursorTimeline: coordinator.cursorTimeline,
                cursorTimelineRevision: coordinator.cursorTimelineRevision,
                cursorCIImage: coordinator.cursorTimeline != nil ? coordinator.cursorCIImage : nil,
                cursorSpriteBank: coordinator.cursorTimeline != nil ? coordinator.cursorSpriteBank : nil,
                cursorOverlayProvider: coordinator.cursorOverlayProvider,
                isPlaying: coordinator.isPlaying,
                nominalFrameRate: coordinator.nominalFrameRate,
                seekRevision: coordinator.seekRevision,
                motionBlur: coordinator.project.motionBlur,
                sourceFPS: coordinator.sourceFPS,
                cameraPlayer: coordinator.cameraPlayer,
                cameraOverlay: coordinator.project.cameraOverlay,
                keystrokeTimeline: coordinator.keystrokeTimeline,
                keystrokeTimelineRevision: coordinator.keystrokeTimelineRevision,
                keystrokeOverlay: coordinator.project.keystrokeOverlay,
                captionTimeline: coordinator.captionTimeline,
                captionTimelineRevision: coordinator.captionTimelineRevision,
                captionStyle: coordinator.project.captionStyle,
                cornerRadius: coordinator.project.backgroundStyle.enabled ? 0 : 4,
                cropRect: effectiveCropRect,
                aspectRatio: coordinator.project.aspectRatio,
                deviceFrame: coordinator.project.deviceFrame,
                subtitleCues: coordinator.project.subtitleCues,
                subtitleStyle: coordinator.project.subtitleStyle,
                subtitleTimingRevision: coordinator.subtitleTimingRevision,
                subtitleTextRevision: coordinator.subtitleTextRevision,
                htmlFrameRasterizer: coordinator.htmlFrameRasterizer
            )

            RegionEffectOverlay(
                coordinator: coordinator,
                videoContentRect: layout.normalizedVideoContentRect
            )
        }
        .aspectRatio(compositeAspectRatio(for: layout), contentMode: .fit)
    }
}
