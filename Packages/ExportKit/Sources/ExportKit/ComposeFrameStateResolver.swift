// Packages/ExportKit/Sources/ExportKit/ComposeFrameStateResolver.swift

import CoreGraphics
import CoreImage
import EditorKit
import Foundation

/// Shared per-frame overlay and effect state resolver used across standard (`FrameEffects`)
/// and fork (`CompositorExporter`) MP4/GIF/HTML compositing pipelines prior to `FrameCompositor.compose`.
struct ComposeFrameStateResolver: Sendable {
    let sourceDisplaySize: CGSize
    let cursorTimeline: SmoothedCursorTimeline?
    let zoomInterpolator: ZoomInterpolator?
    let cursorImage: SendableCIImage
    let cursorSprites: CursorSpriteBank?
    let cursorOverlayProvider: CursorOverlayProvider?
    let motionBlur: MotionBlurLevel
    let camera: CameraFrameSampler?
    let cameraOverlay: CameraOverlayStyle
    let keystrokeTimeline: KeystrokeTimeline?
    let keystrokeOverlay: KeystrokeOverlayStyle
    let captionTimeline: CaptionTimeline?
    let captionStyle: CaptionStyle
    let subtitleIndex: SubtitleTimelineIndex?
    let subtitleStyle: SubtitleStyle

    init(
        sourceDisplaySize: CGSize,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        cursorImage: SendableCIImage,
        cursorSprites: CursorSpriteBank?,
        cursorOverlayProvider: CursorOverlayProvider?,
        motionBlur: MotionBlurLevel,
        camera: CameraFrameSampler?,
        cameraOverlay: CameraOverlayStyle,
        keystrokeTimeline: KeystrokeTimeline?,
        keystrokeOverlay: KeystrokeOverlayStyle,
        captionTimeline: CaptionTimeline?,
        captionStyle: CaptionStyle,
        subtitleIndex: SubtitleTimelineIndex? = nil,
        subtitleStyle: SubtitleStyle = .default
    ) {
        self.sourceDisplaySize = sourceDisplaySize
        self.cursorTimeline = cursorTimeline
        self.zoomInterpolator = zoomInterpolator
        self.cursorImage = cursorImage
        self.cursorSprites = cursorSprites
        self.cursorOverlayProvider = cursorOverlayProvider
        self.motionBlur = motionBlur
        self.camera = camera
        self.cameraOverlay = cameraOverlay
        let showsKeystrokes = keystrokeOverlay.enabled
            && keystrokeTimeline?.hasVisibleEvents(shortcutsOnly: keystrokeOverlay.shortcutsOnly) == true
        self.keystrokeTimeline = showsKeystrokes ? keystrokeTimeline : nil
        self.keystrokeOverlay = keystrokeOverlay
        self.captionTimeline = captionStyle.enabled && captionTimeline?.isEmpty == false ? captionTimeline : nil
        self.captionStyle = captionStyle
        self.subtitleIndex = subtitleIndex
        self.subtitleStyle = subtitleStyle
    }

    /// Keystrokes, captions, subtitles, and the camera feed change while the screen is still,
    /// when a recording has no source video frames to draw them on.
    var hasTimedOverlays: Bool {
        keystrokeTimeline != nil
            || captionTimeline != nil
            || (camera != nil && cameraOverlay.enabled)
            || (subtitleStyle.enabled && subtitleIndex?.cues.isEmpty == false)
    }

    func compose(
        sourceImage: CIImage,
        at sourceTime: TimeInterval,
        previousSourceTime: TimeInterval?,
        compositor: FrameCompositor,
        effects: [RecordingEffectSegment] = [],
        partitionedEffects: FrameCompositor.PartitionedEffects? = nil,
        htmlOverlays: [(image: CIImage, rect: NormalizedRect)] = []
    ) -> CIImage {
        let sourceRect = CGRect(origin: .zero, size: sourceDisplaySize)

        let cursorPos = cursorTimeline?.position(at: sourceTime)
        let zoomTransform: FrameTransform
        if let interp = zoomInterpolator {
            zoomTransform = interp.transform(at: sourceTime, cursorPosition: cursorPos)
        } else {
            zoomTransform = .identity
        }

        let blurParams: MotionBlurParameters
        if motionBlur != .off,
           let interp = zoomInterpolator,
           let prevTime = previousSourceTime {
            let prevCursor = cursorTimeline?.position(at: prevTime)
            blurParams = .compute(
                from: interp.transform(at: prevTime, cursorPosition: prevCursor),
                to: zoomTransform,
                frameSize: sourceDisplaySize,
                level: motionBlur
            )
        } else {
            blurParams = .none
        }

        let resolvedCursor = cursor(at: sourceTime)
        let clickRipple: CIImage? = (cursorSprites?.targetHeight ?? cursorImage.image?.extent.height).flatMap { height in
            guard let provider = cursorOverlayProvider else { return nil }
            if provider.styleConfig.clickRippleRadius > 0 {
                return provider.rippleImage(at: sourceTime)
            }
            return provider.rippleImage(at: sourceTime, fullRadius: height * 1.3)
        }

        let activeCue: SubtitleCue? = subtitleStyle.enabled
            ? subtitleIndex?.cue(at: sourceTime)
            : nil

        return compositor.compose(
            frame: sourceImage.cropped(to: sourceRect),
            zoomTransform: zoomTransform,
            cursorPosition: cursorPos.map { CGPoint(x: $0.x, y: $0.y) },
            cursorImage: resolvedCursor?.image,
            cursorHotspot: resolvedCursor?.hotspot,
            clickRipple: clickRipple,
            time: sourceTime,
            effects: partitionedEffects == nil ? effects : [],
            partitionedEffects: partitionedEffects,
            motionBlur: blurParams,
            cameraFrame: camera?.frame(at: sourceTime),
            cameraOverlay: cameraOverlay,
            keystrokeDisplay: keystrokeTimeline?.activeDisplay(
                at: sourceTime,
                shortcutsOnly: keystrokeOverlay.shortcutsOnly
            ),
            keystrokeStyle: keystrokeOverlay,
            captionText: captionTimeline?.activeCue(at: sourceTime)?.text,
            captionStyle: captionStyle,
            subtitleCue: activeCue,
            subtitleStyle: subtitleStyle,
            htmlOverlays: htmlOverlays
        )
    }

    /// Resolves source time (and previous source time) via `timelineMap`, composes the frame,
    /// and fits it to `targetSize`.
    func composeAndFit(
        sourceImage: CIImage,
        outputTime: TimeInterval,
        frameDuration: TimeInterval,
        timelineMap: TimelineMap,
        compositor: FrameCompositor,
        partitionedEffects: FrameCompositor.PartitionedEffects,
        targetSize: CGSize,
        htmlOverlays: [(image: CIImage, rect: NormalizedRect)] = []
    ) -> CIImage {
        let sourceTimeSec = timelineMap.sourceTime(forOutputTime: outputTime)?.sourceTime
            ?? max(0, outputTime)
        let prevOutputTime = max(0, outputTime - frameDuration)
        let prevSourceTimeSec = timelineMap.sourceTime(forOutputTime: prevOutputTime)?.sourceTime
            ?? max(0, prevOutputTime)
        let composed = compose(
            sourceImage: sourceImage,
            at: sourceTimeSec,
            previousSourceTime: prevSourceTimeSec,
            compositor: compositor,
            partitionedEffects: partitionedEffects,
            htmlOverlays: htmlOverlays
        )
        return Self.fitImage(composed, to: targetSize)
    }

    static func fitImage(_ image: CIImage, to targetSize: CGSize) -> CIImage {
        let outputRect = CGRect(origin: .zero, size: targetSize)
        let currentExtent = image.extent
        if abs(currentExtent.width - targetSize.width) > 0.5 || abs(currentExtent.height - targetSize.height) > 0.5,
           currentExtent.width > 0, currentExtent.height > 0 {
            let scaleX = targetSize.width / currentExtent.width
            let scaleY = targetSize.height / currentExtent.height
            return image
                .transformed(by: CGAffineTransform(translationX: -currentExtent.origin.x, y: -currentExtent.origin.y))
                .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
                .cropped(to: outputRect)
        }
        return image.cropped(to: outputRect)
    }

    private func cursor(at time: TimeInterval) -> (image: CIImage, hotspot: CGPoint?)? {
        if let cursorSprites {
            guard let cursorOverlayProvider else {
                let sprite = cursorSprites.sprite(for: .arrow)
                return (sprite.image, sprite.hotspot)
            }
            return cursorOverlayProvider.styledCursor(at: time, sprites: cursorSprites).map { ($0.image, $0.hotspot) }
        }
        guard let image = cursorImage.image else { return nil }
        guard let cursorOverlayProvider else { return (image, nil) }
        return cursorOverlayProvider.styledCursor(image, at: time).map { ($0, nil) }
    }
}
