import SwiftUI
import AVKit
@preconcurrency import EditorKit

/// Video preview with real-time timeline effects (Metal) and background styling.
///
/// Architecture:
/// - Timeline effects: rendered in real time via `MetalPreviewView`
/// - Solid / gradient backgrounds: SwiftUI decorations (padding, color, shadow, corners)
///   with `FrameCompositor` background compositing disabled
/// - `.liquidGlass` background: composited directly by `FrameCompositor` in the single
///   `MetalPreviewView` pass (blurred backdrop, shadow, and rounded video frame)
struct EditorPreviewView: View {
    let coordinator: EditorCoordinator

    private var bg: EditorKit.BackgroundStyle {
        coordinator.project.backgroundStyle
    }

    private var frameCornerRadius: CGFloat {
        CGFloat(bg.clampedCornerRadius(for: coordinator.project.videoSize))
    }

    /// Video aspect ratio for constraining the preview area
    private var videoAspectRatio: CGFloat {
        let size = coordinator.project.videoSize
        guard size.height > 0 else { return 16.0 / 9.0 }
        return size.width / size.height
    }

    /// Aspect ratio including background padding
    private var compositeAspectRatio: CGFloat {
        let size = coordinator.project.videoSize
        guard size.height > 0 else { return 16.0 / 9.0 }
        let pad = bg.padding * 2
        return (size.width + pad) / (size.height + pad)
    }

    var body: some View {
        // Compute preview→source scale so corner radius, padding and shadow
        // — all stored in SOURCE-pixel units to match the export compositor
        // — can be rendered in view points. Keep a single structural branch
        // so toggling `backgroundStyle.enabled` preserves the existing
        // `MTKView`, `CIContext`, and `AVPlayerItemVideoOutput` instance.
        GeometryReader { proxy in
            let totalSourceWidth = bg.enabled
                ? coordinator.project.videoSize.width + bg.padding * 2
                : coordinator.project.videoSize.width
            let displayScale: CGFloat = totalSourceWidth > 0
                ? proxy.size.width / totalSourceWidth
                : 1.0
            let isLiquidGlass = bg.enabled && bg.colorType == .liquidGlass
            let scaledCorner = bg.enabled
                ? (isLiquidGlass ? 0 : frameCornerRadius * displayScale)
                : (4 * displayScale)
            let scaledPadding = bg.enabled ? bg.padding * displayScale : 0
            let showSwiftUIShadow = bg.enabled && !isLiquidGlass && bg.shadowEnabled
            let scaledShadowRadius = bg.shadowRadius * displayScale

            ZStack {
                if bg.enabled && !isLiquidGlass {
                    backgroundFill
                }

                metalPreview(
                    backgroundStyle: isLiquidGlass ? bg : EditorKit.BackgroundStyle(enabled: false),
                    cornerRadius: scaledCorner
                )
                .shadow(
                    color: showSwiftUIShadow ? .black.opacity(bg.shadowOpacity) : .clear,
                    radius: showSwiftUIShadow ? scaledShadowRadius : 0,
                    y: showSwiftUIShadow ? scaledShadowRadius * 0.3 : 0
                )
                .padding(isLiquidGlass ? 0 : scaledPadding)

                BlurRegionOverlay(coordinator: coordinator)
                    .padding(scaledPadding)
            }
        }
        .aspectRatio(bg.enabled ? compositeAspectRatio : videoAspectRatio, contentMode: .fit)
    }

    // NOTE on corner style: the Annotate tool is the user's reference.
    // Annotate's outer "beautifyBackground" is a plain Rectangle() with NO
    // corner clipping — only the inner image gets rounded corners. We
    // previously tried a rounded outer frame (cornerRadius: 8 then 12);
    // at small padding, that extra outer arc visually competed with the
    // inner image's rounding, and the user correctly identified this as
    // "not like Annotate." Match Annotate's structure exactly:
    //
    //   ZStack {
    //     flat background rectangle  // no clipShape
    //     inner image
    //       .clipShape(RoundedRectangle(cornerRadius: slider))
    //       .shadow(...)
    //       .padding(bg.padding)
    //   }

    /// Metal preview for timeline effects, optionally compositing a `.liquidGlass` background.
    ///
    /// Corner rounding is applied INSIDE `MetalPreviewView` at the CAMetalLayer
    /// level rather than via `.clipShape` — SwiftUI's clipShape on a
    /// Metal-backed NSViewRepresentable can leave one or more edges
    /// un-clipped (users reported the top corners rounded but the right
    /// side rendered as a straight vertical line).
    private func metalPreview(
        backgroundStyle: EditorKit.BackgroundStyle = EditorKit.BackgroundStyle(enabled: false),
        cornerRadius: CGFloat
    ) -> some View {
        MetalPreviewView(
            player: coordinator.player,
            playerItem: coordinator.playerItem,
            backgroundStyle: backgroundStyle,
            zoomSegments: coordinator.project.zoomSegments,
            effectSegments: coordinator.project.effectSegments,
            videoSize: coordinator.project.videoSize,
            cursorTimeline: coordinator.cursorTimeline,
            cursorTimelineRevision: coordinator.cursorTimelineRevision,
            cursorCIImage: coordinator.cursorTimeline != nil ? coordinator.cursorCIImage : nil,
            cursorOverlayProvider: coordinator.cursorOverlayProvider,
            isPlaying: coordinator.isPlaying,
            seekRevision: coordinator.seekRevision,
            cornerRadius: cornerRadius
        )
    }

    @ViewBuilder
    private var backgroundFill: some View {
        switch bg.colorType {
        case .solid:
            Color(red: bg.solidColor.red, green: bg.solidColor.green, blue: bg.solidColor.blue, opacity: bg.solidColor.alpha)
        case .gradient:
            LinearGradient(
                colors: [
                    Color(red: bg.gradientFrom.red, green: bg.gradientFrom.green, blue: bg.gradientFrom.blue),
                    Color(red: bg.gradientTo.red, green: bg.gradientTo.green, blue: bg.gradientTo.blue),
                ],
                startPoint: gradientStartPoint,
                endPoint: gradientEndPoint
            )
        case .liquidGlass:
            EmptyView()
        }
    }

    private var gradientStartPoint: UnitPoint {
        let point = bg.gradientUnitPoints.start
        return UnitPoint(x: point.x, y: point.y)
    }

    private var gradientEndPoint: UnitPoint {
        let point = bg.gradientUnitPoints.end
        return UnitPoint(x: point.x, y: point.y)
    }
}
