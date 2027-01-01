// Packages/ExportKit/Sources/ExportKit/CompositorExporter.swift

import Foundation
import AVFoundation
import CoreImage
import EditorKit
import SharedKit

/// A wrapper that lets a non-`Sendable` `CIImage` cross isolation boundaries.
///
/// `CIImage` is immutable at runtime and thread-safe to read from multiple
/// actors, but Apple hasn't annotated it as `Sendable`. The `@unchecked
/// Sendable` escape hatch is the recommended pattern for values that the
/// SDK will eventually mark `Sendable` but hasn't yet.
///
/// Why a wrapper instead of `sending CIImage?` on the parameter: Swift 6.0
/// (Xcode 16.4, used on CI) does region-based isolation analysis that
/// refuses to "send" a value whose source is a computed property on an
/// `@MainActor` class — the backing storage stays in the actor's region.
/// Wrapping in a `Sendable` type disconnects the region so the value can
/// cross to a nonisolated callee. Swift 6.3 (Xcode 26) relaxes this and
/// accepts the bare `sending` parameter, hence the local-passes-CI-fails
/// divergence we hit.
public struct SendableCIImage: @unchecked Sendable {
    public let image: CIImage?
    public init(_ image: CIImage?) { self.image = image }
}

/// Exports a recording with visual effects, cuts and speed changes baked in, in a single pass.
///
/// The cursor is drawn from `cursorSprites`, which follow its recorded shape. Without them a
/// `cursorImage` is used for every shape, and without either the sprites are made from the project.
public enum CompositorExporter {

    public static func export(
        source: URL,
        project: RecordingProject,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        blurEffects: [RecordingEffectSegment] = [],
        cursorImage: SendableCIImage = SendableCIImage(nil),
        cursorSprites: CursorSpriteBank? = nil,
        cursorOverlayProvider: CursorOverlayProvider? = nil,
        keystrokeTimeline: KeystrokeTimeline? = nil,
        keystrokeOverlay: KeystrokeOverlayStyle = .default,
        captionTimeline: CaptionTimeline? = nil,
        captionStyle: CaptionStyle = .default,
        applyTrimRegions: Bool = true,
        destination: URL,
        quality: ExportQuality,
        codec: VideoCodec = .h264,
        audioMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        let video = try await SourceVideo.load(from: AVURLAsset(url: source))
        return try await SinglePassMP4Pipeline.export(
            source: source,
            trimRegions: applyTrimRegions ? project.trimRegions : [],
            speedSegments: project.effectSegments.speedSegments,
            effects: FrameEffects(
                sourceSize: video.displaySize,
                backgroundStyle: project.backgroundStyle,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoomInterpolator,
                blurEffects: blurEffects,
                annotations: project.annotations,
                annotationPixelsPerPoint: project.annotationPixelsPerPoint,
                speedLabels: project.speedLabels,
                cursorImage: cursorImage,
                cursorSprites: cursorSprites ?? defaultSprites(
                    for: project, cursorImage: cursorImage, provider: cursorOverlayProvider
                ),
                cursorOverlayProvider: cursorOverlayProvider,
                motionBlur: project.motionBlur,
                camera: await cameraSampler(for: project),
                cameraOverlay: project.cameraOverlay,
                keystrokeTimeline: keystrokeTimeline,
                keystrokeOverlay: keystrokeOverlay,
                captionTimeline: captionTimeline,
                captionStyle: captionStyle
            ),
            quality: quality,
            codec: codec,
            audioMix: audioMix,
            normalizeAudio: normalizeAudio,
            destination: destination,
            progress: progress,
            status: status
        )
    }

    public static func exportGIF(
        source: URL,
        project: RecordingProject,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        blurEffects: [RecordingEffectSegment] = [],
        cursorImage: SendableCIImage = SendableCIImage(nil),
        cursorSprites: CursorSpriteBank? = nil,
        cursorOverlayProvider: CursorOverlayProvider? = nil,
        keystrokeTimeline: KeystrokeTimeline? = nil,
        keystrokeOverlay: KeystrokeOverlayStyle = .default,
        captionTimeline: CaptionTimeline? = nil,
        captionStyle: CaptionStyle = .default,
        applyTrimRegions: Bool = true,
        destination: URL,
        quality: ExportQuality,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        let video = try await SourceVideo.load(from: AVURLAsset(url: source))
        return try await GIFExporter.export(
            source: source,
            trimRegions: applyTrimRegions ? project.trimRegions : [],
            speedSegments: project.effectSegments.speedSegments,
            effects: FrameEffects(
                sourceSize: video.displaySize,
                backgroundStyle: project.backgroundStyle,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoomInterpolator,
                blurEffects: blurEffects,
                annotations: project.annotations,
                annotationPixelsPerPoint: project.annotationPixelsPerPoint,
                speedLabels: project.speedLabels,
                cursorImage: cursorImage,
                cursorSprites: cursorSprites ?? defaultSprites(
                    for: project, cursorImage: cursorImage, provider: cursorOverlayProvider
                ),
                cursorOverlayProvider: cursorOverlayProvider,
                motionBlur: project.motionBlur,
                camera: await cameraSampler(for: project),
                cameraOverlay: project.cameraOverlay,
                keystrokeTimeline: keystrokeTimeline,
                keystrokeOverlay: keystrokeOverlay,
                captionTimeline: captionTimeline,
                captionStyle: captionStyle
            ),
            quality: quality,
            destination: destination,
            progress: progress,
            status: status
        )
    }
}

private func defaultSprites(
    for project: RecordingProject, cursorImage: SendableCIImage, provider: CursorOverlayProvider?
) -> CursorSpriteBank? {
    guard project.showsCursor, cursorImage.image == nil, provider != nil else { return nil }
    return VectorCursorRenderer.makeBank(targetHeight: project.cursorTargetHeight * project.clampedCursorScale)
}

/// A camera video that can't be read is left out rather than failing the export.
private func cameraSampler(for project: RecordingProject) async -> CameraFrameSampler? {
    guard project.hasVisibleCameraOverlay, let url = project.cameraVideoURL,
          FileManager.default.isReadableFile(atPath: url.path) else { return nil }
    do {
        return try await CameraFrameSampler(url: url)
    } catch {
        NSLog("[Capso] Exporting without the camera: %@", String(describing: error))
        return nil
    }
}

extension AVMutableVideoComposition {
    /// Renders evenly spaced frames instead of following the timing of the source's frames.
    func useFixedFrameRate(_ fps: Double) {
        sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        frameDuration = CMTime(fps: fps)
    }
}

private extension CMTime {
    init(fps: Double) {
        self.init(value: 1, timescale: max(1, CMTimeScale(fps.rounded())))
    }
}

/// Everything needed to render one edited frame.
struct FrameEffects: Sendable {
    let sourceSize: CGSize
    let compositor: FrameCompositor
    let cursorTimeline: SmoothedCursorTimeline?
    let zoomInterpolator: ZoomInterpolator?
    let speedLabels: SpeedLabelTimeline
    let annotations: [VideoAnnotation]
    let blurEffects: [RecordingEffectSegment]
    let cursorImage: SendableCIImage
    let cursorSprites: CursorSpriteBank?
    let cursorOverlayProvider: CursorOverlayProvider?
    let motionBlur: MotionBlurLevel
    let camera: CameraFrameSampler?
    let cameraOverlay: CameraOverlayStyle
    /// `nil` when no keystrokes would be visible.
    let keystrokeTimeline: KeystrokeTimeline?
    let keystrokeOverlay: KeystrokeOverlayStyle
    /// `nil` when no captions would be visible.
    let captionTimeline: CaptionTimeline?
    let captionStyle: CaptionStyle

    init(
        sourceSize: CGSize,
        backgroundStyle: BackgroundStyle,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        blurEffects: [RecordingEffectSegment],
        annotations: [VideoAnnotation] = [],
        annotationPixelsPerPoint: CGFloat = 1,
        speedLabels: SpeedLabelTimeline = .init(),
        cursorImage: SendableCIImage,
        cursorSprites: CursorSpriteBank?,
        cursorOverlayProvider: CursorOverlayProvider?,
        motionBlur: MotionBlurLevel,
        camera: CameraFrameSampler?,
        cameraOverlay: CameraOverlayStyle,
        keystrokeTimeline: KeystrokeTimeline?,
        keystrokeOverlay: KeystrokeOverlayStyle,
        captionTimeline: CaptionTimeline?,
        captionStyle: CaptionStyle
    ) {
        self.sourceSize = sourceSize
        self.compositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: backgroundStyle,
            outputScale: 1.0,
            annotationPixelsPerPoint: annotationPixelsPerPoint
        )
        self.cursorTimeline = cursorTimeline
        self.zoomInterpolator = zoomInterpolator
        self.speedLabels = speedLabels
        self.annotations = annotations
        self.blurEffects = blurEffects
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
    }

    struct Timing: Sendable {
        let fps: Double
        var fixed = false
        var holds = IndexSet()
        // The first tick of a retained piece represents its exact edit point.
        var joins: [Int: Double] = [:]
        var sourceMasks: [RecordingEffectSegment]?

        // If the last piece ends before its first grid tick, let the reader
        // sample that piece once. Its output PTS and the session end stay exact.
        func extendShortTail(of track: AVAssetTrack, duration: Double) {
            guard fixed, !joins.isEmpty, let last = joins.keys.max(),
                  Double(last) / fps >= duration, let start = joins[last],
                  let video = track as? AVMutableCompositionTrack else { return }
            let range = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 90_000),
                end: CMTime(seconds: duration, preferredTimescale: 90_000)
            )
            video.scaleTimeRange(range, toDuration: CMTime(fps: fps))
        }

        func join(at time: Double) -> Double? {
            guard !joins.isEmpty, time.isFinite else { return nil }
            return joins[Int((time * fps).rounded())]
        }

        func holdsPreviousFrame(at time: Double) -> Bool {
            !holds.isEmpty && time.isFinite && holds.contains(Int((time * fps).rounded()))
        }
    }

    /// Preserve source timestamps on continuous recordings. Only switch clocks if
    /// an animation actually changes between two screen samples.
    func timing(for video: SourceVideo, timeline: CompositionTimeline) async -> Timing {
        var source = Timing(fps: video.fps)
        var animated = Timing(fps: max(30, video.steadyFPS.rounded()), fixed: true)
        // A cut can skip every change, leaving two individually constant pieces.
        // Source timing has no obligation to provide a sample at their join.
        let edited = timeline.segments.count > 1 || (timeline.segments.first?.sourceStart ?? 0) > 0
        for piece in timeline.segments.dropFirst() {
            let first = Int(ceil(piece.compositionStart * animated.fps - 1e-8))
            animated.joins[first] = piece.compositionStart
        }
        if !speedLabels.isEmpty || !annotations.isEmpty || keystrokeTimeline != nil || captionTimeline != nil { return animated }
        let needsIndependentFrames = !blurEffects.isEmpty || camera != nil
        guard cursorTimeline != nil || zoomInterpolator != nil || needsIndependentFrames else {
            return timeline.hasSpeedChanges ? Timing(fps: video.steadyFPS, fixed: true) : source
        }
        // Sample cursors use media time. The track edit can offset that time
        // (for example, to accommodate frame reordering).
        guard let edits = try? await video.track.load(.segments).filter({ !$0.isEmpty }),
              edits.count == 1, let mapping = edits.first?.timeMapping,
              mapping.source.duration == mapping.target.duration,
              let cursor = video.track.makeSampleCursor(presentationTimeStamp: mapping.source.start)
        else { return animated }
        let shift = (mapping.target.start - mapping.source.start).seconds
        let lastTime = mapping.target.end.seconds
        guard shift.isFinite, lastTime.isFinite else { return animated }

        // Preserve source timing through jitter and isolated dropped frames.
        let gapThreshold: TimeInterval = 0.1
        var result = animated
        result.fixed = edited || timeline.hasSpeedChanges
        var masks = blurEffects
        repeat {
            let start = cursor.presentationTimeStamp.seconds + shift
            let advanced = cursor.stepInPresentationOrder(byCount: 1) == 1
            let end = advanced ? cursor.presentationTimeStamp.seconds + shift : lastTime
            guard start.isFinite, end.isFinite else { return animated }
            if start >= lastTime { break }
            if end - start > gapThreshold || (camera != nil && end - start > 1.5 / animated.fps) {
                inspectGap(start..<end, timeline: timeline, timing: &result)
            } else if !result.fixed {
                // On a continuous track protect the whole sample containing the onset.
                // A sub-frame mask edge must not re-clock every frame of the movie.
                for i in masks.indices where start < masks[i].startTime && masks[i].startTime < end {
                    masks[i].startTime = start
                }
            }
            if !advanced { break }
        } while !Task.isCancelled
        if result.fixed {
            for tick in result.joins.keys { result.holds.remove(tick) }
            return result
        }
        source.sourceMasks = masks
        return source
    }

    /// Cuts can start inside a held sample. Never carry a previous frame across a cut.
    private func inspectGap(_ gap: Range<Double>, timeline: CompositionTimeline, timing: inout Timing) {
        for piece in timeline.segments {
            let lower = max(gap.lowerBound, piece.sourceStart)
            let upper = min(gap.upperBound, piece.sourceStart + piece.sourceDuration)
            guard lower < upper else { continue }
            func tick(_ sourceTime: Double) -> Int {
                let time = piece.compositionStart + (sourceTime - piece.sourceStart) / piece.speed
                return Int(ceil(time * timing.fps - 1e-8))
            }
            let first = max(0, tick(lower))
            let limit = tick(upper)
            guard limit > first else { continue }
            // The camera has its own clock. Never hold it just because the screen is still.
            if camera != nil {
                if limit > first + 1 { timing.fixed = true }
                continue
            }
            var previousTime = lower
            var previous = pointer(at: lower)
            var changed = true
            for tick in first..<limit {
                let time = timeline.sourceTime(forCompositionTime: timing.joins[tick] ?? Double(tick) / timing.fps)
                let frame = pointer(at: time)
                let maskChanged = blurEffects.blurChanges(from: previousTime, to: time)
                // Keep a settling tick for motion blur and both edges of the gap.
                if frame != previous || maskChanged {
                    timing.fixed = true
                } else if !changed && tick + 1 < limit {
                    timing.holds.insert(tick)
                }
                previousTime = time
                changed = frame != previous
                previous = frame
            }
        }
    }

    private func pointer(at time: Double) -> PointerFrame {
        PointerFrame(at: time, timeline: cursorTimeline, overlay: cursorOverlayProvider, zoom: zoomInterpolator)
    }

    /// Rendered frames are Rec. 709; the writer has to tag them the same way.
    static var outputColorProperties: [String: Any] {
        [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
    }

    /// Effects are keyed to source time, so composition time goes through `timeline` first.
    func makeVideoComposition(
        for asset: AVAsset,
        timeline: CompositionTimeline,
        targetSize: CGSize,
        timing: Timing
    ) async throws -> AVMutableVideoComposition {
        let fps = timing.fps
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let frameDuration = 1.0 / max(1, fps)
        // Track edits are quantized to 1/600 s. Bias the onset toward coverage
        // when rounding puts a retained boundary just before the requested mask.
        let masks = timing.sourceMasks ?? blurEffects.map { mask in
            var adjusted = mask
            adjusted.startTime = (mask.startTime * 600).rounded(.down) / 600
            return adjusted
        }
        let joins = timing.joins
        let composition = try await AVMutableVideoComposition.videoComposition(
            with: asset,
            applyingCIFiltersWithHandler: { request in
                let pts = request.compositionTime.seconds
                let time = joins.isEmpty ? pts : joins[Int((pts * fps).rounded())] ?? pts
                // A stretched sub-frame tail still samples its original source interval.
                let sample = pts >= timeline.totalDuration && time < pts
                    ? time + (pts - time) * fps * (timeline.totalDuration - time) : pts
                let image = render(
                    request.sourceImage,
                    at: timeline.sourceTime(forCompositionTime: time),
                    sampleTime: time == pts ? nil : timeline.sourceTime(forCompositionTime: sample),
                    previousTime: timeline.previousSourceTime(forCompositionTime: time, frameDuration: frameDuration),
                    targetSize: targetSize,
                    masks: masks
                )
                request.finish(with: image, context: ciContext)
            }
        )
        composition.renderSize = targetSize
        if timing.fixed {
            composition.useFixedFrameRate(fps)
        } else {
            composition.frameDuration = CMTime(fps: fps)
        }
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return composition
    }

    private func zoomTransform(at time: TimeInterval) -> FrameTransform {
        let cursorPosition = cursorTimeline?.position(at: time)
        return zoomInterpolator?.transform(
            at: time,
            cursorPosition: cursorPosition.map { (x: $0.x, y: $0.y) }
        ) ?? .identity
    }

    /// Click squeeze and idle fade are baked into the image; `nil` when the cursor is hidden.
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

    func render(
        _ frame: CIImage,
        at time: TimeInterval,
        sampleTime: TimeInterval?,
        previousTime: TimeInterval,
        targetSize: CGSize,
        masks: [RecordingEffectSegment]
    ) -> CIImage {
        let cursorPosition = cursorTimeline?.position(at: time)
        let zoomTransform = zoomTransform(at: time)
        let blurParams: MotionBlurParameters = motionBlur == .off || zoomInterpolator == nil
            ? .none
            : .compute(
                from: self.zoomTransform(at: previousTime),
                to: zoomTransform,
                frameSize: sourceSize,
                level: motionBlur
            )

        let cursor = cursor(at: time)
        let ripple = (cursorSprites?.targetHeight ?? cursorImage.image?.extent.height).flatMap { height in
            cursorOverlayProvider?.rippleImage(at: time, fullRadius: height * 1.3)
        }

        var result = compositor.compose(
            frame: frame.cropped(to: CGRect(origin: .zero, size: sourceSize)),
            zoomTransform: zoomTransform,
            cursorPosition: cursorPosition.map { CGPoint(x: $0.x, y: $0.y) },
            cursorImage: cursor?.image,
            cursorHotspot: cursor?.hotspot,
            clickRipple: ripple,
            blurEffects: masks,
            annotations: annotations,
            speedLabel: speedLabels.active(at: time),
            time: time,
            sampleTime: sampleTime,
            motionBlur: blurParams,
            cameraFrame: camera?.frame(at: time),
            cameraOverlay: cameraOverlay,
            keystrokeDisplay: keystrokeTimeline?.activeDisplay(at: time, shortcutsOnly: keystrokeOverlay.shortcutsOnly),
            keystrokeStyle: keystrokeOverlay,
            captionText: captionTimeline?.activeCue(at: time)?.text,
            captionStyle: captionStyle
        )

        let outputSize = compositor.outputSize
        if targetSize != outputSize {
            // Fill rather than fit: rounding to even sizes would otherwise leave a hairline edge.
            let scale = max(targetSize.width / outputSize.width, targetSize.height / outputSize.height)
            result = result.transformed(
                by: CGAffineTransform(scaleX: scale, y: scale),
                highQualityDownsample: true
            )
        }
        return result.cropped(to: CGRect(origin: .zero, size: targetSize))
    }
}
