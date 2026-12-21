// Packages/ExportKit/Sources/ExportKit/CompositorExporter.swift

import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import EditorKit
import Foundation
import ImageIO
import os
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

/// Exports a recording with visual effects, trims, speed/freeze edits, and mixed audio
/// baked in during a **single encode pass**.
///
/// - Without active `.htmlOverlay` segments (or when `htmlRasterizer == nil`):
///   builds one `AVMutableComposition` + `AVMutableVideoComposition` + `AVAudioMix`
///   and encodes via `AVAssetReader`/`AVAssetWriter` (H.264 / HEVC + single stereo AAC).
/// - With active `.htmlOverlay` segments and `htmlRasterizer != nil`:
///   runs an async single-pass `AVAssetReader` -> `await htmlRasterizer.renderFrame(...)`
///   (only on timestamps covered by an HTML overlay) -> `FrameCompositor` -> `AVAssetWriter`
///   pipeline so MainActor is never blocked inside synchronous CoreImage callbacks.
public enum CompositorExporter {

    public static func export(
        source: URL,
        project: RecordingProject,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        blurEffects: [RecordingEffectSegment] = [],
        cursorImage: SendableCIImage = SendableCIImage(nil),
        cursorOverlayProvider: CursorOverlayProvider? = nil,
        applyTrimRegions: Bool = true,
        destination: URL,
        quality: ExportQuality,
        codec: VideoCodec = .h264,
        duckingRamps: [AudioVolumeRamp] = [],
        loudnessGainDB: Double? = nil,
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
        let speedSegments = applyTrimRegions ? project.speedSegments : []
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
                destination: destination,
                quality: quality,
                codec: effectiveCodec,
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
            cursorOverlayProvider: cursorOverlayProvider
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
        cursorOverlayProvider: CursorOverlayProvider? = nil,
        applyTrimRegions: Bool = true,
        destination: URL,
        quality: ExportQuality,
        htmlRasterizer: (any HTMLFrameRasterizing)? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        try await exportGIF(
            source: source,
            project: project,
            cursorTimeline: cursorTimeline,
            zoomInterpolator: zoomInterpolator,
            blurEffects: blurEffects,
            cursorImage: cursorImage,
            cursorOverlayProvider: cursorOverlayProvider,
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
        cursorOverlayProvider: CursorOverlayProvider? = nil,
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
        let speedSegments = applyTrimRegions ? project.speedSegments : []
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
                destination: destination,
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
        CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false,
        ])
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
            aspectRatio: project.aspectRatio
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
            aspectRatio: project.aspectRatio
        )
        return (compositor, plan)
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
        let fps = max(1, Int32(built.nominalFrameRate.rounded()))
        let ciContextBox = UncheckedSendableBox(makeExportCIContext())
        let timelineMap = built.timelineMap

        let filterComposition = try await AVMutableVideoComposition.videoComposition(
            with: built.composition,
            applyingCIFiltersWithHandler: { request in
                let sourceImage = request.sourceImage
                let outputTimeSec = request.compositionTime.seconds
                let sourceTimeSec = timelineMap.sourceTime(forOutputTime: outputTimeSec)?.sourceTime
                    ?? max(0, outputTimeSec)

                let composed = composeBaseFrame(
                    sourceImage: sourceImage,
                    sourceDisplaySize: sourceDisplaySize,
                    sourceTime: sourceTimeSec,
                    compositor: compositor,
                    cursorTimeline: cursorTimeline,
                    zoomInterpolator: zoomInterpolator,
                    effects: effects,
                    subtitleIndex: subtitleIndex,
                    subtitleStyle: subtitleStyle,
                    htmlOverlays: [],
                    cursorImage: cursorImage.image,
                    cursorOverlayProvider: cursorOverlayProvider
                )

                let finalImage = fitImage(composed, to: outSize)
                request.finish(with: finalImage, context: ciContextBox.value)
            }
        )

        filterComposition.renderSize = outSize
        if useIndependentFrameTiming {
            filterComposition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        }
        filterComposition.frameDuration = frameDurationOverride ?? CMTime(value: 1, timescale: CMTimeScale(fps))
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
            aOut.alwaysCopiesSampleData = false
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
                            postMixGain: postMixGain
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
                        frameIndex += 1

                        let sourceTimeSec = timelineMap.sourceTime(forOutputTime: outputTimeSec)?.sourceTime
                            ?? max(0, outputTimeSec)

                        // Rasterize ONLY the HTML overlays active at `sourceTimeSec`.
                        let overlays = try await renderActiveHTMLOverlays(
                            segments: htmlSegments,
                            at: sourceTimeSec,
                            canvasSize: compositor.logicalOutputSize,
                            rasterizer: htmlRasterizer
                        )
                        let overlayPairs = overlays.map { (UncheckedSendableBox($0.image), $0.rect) }

                        let renderedBufferBox: UncheckedSendableBox<CVPixelBuffer> = try await ExportBlockingExecutor.media.run { flag in
                            try flag.checkCancellation()
                            let dst = try autoreleasepool { () -> CVPixelBuffer in
                                let srcCI = CIImage(cvPixelBuffer: srcBufferBox.value)
                                let baseComposed = composeBaseFrame(
                                    sourceImage: srcCI,
                                    sourceDisplaySize: sourceDisplaySize,
                                    sourceTime: sourceTimeSec,
                                    compositor: compositor,
                                    cursorTimeline: cursorTimeline,
                                    zoomInterpolator: zoomInterpolator,
                                    effects: effects,
                                    subtitleIndex: subtitleIndex,
                                    subtitleStyle: subtitleStyle,
                                    htmlOverlays: overlayPairs.map { ($0.0.value, $0.1) },
                                    cursorImage: cursorImage.image,
                                    cursorOverlayProvider: cursorOverlayProvider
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
        let outSize = plan.targetSize
        let outputRect = CGRect(origin: .zero, size: outSize)
        let pixelBufferPoolBox = UncheckedSendableBox(makePixelBufferPool(size: outSize))
        let timelineMap = built.timelineMap

        final class GIFPipelineState: @unchecked Sendable {
            var gifWriter: GIFFrameWriter
            var frameSampler: VideoFrameSampler
            init(gifWriter: GIFFrameWriter, frameSampler: VideoFrameSampler) {
                self.gifWriter = gifWriter
                self.frameSampler = frameSampler
            }
        }

        // Keep GIFFrameWriter / CGImageDestination strictly scoped so all retained standalone
        // RGBA8 frame buffers are freed immediately after finalize returns (before staging.commit).
        let pipelineState = GIFPipelineState(
            gifWriter: try GIFFrameWriter(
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

                let sourceTimeSec = timelineMap.sourceTime(forOutputTime: pts)?.sourceTime
                    ?? max(0, pts)
                let overlays = try await renderActiveHTMLOverlays(
                    segments: htmlSegments,
                    at: sourceTimeSec,
                    canvasSize: compositor.logicalOutputSize,
                    rasterizer: htmlRasterizer
                )
                let overlayPairs = overlays.map { (UncheckedSendableBox($0.image), $0.rect) }

                // Offload CoreImage render + vImage RGBA copy + GIF frame append onto the
                // bounded GCD media executor so Swift's cooperative pool is never starved.
                let keepGoing: Bool = try await ExportBlockingExecutor.media.run { flag in
                    try flag.checkCancellation()
                    let cgImage: CGImage? = try autoreleasepool {
                        let srcCI = CIImage(cvPixelBuffer: srcBufferBox.value)
                        let baseComposed = composeBaseFrame(
                            sourceImage: srcCI,
                            sourceDisplaySize: sourceDisplaySize,
                            sourceTime: sourceTimeSec,
                            compositor: compositor,
                            cursorTimeline: cursorTimeline,
                            zoomInterpolator: zoomInterpolator,
                            effects: effects,
                            subtitleIndex: subtitleIndex,
                            subtitleStyle: subtitleStyle,
                            htmlOverlays: overlayPairs.map { ($0.0.value, $0.1) },
                            cursorImage: cursorImage.image,
                            cursorOverlayProvider: cursorOverlayProvider
                        )
                        let finalCI = fitImage(baseComposed, to: outSize)
                        let dstBuffer = try allocatePixelBuffer(from: pixelBufferPoolBox.value, size: outSize)
                        ciContextBox.value.render(finalCI, to: dstBuffer, bounds: outputRect, colorSpace: sRGB)
                        return GIFExporter.makeStandaloneCGImage(
                            from: dstBuffer,
                            targetSize: plan.targetSize,
                            colorSpace: sRGB
                        )
                    }
                    guard let cgImage else { return true }
                    return pipelineState.gifWriter.append(cgImage, at: pts)
                }

                if !keepGoing {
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
            let continuation: CheckedContinuation<Void, Error>
            // Owned strictly by `queue`.
            var completed = false
            var statusObservation: NSKeyValueObservation?

            init(
                writer: AVAssetWriter,
                output: AVAssetReaderAudioMixOutput,
                input: AVAssetWriterInput,
                readerLock: NSLock,
                postMixGain: Float,
                continuation: CheckedContinuation<Void, Error>
            ) {
                self.writer = writer
                self.output = output
                self.input = input
                self.readerLock = readerLock
                self.postMixGain = postMixGain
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
                        let processed = AudioMixHelper.applyPostMixGain(postMixGain, to: rawAudio)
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
            postMixGain: Float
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
        compositor: FrameCompositor,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        effects: [RecordingEffectSegment],
        subtitleIndex: SubtitleTimelineIndex,
        subtitleStyle: SubtitleStyle,
        htmlOverlays: [(image: CIImage, rect: NormalizedRect)],
        cursorImage: CIImage?,
        cursorOverlayProvider: CursorOverlayProvider?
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

        let scaledCursor: CIImage? = cursorImage.flatMap { cursorImg in
            cursorOverlayProvider.map { $0.styledCursor(cursorImg, at: sourceTime) } ?? cursorImg
        }

        let clickRipple: CIImage? = cursorImage.flatMap { cursorImg in
            guard let provider = cursorOverlayProvider else { return nil }
            if provider.styleConfig.clickRippleRadius > 0 {
                return provider.rippleImage(at: sourceTime)
            }
            return provider.rippleImage(at: sourceTime, fullRadius: cursorImg.extent.height * 1.3)
        }

        let activeCue: SubtitleCue? = subtitleStyle.enabled
            ? subtitleIndex.cue(at: sourceTime)
            : nil

        let cgCursorPos = cursorPos.map { CGPoint(x: $0.x, y: $0.y) }
        return compositor.compose(
            frame: sourceImage.cropped(to: sourceRect),
            zoomTransform: zoomTransform,
            cursorPosition: cgCursorPos,
            cursorImage: scaledCursor,
            clickRipple: clickRipple,
            time: sourceTime,
            effects: effects,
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

    private static func renderActiveHTMLOverlays(
        segments: [RecordingEffectSegment],
        at sourceTime: TimeInterval,
        canvasSize: CGSize,
        rasterizer: any HTMLFrameRasterizing
    ) async throws -> [RenderedHTMLOverlay] {
        var active: [(index: Int, payload: HTMLOverlayPayload, localTime: TimeInterval, duration: TimeInterval)] = []
        for segment in segments where segment.contains(sourceTime) {
            guard case .htmlOverlay(let payload) = segment.payload else { continue }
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
