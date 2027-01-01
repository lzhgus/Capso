import SwiftUI
import AVKit
@preconcurrency import EditorKit

/// Video preview with real-time timeline effects (Metal) + background effects (SwiftUI).
///
/// Architecture:
/// - Timeline effects: rendered in real time via MetalPreviewView
/// - Background: SwiftUI decorations (padding, color, shadow, corners) — reliable and flicker-free
///
/// The FrameCompositor in the Metal renderer is configured with background DISABLED
/// so it only applies timeline effects. Background styling is handled by the SwiftUI layer.
/// A visible camera, keystrokes or captions are the exception: they may sit on the background's padding,
/// so the compositor then draws the whole canvas, exactly as the export does.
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

    /// The same layout the export uses, in source pixels.
    private var canvasLayout: (canvasSize: CGSize, frameRect: CGRect) {
        FrameCompositor.canvasLayout(
            sourceSize: coordinator.project.videoSize, backgroundStyle: bg, outputScale: 1.0
        )
    }

    /// Aspect ratio of the whole canvas, including the background
    private var compositeAspectRatio: CGFloat {
        let size = canvasLayout.canvasSize
        guard size.width > 0, size.height > 0 else { return 16.0 / 9.0 }
        return size.width / size.height
    }

    var body: some View {
        // Compute preview→source scale so corner radius, padding and shadow
        // — all stored in SOURCE-pixel units to match the export compositor
        // — can be rendered in view points. Without this, the preview shows
        // a different-sized corner than what the exported video contains,
        // and the slider max is pinned to the preview's view-point range
        // instead of the source's pixel range.
        if bg.enabled {
            GeometryReader { proxy in
                let compositeSourceWidth = canvasLayout.canvasSize.width
                let displayScale: CGFloat = compositeSourceWidth > 0
                    ? proxy.size.width / compositeSourceWidth
                    : 1.0
                previewWithBackground(displayScale: displayScale)
            }
            .aspectRatio(compositeAspectRatio, contentMode: .fit)
        } else {
            GeometryReader { proxy in
                let sourceWidth = coordinator.project.videoSize.width
                let displayScale: CGFloat = sourceWidth > 0
                    ? proxy.size.width / sourceWidth
                    : 1.0
                metalPreview(cornerRadius: 4 * displayScale)
            }
            .aspectRatio(videoAspectRatio, contentMode: .fit)
        }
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
    //       .padding(insets)
    //   }

    /// Metal preview configured for zoom-only (no background compositing).
    ///
    /// Corner rounding is applied INSIDE `MetalPreviewView` at the CAMetalLayer
    /// level rather than via `.clipShape` — SwiftUI's clipShape on a
    /// Metal-backed NSViewRepresentable can leave one or more edges
    /// un-clipped (users reported the top corners rounded but the right
    /// side rendered as a straight vertical line).
    private func metalPreview(
        cornerRadius: CGFloat,
        backgroundStyle: EditorKit.BackgroundStyle = EditorKit.BackgroundStyle(enabled: false),
        blurRegionInsets: EdgeInsets = EdgeInsets()
    ) -> some View {
        ZStack {
            MetalPreviewView(
                player: coordinator.player,
                playerItem: coordinator.playerItem,
                backgroundStyle: backgroundStyle,
                zoomSegments: coordinator.project.zoomSegments,
                effectSegments: coordinator.project.effectSegments,
                annotations: coordinator.project.annotations,
                annotationPixelsPerPoint: coordinator.project.annotationPixelsPerPoint,
                speedLabels: coordinator.project.speedLabels,
                videoSize: coordinator.project.videoSize,
                cursorTimeline: coordinator.cursorTimeline,
                cursorCIImage: coordinator.cursorCIImage,
                cursorSpriteBank: coordinator.cursorSpriteBank,
                cursorOverlayProvider: coordinator.cursorOverlayProvider,
                cuts: coordinator.project.trimRegions,
                motionBlur: coordinator.project.motionBlur,
                sourceFPS: coordinator.sourceFPS,
                cameraPlayer: coordinator.cameraPlayer,
                cameraOverlay: coordinator.project.cameraOverlay,
                keystrokeTimeline: coordinator.keystrokeTimeline,
                keystrokeOverlay: coordinator.project.keystrokeOverlay,
                captionTimeline: coordinator.captionTimeline,
                captionStyle: coordinator.project.captionStyle,
                cornerRadius: cornerRadius,
                selection: coordinator.selectedEffectSegment.flatMap {
                    $0.blurTrack == nil ? nil : ($0.id, coordinator.blurFollow)
                }
            )

            VideoAnnotationOverlay(coordinator: coordinator)
                .padding(blurRegionInsets)
            BlurRegionOverlay(coordinator: coordinator)
                .padding(blurRegionInsets)
        }
    }

    /// Renders the framed preview at a given preview→source scale.
    ///
    /// `displayScale` converts source-pixel units (slider values for
    /// cornerRadius / padding / shadowRadius) into view points. This keeps
    /// the preview visually consistent with the exported video, which is
    /// drawn in source space by `FrameCompositor`.
    private func previewWithBackground(displayScale: CGFloat) -> some View {
        let scaledCorner = frameCornerRadius * displayScale
        let (canvasSize, frameRect) = canvasLayout
        // `frameRect` has a bottom-left origin.
        let insets = EdgeInsets(
            top: (canvasSize.height - frameRect.maxY) * displayScale,
            leading: frameRect.minX * displayScale,
            bottom: frameRect.minY * displayScale,
            trailing: (canvasSize.width - frameRect.maxX) * displayScale
        )
        let scaledShadowRadius = bg.shadowRadius * displayScale
        let drawsWholeCanvas = coordinator.project.hasVisibleCameraOverlay || coordinator.hasVisibleKeystrokeOverlay
            || coordinator.hasVisibleCaptions || !coordinator.project.speedLabels.isEmpty
        let showsShadow = bg.shadowEnabled && !drawsWholeCanvas

        return ZStack {
            // Flat background rectangle — no corner clipping. Matches
            // Annotate's BeautifyBackground structure exactly.
            if !drawsWholeCanvas {
                backgroundFill
            }

            // One view for both cases: a new one would stay empty until playback
            // delivers its first frame.
            metalPreview(
                cornerRadius: drawsWholeCanvas ? 0 : scaledCorner,
                backgroundStyle: drawsWholeCanvas ? bg : EditorKit.BackgroundStyle(enabled: false),
                blurRegionInsets: drawsWholeCanvas ? insets : EdgeInsets()
            )
            .shadow(
                color: showsShadow ? .black.opacity(bg.shadowOpacity) : .clear,
                radius: showsShadow ? scaledShadowRadius : 0,
                y: showsShadow ? scaledShadowRadius * 0.3 : 0
            )
            .padding(drawsWholeCanvas ? EdgeInsets() : insets)
        }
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
            // Second player view blurred as backdrop. The overlay keeps its overflow
            // from enlarging the canvas.
            Color.clear
                .overlay {
                    MetalPreviewView(
                        player: coordinator.player,
                        playerItem: coordinator.playerItem,
                        backgroundStyle: EditorKit.BackgroundStyle(enabled: false),
                        zoomSegments: [],
                        effectSegments: [],
                        videoSize: coordinator.project.videoSize,
                        cursorTimeline: nil,
                        cursorCIImage: nil,
                        cursorOverlayProvider: nil
                    )
                    .aspectRatio(videoAspectRatio, contentMode: .fill)
                    .scaleEffect(1.15)
                    .blur(radius: 40, opaque: true)
                    .saturation(1.8)
                    .contrast(0.95)
                }
                .clipped()
                .allowsHitTesting(false)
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
