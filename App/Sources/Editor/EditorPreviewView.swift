import SwiftUI
import AVKit
@preconcurrency import EditorKit

/// Video preview driven end-to-end by W5's unified `FrameCompositor` pipeline in Metal
/// (Crop, AspectRatio, Zoom, Motion3D, Blur, Spotlight, CursorStyle, DeviceFrame, Background,
/// Stickers, Subtitles, and HTML Overlays) so live preview and export render identically.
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
                zoomSegments: coordinator.project.zoomSegments,
                effectSegments: coordinator.project.effectSegments,
                videoSize: coordinator.project.videoSize,
                videoPreferredTransform: coordinator.videoPreferredTransform,
                cursorTimeline: coordinator.cursorTimeline,
                cursorTimelineRevision: coordinator.cursorTimelineRevision,
                cursorCIImage: coordinator.cursorTimeline != nil ? coordinator.cursorCIImage : nil,
                cursorOverlayProvider: coordinator.cursorOverlayProvider,
                isPlaying: coordinator.isPlaying,
                nominalFrameRate: coordinator.nominalFrameRate,
                seekRevision: coordinator.seekRevision,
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
