// Packages/ExportKit/Sources/ExportKit/CompositorExporter.swift

import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import EditorKit
import Foundation
import ImageIO
import Metal
import os
import SharedKit

/// Process-wide Metal-backed `CIContext` shared across export pipelines.
///
/// `CIContext` is thread-safe and expensive to construct (Metal pipeline/shader setup).
/// Disabling intermediate caching prevents sequential export frames from accumulating
/// single-use GPU textures in VRAM.
enum ExportCIContext {
    /// Shared Metal-backed `CIContext` for `AVVideoComposition` filter pipelines.
    /// Keeps `.cacheIntermediates: true` (default) so CoreImage caches static per-export
    /// subgraphs (background gradients, rounded-corner masks, drop shadows) across frames.
    static let shared: CIContext = {
        let options: [CIContextOption: Any] = [
            .useSoftwareRenderer: false,
            .allowLowPower: false,
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }()
}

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

/// Exports a recording with visual effects, trims, speed/freeze edits, and mixed audio
/// baked in during a **single encode pass**.
///
/// The cursor is drawn from `cursorSprites`, which follow its recorded shape. Without them a
/// `cursorImage` is used for every shape, and without either the sprites are made from the project.
///
/// - Standard projects (including upstream speed segments, motion blur, camera overlay,
///   keystrokes, captions, per-track audio mix & normalization) use `SinglePassMP4Pipeline`
///   and `GIFExporter`.
/// - Projects using fork-specific timeline/visual features (crop, `CanvasAspectRatio`,
///   device frame, spotlight, 3D motion, stickers, bilingual subtitles, HTML motion overlays,
///   freeze frames, `SpeedSegment`, or `AudioMixSettings` ducking/loudness) use
///   `ExportCompositionBuilder` + `MP4Exporter` / async HTML single-pass pipelines.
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
        precomputedNormalizationPlan: AudioNormalizationPlan? = nil,
        duckingRamps: [AudioVolumeRamp] = [],
        loudnessGainDB: Double? = nil,
        htmlRasterizer: (any HTMLFrameRasterizing)? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else {
            throw ExportError.sourceFileNotFound
        }

        let hasForkTimeline = applyTrimRegions && (!project.speedSegments.isEmpty || !project.freezeFrameSegments.isEmpty)
        let hasForkAudio = !duckingRamps.isEmpty || loudnessGainDB != nil || project.audioMix != .default
        let hasHTML = htmlRasterizer != nil && project.effectSegments.contains { $0.kind == .htmlOverlay }
        let hasForkVisual = project.cropRect != nil
            || project.aspectRatio != .auto
            || project.deviceFrame.kind != .none
            || (project.subtitleStyle.enabled && !project.subtitleCues.isEmpty)
            || project.effectSegments.contains {
                $0.kind == .spotlight || $0.kind == .motion3d || $0.kind == .sticker
            }

        let needsForkPipeline = hasForkTimeline || hasForkAudio || hasHTML || hasForkVisual
        if !needsForkPipeline {
            let video = try await SourceVideo.load(from: AVURLAsset(url: source))
            let resolvedBlur = blurEffects.isEmpty
                ? project.effectSegments.filter { $0.kind == .blur }
                : blurEffects
            return try await SinglePassMP4Pipeline.export(
                source: source,
                trimRegions: applyTrimRegions ? project.trimRegions : [],
                speedSegments: project.effectSegments.speedSegments,
                effects: FrameEffects(
                    sourceSize: video.displaySize,
                    backgroundStyle: project.backgroundStyle,
                    cursorTimeline: cursorTimeline,
                    zoomInterpolator: zoomInterpolator,
                    blurEffects: resolvedBlur,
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
                precomputedNormalizationPlan: precomputedNormalizationPlan,
                destination: destination,
                progress: progress,
                status: status
            )
        }

        let tracker = ExportProgressTracker(progress: progress, status: status)
        tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

        let asset = AVURLAsset(url: source)
        let trimRegions = applyTrimRegions ? project.trimRegions : []
        let speedSegments = applyTrimRegions ? mergedForkSpeedSegments(for: project) : []
        let mutedSourceRanges = applyTrimRegions ? mutedSpeedSourceRanges(for: project) : []
        let freezeSegments = applyTrimRegions ? project.freezeFrameSegments : []

        if applyTrimRegions && (!trimRegions.isEmpty || !speedSegments.isEmpty || !freezeSegments.isEmpty) {
            tracker.report(stage: .trimming, fraction: 0.04)
        }

        let built = try await ExportCompositionBuilder.build(
            asset: asset,
            trimRegions: trimRegions,
            speedSegments: speedSegments,
            freezeFrameSegments: freezeSegments,
            audioMixSettings: project.audioMix,
            trackMix: audioMix,
            normalizeAudio: normalizeAudio,
            precomputedNormalizationPlan: precomputedNormalizationPlan,
            mutedSourceRanges: mutedSourceRanges,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB
        )

        guard built.videoTrack != nil else {
            throw ExportError.frameExtractionFailed
        }

        let effectiveEffects: [RecordingEffectSegment] = {
            if blurEffects.isEmpty {
                return project.effectSegments
            }
            let nonBlur = project.effectSegments.filter { $0.kind != .blur }
            return blurEffects + nonBlur
        }()
        let htmlSegments = project.effectSegments.filter { $0.kind == .htmlOverlay }
        let compositor = makeCompositor(for: built.orientedSize, project: project, quality: quality)
        let effectiveZoomInterpolator = zoomInterpolator?.withCropRect(
            project.cropRect,
            cursorTimeline: cursorTimeline
        )
        let effectiveCodec = VideoCodecSettings.resolvedCodec(for: codec)
        let subtitleIndex = SubtitleTimelineIndex(cues: project.subtitleCues)
        let overlayInputs = await makeForkOverlayInputs(
            for: project,
            cursorImage: cursorImage,
            cursorSprites: cursorSprites,
            cursorOverlayProvider: cursorOverlayProvider,
            keystrokeTimeline: keystrokeTimeline,
            keystrokeOverlay: keystrokeOverlay,
            captionTimeline: captionTimeline,
            captionStyle: captionStyle
        )

        if let htmlRasterizer, !htmlSegments.isEmpty {
            return try await exportMP4WithAsyncHTMLPipeline(
                built: built,
                compositor: compositor,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: effectiveZoomInterpolator,
                effects: effectiveEffects,
                subtitleIndex: subtitleIndex,
                subtitleStyle: project.subtitleStyle,
                htmlSegments: htmlSegments,
                htmlRasterizer: htmlRasterizer,
                cursorImage: cursorImage,
                cursorOverlayProvider: cursorOverlayProvider,
                overlayInputs: overlayInputs,
                destination: destination,
                quality: quality,
                codec: effectiveCodec,
                tracker: tracker
            )
        }

        if let compVideo = built.videoTrack,
           DirectMetalCompositedExporter.canUseDirectPipeline(
               videoTrack: compVideo,
               preferredTransform: built.preferredTransform
           ) {
            let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: "mp4")
            defer { staging.cleanup() }

            let outSize = VideoCodecSettings.targetSize(for: compositor.outputSize, quality: .maximum)
            let baseFPS = max(1, Int32(built.nominalFrameRate.rounded()))
            let hasRetiming = built.slices.contains { $0.kind == .freezeFrame || abs($0.rate - 1.0) > 0.001 }
            let fixedRate = overlayInputs.hasTimedOverlays || hasRetiming
            let fps = overlayInputs.hasTimedOverlays ? max(30, baseFPS) : baseFPS
            let frameDurationSec = 1.0 / Double(fps)
            let timelineMap = built.timelineMap
            let partitionedEffects = FrameCompositor.PartitionedEffects(effects: effectiveEffects)
            let sourceDisplaySize = built.orientedSize
            let totalDuration = max(0.001, built.outputDuration)
            let sessionRange = CMTimeRange(
                start: .zero,
                duration: built.composition.duration > .zero
                    ? built.composition.duration
                    : CMTime(seconds: totalDuration, preferredTimescale: 600)
            )

            let audioConfig: DirectMetalCompositedExporter.AudioLaneConfig? = built.audioTracks.isEmpty
                ? nil
                : DirectMetalCompositedExporter.AudioLaneConfig(
                    tracks: built.audioTracks,
                    audioMix: built.audioMix,
                    audioTimePitchAlgorithm: nil,
                    pcmSettings: AudioMixHelper.pcmMixSettings,
                    aacSettings: AudioMixHelper.aacOutputSettings(for: quality),
                    postMixGain: built.postMixAudioGain,
                    applySoftLimiter: built.applyNormalizationLimiter
                )

            let writerSettings = VideoCodecSettings.videoOutputSettings(
                size: outSize,
                fps: Double(fps),
                quality: quality,
                codec: effectiveCodec
            )

            tracker.report(stage: .compositing, fraction: 0.08, forceEmit: true)

            try await DirectMetalCompositedExporter.exportMP4(
                asset: built.composition,
                videoTrack: compVideo,
                sessionRange: sessionRange,
                targetSize: outSize,
                fps: Double(fps),
                fixedFrameRate: fixedRate,
                videoWriterSettings: writerSettings,
                audioConfig: audioConfig,
                ciContext: makeExportCIContext(),
                destination: staging.stagingURL,
                useRec709ColorSpace: false,
                composeFrame: { sourceImage, outputTimeSec, _ in
                    let sourceTimeSec = timelineMap.sourceTime(forOutputTime: outputTimeSec)?.sourceTime
                        ?? max(0, outputTimeSec)
                    let prevOutputTime = max(0, outputTimeSec - frameDurationSec)
                    let prevSourceTimeSec = timelineMap.sourceTime(forOutputTime: prevOutputTime)?.sourceTime
                        ?? max(0, prevOutputTime)
                    let composed = composeBaseFrame(
                        sourceImage: sourceImage,
                        sourceDisplaySize: sourceDisplaySize,
                        sourceTime: sourceTimeSec,
                        previousSourceTime: prevSourceTimeSec,
                        compositor: compositor,
                        cursorTimeline: cursorTimeline,
                        zoomInterpolator: effectiveZoomInterpolator,
                        effects: [],
                        partitionedEffects: partitionedEffects,
                        subtitleIndex: subtitleIndex,
                        subtitleStyle: project.subtitleStyle,
                        htmlOverlays: [],
                        cursorImage: cursorImage.image,
                        cursorOverlayProvider: cursorOverlayProvider,
                        overlayInputs: overlayInputs
                    )
                    return fitImage(composed, to: outSize)
                },
                onProgress: { rawFraction in
                    let mapped = min(0.96, 0.08 + 0.88 * rawFraction)
                    tracker.report(stage: .compositing, fraction: mapped)
                }
            )

            tracker.report(stage: .finalizing, fraction: 0.97)
            try staging.commit()
            tracker.finish()
            return destination
        }

        let videoComposition = try await buildVideoComposition(
            built: built,
            compositor: compositor,
            cursorTimeline: cursorTimeline,
            zoomInterpolator: effectiveZoomInterpolator,
            effects: effectiveEffects,
            subtitleIndex: subtitleIndex,
            subtitleStyle: project.subtitleStyle,
            cursorImage: cursorImage,
            cursorOverlayProvider: cursorOverlayProvider,
            overlayInputs: overlayInputs,
            useIndependentFrameTiming: overlayInputs.hasTimedOverlays
        )

        return try await MP4Exporter.export(
            builtComposition: built,
            videoComposition: videoComposition,
            quality: quality,
            codec: effectiveCodec,
            destination: destination,
            stage: .compositing,
            tracker: tracker
        )
    }

    /// Exports a composited, optionally trimmed/retimed project directly to an animated GIF
    /// in a single decode pass without creating intermediate MP4 files.
    public static func exportGIF(
        source: URL,
        project: RecordingProject,
        cursorTimeline: SmoothedCursorTimeline? = nil,
        zoomInterpolator: ZoomInterpolator? = nil,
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
        htmlRasterizer: (any HTMLFrameRasterizing)? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        let hasForkTimeline = applyTrimRegions && (!project.speedSegments.isEmpty || !project.freezeFrameSegments.isEmpty)
        let hasHTML = htmlRasterizer != nil && project.effectSegments.contains { $0.kind == .htmlOverlay }
        let hasForkVisual = project.cropRect != nil
            || project.aspectRatio != .auto
            || project.deviceFrame.kind != .none
            || (project.subtitleStyle.enabled && !project.subtitleCues.isEmpty)
            || project.effectSegments.contains {
                $0.kind == .spotlight || $0.kind == .motion3d || $0.kind == .sticker
            }

        if !hasForkTimeline && !hasHTML && !hasForkVisual {
            guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else {
                throw ExportError.sourceFileNotFound
            }
            let video = try await SourceVideo.load(from: AVURLAsset(url: source))
            let resolvedBlur = blurEffects.isEmpty
                ? project.effectSegments.filter { $0.kind == .blur }
                : blurEffects
            return try await GIFExporter.export(
                source: source,
                trimRegions: applyTrimRegions ? project.trimRegions : [],
                speedSegments: project.effectSegments.speedSegments,
                effects: FrameEffects(
                    sourceSize: video.displaySize,
                    backgroundStyle: project.backgroundStyle,
                    cursorTimeline: cursorTimeline,
                    zoomInterpolator: zoomInterpolator,
                    blurEffects: resolvedBlur,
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

        return try await exportGIF(
            source: source,
            project: project,
            cursorTimeline: cursorTimeline,
            zoomInterpolator: zoomInterpolator,
            blurEffects: blurEffects,
            cursorImage: cursorImage,
            cursorSprites: cursorSprites,
            cursorOverlayProvider: cursorOverlayProvider,
            keystrokeTimeline: keystrokeTimeline,
            keystrokeOverlay: keystrokeOverlay,
            captionTimeline: captionTimeline,
            captionStyle: captionStyle,
            applyTrimRegions: applyTrimRegions,
            destination: destination,
            quality: quality,
            planOverride: nil,
            htmlRasterizer: htmlRasterizer,
            progress: progress,
            status: status
        )
    }

    static func exportGIF(
        source: URL,
        project: RecordingProject,
        cursorTimeline: SmoothedCursorTimeline? = nil,
        zoomInterpolator: ZoomInterpolator? = nil,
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
        planOverride: GIFExportPlan?,
        htmlRasterizer: (any HTMLFrameRasterizing)? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else {
            throw ExportError.sourceFileNotFound
        }

        let tracker = ExportProgressTracker(progress: progress, status: status)
        tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

        let asset = AVURLAsset(url: source)
        let trimRegions = applyTrimRegions ? project.trimRegions : []
        let speedSegments = applyTrimRegions ? mergedForkSpeedSegments(for: project) : []
        let freezeSegments = applyTrimRegions ? project.freezeFrameSegments : []

        let built = try await ExportCompositionBuilder.build(
            asset: asset,
            trimRegions: trimRegions,
            speedSegments: speedSegments,
            freezeFrameSegments: freezeSegments
        )

        guard built.videoTrack != nil else {
            throw ExportError.frameExtractionFailed
        }

        let effectiveEffects: [RecordingEffectSegment] = {
            if blurEffects.isEmpty {
                return project.effectSegments
            }
            let nonBlur = project.effectSegments.filter { $0.kind != .blur }
            return blurEffects + nonBlur
        }()
        let htmlSegments = project.effectSegments.filter { $0.kind == .htmlOverlay }
        let (compositor, plan) = makeGIFCompositor(
            for: built.orientedSize,
            project: project,
            quality: quality,
            totalSeconds: built.outputDuration,
            planOverride: planOverride
        )
        let effectiveZoomInterpolator = zoomInterpolator?.withCropRect(
            project.cropRect,
            cursorTimeline: cursorTimeline
        )
        let subtitleIndex = SubtitleTimelineIndex(cues: project.subtitleCues)
        let overlayInputs = await makeForkOverlayInputs(
            for: project,
            cursorImage: cursorImage,
            cursorSprites: cursorSprites,
            cursorOverlayProvider: cursorOverlayProvider,
            keystrokeTimeline: keystrokeTimeline,
            keystrokeOverlay: keystrokeOverlay,
            captionTimeline: captionTimeline,
            captionStyle: captionStyle
        )

        if let htmlRasterizer, !htmlSegments.isEmpty {
            return try await exportGIFWithAsyncHTMLPipeline(
                built: built,
                compositor: compositor,
                plan: plan,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: effectiveZoomInterpolator,
                effects: effectiveEffects,
                subtitleIndex: subtitleIndex,
                subtitleStyle: project.subtitleStyle,
                htmlSegments: htmlSegments,
                htmlRasterizer: htmlRasterizer,
                cursorImage: cursorImage,
                cursorOverlayProvider: cursorOverlayProvider,
                overlayInputs: overlayInputs,
                destination: destination,
                tracker: tracker
            )
        }

        if let compVideo = built.videoTrack,
           DirectMetalCompositedExporter.canUseDirectPipeline(
               videoTrack: compVideo,
               preferredTransform: built.preferredTransform
           ) {
            let outSize = CGSize(
                width: max(2, Int(plan.targetSize.width.rounded())),
                height: max(2, Int(plan.targetSize.height.rounded()))
            )
            let timelineMap = built.timelineMap
            let partitionedEffects = FrameCompositor.PartitionedEffects(effects: effectiveEffects)
            let sourceDisplaySize = built.orientedSize
            let frameDurationSec = plan.frameDuration.seconds > 0
                ? plan.frameDuration.seconds
                : (1.0 / max(1.0, plan.targetFps))

            return try await DirectMetalCompositedExporter.exportGIF(
                asset: built.composition,
                videoTrack: compVideo,
                timeRange: nil,
                plan: plan,
                totalSeconds: built.outputDuration,
                useIndependentFrameTiming: true,
                ciContext: makeExportCIContext(),
                destination: destination,
                composeFrame: { sourceImage, outputTimeSec, _ in
                    let sourceTimeSec = timelineMap.sourceTime(forOutputTime: outputTimeSec)?.sourceTime
                        ?? max(0, outputTimeSec)
                    let prevOutputTime = max(0, outputTimeSec - frameDurationSec)
                    let prevSourceTimeSec = timelineMap.sourceTime(forOutputTime: prevOutputTime)?.sourceTime
                        ?? max(0, prevOutputTime)
                    let composed = composeBaseFrame(
                        sourceImage: sourceImage,
                        sourceDisplaySize: sourceDisplaySize,
                        sourceTime: sourceTimeSec,
                        previousSourceTime: prevSourceTimeSec,
                        compositor: compositor,
                        cursorTimeline: cursorTimeline,
                        zoomInterpolator: effectiveZoomInterpolator,
                        effects: [],
                        partitionedEffects: partitionedEffects,
                        subtitleIndex: subtitleIndex,
                        subtitleStyle: project.subtitleStyle,
                        htmlOverlays: [],
                        cursorImage: cursorImage.image,
                        cursorOverlayProvider: cursorOverlayProvider,
                        overlayInputs: overlayInputs
                    )
                    return fitImage(composed, to: outSize)
                },
                tracker: tracker
            )
        }

        let videoComposition = try await buildVideoComposition(
            built: built,
            compositor: compositor,
            cursorTimeline: cursorTimeline,
            zoomInterpolator: effectiveZoomInterpolator,
            effects: effectiveEffects,
            subtitleIndex: subtitleIndex,
            subtitleStyle: project.subtitleStyle,
            cursorImage: cursorImage,
            cursorOverlayProvider: cursorOverlayProvider,
            overlayInputs: overlayInputs,
            targetSizeOverride: plan.targetSize,
            frameDurationOverride: plan.frameDuration,
            useIndependentFrameTiming: true
        )

        return try await GIFExporter.export(
            asset: built.composition,
            videoComposition: videoComposition,
            quality: quality,
            planOverride: plan,
            destination: destination,
            progress: progress,
            status: status
        )
    }

    // MARK: - Video Composition Builder (Non-HTML Single Pass)

    private static func makeExportCIContext() -> CIContext {
        ExportCIContext.shared
    }

    private static func makeBGRAOutputPixelBufferAttributes(size: CGSize) -> [String: Any] {
        [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: max(1, Int(size.width.rounded())),
            kCVPixelBufferHeightKey as String: max(1, Int(size.height.rounded())),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
    }

    private static func makePixelBufferPool(size: CGSize) -> CVPixelBufferPool? {
        var pool: CVPixelBufferPool?
        let poolAttributes: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 2,
        ]
        let pixelAttributes = makeBGRAOutputPixelBufferAttributes(size: size)
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            pixelAttributes as CFDictionary,
            &pool
        )
        return status == kCVReturnSuccess ? pool : nil
    }

    private static func makeCompositor(
        for sourceSize: CGSize,
        project: RecordingProject,
        quality: ExportQuality
    ) -> FrameCompositor {
        let fullLayout = FrameCompositor.Layout(
            sourceSize: sourceSize,
            backgroundStyle: project.backgroundStyle,
            outputScale: 1.0,
            cropRect: project.cropRect,
            aspectRatio: project.aspectRatio,
            deviceFrame: project.deviceFrame
        )
        let targetSize = VideoCodecSettings.targetSize(for: fullLayout.outputSize, quality: quality)
        let layout: FrameCompositor.Layout
        if fullLayout.outputSize.width > 0, targetSize.width < fullLayout.outputSize.width - 1.0 {
            let scale = targetSize.width / fullLayout.outputSize.width
            layout = FrameCompositor.Layout(
                sourceSize: sourceSize,
                backgroundStyle: project.backgroundStyle,
                outputScale: scale,
                cropRect: project.cropRect,
                aspectRatio: project.aspectRatio,
                deviceFrame: project.deviceFrame
            )
        } else {
            layout = fullLayout
        }
        return FrameCompositor(
            layout: layout,
            backgroundStyle: project.backgroundStyle,
            aspectRatio: project.aspectRatio,
            prefersGPULiveShadow: true
        )
    }

    /// Computes a `GIFExportPlan` against the full logical canvas and builds a `FrameCompositor`
    /// scaled directly to the GIF's target dimensions (preserving 1.0x `logicalOutputSize` for HTML).
    static func makeGIFCompositor(
        for sourceSize: CGSize,
        project: RecordingProject,
        quality: ExportQuality,
        totalSeconds: Double,
        planOverride: GIFExportPlan? = nil
    ) -> (compositor: FrameCompositor, plan: GIFExportPlan) {
        let fullLayout = FrameCompositor.Layout(
            sourceSize: sourceSize,
            backgroundStyle: project.backgroundStyle,
            outputScale: 1.0,
            cropRect: project.cropRect,
            aspectRatio: project.aspectRatio,
            deviceFrame: project.deviceFrame
        )
        let fullSize = fullLayout.outputSize
        let plan = planOverride ?? GIFExportPlan.make(
            sourceSize: fullSize,
            quality: quality,
            totalSeconds: totalSeconds
        )
        let layout: FrameCompositor.Layout
        if fullSize.width > 0, fullSize.height > 0 {
            let scaleW = plan.targetSize.width / fullSize.width
            let scaleH = plan.targetSize.height / fullSize.height
            let scale = min(1.0, min(scaleW, scaleH))
            if scale < 1.0 - 1e-4 {
                layout = FrameCompositor.Layout(
                    sourceSize: sourceSize,
                    backgroundStyle: project.backgroundStyle,
                    outputScale: scale,
                    cropRect: project.cropRect,
                    aspectRatio: project.aspectRatio,
                    deviceFrame: project.deviceFrame
                )
            } else {
                layout = fullLayout
            }
        } else {
            layout = fullLayout
        }
        let compositor = FrameCompositor(
            layout: layout,
            backgroundStyle: project.backgroundStyle,
            aspectRatio: project.aspectRatio,
            prefersGPULiveShadow: true
        )
        return (compositor, plan)
    }

    private struct ForkOverlayInputs: Sendable {
        let cursorSprites: CursorSpriteBank?
        let motionBlur: MotionBlurLevel
        let camera: CameraFrameSampler?
        let cameraOverlay: CameraOverlayStyle
        let keystrokeTimeline: KeystrokeTimeline?
        let keystrokeOverlay: KeystrokeOverlayStyle
        let captionTimeline: CaptionTimeline?
        let captionStyle: CaptionStyle

        var hasTimedOverlays: Bool {
            keystrokeTimeline != nil || captionTimeline != nil || (camera != nil && cameraOverlay.enabled)
        }

        static let none = ForkOverlayInputs(
            cursorSprites: nil,
            motionBlur: .off,
            camera: nil,
            cameraOverlay: .default,
            keystrokeTimeline: nil,
            keystrokeOverlay: .default,
            captionTimeline: nil,
            captionStyle: .default
        )
    }

    private static func makeForkOverlayInputs(
        for project: RecordingProject,
        cursorImage: SendableCIImage,
        cursorSprites: CursorSpriteBank?,
        cursorOverlayProvider: CursorOverlayProvider?,
        keystrokeTimeline: KeystrokeTimeline?,
        keystrokeOverlay: KeystrokeOverlayStyle,
        captionTimeline: CaptionTimeline?,
        captionStyle: CaptionStyle
    ) async -> ForkOverlayInputs {
        let showsKeystrokes = keystrokeOverlay.enabled
            && keystrokeTimeline?.hasVisibleEvents(shortcutsOnly: keystrokeOverlay.shortcutsOnly) == true
        let showsCaptions = captionStyle.enabled && captionTimeline?.isEmpty == false
        return ForkOverlayInputs(
            cursorSprites: cursorSprites ?? defaultSprites(
                for: project, cursorImage: cursorImage, provider: cursorOverlayProvider
            ),
            motionBlur: project.motionBlur,
            camera: await cameraSampler(for: project),
            cameraOverlay: project.cameraOverlay,
            keystrokeTimeline: showsKeystrokes ? keystrokeTimeline : nil,
            keystrokeOverlay: keystrokeOverlay,
            captionTimeline: showsCaptions ? captionTimeline : nil,
            captionStyle: captionStyle
        )
    }

    public static func mutedSpeedSourceRanges(for project: RecordingProject) -> [ClosedRange<TimeInterval>] {
        project.effectSegments.speedSegments.compactMap { segment in
            guard case .speed(let payload) = segment.payload, payload.muteAudio else { return nil }
            return segment.startTime...segment.endTime
        }
    }

    public static func mergedForkSpeedSegments(for project: RecordingProject) -> [SpeedSegment] {
        TimelineMap.mergedSpeedSegments(for: project)
    }

    private static func buildVideoComposition(
        built: BuiltExportComposition,
        compositor: FrameCompositor,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        effects: [RecordingEffectSegment],
        subtitleIndex: SubtitleTimelineIndex,
        subtitleStyle: SubtitleStyle,
        cursorImage: SendableCIImage,
        cursorOverlayProvider: CursorOverlayProvider?,
        overlayInputs: ForkOverlayInputs = .none,
        targetSizeOverride: CGSize? = nil,
        frameDurationOverride: CMTime? = nil,
        useIndependentFrameTiming: Bool = false
    ) async throws -> AVMutableVideoComposition {
        let sourceDisplaySize = built.orientedSize
        let outSize: CGSize
        if let targetSizeOverride, targetSizeOverride.width > 0, targetSizeOverride.height > 0 {
            outSize = CGSize(
                width: max(2, Int(targetSizeOverride.width.rounded())),
                height: max(2, Int(targetSizeOverride.height.rounded()))
            )
        } else {
            outSize = VideoCodecSettings.targetSize(for: compositor.outputSize, quality: .maximum)
        }
        let baseFPS = max(1, Int32(built.nominalFrameRate.rounded()))
        let fps = useIndependentFrameTiming ? max(30, baseFPS) : baseFPS
        let frameDuration = frameDurationOverride ?? CMTime(value: 1, timescale: CMTimeScale(fps))
        let frameDurationSec = frameDuration.seconds > 0 ? frameDuration.seconds : (1.0 / Double(fps))
        let ciContextBox = UncheckedSendableBox(makeExportCIContext())
        let timelineMap = built.timelineMap
        let partitionedEffects = FrameCompositor.PartitionedEffects(effects: effects)

        let filterComposition = try await AVMutableVideoComposition.videoComposition(
            with: built.composition,
            applyingCIFiltersWithHandler: { request in
                let sourceImage = request.sourceImage
                let outputTimeSec = request.compositionTime.seconds
                let sourceTimeSec = timelineMap.sourceTime(forOutputTime: outputTimeSec)?.sourceTime
                    ?? max(0, outputTimeSec)
                let prevOutputTime = max(0, outputTimeSec - frameDurationSec)
                let prevSourceTimeSec = timelineMap.sourceTime(forOutputTime: prevOutputTime)?.sourceTime
                    ?? max(0, prevOutputTime)

                let composed = composeBaseFrame(
                    sourceImage: sourceImage,
                    sourceDisplaySize: sourceDisplaySize,
                    sourceTime: sourceTimeSec,
                    previousSourceTime: prevSourceTimeSec,
                    compositor: compositor,
                    cursorTimeline: cursorTimeline,
                    zoomInterpolator: zoomInterpolator,
                    effects: [],
                    partitionedEffects: partitionedEffects,
                    subtitleIndex: subtitleIndex,
                    subtitleStyle: subtitleStyle,
                    htmlOverlays: [],
                    cursorImage: cursorImage.image,
                    cursorOverlayProvider: cursorOverlayProvider,
                    overlayInputs: overlayInputs
                )

                let finalImage = fitImage(composed, to: outSize)
                request.finish(with: finalImage, context: ciContextBox.value)
            }
        )

        filterComposition.renderSize = outSize
        if useIndependentFrameTiming {
            filterComposition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        }
        filterComposition.frameDuration = frameDuration
        return filterComposition
    }

    // MARK: - Async HTML Overlay MP4 Single-Pass Pipeline

    private static func exportMP4WithAsyncHTMLPipeline(
        built: BuiltExportComposition,
        compositor: FrameCompositor,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        effects: [RecordingEffectSegment],
        subtitleIndex: SubtitleTimelineIndex,
        subtitleStyle: SubtitleStyle,
        htmlSegments: [RecordingEffectSegment],
        htmlRasterizer: any HTMLFrameRasterizing,
        cursorImage: SendableCIImage,
        cursorOverlayProvider: CursorOverlayProvider?,
        overlayInputs: ForkOverlayInputs = .none,
        destination: URL,
        quality: ExportQuality,
        codec: VideoCodec,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        guard let compVideo = built.videoTrack else {
            throw ExportError.frameExtractionFailed
        }

        let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: "mp4")
        defer { staging.cleanup() }

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: built.composition)
            writer = try AVAssetWriter(outputURL: staging.stagingURL, fileType: .mp4)
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        let nominalFPS = (built.nominalFrameRate.isFinite && built.nominalFrameRate > 0)
            ? Double(built.nominalFrameRate)
            : 30.0
        // Avoid forcing 15-24fps recordings up to 30fps, while keeping sparse VFR static-screen
        // captures (< 15fps nominal) at 30fps so animated HTML overlays still render smoothly.
        let effectiveFPS = nominalFPS >= 15.0 ? min(60.0, nominalFPS) : 30.0
        let clampedFPS = max(1, Int32(effectiveFPS.rounded(.up)))
        let videoOutput = try await makeUprightVideoReaderOutput(
            for: built,
            compVideo: compVideo,
            targetFPS: effectiveFPS
        )
        guard reader.canAdd(videoOutput) else {
            throw ExportError.exportSessionFailed("Could not add video reader output for HTML pipeline.")
        }
        reader.add(videoOutput)

        let outSize = VideoCodecSettings.targetSize(for: compositor.outputSize, quality: .maximum)
        let (videoInput, _) = try VideoCodecSettings.makeVideoWriterInput(
            for: writer,
            size: outSize,
            fps: Double(clampedFPS),
            quality: quality,
            requestedCodec: codec
        )
        guard writer.canAdd(videoInput) else {
            throw ExportError.exportSessionFailed("Could not add video writer input for HTML pipeline.")
        }
        writer.add(videoInput)

        let pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: makeBGRAOutputPixelBufferAttributes(size: outSize)
        )

        var audioOutput: AVAssetReaderAudioMixOutput?
        var audioInput: AVAssetWriterInput?
        if !built.audioTracks.isEmpty {
            let aOut = AVAssetReaderAudioMixOutput(
                audioTracks: built.audioTracks,
                audioSettings: AudioMixHelper.pcmMixSettings
            )
            aOut.audioMix = built.audioMix
            aOut.alwaysCopiesSampleData = built.applyNormalizationLimiter || abs(built.postMixAudioGain - 1.0) > 1e-4
            guard reader.canAdd(aOut) else {
                throw ExportError.exportSessionFailed("Could not add audio mix output for HTML pipeline.")
            }
            reader.add(aOut)

            let aIn = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: AudioMixHelper.aacOutputSettings(for: quality)
            )
            aIn.expectsMediaDataInRealTime = false
            guard writer.canAdd(aIn) else {
                throw ExportError.exportSessionFailed("Could not add audio writer input for HTML pipeline.")
            }
            writer.add(aIn)
            audioOutput = aOut
            audioInput = aIn
        }

        guard reader.startReading() else {
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed to start.")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer failed to start.")
        }
        writer.startSession(atSourceTime: .zero)
        tracker.report(stage: .compositing, fraction: 0.08, forceEmit: true)

        let ciContextBox = UncheckedSendableBox(makeExportCIContext())
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let sourceDisplaySize = built.orientedSize
        let outputRect = CGRect(origin: .zero, size: outSize)
        let totalDuration = max(0.001, built.outputDuration)
        let timelineMap = built.timelineMap
        let postMixGain = built.postMixAudioGain
        let partitionedEffects = FrameCompositor.PartitionedEffects(effects: effects)
        let sortedHTMLSegments = htmlSegments.sorted { $0.startTime < $1.startTime }

        // Serialize AVAssetReader sample reads across decoupled video and audio pipelines
        // while keeping async HTML rasterization, CoreImage rendering, and writer encoding lock-free.
        let readerLock = NSLock()
        let videoFeeder = AsyncVideoWriterFeeder(
            writer: writer,
            input: videoInput,
            adaptor: pixelBufferAdaptor,
            maxBufferedFrames: 2
        )
        videoFeeder.start()

        let videoOutputBox = UncheckedSendableBox(videoOutput)
        let adaptorBox = UncheckedSendableBox(pixelBufferAdaptor)
        let audioPairBox: UncheckedSendableBox<(output: AVAssetReaderAudioMixOutput, input: AVAssetWriterInput)>? =
            if let aOut = audioOutput, let aIn = audioInput {
                UncheckedSendableBox((aOut, aIn))
            } else {
                nil
            }
        let writerBox = UncheckedSendableBox(writer)
        let applyAudioSoftLimiter = built.applyNormalizationLimiter

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                // Decoupled event-driven audio drainer (independent of video HTML rendering backpressure).
                if let audioPairBox {
                    group.addTask {
                        try await EventDrivenAudioDrainer.drain(
                            writer: writerBox.value,
                            output: audioPairBox.value.output,
                            input: audioPairBox.value.input,
                            readerLock: readerLock,
                            postMixGain: postMixGain,
                            applySoftLimiter: applyAudioSoftLimiter
                        )
                    }
                }

                // Async video compositor + event-driven bounded writer feeder.
                group.addTask {
                    final class SamplerHolder: @unchecked Sendable {
                        var sampler: VideoFrameSampler
                        init(_ sampler: VideoFrameSampler) { self.sampler = sampler }
                    }
                    let samplerHolder = SamplerHolder(
                        VideoFrameSampler(
                            output: videoOutputBox.value,
                            readerLock: readerLock
                        )
                    )
                    var frameIndex: Int64 = 0
                    while true {
                        try Task.checkCancellation()
                        let pts = CMTime(value: frameIndex, timescale: CMTimeScale(clampedFPS))
                        let outputTimeSec = pts.seconds
                        let withinDuration = frameIndex == 0 || outputTimeSec < totalDuration - 1e-4
                        guard withinDuration else { break }

                        let sourceTimeSec = timelineMap.sourceTime(forOutputTime: outputTimeSec)?.sourceTime
                            ?? max(0, outputTimeSec)
                        let prevOutputTimeSec = max(0, outputTimeSec - (1.0 / Double(clampedFPS)))
                        let prevSourceTimeSec = timelineMap.sourceTime(forOutputTime: prevOutputTimeSec)?.sourceTime
                            ?? max(0, prevOutputTimeSec)

                        let renderedBufferBox: UncheckedSendableBox<CVPixelBuffer>?
                        if hasActiveHTMLOverlay(in: sortedHTMLSegments, at: sourceTimeSec) {
                            let srcBufferBox: UncheckedSendableBox<CVPixelBuffer>? = try await ExportBlockingExecutor.media.run { flag in
                                try flag.checkCancellation()
                                guard let pb = samplerHolder.sampler.pixelBuffer(at: outputTimeSec) else {
                                    return nil
                                }
                                return UncheckedSendableBox(pb)
                            }
                            guard let srcBufferBox else {
                                break
                            }

                            // Rasterize ONLY the HTML overlays active at `sourceTimeSec`.
                            let overlays = try await renderActiveHTMLOverlays(
                                sortedSegments: sortedHTMLSegments,
                                at: sourceTimeSec,
                                canvasSize: compositor.logicalOutputSize,
                                rasterizer: htmlRasterizer
                            )
                            let overlayPairs = overlays.map { (UncheckedSendableBox($0.image), $0.rect) }

                            renderedBufferBox = try await ExportBlockingExecutor.media.run { flag in
                                try flag.checkCancellation()
                                let dst = try autoreleasepool { () -> CVPixelBuffer in
                                    let srcCI = CIImage(cvPixelBuffer: srcBufferBox.value)
                                    let baseComposed = composeBaseFrame(
                                        sourceImage: srcCI,
                                        sourceDisplaySize: sourceDisplaySize,
                                        sourceTime: sourceTimeSec,
                                        previousSourceTime: prevSourceTimeSec,
                                        compositor: compositor,
                                        cursorTimeline: cursorTimeline,
                                        zoomInterpolator: zoomInterpolator,
                                        effects: [],
                                        partitionedEffects: partitionedEffects,
                                        subtitleIndex: subtitleIndex,
                                        subtitleStyle: subtitleStyle,
                                        htmlOverlays: overlayPairs.map { ($0.0.value, $0.1) },
                                        cursorImage: cursorImage.image,
                                        cursorOverlayProvider: cursorOverlayProvider,
                                        overlayInputs: overlayInputs
                                    )
                                    let finalCI = fitImage(baseComposed, to: outSize)
                                    let dstBuffer = try allocatePixelBuffer(
                                        from: adaptorBox.value.pixelBufferPool,
                                        size: outSize
                                    )
                                    ciContextBox.value.render(
                                        finalCI,
                                        to: dstBuffer,
                                        bounds: outputRect,
                                        colorSpace: colorSpace
                                    )
                                    return dstBuffer
                                }
                                return UncheckedSendableBox(dst)
                            }
                        } else {
                            // No active HTML overlay at this timestamp: fuse read + compose + GPU render
                            // into a single executor hop to eliminate redundant actor/queue round-trips.
                            renderedBufferBox = try await ExportBlockingExecutor.media.run { flag in
                                try flag.checkCancellation()
                                guard let pb = samplerHolder.sampler.pixelBuffer(at: outputTimeSec) else {
                                    return nil
                                }
                                let dst = try autoreleasepool { () -> CVPixelBuffer in
                                    let srcCI = CIImage(cvPixelBuffer: pb)
                                    let baseComposed = composeBaseFrame(
                                        sourceImage: srcCI,
                                        sourceDisplaySize: sourceDisplaySize,
                                        sourceTime: sourceTimeSec,
                                        previousSourceTime: prevSourceTimeSec,
                                        compositor: compositor,
                                        cursorTimeline: cursorTimeline,
                                        zoomInterpolator: zoomInterpolator,
                                        effects: [],
                                        partitionedEffects: partitionedEffects,
                                        subtitleIndex: subtitleIndex,
                                        subtitleStyle: subtitleStyle,
                                        htmlOverlays: [],
                                        cursorImage: cursorImage.image,
                                        cursorOverlayProvider: cursorOverlayProvider,
                                        overlayInputs: overlayInputs
                                    )
                                    let finalCI = fitImage(baseComposed, to: outSize)
                                    let dstBuffer = try allocatePixelBuffer(
                                        from: adaptorBox.value.pixelBufferPool,
                                        size: outSize
                                    )
                                    ciContextBox.value.render(
                                        finalCI,
                                        to: dstBuffer,
                                        bounds: outputRect,
                                        colorSpace: colorSpace
                                    )
                                    return dstBuffer
                                }
                                return UncheckedSendableBox(dst)
                            }
                        }
                        guard let renderedBufferBox else {
                            break
                        }
                        frameIndex += 1

                        try await videoFeeder.enqueue(
                            SendablePixelBufferFrame(pixelBuffer: renderedBufferBox.value, pts: pts)
                        )

                        tracker.reportPTS(
                            outputTimeSec,
                            totalDuration: totalDuration,
                            stage: .compositing,
                            startFraction: 0.08,
                            endFraction: 0.96
                        )
                    }
                    try await videoFeeder.finish()
                }

                do {
                    while let _ = try await group.next() {}
                } catch {
                    group.cancelAll()
                    videoFeeder.cancel()
                    throw error
                }
            }
        } catch is CancellationError {
            await videoFeeder.cancelAndDrain()
            reader.cancelReading()
            writer.cancelWriting()
            throw ExportError.cancelled
        } catch {
            await videoFeeder.cancelAndDrain()
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }

        if Task.isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            throw ExportError.cancelled
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed.")
        }
        if reader.status == .reading {
            reader.cancelReading()
        }

        tracker.report(stage: .finalizing, fraction: 0.97)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer did not complete.")
        }

        if Task.isCancelled {
            throw ExportError.cancelled
        }

        try staging.commit()
        tracker.finish()
        return destination
    }

    // MARK: - Async HTML Overlay GIF Single-Pass Pipeline

    private static func exportGIFWithAsyncHTMLPipeline(
        built: BuiltExportComposition,
        compositor: FrameCompositor,
        plan: GIFExportPlan,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        effects: [RecordingEffectSegment],
        subtitleIndex: SubtitleTimelineIndex,
        subtitleStyle: SubtitleStyle,
        htmlSegments: [RecordingEffectSegment],
        htmlRasterizer: any HTMLFrameRasterizing,
        cursorImage: SendableCIImage,
        cursorOverlayProvider: CursorOverlayProvider?,
        overlayInputs: ForkOverlayInputs = .none,
        destination: URL,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        guard let compVideo = built.videoTrack else {
            throw ExportError.frameExtractionFailed
        }

        let totalSeconds = built.outputDuration
        guard totalSeconds.isFinite, totalSeconds > 0 else {
            throw ExportError.frameExtractionFailed
        }

        if Task.isCancelled {
            throw ExportError.cancelled
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: built.composition)
        } catch {
            throw ExportError.frameExtractionFailed
        }

        // Enable independent frame timing whenever sub-1fps or source fps exceeds GIF target fps
        // so AVFoundation decodes at `plan.frameDuration` instead of decoding all 60fps source frames.
        let useIndependentFrameTiming = plan.targetFps < 1.0
            || (built.nominalFrameRate.isFinite && Double(built.nominalFrameRate) > plan.targetFps + 1e-3)
        let videoOutput = try await makeUprightVideoReaderOutput(
            for: built,
            compVideo: compVideo,
            targetFPS: plan.targetFps,
            frameDurationOverride: plan.frameDuration,
            useIndependentFrameTiming: useIndependentFrameTiming
        )
        guard reader.canAdd(videoOutput) else {
            throw ExportError.frameExtractionFailed
        }
        reader.add(videoOutput)

        guard reader.startReading() else {
            throw ExportError.frameExtractionFailed
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: "gif")
        defer { staging.cleanup() }

        let ciContextBox = UncheckedSendableBox(makeExportCIContext())
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let sourceDisplaySize = built.orientedSize
        let outW = plan.targetWidth
        let outH = plan.targetHeight
        let outSize = CGSize(width: outW, height: outH)
        let outputRect = CGRect(origin: .zero, size: outSize)
        let timelineMap = built.timelineMap
        let partitionedEffects = FrameCompositor.PartitionedEffects(effects: effects)
        let sortedHTMLSegments = htmlSegments.sorted { $0.startTime < $1.startTime }

        final class GIFPipelineState: @unchecked Sendable {
            let gifWriter: StreamingGIFWriter
            var frameSampler: VideoFrameSampler
            init(gifWriter: StreamingGIFWriter, frameSampler: VideoFrameSampler) {
                self.gifWriter = gifWriter
                self.frameSampler = frameSampler
            }
        }

        // Stream directly into our multi-core parallel GIF89a encoder with direct CIContext->BGRA
        // bitmap rendering (zero intermediate CVPixelBufferPool, vImagePermute, or CGImage).
        let pipelineState = GIFPipelineState(
            gifWriter: try StreamingGIFWriter(
                url: staging.stagingURL,
                plan: plan,
                totalSeconds: totalSeconds
            ),
            frameSampler: VideoFrameSampler(output: videoOutput)
        )
        defer { pipelineState.gifWriter.discard() }

        tracker.report(stage: .compositing, fraction: 0.08, forceEmit: true)

        do {
            for sampleIndex in 0..<plan.maxFrameCount {
                if Task.isCancelled {
                    reader.cancelReading()
                    throw ExportError.cancelled
                }
                if reader.status == .failed {
                    throw ExportError.frameExtractionFailed
                }

                let pts = plan.sampleTime(at: sampleIndex)
                if sampleIndex > 0 && pts >= totalSeconds - 1e-4 {
                    break
                }

                let sourceTimeSec = timelineMap.sourceTime(forOutputTime: pts)?.sourceTime
                    ?? max(0, pts)
                let prevOutputPTS = max(0, pts - plan.frameDuration.seconds)
                let prevSourceTimeSec = timelineMap.sourceTime(forOutputTime: prevOutputPTS)?.sourceTime
                    ?? max(0, prevOutputPTS)

                let stepResult: (eof: Bool, keepGoing: Bool)
                if hasActiveHTMLOverlay(in: sortedHTMLSegments, at: sourceTimeSec) {
                    let srcBufferBox: UncheckedSendableBox<CVPixelBuffer>? = try await ExportBlockingExecutor.media.run { flag in
                        try flag.checkCancellation()
                        guard let pb = pipelineState.frameSampler.pixelBuffer(at: pts) else {
                            return nil
                        }
                        return UncheckedSendableBox(pb)
                    }
                    guard let srcBufferBox else {
                        break
                    }

                    let overlays = try await renderActiveHTMLOverlays(
                        sortedSegments: sortedHTMLSegments,
                        at: sourceTimeSec,
                        canvasSize: compositor.logicalOutputSize,
                        rasterizer: htmlRasterizer
                    )
                    let overlayPairs = overlays.map { (UncheckedSendableBox($0.image), $0.rect) }

                    let keepGoing: Bool = try await ExportBlockingExecutor.media.run { flag in
                        try flag.checkCancellation()
                        guard let frame = pipelineState.gifWriter.dequeueFrameBuffer() else { return true }
                        autoreleasepool {
                            let srcCI = CIImage(cvPixelBuffer: srcBufferBox.value)
                            let baseComposed = composeBaseFrame(
                                sourceImage: srcCI,
                                sourceDisplaySize: sourceDisplaySize,
                                sourceTime: sourceTimeSec,
                                previousSourceTime: prevSourceTimeSec,
                                compositor: compositor,
                                cursorTimeline: cursorTimeline,
                                zoomInterpolator: zoomInterpolator,
                                effects: [],
                                partitionedEffects: partitionedEffects,
                                subtitleIndex: subtitleIndex,
                                subtitleStyle: subtitleStyle,
                                htmlOverlays: overlayPairs.map { ($0.0.value, $0.1) },
                                cursorImage: cursorImage.image,
                                cursorOverlayProvider: cursorOverlayProvider,
                                overlayInputs: overlayInputs
                            )
                            let finalCI = fitImage(baseComposed, to: outSize)
                            ciContextBox.value.render(
                                finalCI,
                                toBitmap: frame.bytes,
                                rowBytes: outW * 4,
                                bounds: outputRect,
                                format: .BGRA8,
                                colorSpace: sRGB
                            )
                        }
                        return pipelineState.gifWriter.append(frame, at: pts)
                    }
                    stepResult = (false, keepGoing)
                } else {
                    stepResult = try await ExportBlockingExecutor.media.run { flag in
                        try flag.checkCancellation()
                        guard let pb = pipelineState.frameSampler.pixelBuffer(at: pts) else {
                            return (true, false)
                        }
                        guard let frame = pipelineState.gifWriter.dequeueFrameBuffer() else { return (false, true) }
                        autoreleasepool {
                            let srcCI = CIImage(cvPixelBuffer: pb)
                            let baseComposed = composeBaseFrame(
                                sourceImage: srcCI,
                                sourceDisplaySize: sourceDisplaySize,
                                sourceTime: sourceTimeSec,
                                previousSourceTime: prevSourceTimeSec,
                                compositor: compositor,
                                cursorTimeline: cursorTimeline,
                                zoomInterpolator: zoomInterpolator,
                                effects: [],
                                partitionedEffects: partitionedEffects,
                                subtitleIndex: subtitleIndex,
                                subtitleStyle: subtitleStyle,
                                htmlOverlays: [],
                                cursorImage: cursorImage.image,
                                cursorOverlayProvider: cursorOverlayProvider,
                                overlayInputs: overlayInputs
                            )
                            let finalCI = fitImage(baseComposed, to: outSize)
                            ciContextBox.value.render(
                                finalCI,
                                toBitmap: frame.bytes,
                                rowBytes: outW * 4,
                                bounds: outputRect,
                                format: .BGRA8,
                                colorSpace: sRGB
                            )
                        }
                        return (false, pipelineState.gifWriter.append(frame, at: pts))
                    }
                }

                if stepResult.eof || !stepResult.keepGoing {
                    break
                }

                tracker.reportPTS(
                    pts,
                    totalDuration: totalSeconds,
                    stage: .compositing,
                    startFraction: 0.08,
                    endFraction: 0.96
                )
            }
        } catch is CancellationError {
            reader.cancelReading()
            throw ExportError.cancelled
        } catch {
            reader.cancelReading()
            throw error
        }

        if reader.status == .failed {
            throw ExportError.frameExtractionFailed
        }
        if reader.status == .reading {
            reader.cancelReading()
        }

        do {
            try await ExportBlockingExecutor.media.run { flag in
                try pipelineState.gifWriter.finalize(cancellationFlag: flag) {
                    tracker.report(stage: .finalizing, fraction: 0.98)
                }
            }
        } catch is CancellationError {
            throw ExportError.cancelled
        }

        if Task.isCancelled {
            throw ExportError.cancelled
        }

        try staging.commit()
        tracker.finish()
        return destination
    }

    // MARK: - Event-Driven HTML Pipeline Helpers

    struct SendablePixelBufferFrame: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
        let pts: CMTime
    }

    /// Event-driven bounded queue feeding composited video frames to `AVAssetWriterInput`
    /// via `requestMediaDataWhenReady(on:using:)`, eliminating sleep-polling backpressure.
    final class AsyncVideoWriterFeeder: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.capso.exportkit.html.video.feeder")
        private let lock = NSLock()
        private let writer: AVAssetWriter
        private let input: AVAssetWriterInput
        private let adaptor: AVAssetWriterInputPixelBufferAdaptor
        private let maxBufferedFrames: Int

        private var pendingFrames: [SendablePixelBufferFrame] = []
        private var producerFinished = false
        private var finished = false
        private var inputMarkedFinished = false
        private var terminatedError: Error?
        private var spaceWaiter: CheckedContinuation<Void, Error>?
        private var completionWaiter: CheckedContinuation<Void, Error>?
        // Owned strictly by `queue`.
        private var statusObservation: NSKeyValueObservation?

        init(
            writer: AVAssetWriter,
            input: AVAssetWriterInput,
            adaptor: AVAssetWriterInputPixelBufferAdaptor,
            maxBufferedFrames: Int = 2
        ) {
            self.writer = writer
            self.input = input
            self.adaptor = adaptor
            self.maxBufferedFrames = max(1, maxBufferedFrames)
        }

        deinit {
            statusObservation?.invalidate()
        }

        func start() {
            queue.async { [self] in
                let shouldStart = lock.withLock { !finished && terminatedError == nil }
                guard shouldStart else { return }

                if writer.status != .writing {
                    handleWriterNotWritingOnQueue()
                    return
                }

                statusObservation = writer.observe(\.status, options: [.new]) { [weak self] _, _ in
                    guard let self else { return }
                    self.queue.async { [self] in
                        let active = self.lock.withLock { !self.finished && self.terminatedError == nil }
                        guard active, self.writer.status != .writing else { return }
                        self.handleWriterNotWritingOnQueue()
                    }
                }

                input.requestMediaDataWhenReady(on: queue) { [self] in
                    self.drainOnQueue()
                }
            }
        }

        func enqueue(_ frame: SendablePixelBufferFrame) async throws {
            while true {
                try Task.checkCancellation()
                enum Action {
                    case enqueued
                    case failed(Error)
                    case wait
                }
                let action: Action = lock.withLock {
                    if let err = terminatedError {
                        return .failed(err)
                    }
                    if pendingFrames.count < maxBufferedFrames {
                        pendingFrames.append(frame)
                        return .enqueued
                    }
                    return .wait
                }
                switch action {
                case .enqueued:
                    queue.async { [self] in self.drainOnQueue() }
                    return
                case .failed(let err):
                    throw err
                case .wait:
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                            let immediate: Result<Void, Error>? = lock.withLock {
                                if let err = terminatedError {
                                    return .failure(err)
                                }
                                if Task.isCancelled {
                                    return .failure(ExportError.cancelled)
                                }
                                if pendingFrames.count < maxBufferedFrames {
                                    return .success(())
                                }
                                spaceWaiter = cont
                                return nil
                            }
                            if let immediate {
                                cont.resume(with: immediate)
                            } else {
                                queue.async { [self] in self.drainOnQueue() }
                            }
                        }
                    } onCancel: {
                        self.cancel()
                    }
                }
            }
        }

        func finish() async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let immediate: Result<Void, Error>? = lock.withLock {
                        if let err = terminatedError {
                            return .failure(err)
                        }
                        if Task.isCancelled {
                            return .failure(ExportError.cancelled)
                        }
                        if finished {
                            return .success(())
                        }
                        producerFinished = true
                        completionWaiter = cont
                        return nil
                    }
                    if let immediate {
                        cont.resume(with: immediate)
                    } else {
                        queue.async { [self] in self.drainOnQueue() }
                    }
                }
            } onCancel: {
                self.cancel()
            }
        }

        func cancel() {
            let (space, completion) = lock.withLock {
                () -> (CheckedContinuation<Void, Error>?, CheckedContinuation<Void, Error>?) in
                if terminatedError == nil && !finished {
                    terminatedError = ExportError.cancelled
                }
                pendingFrames.removeAll()
                let s = spaceWaiter
                spaceWaiter = nil
                let c = completionWaiter
                completionWaiter = nil
                return (s, c)
            }
            space?.resume(throwing: ExportError.cancelled)
            completion?.resume(throwing: ExportError.cancelled)
            queue.async { [self] in
                self.finalizeCancellationOnQueue()
            }
        }

        /// Terminates feeder state, performs conditional `input.markAsFinished()` on `queue`
        /// (only when `writer.status == .writing`), and waits until `queue` is completely drained
        /// so callers can safely invoke `writer.cancelWriting()` with zero AVFoundation races.
        func cancelAndDrain() async {
            cancel()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                queue.async { [self] in
                    self.finalizeCancellationOnQueue()
                    cont.resume()
                }
            }
        }

        private func finalizeCancellationOnQueue() {
            statusObservation?.invalidate()
            statusObservation = nil
            let shouldMarkFinished = lock.withLock { () -> Bool in
                if terminatedError == nil && !finished {
                    terminatedError = ExportError.cancelled
                }
                finished = true
                pendingFrames.removeAll()
                guard !inputMarkedFinished else { return false }
                inputMarkedFinished = true
                return true
            }
            if shouldMarkFinished, writer.status == .writing {
                input.markAsFinished()
            }
        }

        private func handleWriterNotWritingOnQueue() {
            if writer.status == .cancelled {
                failOnQueue(ExportError.cancelled)
            } else {
                failOnQueue(ExportError.exportSessionFailed(
                    writer.error?.localizedDescription ?? "Writer failed during HTML export."
                ))
            }
        }

        private func drainOnQueue() {
            let shouldStop = lock.withLock { finished || terminatedError != nil }
            if shouldStop { return }

            if writer.status != .writing {
                handleWriterNotWritingOnQueue()
                return
            }

            while input.isReadyForMoreMediaData {
                let nextStep: (frame: SendablePixelBufferFrame?, spaceWaiter: CheckedContinuation<Void, Error>?, abort: Bool) =
                    lock.withLock {
                        if finished || terminatedError != nil {
                            return (nil, nil, true)
                        }
                        guard !pendingFrames.isEmpty else {
                            return (nil, nil, false)
                        }
                        let frame = pendingFrames.removeFirst()
                        var waiter: CheckedContinuation<Void, Error>?
                        if pendingFrames.count < maxBufferedFrames, let w = spaceWaiter {
                            spaceWaiter = nil
                            waiter = w
                        }
                        return (frame, waiter, false)
                    }

                if nextStep.abort { return }
                if let waiter = nextStep.spaceWaiter {
                    waiter.resume()
                }
                guard let frame = nextStep.frame else {
                    break
                }

                guard writer.status == .writing else {
                    handleWriterNotWritingOnQueue()
                    return
                }

                let appended: Bool = autoreleasepool {
                    adaptor.append(frame.pixelBuffer, withPresentationTime: frame.pts)
                }
                if !appended {
                    failOnQueue(ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Failed to append composited video frame."))
                    return
                }
            }

            let (completionToResume, shouldMarkFinished): (CheckedContinuation<Void, Error>?, Bool) = lock.withLock {
                guard !finished, terminatedError == nil, producerFinished, pendingFrames.isEmpty else {
                    return (nil, false)
                }
                finished = true
                let mark = !inputMarkedFinished
                inputMarkedFinished = true
                let c = completionWaiter
                completionWaiter = nil
                return (c, mark)
            }
            if let completionToResume {
                statusObservation?.invalidate()
                statusObservation = nil
                if shouldMarkFinished, writer.status == .writing {
                    input.markAsFinished()
                }
                completionToResume.resume()
            }
        }

        private func failOnQueue(_ error: Error) {
            statusObservation?.invalidate()
            statusObservation = nil
            let (space, completion, shouldMarkFinished) = lock.withLock {
                () -> (CheckedContinuation<Void, Error>?, CheckedContinuation<Void, Error>?, Bool) in
                guard terminatedError == nil && !finished else {
                    return (nil, nil, false)
                }
                terminatedError = error
                finished = true
                pendingFrames.removeAll()
                let mark = !inputMarkedFinished
                inputMarkedFinished = true
                let s = spaceWaiter
                spaceWaiter = nil
                let c = completionWaiter
                completionWaiter = nil
                return (s, c, mark)
            }
            if shouldMarkFinished, writer.status == .writing {
                input.markAsFinished()
            }
            space?.resume(throwing: error)
            completion?.resume(throwing: error)
        }
    }

    /// Event-driven audio drainer for the HTML MP4 pipeline so audio interleaving progresses
    /// independently of async WebKit HTML frame rendering, with local `autoreleasepool` scoping.
    enum EventDrivenAudioDrainer {
        private final class State: @unchecked Sendable {
            let queue = DispatchQueue(label: "com.capso.exportkit.html.audio.drainer")
            let writer: AVAssetWriter
            let output: AVAssetReaderAudioMixOutput
            let input: AVAssetWriterInput
            let readerLock: NSLock
            let postMixGain: Float
            let applySoftLimiter: Bool
            let continuation: CheckedContinuation<Void, Error>
            // Owned strictly by `queue`.
            var completed = false
            var audioScratch: [Float] = []
            var statusObservation: NSKeyValueObservation?

            init(
                writer: AVAssetWriter,
                output: AVAssetReaderAudioMixOutput,
                input: AVAssetWriterInput,
                readerLock: NSLock,
                postMixGain: Float,
                applySoftLimiter: Bool,
                continuation: CheckedContinuation<Void, Error>
            ) {
                self.writer = writer
                self.output = output
                self.input = input
                self.readerLock = readerLock
                self.postMixGain = postMixGain
                self.applySoftLimiter = applySoftLimiter
                self.continuation = continuation
            }

            deinit {
                statusObservation?.invalidate()
            }

            func start() {
                queue.async { [self] in
                    guard !self.completed else { return }
                    if self.writer.status != .writing {
                        self.handleWriterNotWriting()
                        return
                    }
                    self.statusObservation = self.writer.observe(\.status, options: [.new]) { [weak self] _, _ in
                        guard let self else { return }
                        self.queue.async { [self] in
                            guard !self.completed, self.writer.status != .writing else { return }
                            self.handleWriterNotWriting()
                        }
                    }
                    self.input.requestMediaDataWhenReady(on: self.queue) { [self] in
                        self.drain()
                    }
                }
            }

            func cancel() {
                queue.async { [self] in
                    self.finish(throwing: ExportError.cancelled)
                }
            }

            private func handleWriterNotWriting() {
                guard !completed else { return }
                if writer.status == .cancelled {
                    finish(throwing: ExportError.cancelled)
                } else {
                    finish(throwing: ExportError.exportSessionFailed(
                        writer.error?.localizedDescription ?? "Writer failed during HTML audio export."
                    ))
                }
            }

            private func drain() {
                guard !completed else { return }
                if writer.status != .writing {
                    handleWriterNotWriting()
                    return
                }
                while input.isReadyForMoreMediaData {
                    guard !completed else { return }
                    guard writer.status == .writing else {
                        handleWriterNotWriting()
                        return
                    }
                    let keepGoing: Bool = autoreleasepool {
                        let rawAudio = readerLock.withLock { output.copyNextSampleBuffer() }
                        guard let rawAudio else {
                            completeSuccessfully()
                            return false
                        }
                        let processed: CMSampleBuffer
                        if applySoftLimiter || abs(postMixGain - 1.0) > 1e-4 {
                            if output.alwaysCopiesSampleData {
                                AudioMixHelper.applyPostMixGainInPlace(
                                    postMixGain,
                                    to: rawAudio,
                                    applySoftLimiter: applySoftLimiter,
                                    scratchBuffer: &audioScratch
                                )
                                processed = rawAudio
                            } else {
                                processed = AudioMixHelper.applyPostMixGain(
                                    postMixGain,
                                    to: rawAudio,
                                    applySoftLimiter: applySoftLimiter
                                )
                            }
                        } else {
                            processed = rawAudio
                        }
                        guard input.append(processed) else {
                            finish(throwing: ExportError.exportSessionFailed(
                                writer.error?.localizedDescription ?? "Failed to append audio sample."
                            ))
                            return false
                        }
                        return true
                    }
                    if !keepGoing { return }
                }
            }

            private func completeSuccessfully() {
                guard !completed else { return }
                completed = true
                statusObservation?.invalidate()
                statusObservation = nil
                if writer.status == .writing {
                    input.markAsFinished()
                }
                continuation.resume()
            }

            private func finish(throwing error: Error) {
                guard !completed else { return }
                completed = true
                statusObservation?.invalidate()
                statusObservation = nil
                if writer.status == .writing {
                    input.markAsFinished()
                }
                continuation.resume(throwing: error)
            }
        }

        static func drain(
            writer: AVAssetWriter,
            output: AVAssetReaderAudioMixOutput,
            input: AVAssetWriterInput,
            readerLock: NSLock,
            postMixGain: Float,
            applySoftLimiter: Bool = false
        ) async throws {
            let slot = LockedSlot<State>()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let state = State(
                        writer: writer,
                        output: output,
                        input: input,
                        readerLock: readerLock,
                        postMixGain: postMixGain,
                        applySoftLimiter: applySoftLimiter,
                        continuation: cont
                    )
                    if slot.store(state) {
                        state.cancel()
                    } else {
                        state.start()
                    }
                }
            } onCancel: {
                slot.markCancelledAndTake()?.cancel()
            }
        }
    }

    // MARK: - Frame Composition Helpers

    /// Independently samples frames from an `AVAssetReaderOutput` at arbitrary monotonically
    /// increasing output timestamps, holding the active source frame across sparse timestamp
    /// gaps (e.g. VFR or static-desktop recordings) and skipping intermediate frames when
    /// downsampling (e.g. GIF exports).
    private struct VideoFrameSampler {
        private struct Sample {
            let pts: Double
            let sampleBuffer: CMSampleBuffer
            let pixelBuffer: CVPixelBuffer
        }

        private let output: AVAssetReaderOutput
        private let readerLock: NSLock?
        private var current: Sample?
        private var next: Sample?
        private var exhausted = false

        init(output: AVAssetReaderOutput, readerLock: NSLock? = nil) {
            self.output = output
            self.readerLock = readerLock
            self.next = Self.readNextValidSample(from: output, lock: readerLock)
            if self.next == nil {
                self.exhausted = true
            }
        }

        mutating func pixelBuffer(at outputTime: Double) -> CVPixelBuffer? {
            if current == nil {
                guard let first = next else { return nil }
                current = first
                next = Self.readNextValidSample(from: output, lock: readerLock)
                if next == nil { exhausted = true }
            }

            while !exhausted, let upcoming = next, upcoming.pts <= outputTime + 1e-4 {
                autoreleasepool {
                    current = upcoming
                    next = Self.readNextValidSample(from: output, lock: readerLock)
                    if next == nil { exhausted = true }
                }
            }

            return current?.pixelBuffer
        }

        private static func readNextValidSample(from output: AVAssetReaderOutput, lock: NSLock?) -> Sample? {
            while true {
                enum Step {
                    case found(Sample)
                    case skip
                    case end
                }
                let step: Step = autoreleasepool {
                    let sampleBuffer: CMSampleBuffer?
                    if let lock {
                        sampleBuffer = lock.withLock { output.copyNextSampleBuffer() }
                    } else {
                        sampleBuffer = output.copyNextSampleBuffer()
                    }
                    guard let sampleBuffer else {
                        return .end
                    }
                    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                        return .skip
                    }
                    let rawPTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                    let pts = rawPTS.isFinite ? rawPTS : 0
                    return .found(Sample(pts: pts, sampleBuffer: sampleBuffer, pixelBuffer: pixelBuffer))
                }
                switch step {
                case .found(let sample):
                    return sample
                case .skip:
                    continue
                case .end:
                    return nil
                }
            }
        }
    }

    private static func makeUprightVideoReaderOutput(
        for built: BuiltExportComposition,
        compVideo: AVMutableCompositionTrack,
        targetFPS: Double,
        frameDurationOverride: CMTime? = nil,
        useIndependentFrameTiming: Bool = false
    ) async throws -> AVAssetReaderOutput {
        let pixelSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        let videoComp = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: built.composition)
        if let frameDurationOverride, frameDurationOverride.isValid, frameDurationOverride > .zero {
            videoComp.frameDuration = frameDurationOverride
        } else if targetFPS.isFinite && targetFPS > 0 && targetFPS < 1.0 {
            let timescale: CMTimeScale = 60_000
            let value = max(1, Int64((Double(timescale) / targetFPS).rounded()))
            videoComp.frameDuration = CMTime(value: value, timescale: timescale)
        } else {
            let clampedFPS = max(1, Int32(targetFPS.rounded(.up)))
            videoComp.frameDuration = CMTime(value: 1, timescale: CMTimeScale(clampedFPS))
        }
        if useIndependentFrameTiming {
            videoComp.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        }
        if videoComp.renderSize.width <= 0 || videoComp.renderSize.height <= 0 {
            videoComp.renderSize = built.orientedSize
        }

        let compOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [compVideo],
            videoSettings: pixelSettings
        )
        compOutput.videoComposition = videoComp
        compOutput.alwaysCopiesSampleData = false
        return compOutput
    }

    private static func composeBaseFrame(
        sourceImage: CIImage,
        sourceDisplaySize: CGSize,
        sourceTime: TimeInterval,
        previousSourceTime: TimeInterval? = nil,
        compositor: FrameCompositor,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        effects: [RecordingEffectSegment],
        partitionedEffects: FrameCompositor.PartitionedEffects? = nil,
        subtitleIndex: SubtitleTimelineIndex,
        subtitleStyle: SubtitleStyle,
        htmlOverlays: [(image: CIImage, rect: NormalizedRect)],
        cursorImage: CIImage?,
        cursorOverlayProvider: CursorOverlayProvider?,
        overlayInputs: ForkOverlayInputs = .none
    ) -> CIImage {
        let sourceRect = CGRect(origin: .zero, size: sourceDisplaySize)

        let cursorPos = cursorTimeline?.position(at: sourceTime)
        let zoomTransform: FrameTransform
        if let interp = zoomInterpolator {
            let cp = cursorPos.map { (x: $0.x, y: $0.y) }
            zoomTransform = interp.transform(at: sourceTime, cursorPosition: cp)
        } else {
            zoomTransform = .identity
        }

        let blurParams: MotionBlurParameters
        if overlayInputs.motionBlur != .off,
           let interp = zoomInterpolator,
           let prevTime = previousSourceTime {
            let prevCursor = cursorTimeline?.position(at: prevTime)
            blurParams = .compute(
                from: interp.transform(at: prevTime, cursorPosition: prevCursor),
                to: zoomTransform,
                frameSize: sourceDisplaySize,
                level: overlayInputs.motionBlur
            )
        } else {
            blurParams = .none
        }

        let resolvedCursor: (image: CIImage, hotspot: CGPoint?)?
        if let sprites = overlayInputs.cursorSprites {
            if let provider = cursorOverlayProvider {
                resolvedCursor = provider.styledCursor(at: sourceTime, sprites: sprites).map { ($0.image, $0.hotspot) }
            } else {
                let arrow = sprites.sprite(for: .arrow)
                resolvedCursor = (arrow.image, arrow.hotspot)
            }
        } else if let cursorImg = cursorImage {
            if let provider = cursorOverlayProvider {
                resolvedCursor = provider.styledCursor(cursorImg, at: sourceTime).map { ($0, nil) }
            } else {
                resolvedCursor = (cursorImg, nil)
            }
        } else {
            resolvedCursor = nil
        }

        let clickRipple: CIImage? = (overlayInputs.cursorSprites?.targetHeight ?? cursorImage?.extent.height).flatMap { height in
            guard let provider = cursorOverlayProvider else { return nil }
            if provider.styleConfig.clickRippleRadius > 0 {
                return provider.rippleImage(at: sourceTime)
            }
            return provider.rippleImage(at: sourceTime, fullRadius: height * 1.3)
        }

        let activeCue: SubtitleCue? = subtitleStyle.enabled
            ? subtitleIndex.cue(at: sourceTime)
            : nil

        let cameraFrame = overlayInputs.camera?.frame(at: sourceTime)
        let keystrokeDisplay = overlayInputs.keystrokeTimeline?.activeDisplay(
            at: sourceTime,
            shortcutsOnly: overlayInputs.keystrokeOverlay.shortcutsOnly
        )
        let captionText = overlayInputs.captionTimeline?.activeCue(at: sourceTime)?.text

        let cgCursorPos = cursorPos.map { CGPoint(x: $0.x, y: $0.y) }
        return compositor.compose(
            frame: sourceImage.cropped(to: sourceRect),
            zoomTransform: zoomTransform,
            cursorPosition: cgCursorPos,
            cursorImage: resolvedCursor?.image,
            cursorHotspot: resolvedCursor?.hotspot,
            clickRipple: clickRipple,
            time: sourceTime,
            effects: partitionedEffects == nil ? effects : [],
            partitionedEffects: partitionedEffects,
            motionBlur: blurParams,
            cameraFrame: cameraFrame,
            cameraOverlay: overlayInputs.cameraOverlay,
            keystrokeDisplay: keystrokeDisplay,
            keystrokeStyle: overlayInputs.keystrokeOverlay,
            captionText: captionText,
            captionStyle: overlayInputs.captionStyle,
            subtitleCue: activeCue,
            subtitleStyle: subtitleStyle,
            htmlOverlays: htmlOverlays
        )
    }

    private static func fitImage(_ image: CIImage, to targetSize: CGSize) -> CIImage {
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

    private struct RenderedHTMLOverlay: @unchecked Sendable {
        let image: CIImage
        let rect: NormalizedRect
    }

    private static func hasActiveHTMLOverlay(
        in sortedSegments: [RecordingEffectSegment],
        at sourceTime: TimeInterval
    ) -> Bool {
        for segment in sortedSegments {
            if segment.startTime > sourceTime { break }
            if segment.contains(sourceTime) { return true }
        }
        return false
    }

    private static func renderActiveHTMLOverlays(
        sortedSegments: [RecordingEffectSegment],
        at sourceTime: TimeInterval,
        canvasSize: CGSize,
        rasterizer: any HTMLFrameRasterizing
    ) async throws -> [RenderedHTMLOverlay] {
        var active: [(index: Int, payload: HTMLOverlayPayload, localTime: TimeInterval, duration: TimeInterval)] = []
        for segment in sortedSegments {
            if segment.startTime > sourceTime { break }
            guard segment.contains(sourceTime),
                  case .htmlOverlay(let payload) = segment.payload else { continue }
            active.append((
                index: active.count,
                payload: payload,
                localTime: max(0, sourceTime - segment.startTime),
                duration: max(0, segment.duration)
            ))
        }
        guard !active.isEmpty else { return [] }

        if active.count == 1 {
            let item = active[0]
            let image = try await rasterizer.renderFrame(
                payload: item.payload,
                localTime: item.localTime,
                duration: item.duration,
                canvasSize: canvasSize
            )
            return [RenderedHTMLOverlay(image: image, rect: item.payload.rect)]
        }

        // Render multiple active overlays with bounded concurrency (matching WebView pool size 2)
        // while preserving original segment z-order.
        let maxConcurrency = 2
        var ordered = [RenderedHTMLOverlay?](repeating: nil, count: active.count)
        try await withThrowingTaskGroup(of: (Int, RenderedHTMLOverlay).self) { group in
            var nextIndex = 0
            let initialBatch = min(maxConcurrency, active.count)
            for _ in 0..<initialBatch {
                let item = active[nextIndex]
                nextIndex += 1
                group.addTask {
                    let image = try await rasterizer.renderFrame(
                        payload: item.payload,
                        localTime: item.localTime,
                        duration: item.duration,
                        canvasSize: canvasSize
                    )
                    return (item.index, RenderedHTMLOverlay(image: image, rect: item.payload.rect))
                }
            }

            while let (idx, overlay) = try await group.next() {
                ordered[idx] = overlay
                if nextIndex < active.count {
                    let item = active[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let image = try await rasterizer.renderFrame(
                            payload: item.payload,
                            localTime: item.localTime,
                            duration: item.duration,
                            canvasSize: canvasSize
                        )
                        return (item.index, RenderedHTMLOverlay(image: image, rect: item.payload.rect))
                    }
                }
            }
        }
        return ordered.compactMap { $0 }
    }

    private static func allocatePixelBuffer(
        from pool: CVPixelBufferPool?,
        size: CGSize
    ) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        if let pool {
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
            if status == kCVReturnSuccess, let pb = pixelBuffer {
                return pb
            }
        }
        let attrs = makeBGRAOutputPixelBufferAttributes(size: size)
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            max(1, Int(size.width.rounded())),
            max(1, Int(size.height.rounded())),
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else {
            throw ExportError.frameExtractionFailed
        }
        return pb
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
    let backgroundStyle: BackgroundStyle
    let fullLayout: FrameCompositor.Layout
    let cursorTimeline: SmoothedCursorTimeline?
    let zoomInterpolator: ZoomInterpolator?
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

    /// Full `1.0x` output canvas size computed purely from geometry with zero rasterization.
    var fullOutputSize: CGSize { fullLayout.outputSize }

    init(
        sourceSize: CGSize,
        backgroundStyle: BackgroundStyle,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        blurEffects: [RecordingEffectSegment],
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
        self.backgroundStyle = backgroundStyle
        self.fullLayout = FrameCompositor.Layout(
            sourceSize: sourceSize,
            backgroundStyle: backgroundStyle,
            outputScale: 1.0
        )
        self.cursorTimeline = cursorTimeline
        self.zoomInterpolator = zoomInterpolator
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

    /// Keystrokes, captions, and the camera feed change while the screen is still, when a recording
    /// has no frames to draw them on.
    private var hasTimedOverlays: Bool {
        keystrokeTimeline != nil || captionTimeline != nil || (camera != nil && cameraOverlay.enabled)
    }

    func rendersAtFixedRate(_ timeline: CompositionTimeline) -> Bool {
        timeline.hasSpeedChanges || hasTimedOverlays
    }

    func frameRate(for video: SourceVideo, timeline: CompositionTimeline) -> Double {
        guard rendersAtFixedRate(timeline) else { return video.fps }
        return hasTimedOverlays ? max(30, video.steadyFPS) : video.steadyFPS
    }

    /// Rendered frames are Rec. 709; the writer has to tag them the same way.
    static var outputColorProperties: [String: Any] {
        [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
    }

    /// Builds a target-scaled GPU-preferred `FrameCompositor` and pre-partitioned blur segments
    /// shared by both the direct Metal pipeline and the `AVMutableVideoComposition` fallback.
    func makeRenderContext(
        targetSize: CGSize
    ) -> (compositor: FrameCompositor, partitionedBlur: FrameCompositor.PartitionedEffects) {
        let fullSize = fullLayout.outputSize
        let renderCompositor: FrameCompositor
        if fullSize.width > 0, fullSize.height > 0,
           targetSize.width < fullSize.width - 1.0 || targetSize.height < fullSize.height - 1.0 {
            let scale = min(1.0, min(targetSize.width / fullSize.width, targetSize.height / fullSize.height))
            renderCompositor = FrameCompositor(
                sourceSize: sourceSize,
                backgroundStyle: backgroundStyle,
                outputScale: scale,
                prefersGPULiveShadow: true
            )
        } else {
            renderCompositor = FrameCompositor(
                layout: fullLayout,
                backgroundStyle: backgroundStyle,
                prefersGPULiveShadow: true
            )
        }
        return (renderCompositor, FrameCompositor.PartitionedEffects(blur: blurEffects))
    }

    /// Composes one output frame at `outputTime` in composition time using `timeline`.
    func composeOutputFrame(
        _ frame: CIImage,
        compositor: FrameCompositor,
        partitionedBlur: FrameCompositor.PartitionedEffects,
        timeline: CompositionTimeline,
        outputTime: TimeInterval,
        frameDuration: TimeInterval,
        targetSize: CGSize
    ) -> CIImage {
        render(
            frame,
            compositor: compositor,
            partitionedBlur: partitionedBlur,
            at: timeline.sourceTime(forCompositionTime: outputTime),
            previousTime: timeline.previousSourceTime(forCompositionTime: outputTime, frameDuration: frameDuration),
            targetSize: targetSize
        )
    }

    /// Effects are keyed to source time, so composition time goes through `timeline` first.
    func makeVideoComposition(
        for asset: AVAsset,
        timeline: CompositionTimeline,
        targetSize: CGSize,
        fps: Double
    ) async throws -> AVMutableVideoComposition {
        let ciContextBox = UncheckedSendableBox(ExportCIContext.shared)
        let frameDuration = 1.0 / max(1, fps)
        let (renderCompositor, partitionedBlur) = makeRenderContext(targetSize: targetSize)

        let composition = try await AVMutableVideoComposition.videoComposition(
            with: asset,
            applyingCIFiltersWithHandler: { request in
                let time = request.compositionTime.seconds
                let image = composeOutputFrame(
                    request.sourceImage,
                    compositor: renderCompositor,
                    partitionedBlur: partitionedBlur,
                    timeline: timeline,
                    outputTime: time,
                    frameDuration: frameDuration,
                    targetSize: targetSize
                )
                request.finish(with: image, context: ciContextBox.value)
            }
        )
        composition.renderSize = targetSize
        if rendersAtFixedRate(timeline) {
            composition.useFixedFrameRate(fps)
        } else {
            composition.frameDuration = CMTime(fps: fps)
        }
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return composition
    }

    private func zoomTransform(
        at time: TimeInterval,
        cursorPosition: (x: Double, y: Double)?
    ) -> FrameTransform {
        zoomInterpolator?.transform(at: time, cursorPosition: cursorPosition) ?? .identity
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

    private func render(
        _ frame: CIImage,
        compositor: FrameCompositor,
        partitionedBlur: FrameCompositor.PartitionedEffects,
        at time: TimeInterval,
        previousTime: TimeInterval,
        targetSize: CGSize
    ) -> CIImage {
        let cursorPosition = cursorTimeline?.position(at: time)
        let zoomTransform = zoomTransform(at: time, cursorPosition: cursorPosition)
        let blurParams: MotionBlurParameters
        if motionBlur == .off || zoomInterpolator == nil {
            blurParams = .none
        } else {
            let prevCursor = cursorTimeline?.position(at: previousTime)
            blurParams = .compute(
                from: self.zoomTransform(at: previousTime, cursorPosition: prevCursor),
                to: zoomTransform,
                frameSize: sourceSize,
                level: motionBlur
            )
        }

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
            time: time,
            partitionedEffects: partitionedBlur,
            motionBlur: blurParams,
            cameraFrame: camera?.frame(at: time),
            cameraOverlay: cameraOverlay,
            keystrokeDisplay: keystrokeTimeline?.activeDisplay(at: time, shortcutsOnly: keystrokeOverlay.shortcutsOnly),
            keystrokeStyle: keystrokeOverlay,
            captionText: captionTimeline?.activeCue(at: time)?.text,
            captionStyle: captionStyle
        )

        let outputSize = compositor.outputSize
        if abs(targetSize.width - outputSize.width) > 0.5 || abs(targetSize.height - outputSize.height) > 0.5 {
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
