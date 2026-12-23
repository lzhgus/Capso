// Packages/ExportKit/Sources/ExportKit/GIFExporter.swift
import Accelerate
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import EditorKit
import Foundation
import ImageIO
import SharedKit
import UniformTypeIdentifiers

/// Immutable, single-source-of-truth plan for animated GIF export shared across plain,
/// composited, and async HTML GIF pipelines.
///
/// Guarantees:
/// - Actual submitted frames never exceed `maxFrameCount` (the exact count declared to ImageIO).
/// - Both width and height, per-frame pixel count, and total estimated uncompressed RGBA8 bytes
///   stay within budget using overflow-safe arithmetic.
/// - Long clips (> 600s) smoothly drop below 1 fps without violating the ImageIO frame count contract.
public struct GIFExportPlan: Sendable, Equatable {
    public static let defaultMaxFrames: Int = 600
    /// 512 MiB cap on total uncompressed RGBA8 frame bitmaps retained by ImageIO before Finalize.
    public static let defaultMaxUncompressedBytes: UInt64 = 512 * 1024 * 1024

    public let targetSize: CGSize
    public let targetFps: Double
    public let maxFrameCount: Int
    public let totalSeconds: Double
    public let estimatedUncompressedBytes: UInt64
    public let wasConstrainedByBudget: Bool
    /// Single rational `CMTime` duration for one output GIF frame (supports `< 1.0` fps).
    /// Shared across video composition timing, reader output cadence, HTML overlay sampling,
    /// and centisecond delay accumulation so no dual-timebase drift can occur.
    public let frameDuration: CMTime

    public var targetWidth: Int { max(1, Int(targetSize.width.rounded())) }
    public var targetHeight: Int { max(1, Int(targetSize.height.rounded())) }

    /// Exact rational output timestamp for frame `index` in `0..<maxFrameCount`.
    public func sampleCMTime(at index: Int) -> CMTime {
        guard index > 0, frameDuration.isValid, frameDuration.value > 0, frameDuration.timescale > 0 else {
            return .zero
        }
        let (ticks, overflow) = frameDuration.value.multipliedReportingOverflow(by: Int64(index))
        if overflow {
            return CMTime(seconds: totalSeconds, preferredTimescale: frameDuration.timescale)
        }
        return CMTime(value: ticks, timescale: frameDuration.timescale)
    }

    /// Output timestamp (in seconds) for frame `index` in `0..<maxFrameCount`,
    /// derived from the single rational `frameDuration` timebase.
    public func sampleTime(at index: Int) -> Double {
        guard index > 0 else { return 0 }
        return sampleCMTime(at: index).seconds
    }

    /// Computes the next minimum PTS (in seconds) to accept after capturing a frame at `pts`.
    /// Aligns to the next rational grid step past `pts` so VFR static gaps cannot cause
    /// subsequent high-frame-rate bursts to exhaust `maxFrameCount` and truncate the tail.
    func nextSampleTime(after pts: Double, emittedCount: Int) -> Double {
        let step = frameDuration.seconds
        guard step.isFinite, step > 0 else {
            return sampleTime(at: emittedCount + 1)
        }
        let clampedPTS = max(0, pts)
        let nextGridIndex = max(emittedCount + 1, Int(floor((clampedPTS + 1e-6) / step)) + 1)
        let gridTime = sampleTime(at: nextGridIndex)
        let minDelayStep = min(step, 0.02)
        return max(gridTime, clampedPTS + minDelayStep) - 1e-6
    }

    static func makeRationalFrameDuration(
        forTargetFps fps: Double,
        frameCount: Int,
        totalSeconds: Double
    ) -> CMTime {
        guard fps.isFinite, fps > 0 else {
            return CMTime(value: 1, timescale: 15)
        }
        let rounded = fps.rounded()
        if fps >= 1.0 && abs(fps - rounded) < 1e-6 && rounded <= 120 {
            return CMTime(value: 1, timescale: CMTimeScale(Int32(rounded)))
        }
        let timescale: CMTimeScale = 60_000
        let rawTicks = Double(timescale) / fps
        var value = max(1, Int64(rawTicks.rounded()))
        if frameCount > 1, totalSeconds.isFinite, totalSeconds > 0 {
            let lastSampleSec = (Double(value) * Double(frameCount - 1)) / Double(timescale)
            if lastSampleSec >= totalSeconds - 1e-6 {
                value = max(1, Int64(rawTicks.rounded(.down)))
            }
        }
        return CMTime(value: value, timescale: timescale)
    }

    /// Overflow-safe estimate of uncompressed RGBA8 bytes for `frameCount` frames of `width × height`.
    public static func estimatedRGBA8Bytes(width: Int, height: Int, frameCount: Int) -> UInt64 {
        guard width > 0, height > 0, frameCount > 0 else { return 0 }
        let (pixels, pOverflow) = UInt64(width).multipliedReportingOverflow(by: UInt64(height))
        if pOverflow { return .max }
        let (bytesPerFrame, bOverflow) = pixels.multipliedReportingOverflow(by: 4)
        if bOverflow { return .max }
        let (total, tOverflow) = bytesPerFrame.multipliedReportingOverflow(by: UInt64(frameCount))
        return tOverflow ? .max : total
    }

    public static func make(
        sourceSize: CGSize,
        quality: ExportQuality,
        totalSeconds: Double,
        maxFrames: Int = defaultMaxFrames,
        maxUncompressedBytes: UInt64 = defaultMaxUncompressedBytes
    ) -> GIFExportPlan {
        let baseFps: Double
        let maxWidth: Int
        let maxHeight: Int
        let maxPixelsPerFrame: UInt64
        switch quality {
        case .maximum:
            baseFps = 25.0
            maxWidth = 1920
            maxHeight = 1920
            maxPixelsPerFrame = 1920 * 1200
        case .social:
            baseFps = 20.0
            maxWidth = 1080
            maxHeight = 1080
            maxPixelsPerFrame = 1080 * 1080
        case .web:
            baseFps = 15.0
            maxWidth = 720
            maxHeight = 720
            maxPixelsPerFrame = 720 * 720
        }

        let safeDuration = (totalSeconds.isFinite && totalSeconds > 0) ? totalSeconds : 0.001
        let srcW = (sourceSize.width.isFinite && abs(sourceSize.width) > 0) ? abs(Double(sourceSize.width)) : Double(maxWidth)
        let srcH = (sourceSize.height.isFinite && abs(sourceSize.height) > 0) ? abs(Double(sourceSize.height)) : Double(maxHeight)

        let scaleW = srcW > Double(maxWidth) ? Double(maxWidth) / srcW : 1.0
        let scaleH = srcH > Double(maxHeight) ? Double(maxHeight) / srcH : 1.0
        var scale = min(1.0, min(scaleW, scaleH))

        let scaledPixels = (srcW * scale) * (srcH * scale)
        if scaledPixels > Double(maxPixelsPerFrame) {
            scale *= sqrt(Double(maxPixelsPerFrame) / scaledPixels)
        }

        var dstW = max(1, min(maxWidth, Int((srcW * scale).rounded())))
        var dstH = max(1, min(maxHeight, Int((srcH * scale).rounded())))
        while UInt64(dstW).multipliedReportingOverflow(by: UInt64(dstH)).partialValue > maxPixelsPerFrame,
              (dstW > 1 || dstH > 1) {
            if dstW >= dstH && dstW > 1 {
                dstW -= 1
            } else if dstH > 1 {
                dstH -= 1
            } else {
                break
            }
        }

        let effectiveMaxFrames = max(1, maxFrames)
        let rawFramesDouble = ceil(safeDuration * baseFps)
        let rawExceedsCap = !rawFramesDouble.isFinite || rawFramesDouble > Double(effectiveMaxFrames)
        var frameCount = rawExceedsCap ? effectiveMaxFrames : max(1, Int(rawFramesDouble))
        var targetFps = rawExceedsCap ? (Double(frameCount) / safeDuration) : baseFps

        var constrainedByBudget = false
        let effectiveBudget = max(UInt64(4), maxUncompressedBytes)
        if estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: frameCount) > effectiveBudget {
            constrainedByBudget = true

            // Step 1: Adaptively reduce spatial dimensions down to 0.5x of quality-capped size first.
            let budgetPerFrame = max(UInt64(4), effectiveBudget / UInt64(frameCount))
            let currentPerFrame = estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: 1)
            if currentPerFrame > budgetPerFrame {
                let desiredScale = sqrt(Double(budgetPerFrame) / Double(currentPerFrame))
                let spatialScale = max(0.5, min(1.0, desiredScale))
                dstW = max(1, Int((Double(dstW) * spatialScale).rounded(.down)))
                dstH = max(1, Int((Double(dstH) * spatialScale).rounded(.down)))
            }

            // Step 2: If still above budget, adaptively reduce frame count (and targetFps).
            if estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: frameCount) > effectiveBudget {
                let perFrameAfterSpatial = max(UInt64(4), estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: 1))
                let affordableFrames = effectiveBudget / perFrameAfterSpatial
                if affordableFrames >= 1 {
                    frameCount = Int(min(UInt64(frameCount), affordableFrames))
                    targetFps = Double(frameCount) / safeDuration
                } else {
                    // Even a single frame exceeds budget: scale dimensions further to fit 1 frame.
                    frameCount = 1
                    targetFps = 1.0 / safeDuration
                    let singleScale = sqrt(Double(effectiveBudget) / Double(perFrameAfterSpatial))
                    dstW = max(1, Int((Double(dstW) * singleScale).rounded(.down)))
                    dstH = max(1, Int((Double(dstH) * singleScale).rounded(.down)))
                }
            }

            // Final defensive guarantee against rounding residue.
            while estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: frameCount) > effectiveBudget,
                  (frameCount > 1 || dstW > 1 || dstH > 1) {
                if frameCount > 1 {
                    frameCount -= 1
                    targetFps = Double(frameCount) / safeDuration
                } else if dstW >= dstH && dstW > 1 {
                    dstW -= 1
                } else if dstH > 1 {
                    dstH -= 1
                } else {
                    break
                }
            }
        }

        let estimatedBytes = estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: frameCount)
        let rationalFrameDuration = makeRationalFrameDuration(
            forTargetFps: targetFps,
            frameCount: frameCount,
            totalSeconds: safeDuration
        )
        let effectiveTargetFps = Double(rationalFrameDuration.timescale) / Double(rationalFrameDuration.value)
        return GIFExportPlan(
            targetSize: CGSize(width: dstW, height: dstH),
            targetFps: effectiveTargetFps,
            maxFrameCount: frameCount,
            totalSeconds: safeDuration,
            estimatedUncompressedBytes: estimatedBytes,
            wasConstrainedByBudget: constrainedByBudget,
            frameDuration: rationalFrameDuration
        )
    }

    /// Returns a copy with even pixel dimensions (rounded down when >= 2 so it never exceeds
    /// the memory budget), matching AVVideoComposition / aspect-ratio alignment expectations.
    var evenAligned: GIFExportPlan {
        let evenW = targetWidth >= 2 ? (targetWidth & ~1) : targetWidth
        let evenH = targetHeight >= 2 ? (targetHeight & ~1) : targetHeight
        guard evenW != targetWidth || evenH != targetHeight else { return self }
        return GIFExportPlan(
            targetSize: CGSize(width: evenW, height: evenH),
            targetFps: targetFps,
            maxFrameCount: maxFrameCount,
            totalSeconds: totalSeconds,
            estimatedUncompressedBytes: Self.estimatedRGBA8Bytes(
                width: evenW, height: evenH, frameCount: maxFrameCount
            ),
            wasConstrainedByBudget: wasConstrainedByBudget,
            frameDuration: frameDuration
        )
    }
}

/// Shared GIF frame timing, cumulative centisecond delay accounting, and `CGImageDestination`
/// commit state used by both standard (`GIFExporter`) and async HTML (`CompositorExporter`) paths.
struct GIFFrameWriter {
    private var destination: CGImageDestination?
    private let plan: GIFExportPlan
    private let totalSeconds: Double
    private var pendingImage: CGImage?
    private(set) var writtenCentiseconds: Int = 0
    private(set) var emittedCount: Int = 0

    init(url: URL, plan: GIFExportPlan, totalSeconds: Double) throws {
        self.destination = try GIFExporter.createGIFDestination(
            url: url,
            estimatedFrameCount: plan.maxFrameCount
        )
        self.plan = plan
        self.totalSeconds = totalSeconds
    }

    var isAtFrameLimit: Bool {
        emittedCount + (pendingImage != nil ? 1 : 0) >= plan.maxFrameCount
    }

    @discardableResult
    mutating func append(_ image: CGImage, at pts: Double) -> Bool {
        if let prev = pendingImage {
            flushFrame(prev, until: pts)
        }
        if emittedCount < plan.maxFrameCount {
            pendingImage = image
            return true
        } else {
            pendingImage = nil
            return false
        }
    }

    mutating func finalize(
        cancellationFlag: ExportCancellationFlag? = nil,
        beforeFinalize: (() -> Void)? = nil
    ) throws {
        defer {
            pendingImage = nil
            destination = nil
        }
        if let last = pendingImage {
            flushFrame(last, until: totalSeconds)
            pendingImage = nil
        }
        guard emittedCount > 0 else {
            throw ExportError.frameExtractionFailed
        }
        if cancellationFlag?.isCancelled == true || Task.isCancelled {
            throw ExportError.cancelled
        }
        beforeFinalize?()
        guard let activeDest = destination, CGImageDestinationFinalize(activeDest) else {
            throw ExportError.gifCreationFailed
        }
    }

    mutating func discard() {
        pendingImage = nil
        destination = nil
    }

    private mutating func flushFrame(_ image: CGImage, until endSeconds: Double) {
        guard let activeDest = destination, emittedCount < plan.maxFrameCount else { return }
        let targetCentiseconds = Int((endSeconds * 100.0).rounded())
        let delayCentiseconds = max(2, targetCentiseconds - writtenCentiseconds)
        GIFExporter.addGifFrame(dest: activeDest, image: image, delay: Double(delayCentiseconds) / 100.0)
        writtenCentiseconds += delayCentiseconds
        emittedCount += 1
    }
}

/// Single-pass animated GIF exporter supporting raw URLs, trimmed/speed-adjusted/composited
/// pipelines, as well as pre-built `AVComposition` + optional `AVVideoComposition` with zero
/// intermediate MP4 files.
public enum GIFExporter {
    /// Export a source video URL to an animated GIF.
    public static func export(
        source: URL,
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        let asset = AVURLAsset(url: source)
        return try await export(
            asset: asset,
            videoComposition: nil,
            quality: quality,
            destination: destination,
            timeRange: timeRange,
            progress: progress,
            status: status
        )
    }

    /// Export a source video URL to an animated GIF, optionally cut, retimed, and composited on the fly.
    static func export(
        source: URL,
        trimRegions: [TrimRegion],
        speedSegments: [RecordingEffectSegment] = [],
        effects: FrameEffects? = nil,
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        if trimRegions.isEmpty && speedSegments.isEmpty && effects == nil {
            return try await export(
                source: source,
                quality: quality,
                destination: destination,
                timeRange: timeRange,
                progress: progress,
                status: status
            )
        }
        let asset = AVURLAsset(url: source)
        status?(ExportStatus(stage: .preparing, fractionCompleted: 0))

        let video: SourceVideo
        var workingAsset: AVAsset = asset
        let rawDuration: Double
        do {
            video = try await SourceVideo.load(from: asset)
            rawDuration = try await asset.load(.duration).seconds
        } catch {
            throw ExportError.frameExtractionFailed
        }
        guard rawDuration.isFinite, rawDuration > 0 else {
            throw ExportError.frameExtractionFailed
        }

        let keptRanges = TrimRegion.keptRanges(duration: rawDuration, removing: trimRegions)
        var timeline = CompositionTimeline(keptRanges: keptRanges, speedSegments: speedSegments)
        let effectiveTimeRange: CMTimeRange?
        let totalSeconds: Double
        if !timeline.isFullUnmodified(sourceDuration: rawDuration) {
            status?(ExportStatus(stage: .trimming, fractionCompleted: 0.02))
            let built = try await CompositionTimeline.buildComposition(
                from: asset, keptRanges: keptRanges, speedSegments: speedSegments
            )
            workingAsset = built.composition
            timeline = built.timeline
            totalSeconds = built.duration.seconds
            effectiveTimeRange = nil
        } else {
            effectiveTimeRange = timeRange
            totalSeconds = timeRange.map { CMTimeGetSeconds($0.duration) } ?? rawDuration
        }
        guard totalSeconds.isFinite, totalSeconds > 0 else {
            throw ExportError.frameExtractionFailed
        }

        let sourceDisplaySize: CGSize
        if let effects {
            sourceDisplaySize = effects.fullOutputSize
        } else {
            sourceDisplaySize = VideoCodecSettings.orientedSize(
                naturalSize: video.naturalSize,
                preferredTransform: video.preferredTransform
            )
        }

        let plan = GIFExportPlan.make(
            sourceSize: sourceDisplaySize,
            quality: quality,
            totalSeconds: totalSeconds
        ).evenAligned

        // Direct decoupled Metal + NV12 + StreamingGIFWriter fast path for composited GIFs
        // (falls back automatically to AVMutableVideoComposition for rotated/retimed/non-Metal clips).
        if let effects,
           let compVideoTrack = try await workingAsset.loadTracks(withMediaType: .video).first,
           DirectMetalCompositedExporter.canUseDirectPipeline(
               videoTrack: compVideoTrack,
               preferredTransform: video.preferredTransform
           ) {
            let tracker = ExportProgressTracker(progress: progress, status: status)
            tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

            let (renderCompositor, partitionedBlur) = effects.makeRenderContext(targetSize: plan.targetSize)
            let useIndependentTiming = effects.rendersAtFixedRate(timeline)
                || plan.targetFps < 1.0
            let frameDurationSec = plan.frameDuration.seconds > 0
                ? plan.frameDuration.seconds
                : (1.0 / max(1.0, plan.targetFps))
            let resolvedTimeline = timeline
            let targetSize = plan.targetSize

            return try await DirectMetalCompositedExporter.exportGIF(
                asset: workingAsset,
                videoTrack: compVideoTrack,
                timeRange: effectiveTimeRange,
                plan: plan,
                totalSeconds: totalSeconds,
                useIndependentFrameTiming: useIndependentTiming,
                ciContext: ExportCIContext.shared,
                destination: destination,
                composeFrame: { sourceImage, outputTime, _ in
                    effects.composeOutputFrame(
                        sourceImage,
                        compositor: renderCompositor,
                        partitionedBlur: partitionedBlur,
                        timeline: resolvedTimeline,
                        outputTime: outputTime,
                        frameDuration: frameDurationSec,
                        targetSize: targetSize
                    )
                },
                tracker: tracker
            )
        }

        let videoComposition: AVVideoComposition?
        if let effects {
            let comp = try await effects.makeVideoComposition(
                for: workingAsset,
                timeline: timeline,
                targetSize: plan.targetSize,
                fps: effects.frameRate(for: video, timeline: timeline)
            )
            if comp.sourceTrackIDForFrameTiming == kCMPersistentTrackID_Invalid {
                comp.frameDuration = plan.frameDuration
            }
            videoComposition = comp
        } else {
            videoComposition = nil
        }

        return try await export(
            asset: workingAsset,
            videoComposition: videoComposition,
            quality: quality,
            planOverride: plan,
            destination: destination,
            timeRange: effectiveTimeRange,
            progress: progress,
            status: status
        )
    }

    /// Encode an `AVAsset` (including `AVComposition`) with an optional `AVVideoComposition`
    /// to an animated GIF in a single decode pass.
    public static func export(
        asset: AVAsset,
        videoComposition: AVVideoComposition? = nil,
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        try await export(
            asset: asset,
            videoComposition: videoComposition,
            quality: quality,
            planOverride: nil,
            destination: destination,
            timeRange: timeRange,
            progress: progress,
            status: status
        )
    }

    static func export(
        asset: AVAsset,
        videoComposition: AVVideoComposition?,
        quality: ExportQuality,
        planOverride: GIFExportPlan?,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        let tracker = ExportProgressTracker(progress: progress, status: status)
        tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

        if Task.isCancelled {
            throw ExportError.cancelled
        }

        let assetDuration: CMTime
        do {
            assetDuration = try await asset.load(.duration)
        } catch {
            throw ExportError.frameExtractionFailed
        }

        let startOffset: Double
        let totalSeconds: Double
        if let timeRange {
            startOffset = max(0, CMTimeGetSeconds(timeRange.start))
            totalSeconds = CMTimeGetSeconds(timeRange.duration)
        } else {
            startOffset = 0
            totalSeconds = CMTimeGetSeconds(assetDuration)
        }
        guard totalSeconds.isFinite, totalSeconds > 0 else {
            throw ExportError.frameExtractionFailed
        }

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let primaryTrack = videoTracks.first else {
            throw ExportError.frameExtractionFailed
        }

        let sourceDisplaySize: CGSize
        if let videoComposition, videoComposition.renderSize.width > 0, videoComposition.renderSize.height > 0 {
            sourceDisplaySize = videoComposition.renderSize
        } else {
            let naturalSize = try await primaryTrack.load(.naturalSize)
            let preferredTransform = try await primaryTrack.load(.preferredTransform)
            sourceDisplaySize = VideoCodecSettings.orientedSize(
                naturalSize: naturalSize,
                preferredTransform: preferredTransform
            )
        }

        let plan = planOverride ?? GIFExportPlan.make(
            sourceSize: sourceDisplaySize,
            quality: quality,
            totalSeconds: totalSeconds
        )
        tracker.report(stage: .encoding, fraction: 0.06, forceEmit: true)

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw ExportError.frameExtractionFailed
        }
        if let timeRange {
            reader.timeRange = timeRange
        }

        let baseOutputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        let effectiveVideoComposition: AVVideoComposition?
        let compositionTracks: [AVAssetTrack]
        if let videoComposition {
            effectiveVideoComposition = videoComposition
            compositionTracks = videoTracks
        } else {
            let preferredTransform = try await primaryTrack.load(.preferredTransform)
            let naturalSize = try await primaryTrack.load(.naturalSize)
            let nominalFrameRate = try await primaryTrack.load(.nominalFrameRate)
            let isIdentity = isIdentityTransform(preferredTransform)
            let sourceFPS = (nominalFrameRate.isFinite && nominalFrameRate > 0) ? Double(nominalFrameRate) : 0
            let shouldDecimate = plan.targetFps < 1.0 || (sourceFPS > plan.targetFps + 1e-3)
            if isIdentity && !shouldDecimate {
                effectiveVideoComposition = nil
                compositionTracks = []
            } else {
                let instructionEnd: CMTime
                if let timeRange, CMTimeCompare(timeRange.end, assetDuration) > 0 {
                    instructionEnd = timeRange.end
                } else {
                    instructionEnd = assetDuration
                }
                effectiveVideoComposition = makeOrientedVideoComposition(
                    for: primaryTrack,
                    naturalSize: naturalSize,
                    preferredTransform: preferredTransform,
                    nominalFrameRate: nominalFrameRate,
                    plan: plan,
                    duration: instructionEnd
                )
                compositionTracks = [primaryTrack]
            }
        }

        let readerOutput: AVAssetReaderOutput
        if let effectiveVideoComposition {
            let compOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: compositionTracks,
                videoSettings: baseOutputSettings
            )
            compOutput.videoComposition = effectiveVideoComposition
            compOutput.alwaysCopiesSampleData = false
            readerOutput = compOutput
        } else {
            var trackOutputSettings = baseOutputSettings
            let srcW = Int(sourceDisplaySize.width.rounded())
            let srcH = Int(sourceDisplaySize.height.rounded())
            if plan.targetWidth < srcW || plan.targetHeight < srcH {
                trackOutputSettings[kCVPixelBufferWidthKey as String] = plan.targetWidth
                trackOutputSettings[kCVPixelBufferHeightKey as String] = plan.targetHeight
            }
            let trackOutput = AVAssetReaderTrackOutput(
                track: primaryTrack,
                outputSettings: trackOutputSettings
            )
            trackOutput.alwaysCopiesSampleData = false
            readerOutput = trackOutput
        }

        guard reader.canAdd(readerOutput) else {
            throw ExportError.frameExtractionFailed
        }
        reader.add(readerOutput)

        let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: "gif")
        defer { staging.cleanup() }

        let readerBox = UncheckedSendableBox(reader)
        let readerOutputBox = UncheckedSendableBox(readerOutput)
        let stagingURL = staging.stagingURL

        // Offload blocking synchronous AVAssetReader decode + vImage/RGBA copy +
        // CGImageDestinationFinalize (quantization/LZW) onto the bounded GCD media executor
        // so Swift's cooperative thread pool is never starved.
        do {
            try await ExportBlockingExecutor.media.run { flag in
                let reader = readerBox.value
                let readerOutput = readerOutputBox.value
                guard reader.startReading() else {
                    throw ExportError.frameExtractionFailed
                }
                defer {
                    if reader.status == .reading {
                        reader.cancelReading()
                    }
                }

                // Stream frames directly through our multi-core parallel GIF89a encoder with
                // identical-frame LZW caching and O(1) memory instead of retaining hundreds of
                // uncompressed RGBA8 bitmaps in ImageIO until finalize.
                let gifWriter = try StreamingGIFWriter(
                    url: stagingURL,
                    plan: plan,
                    totalSeconds: totalSeconds
                )
                defer { gifWriter.discard() }

                var nextSampleTime: Double = 0

                while reader.status == .reading {
                    if flag.isCancelled {
                        reader.cancelReading()
                        throw ExportError.cancelled
                    }

                    // Stop once we have already captured the maximum declared number of frames.
                    if gifWriter.isAtFrameLimit {
                        break
                    }

                    let hasMore: Bool = autoreleasepool {
                        guard let sampleBuffer = readerOutput.copyNextSampleBuffer() else { return false }

                        let rawPTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                        guard rawPTS.isFinite else { return true }
                        let pts = max(0, rawPTS - startOffset)

                        if pts < nextSampleTime { return true }

                        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return true }
                        guard let accepted = gifWriter.appendPixelBuffer(pixelBuffer, at: pts) else { return true }

                        if accepted {
                            nextSampleTime = plan.nextSampleTime(after: pts, emittedCount: gifWriter.emittedCount)
                        }

                        tracker.reportPTS(
                            pts,
                            totalDuration: totalSeconds,
                            stage: .encoding,
                            startFraction: 0.06,
                            endFraction: 0.96
                        )
                        return true
                    }
                    if !hasMore { break }
                }

                if flag.isCancelled {
                    reader.cancelReading()
                    throw ExportError.cancelled
                }
                if reader.status == .failed {
                    throw ExportError.frameExtractionFailed
                }
                if reader.status == .reading {
                    reader.cancelReading()
                }

                try gifWriter.finalize(cancellationFlag: flag) {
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

    // MARK: - Orientation Helper

    private static func isIdentityTransform(_ transform: CGAffineTransform) -> Bool {
        let eps: CGFloat = 1e-4
        return abs(transform.a - 1) <= eps
            && abs(transform.b) <= eps
            && abs(transform.c) <= eps
            && abs(transform.d - 1) <= eps
            && abs(transform.tx) <= eps
            && abs(transform.ty) <= eps
    }

    private static func makeOrientedVideoComposition(
        for track: AVAssetTrack,
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        nominalFrameRate: Float,
        plan: GIFExportPlan,
        duration: CMTime
    ) -> AVMutableVideoComposition {
        let displayRect = CGRect(origin: .zero, size: naturalSize)
            .applying(preferredTransform)
            .standardized
        let orientedWidth = max(2.0, displayRect.width)
        let orientedHeight = max(2.0, displayRect.height)
        // Render directly at target GIF dimensions so AVFoundation downscales in hardware
        // instead of allocating full-res 4K/5K BGRA frames just to downscale on CPU.
        let renderWidth = max(2, min(Int(orientedWidth.rounded()), plan.targetWidth))
        let renderHeight = max(2, min(Int(orientedHeight.rounded()), plan.targetHeight))
        let renderSize = CGSize(width: renderWidth, height: renderHeight)
        let sourceFPS = (nominalFrameRate.isFinite && nominalFrameRate > 0) ? Double(nominalFrameRate) : 30.0

        let scaleX = renderSize.width / orientedWidth
        let scaleY = renderSize.height / orientedHeight
        let finalTransform = preferredTransform
            .concatenating(CGAffineTransform(translationX: -displayRect.origin.x, y: -displayRect.origin.y))
            .concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layerInstruction.setTransform(finalTransform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layerInstruction]

        let composition = AVMutableVideoComposition()
        composition.renderSize = renderSize
        if plan.targetFps < 1.0 || sourceFPS > plan.targetFps + 1e-3 {
            composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
            composition.frameDuration = plan.frameDuration
        } else {
            composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(sourceFPS.rounded()))))
        }
        composition.instructions = [instruction]
        return composition
    }

    // MARK: - Shared Internal Helpers (also used by async HTML GIF pipeline)

    static func createGIFDestination(url: URL, estimatedFrameCount: Int) throws -> CGImageDestination {
        let fileProperties: [String: Any] = [
            kCGImagePropertyGIFDictionary as String: [
                kCGImagePropertyGIFLoopCount as String: 0,
            ]
        ]
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.gif.identifier as CFString,
            max(1, estimatedFrameCount),
            nil
        ) else {
            throw ExportError.gifCreationFailed
        }
        CGImageDestinationSetProperties(dest, fileProperties as CFDictionary)
        return dest
    }

    static func addGifFrame(dest: CGImageDestination, image: CGImage, delay: Double) {
        let frameProperties: [String: Any] = [
            kCGImagePropertyGIFDictionary as String: [
                kCGImagePropertyGIFDelayTime as String: delay,
                kCGImagePropertyGIFUnclampedDelayTime as String: delay,
            ]
        ]
        CGImageDestinationAddImage(dest, image, frameProperties as CFDictionary)
    }

    /// Convert a `CVPixelBuffer` (BGRA) into a fully self-contained `CGImage` bounded by `targetSize`
    /// with its own malloc'd RGBA8 sRGB pixel buffer (never retaining the source `CVPixelBuffer`).
    static func makeStandaloneCGImage(
        from pixelBuffer: CVPixelBuffer,
        targetSize: CGSize,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let maxW = targetSize.width > 0 ? targetSize.width : CGFloat(srcWidth)
        let maxH = targetSize.height > 0 ? targetSize.height : CGFloat(srcHeight)
        let scaleW = CGFloat(srcWidth) > maxW ? maxW / CGFloat(srcWidth) : 1.0
        let scaleH = CGFloat(srcHeight) > maxH ? maxH / CGFloat(srcHeight) : 1.0
        let scaleFactor = min(1.0, min(scaleW, scaleH))

        let dstWidth = max(1, Int((CGFloat(srcWidth) * scaleFactor).rounded()))
        let dstHeight = max(1, Int((CGFloat(srcHeight) * scaleFactor).rounded()))
        return makeStandaloneCGImage(
            from: pixelBuffer,
            dstWidth: dstWidth,
            dstHeight: dstHeight,
            colorSpace: colorSpace
        )
    }

    private static func makeStandaloneCGImage(
        from pixelBuffer: CVPixelBuffer,
        dstWidth: Int,
        dstHeight: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let (dstBytesPerRow, rowOverflow) = dstWidth.multipliedReportingOverflow(by: 4)
        guard !rowOverflow else { return nil }
        let (dstByteCount, byteOverflow) = dstBytesPerRow.multipliedReportingOverflow(by: dstHeight)
        guard !byteOverflow, dstByteCount > 0 else { return nil }
        guard let dstBuffer = malloc(dstByteCount) else { return nil }

        var srcVImage = vImage_Buffer(
            data: baseAddress,
            height: vImagePixelCount(srcHeight),
            width: vImagePixelCount(srcWidth),
            rowBytes: srcBytesPerRow
        )
        var dstVImage = vImage_Buffer(
            data: dstBuffer,
            height: vImagePixelCount(dstHeight),
            width: vImagePixelCount(dstWidth),
            rowBytes: dstBytesPerRow
        )

        // Convert little-endian BGRA [B, G, R, A] -> big-endian RGBA [R, G, B, A].
        var permuteMap: [UInt8] = [2, 1, 0, 3]
        let vError: vImage_Error
        if dstWidth == srcWidth && dstHeight == srcHeight {
            vError = vImagePermuteChannels_ARGB8888(
                &srcVImage,
                &dstVImage,
                &permuteMap,
                vImage_Flags(kvImageNoFlags)
            )
        } else {
            let scaleError = vImageScale_ARGB8888(
                &srcVImage,
                &dstVImage,
                nil,
                vImage_Flags(kvImageHighQualityResampling)
            )
            if scaleError == kvImageNoError {
                vError = vImagePermuteChannels_ARGB8888(
                    &dstVImage,
                    &dstVImage,
                    &permuteMap,
                    vImage_Flags(kvImageNoFlags)
                )
            } else {
                vError = scaleError
            }
        }
        guard vError == kvImageNoError else {
            free(dstBuffer)
            return nil
        }

        let dstBitmapInfo: UInt32 =
            CGBitmapInfo.byteOrder32Big.rawValue |
            CGImageAlphaInfo.premultipliedLast.rawValue

        guard let dstProvider = CGDataProvider(
            dataInfo: nil,
            data: dstBuffer,
            size: dstByteCount,
            releaseData: { _, data, _ in
                free(UnsafeMutableRawPointer(mutating: data))
            }
        ) else {
            free(dstBuffer)
            return nil
        }

        return CGImage(
            width: dstWidth,
            height: dstHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: dstBytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: dstBitmapInfo),
            provider: dstProvider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
