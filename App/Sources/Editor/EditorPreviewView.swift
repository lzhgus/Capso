import SwiftUI
import AVKit
@preconcurrency import EditorKit

/// Video preview with real-time timeline effects (Metal), unified interactive region overlay,
/// live subtitle preview, and background/aspect-ratio framing.
struct EditorPreviewView: View {
    let coordinator: EditorCoordinator

    private var bg: EditorKit.BackgroundStyle {
        coordinator.project.backgroundStyle
    }

    private var frameCornerRadius: CGFloat {
        CGFloat(bg.clampedCornerRadius(for: coordinator.project.videoSize))
    }

    private var videoAspectRatio: CGFloat {
        let size = coordinator.project.videoSize
        guard size.height > 0 else { return 16.0 / 9.0 }
        return size.width / size.height
    }

    private var compositeAspectRatio: CGFloat {
        if let explicit = coordinator.project.aspectRatio.aspectValue {
            return CGFloat(explicit)
        }
        let size = coordinator.project.videoSize
        guard size.height > 0 else { return 16.0 / 9.0 }
        let pad = bg.enabled ? bg.padding * 2 : 0
        return (size.width + pad) / (size.height + pad)
    }

    var body: some View {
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
                } else if coordinator.project.aspectRatio != .auto {
                    Color.black.opacity(0.85)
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

                LiveSubtitlePreviewOverlay(coordinator: coordinator)
                    .padding(scaledPadding)
                    .allowsHitTesting(false)

                RegionEffectOverlay(coordinator: coordinator)
                    .padding(scaledPadding)
            }
        }
        .aspectRatio(
            (bg.enabled || coordinator.project.aspectRatio != .auto) ? compositeAspectRatio : videoAspectRatio,
            contentMode: .fit
        )
    }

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
            cornerRadius: cornerRadius,
            cropRect: coordinator.project.cropRect,
            htmlFrameRasterizer: coordinator.htmlFrameRasterizer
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

/// Isolated subview so 30Hz `currentTime` updates only invalidate subtitle text rendering
/// without re-evaluating `MetalPreviewView`.
private struct LiveSubtitlePreviewOverlay: View {
    let coordinator: EditorCoordinator

    var body: some View {
        let style = coordinator.project.subtitleStyle
        if style.enabled,
           let activeCue = coordinator.project.subtitleCues.first(where: { $0.contains(coordinator.currentTime) }) {
            GeometryReader { geo in
                let scaledSize = max(11, min(32, style.fontSize * (geo.size.height / 720.0)))
                let vMargin = max(8, geo.size.height * style.verticalMarginRatio)

                VStack {
                    if style.position == .bottom || style.position == .center {
                        Spacer(minLength: 0)
                    }

                    VStack(spacing: 3) {
                        Text(activeCue.primaryText)
                            .font(.system(size: scaledSize, weight: .semibold))
                            .foregroundStyle(color(from: style.textColor))
                            .multilineTextAlignment(.center)

                        if style.showBilingual,
                           let secondary = activeCue.secondaryText,
                           !secondary.isEmpty {
                            Text(secondary)
                                .font(.system(size: max(10, scaledSize * style.secondaryFontScale), weight: .medium))
                                .foregroundStyle(color(from: style.secondaryTextColor))
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background {
                        if style.backgroundEnabled {
                            RoundedRectangle(cornerRadius: style.backgroundCornerRadius * 0.6, style: .continuous)
                                .fill(color(from: style.backgroundColor))
                        }
                    }
                    .shadow(color: style.shadowEnabled ? .black.opacity(0.65) : .clear, radius: 3, y: 1)
                    .frame(maxWidth: geo.size.width * style.maxWidthRatio)

                    if style.position == .top || style.position == .center {
                        Spacer(minLength: 0)
                    }
                }
                .padding(.vertical, vMargin)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func color(from c: CodableColor) -> Color {
        Color(red: c.red, green: c.green, blue: c.blue, opacity: c.alpha)
    }
}
