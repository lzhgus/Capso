// Packages/ExportKit/Sources/ExportKit/CompositorExporter.swift

import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import EditorKit
import Foundation
import ImageIO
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
        let effectiveCodec = VideoCodecSettings.resolvedCodec(for: codec)

        if let htmlRasterizer, !htmlSegments.isEmpty {
            return try await exportMP4WithAsyncHTMLPipeline(
                built: built,
                compositor: compositor,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoomInterpolator,
                effects: effectiveEffects,
                subtitleCues: project.subtitleCues,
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
            zoomInterpolator: zoomInterpolator,
            effects: effectiveEffects,
            subtitleCues: project.subtitleCues,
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
        let compositor = makeCompositor(for: built.orientedSize, project: project, quality: quality)

        if let htmlRasterizer, !htmlSegments.isEmpty {
            return try await exportGIFWithAsyncHTMLPipeline(
                built: built,
                compositor: compositor,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoomInterpolator,
                effects: effectiveEffects,
                subtitleCues: project.subtitleCues,
                subtitleStyle: project.subtitleStyle,
                htmlSegments: htmlSegments,
                htmlRasterizer: htmlRasterizer,
                cursorImage: cursorImage,
                cursorOverlayProvider: cursorOverlayProvider,
                destination: destination,
                quality: quality,
                tracker: tracker
            )
        }

        let videoComposition = try await buildVideoComposition(
            built: built,
            compositor: compositor,
            cursorTimeline: cursorTimeline,
            zoomInterpolator: zoomInterpolator,
            effects: effectiveEffects,
            subtitleCues: project.subtitleCues,
            subtitleStyle: project.subtitleStyle,
            cursorImage: cursorImage,
            cursorOverlayProvider: cursorOverlayProvider
        )

        return try await GIFExporter.export(
            asset: built.composition,
            videoComposition: videoComposition,
            quality: quality,
            destination: destination,
            progress: progress,
            status: status
        )
    }

    // MARK: - Video Composition Builder (Non-HTML Single Pass)

    private static func makeCompositor(
        for sourceSize: CGSize,
        project: RecordingProject,
        quality: ExportQuality
    ) -> FrameCompositor {
        let fullCompositor = FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: project.backgroundStyle,
            outputScale: 1.0,
            cropRect: project.cropRect,
            aspectRatio: project.aspectRatio,
            deviceFrame: project.deviceFrame
        )
        let targetSize = VideoCodecSettings.targetSize(for: fullCompositor.outputSize, quality: quality)
        guard fullCompositor.outputSize.width > 0, targetSize.width < fullCompositor.outputSize.width - 1.0 else {
            return fullCompositor
        }
        let scale = targetSize.width / fullCompositor.outputSize.width
        return FrameCompositor(
            sourceSize: sourceSize,
            backgroundStyle: project.backgroundStyle,
            outputScale: scale,
            cropRect: project.cropRect,
            aspectRatio: project.aspectRatio,
            deviceFrame: project.deviceFrame
        )
    }

    private static func buildVideoComposition(
        built: BuiltExportComposition,
        compositor: FrameCompositor,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        effects: [RecordingEffectSegment],
        subtitleCues: [SubtitleCue],
        subtitleStyle: SubtitleStyle,
        cursorImage: SendableCIImage,
        cursorOverlayProvider: CursorOverlayProvider?
    ) async throws -> AVMutableVideoComposition {
        let sourceDisplaySize = built.orientedSize
        let outSize = VideoCodecSettings.targetSize(for: compositor.outputSize, quality: .maximum)
        let fps = max(1, Int32(built.nominalFrameRate.rounded()))
        let ciContextBox = UncheckedSendableBox(CIContext(options: [.useSoftwareRenderer: false]))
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
                    subtitleCues: subtitleCues,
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
        filterComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        return filterComposition
    }

    // MARK: - Async HTML Overlay MP4 Single-Pass Pipeline

    private static func exportMP4WithAsyncHTMLPipeline(
        built: BuiltExportComposition,
        compositor: FrameCompositor,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        effects: [RecordingEffectSegment],
        subtitleCues: [SubtitleCue],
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

        let videoOutput = try await makeUprightVideoReaderOutput(for: built, compVideo: compVideo)
        guard reader.canAdd(videoOutput) else {
            throw ExportError.exportSessionFailed("Could not add video reader output for HTML pipeline.")
        }
        reader.add(videoOutput)

        let outSize = VideoCodecSettings.targetSize(for: compositor.outputSize, quality: .maximum)
        let (videoInput, _) = try VideoCodecSettings.makeVideoWriterInput(
            for: writer,
            size: outSize,
            fps: Double(built.nominalFrameRate),
            quality: quality,
            requestedCodec: codec
        )
        guard writer.canAdd(videoInput) else {
            throw ExportError.exportSessionFailed("Could not add video writer input for HTML pipeline.")
        }
        writer.add(videoInput)

        let pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(outSize.width),
                kCVPixelBufferHeightKey as String: Int(outSize.height),
            ]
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

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let sourceDisplaySize = built.orientedSize
        let outputRect = CGRect(origin: .zero, size: outSize)
        let totalDuration = max(0.001, built.outputDuration)
        let timelineMap = built.timelineMap
        let postMixGain = built.postMixAudioGain

        var videoDone = false
        var audioDone = (audioOutput == nil || audioInput == nil)
        var lastVideoPTS = CMTime.zero
        var lastAudioPTS = CMTime.zero

        do {
            while !videoDone || !audioDone {
                try Task.checkCancellation()
                guard writer.status == .writing else {
                    throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer failed during HTML export.")
                }

                var madeProgress = false

                // Drain audio when behind or equal to video PTS so AVAssetWriter interleaving stays balanced.
                if !audioDone,
                   let aOut = audioOutput,
                   let aIn = audioInput,
                   aIn.isReadyForMoreMediaData,
                   (videoDone || CMTimeCompare(lastAudioPTS, lastVideoPTS) <= 0) {
                    if let rawAudio = aOut.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(rawAudio)
                        if pts.isValid { lastAudioPTS = pts }
                        let processed = AudioMixHelper.applyPostMixGain(postMixGain, to: rawAudio)
                        guard aIn.append(processed) else {
                            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Failed to append audio sample.")
                        }
                    } else {
                        aIn.markAsFinished()
                        audioDone = true
                    }
                    madeProgress = true
                    continue
                }

                // Process next video frame (async HTML rasterization only on active HTML overlay timestamps).
                if !videoDone, videoInput.isReadyForMoreMediaData {
                    if let sampleBuffer = videoOutput.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                        if pts.isValid { lastVideoPTS = pts }
                        let outputTimeSec = pts.seconds.isFinite ? pts.seconds : 0
                        let sourceTimeSec = timelineMap.sourceTime(forOutputTime: outputTimeSec)?.sourceTime
                            ?? max(0, outputTimeSec)

                        guard let srcPixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                            madeProgress = true
                            continue
                        }

                        // Rasterize ONLY the HTML overlays active at `sourceTimeSec`.
                        let overlays = try await renderActiveHTMLOverlays(
                            segments: htmlSegments,
                            at: sourceTimeSec,
                            canvasSize: compositor.outputSize,
                            rasterizer: htmlRasterizer
                        )

                        let renderedBuffer = try autoreleasepool { () -> CVPixelBuffer in
                            let srcCI = CIImage(cvPixelBuffer: srcPixelBuffer)
                            let baseComposed = composeBaseFrame(
                                sourceImage: srcCI,
                                sourceDisplaySize: sourceDisplaySize,
                                sourceTime: sourceTimeSec,
                                compositor: compositor,
                                cursorTimeline: cursorTimeline,
                                zoomInterpolator: zoomInterpolator,
                                effects: effects,
                                subtitleCues: subtitleCues,
                                subtitleStyle: subtitleStyle,
                                htmlOverlays: overlays.map { ($0.image, $0.rect) },
                                cursorImage: cursorImage.image,
                                cursorOverlayProvider: cursorOverlayProvider
                            )
                            let finalCI = fitImage(baseComposed, to: outSize)
                            let dstBuffer = try allocatePixelBuffer(
                                from: pixelBufferAdaptor.pixelBufferPool,
                                size: outSize
                            )
                            ciContext.render(
                                finalCI,
                                to: dstBuffer,
                                bounds: outputRect,
                                colorSpace: colorSpace
                            )
                            return dstBuffer
                        }

                        // Wait briefly if writer readiness changed across the async rasterization hop.
                        while !videoInput.isReadyForMoreMediaData {
                            try Task.checkCancellation()
                            guard writer.status == .writing else {
                                throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer failed.")
                            }
                            try await Task.sleep(for: .milliseconds(2))
                        }

                        guard pixelBufferAdaptor.append(renderedBuffer, withPresentationTime: pts) else {
                            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Failed to append composited video frame.")
                        }

                        tracker.reportPTS(
                            outputTimeSec,
                            totalDuration: totalDuration,
                            stage: .compositing,
                            startFraction: 0.08,
                            endFraction: 0.96
                        )
                    } else {
                        videoInput.markAsFinished()
                        videoDone = true
                    }
                    madeProgress = true
                    continue
                }

                // Fallback: drain ready audio even if slightly ahead of video to avoid starvation.
                if !audioDone,
                   let aOut = audioOutput,
                   let aIn = audioInput,
                   aIn.isReadyForMoreMediaData {
                    if let rawAudio = aOut.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(rawAudio)
                        if pts.isValid { lastAudioPTS = pts }
                        let processed = AudioMixHelper.applyPostMixGain(postMixGain, to: rawAudio)
                        guard aIn.append(processed) else {
                            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Failed to append audio sample.")
                        }
                    } else {
                        aIn.markAsFinished()
                        audioDone = true
                    }
                    madeProgress = true
                    continue
                }

                if !madeProgress {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        } catch is CancellationError {
            reader.cancelReading()
            writer.cancelWriting()
            throw ExportError.cancelled
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed.")
        }

        tracker.report(stage: .finalizing, fraction: 0.97)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer did not complete.")
        }

        try staging.commit()
        tracker.finish()
        return destination
    }

    // MARK: - Async HTML Overlay GIF Single-Pass Pipeline

    private static func exportGIFWithAsyncHTMLPipeline(
        built: BuiltExportComposition,
        compositor: FrameCompositor,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        effects: [RecordingEffectSegment],
        subtitleCues: [SubtitleCue],
        subtitleStyle: SubtitleStyle,
        htmlSegments: [RecordingEffectSegment],
        htmlRasterizer: any HTMLFrameRasterizing,
        cursorImage: SendableCIImage,
        cursorOverlayProvider: CursorOverlayProvider?,
        destination: URL,
        quality: ExportQuality,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        guard let compVideo = built.videoTrack else {
            throw ExportError.frameExtractionFailed
        }

        let totalSeconds = built.outputDuration
        guard totalSeconds.isFinite, totalSeconds > 0 else {
            throw ExportError.frameExtractionFailed
        }

        let config = GIFExporter.samplingConfig(for: quality, totalSeconds: totalSeconds)
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: built.composition)
        } catch {
            throw ExportError.frameExtractionFailed
        }

        let videoOutput = try await makeUprightVideoReaderOutput(for: built, compVideo: compVideo)
        guard reader.canAdd(videoOutput) else {
            throw ExportError.frameExtractionFailed
        }
        reader.add(videoOutput)

        guard reader.startReading() else {
            throw ExportError.frameExtractionFailed
        }

        let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: "gif")
        defer { staging.cleanup() }
        let dest = try GIFExporter.createGIFDestination(url: staging.stagingURL, estimatedFrameCount: config.estimatedFrameCount)

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let sourceDisplaySize = built.orientedSize
        let outSize = VideoCodecSettings.targetSize(for: compositor.outputSize, quality: .maximum)
        let outputRect = CGRect(origin: .zero, size: outSize)
        let timelineMap = built.timelineMap

        var nextSampleTime: Double = 0
        var pendingImage: CGImage?
        var writtenCentiseconds = 0
        var emittedCount = 0

        func writeFrame(_ image: CGImage, until end: Double) {
            let delay = max(2, Int((end * 100).rounded()) - writtenCentiseconds)
            GIFExporter.addGifFrame(dest: dest, image: image, delay: Double(delay) / 100)
            writtenCentiseconds += delay
        }

        tracker.report(stage: .compositing, fraction: 0.08, forceEmit: true)

        do {
            while reader.status == .reading {
                if Task.isCancelled {
                    reader.cancelReading()
                    throw ExportError.cancelled
                }

                guard let sampleBuffer = videoOutput.copyNextSampleBuffer() else { break }
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                guard pts.isFinite else { continue }
                if pts < nextSampleTime { continue }
                guard let srcPixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { continue }

                let sourceTimeSec = timelineMap.sourceTime(forOutputTime: pts)?.sourceTime
                    ?? max(0, pts)
                let overlays = try await renderActiveHTMLOverlays(
                    segments: htmlSegments,
                    at: sourceTimeSec,
                    canvasSize: compositor.outputSize,
                    rasterizer: htmlRasterizer
                )

                let cgImage: CGImage? = try autoreleasepool {
                    let srcCI = CIImage(cvPixelBuffer: srcPixelBuffer)
                    let baseComposed = composeBaseFrame(
                        sourceImage: srcCI,
                        sourceDisplaySize: sourceDisplaySize,
                        sourceTime: sourceTimeSec,
                        compositor: compositor,
                        cursorTimeline: cursorTimeline,
                        zoomInterpolator: zoomInterpolator,
                        effects: effects,
                        subtitleCues: subtitleCues,
                        subtitleStyle: subtitleStyle,
                        htmlOverlays: overlays.map { ($0.image, $0.rect) },
                        cursorImage: cursorImage.image,
                        cursorOverlayProvider: cursorOverlayProvider
                    )
                    let finalCI = fitImage(baseComposed, to: outSize)
                    let dstBuffer = try allocatePixelBuffer(from: nil, size: outSize)
                    ciContext.render(finalCI, to: dstBuffer, bounds: outputRect, colorSpace: sRGB)
                    return GIFExporter.makeStandaloneCGImage(from: dstBuffer, maxWidth: config.maxWidth, colorSpace: sRGB)
                }

                guard let cgImage else { continue }
                if let prev = pendingImage {
                    writeFrame(prev, until: pts)
                    emittedCount += 1
                }
                pendingImage = cgImage
                nextSampleTime = Double(emittedCount + 1) / config.targetFps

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

        if let last = pendingImage {
            writeFrame(last, until: totalSeconds)
            emittedCount += 1
        }
        guard emittedCount > 0 else {
            throw ExportError.frameExtractionFailed
        }

        tracker.report(stage: .finalizing, fraction: 0.98)
        guard CGImageDestinationFinalize(dest) else {
            throw ExportError.gifCreationFailed
        }

        try staging.commit()
        tracker.finish()
        return destination
    }

    // MARK: - Frame Composition Helpers

    private static func makeUprightVideoReaderOutput(
        for built: BuiltExportComposition,
        compVideo: AVMutableCompositionTrack
    ) async throws -> AVAssetReaderOutput {
        let pixelSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        let isIdentityTransform = built.preferredTransform == .identity
        if isIdentityTransform {
            let trackOutput = AVAssetReaderTrackOutput(track: compVideo, outputSettings: pixelSettings)
            trackOutput.alwaysCopiesSampleData = false
            return trackOutput
        } else {
            let orientComp = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: built.composition)
            let compOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [compVideo],
                videoSettings: pixelSettings
            )
            compOutput.videoComposition = orientComp
            compOutput.alwaysCopiesSampleData = false
            return compOutput
        }
    }

    private static func composeBaseFrame(
        sourceImage: CIImage,
        sourceDisplaySize: CGSize,
        sourceTime: TimeInterval,
        compositor: FrameCompositor,
        cursorTimeline: SmoothedCursorTimeline?,
        zoomInterpolator: ZoomInterpolator?,
        effects: [RecordingEffectSegment],
        subtitleCues: [SubtitleCue],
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
            ? subtitleCues.first(where: { $0.contains(sourceTime) })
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
        var rendered: [RenderedHTMLOverlay] = []
        for segment in segments where segment.contains(sourceTime) {
            guard case .htmlOverlay(let payload) = segment.payload else { continue }
            let localTime = max(0, sourceTime - segment.startTime)
            let duration = max(0, segment.duration)
            let image = try await rasterizer.renderFrame(
                payload: payload,
                localTime: localTime,
                duration: duration,
                canvasSize: canvasSize
            )
            rendered.append(RenderedHTMLOverlay(image: image, rect: payload.rect))
        }
        return rendered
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
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(size.width),
            Int(size.height),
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
