// Packages/ExportKit/Sources/ExportKit/GIFExporter.swift
import Foundation
import AVFoundation
import CoreVideo
import EditorKit
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics
import SharedKit

enum GIFExporter {
    /// Encode a source `.mov` recording to an animated GIF, optionally cut
    /// and composited on the fly.
    ///
    /// Decodes the source video sequentially via `AVAssetReader`, samples
    /// the decoded stream down to a target frame rate, and writes each
    /// kept frame to a `CGImageDestination`. Per-frame delays are computed
    /// from the actual presentation-time gap between consecutive emitted
    /// frames, so the resulting GIF's total duration always matches the
    /// source — even when the source has uneven frame timing or content
    /// gaps (e.g. screen recordings of mostly-static text where the
    /// screen-capture stream emits frames only when something changes).
    ///
    /// Each emitted frame is rendered into a *standalone*, CPU-backed
    /// CGImage whose memory we malloc/free explicitly. The GIF encoder's
    /// finalize step (`ColorQuantization::hist3d`) walks the pixel data of
    /// every frame at the very end; if any frame's backing memory has
    /// been freed or evicted from a GPU/CIContext cache by then, the
    /// encoder crashes with EXC_BAD_ACCESS deep inside ImageIO. We avoid
    /// that entirely by owning the bytes ourselves.
    static func export(
        source: URL,
        trimRegions: [TrimRegion] = [],
        speedSegments: [RecordingEffectSegment] = [],
        effects: FrameEffects? = nil,
        quality: ExportQuality,
        destination: URL,
        progress: (@Sendable (Double) -> Void)?,
        status: (@Sendable (ExportStatus) -> Void)?
    ) async throws -> URL {
        try await ExportStaging.write(to: destination) { stagingURL in
            try await encode(
                source: source,
                trimRegions: trimRegions,
                speedSegments: speedSegments,
                effects: effects,
                quality: quality,
                destination: stagingURL,
                progress: progress,
                status: status
            )
        }
        status?(ExportStatus(stage: .finalizing, fractionCompleted: 1.0))
        progress?(1.0)
        return destination
    }

    private static func encode(
        source: URL,
        trimRegions: [TrimRegion],
        speedSegments: [RecordingEffectSegment],
        effects: FrameEffects?,
        quality: ExportQuality,
        destination: URL,
        progress: (@Sendable (Double) -> Void)?,
        status: (@Sendable (ExportStatus) -> Void)?
    ) async throws {
        let asset = AVURLAsset(url: source)
        status?(ExportStatus(stage: .preparing, fractionCompleted: 0))

        let video: SourceVideo
        var workingAsset: AVAsset = asset
        var videoTrack: AVAssetTrack
        var totalSeconds: Double
        do {
            video = try await SourceVideo.load(from: asset)
            videoTrack = video.track
            totalSeconds = try await asset.load(.duration).seconds
        } catch {
            throw ExportError.frameExtractionFailed
        }
        guard totalSeconds > 0 else { throw ExportError.frameExtractionFailed }

        let keptRanges = TrimRegion.keptRanges(duration: totalSeconds, removing: trimRegions)
        var timeline = CompositionTimeline(keptRanges: keptRanges, speedSegments: speedSegments)
        if !timeline.isFullUnmodified(sourceDuration: totalSeconds) {
            status?(ExportStatus(stage: .trimming, fractionCompleted: 0.02))
            let built = try await CompositionTimeline.buildComposition(
                from: asset, keptRanges: keptRanges, speedSegments: speedSegments
            )
            guard let track = try await built.composition.loadTracks(withMediaType: .video).first else {
                throw ExportError.frameExtractionFailed
            }
            workingAsset = built.composition
            videoTrack = track
            timeline = built.timeline
            totalSeconds = built.duration.seconds
        }

        // Quality presets — we keep both per-frame area AND total frame
        // count bounded so the GIF encoder's colour-quantisation pass
        // (which scans every emitted frame at the end) doesn't blow up
        // on long high-resolution recordings.
        let (baseFps, maxWidth) = ExportEncodingProfile.gifLimits(quality: quality)

        let timing = await effects?.timing(for: video, timeline: timeline)
        let budget = FrameBudget(duration: totalSeconds, fps: baseFps, joins: timing?.joins.count ?? 0)
        status?(ExportStatus(stage: .encoding, fractionCompleted: 0.08))
        timing?.extendShortTail(of: videoTrack, duration: totalSeconds)

        // AVAssetReader for sequential decoding into BGRA pixel buffers.
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: workingAsset)
        } catch {
            throw ExportError.frameExtractionFailed
        }

        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        let frameOutput: AVAssetReaderOutput
        if let effects, let timing {
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: [videoTrack], videoSettings: outputSettings)
            output.videoComposition = try await effects.makeVideoComposition(
                for: workingAsset,
                timeline: timeline,
                targetSize: ExportEncodingProfile.targetDimensions(
                    sourceSize: effects.compositor.outputSize,
                    quality: .maximum
                ),
                timing: timing
            )
            frameOutput = output
        } else {
            frameOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: outputSettings)
        }
        // Always copy: we copy the data ourselves into a malloc'd buffer
        // immediately, so this isn't strictly required, but defending in
        // depth in case the recycled IOSurface is in use during draw.
        frameOutput.alwaysCopiesSampleData = true
        guard reader.canAdd(frameOutput) else {
            throw ExportError.frameExtractionFailed
        }
        reader.add(frameOutput)

        let stage: ExportStage = effects == nil ? .encoding : .compositing
        try await writeFrames(
            from: reader, output: frameOutput, timing: timing, totalSeconds: totalSeconds,
            budget: budget, maxWidth: maxWidth, destination: destination
        ) { fraction in
            progress?(fraction)
            status?(ExportStatus(stage: stage, fractionCompleted: fraction))
        }
    }

    struct FrameBudget {
        let fps: Double
        let frameCount: Int
        let forceJoins: Bool

        init(duration: Double, fps: Double, joins: Int) {
            let limit = ExportEncodingProfile.maxGIFFrames
            // An exact join can add a frame between ticks. Reserve one more for
            // rounding, but keep at least half the budget for regular sampling.
            forceJoins = joins <= limit / 2
            let reserve = forceJoins ? joins + 1 : 0
            let regular = limit - reserve
            self.fps = min(fps, Double(regular) / duration)
            frameCount = min(regular, max(1, Int(ceil(duration * fps)))) + reserve
        }
    }

    static func writeFrames(
        from reader: AVAssetReader,
        output: AVAssetReaderOutput,
        timing: FrameEffects.Timing?,
        totalSeconds: Double,
        budget: FrameBudget,
        maxWidth: CGFloat,
        destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await BlockingWork.run(reader: reader, output: output) { next, checkCancelled in
            try encodeFrames(
                from: reader, next: next, timing: timing, totalSeconds: totalSeconds,
                budget: budget, maxWidth: maxWidth, destination: destination,
                checkCancelled: checkCancelled, onProgress: onProgress
            )
        }
    }

    private static func encodeFrames(
        from reader: AVAssetReader,
        next: () throws -> CMSampleBuffer?,
        timing: FrameEffects.Timing?,
        totalSeconds: Double,
        budget: FrameBudget,
        maxWidth: CGFloat,
        destination: URL,
        checkCancelled: () throws -> Void,
        onProgress: (Double) -> Void
    ) throws {
        guard reader.startReading() else {
            throw ExportError.frameExtractionFailed
        }

        // Open the GIF destination.
        let fileProperties: [String: Any] = [
            kCGImagePropertyGIFDictionary as String: [
                kCGImagePropertyGIFLoopCount as String: 0,    // infinite loop
            ]
        ]
        guard let dest = CGImageDestinationCreateWithURL(
            destination as CFURL,
            UTType.gif.identifier as CFString,
            budget.frameCount,
            nil
        ) else {
            throw ExportError.gifCreationFailed
        }
        CGImageDestinationSetProperties(dest, fileProperties as CFDictionary)

        // Subsample to target fps and emit frames with their actual
        // presentation-time gaps as the GIF delay (so the GIF's total
        // duration always matches the source).
        let targetInterval = 1.0 / budget.fps
        var nextSampleTime: Double = 0
        var pendingJoins = budget.forceJoins ? Set(timing?.joins.values.map { $0 } ?? []) : []
        var pendingChange = false
        var pendingImage: CGImage?
        var emittedCount = 0
        var emittedCentiseconds = 0
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        // GIF stores delays in whole centiseconds. Rounding against the running total
        // instead of each frame keeps the error from adding up.
        func emit(_ image: CGImage, until endTime: Double) {
            let delay = max(2, Int((endTime * 100).rounded()) - emittedCentiseconds)
            emittedCentiseconds += delay
            addGifFrame(dest: dest, image: image, delay: Double(delay) / 100)
            emittedCount += 1
        }

        var reachedEnd = false
        while !reachedEnd {
            try checkCancelled()
            try autoreleasepool {
                guard let sampleBuffer = try next() else {
                    reachedEnd = true
                    return
                }

                let tick = sampleBuffer.presentationTimeStamp.seconds
                let join = budget.forceJoins ? timing?.join(at: tick) : nil
                let pts = join ?? tick
                guard pts.isFinite else { throw ExportError.frameExtractionFailed }

                // Subsample to target fps using `+= interval` (drift-tolerant
                // greedy keep). For dense sources this gives an even subsample;
                // for sparse sources it always emits the next available frame.
                // A change may fall between GIF ticks. Keep it until the next emitted frame.
                if timing?.holdsPreviousFrame(at: tick) != true { pendingChange = true }
                if join == nil && pts < nextSampleTime { return }
                if !pendingChange {
                    nextSampleTime += targetInterval
                    return
                }

                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                    throw ExportError.frameExtractionFailed
                }
                guard let cgImage = makeStandaloneCGImage(
                    from: pixelBuffer,
                    maxWidth: maxWidth,
                    colorSpace: sRGB
                ) else { throw ExportError.frameExtractionFailed }

                // Flush the previously-held frame with its true on-screen delay.
                // A GIF delay is at least two centiseconds. Replace a pending
                // frame too short to show rather than push a cut into the future.
                // Keep one slot for the final image, even if a short tail adds a video tick.
                if let prev = pendingImage, emittedCount + 1 < budget.frameCount,
                   join == nil || Int((pts * 100).rounded()) - emittedCentiseconds >= 2 {
                    emit(prev, until: pts)
                }

                pendingImage = cgImage
                pendingChange = false
                if let join {
                    pendingJoins.remove(join)
                    nextSampleTime = pts
                }
                nextSampleTime += targetInterval
                onProgress(min(0.99, pts / totalSeconds))
            }
        }

        if reader.status == .failed || !pendingJoins.isEmpty {
            throw ExportError.frameExtractionFailed
        }

        // The final frame stays on screen until the recording ends.
        if let last = pendingImage {
            emit(last, until: totalSeconds)
        }

        guard emittedCount > 0 else { throw ExportError.frameExtractionFailed }
        try checkCancelled()

        guard CGImageDestinationFinalize(dest) else {
            throw ExportError.gifCreationFailed
        }
    }

    /// Convert a `CVPixelBuffer` (BGRA from AVAssetReader) into a fully
    /// self-contained CGImage with its own malloc'd RGBA8 sRGB pixel
    /// buffer.
    ///
    /// The returned CGImage:
    /// - has its own backing bytes in normal heap memory
    /// - does NOT reference the source `CVPixelBuffer` after this
    ///   function returns (the buffer is unlocked via `defer`)
    /// - does NOT depend on a `CIContext` cache, Metal heap, or any
    ///   GPU resource — pure Quartz 2D copy
    ///
    /// Lifetime chain: returned CGImage → CGDataProvider → malloc'd
    /// buffer. The transient CGContext used to perform the draw is
    /// released right after this function returns; that's harmless
    /// because it never owned the bytes.
    private static func makeStandaloneCGImage(
        from pixelBuffer: CVPixelBuffer,
        maxWidth: CGFloat,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        // Compute destination dimensions (downscale only — never upscale).
        let dstSize = ExportEncodingProfile.gifDimensions(
            sourceSize: CGSize(width: srcWidth, height: srcHeight), maxWidth: maxWidth
        )
        let dstWidth = Int(dstSize.width)
        let dstHeight = Int(dstSize.height)

        // Lock the pixel buffer for read so we can build a temporary
        // source CGImage that views its memory.
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        // Borrowed-data provider for the source image. Its release
        // callback is a no-op because the bytes belong to the
        // CVPixelBuffer (we don't own them).
        guard let srcProvider = CGDataProvider(
            dataInfo: nil,
            data: baseAddress,
            size: srcBytesPerRow * srcHeight,
            releaseData: { _, _, _ in /* no-op: borrowed memory */ }
        ) else { return nil }

        // Source CGImage in BGRA8 layout — matches kCVPixelFormatType_32BGRA.
        let srcBitmapInfo: UInt32 =
            CGBitmapInfo.byteOrder32Little.rawValue |
            CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let srcImage = CGImage(
            width: srcWidth,
            height: srcHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: srcBytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: srcBitmapInfo),
            provider: srcProvider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else { return nil }

        // Allocate the destination buffer ourselves. Lifetime is then
        // bound to the CGDataProvider we build below — no shared data
        // with any CGContext, no GPU references.
        let dstBytesPerRow = dstWidth * 4
        let dstByteCount = dstBytesPerRow * dstHeight
        guard let dstBuffer = malloc(dstByteCount) else { return nil }

        // Render the source into our buffer via a transient CGContext.
        // RGBA8 byte layout (R first byte, A last byte) — what most
        // image consumers, including the GIF encoder, expect.
        let dstBitmapInfo: UInt32 =
            CGBitmapInfo.byteOrder32Big.rawValue |
            CGImageAlphaInfo.premultipliedLast.rawValue
        guard let dstContext = CGContext(
            data: dstBuffer,
            width: dstWidth,
            height: dstHeight,
            bitsPerComponent: 8,
            bytesPerRow: dstBytesPerRow,
            space: colorSpace,
            bitmapInfo: dstBitmapInfo
        ) else {
            free(dstBuffer)
            return nil
        }
        dstContext.interpolationQuality = .high
        dstContext.draw(srcImage, in: CGRect(x: 0, y: 0, width: dstWidth, height: dstHeight))

        // Wrap the buffer in a data provider that frees it when the
        // CGImage is finally released. From this point on the buffer is
        // OWNED by the provider — we must not call free() ourselves.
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

    private static func addGifFrame(dest: CGImageDestination, image: CGImage, delay: Double) {
        let frameProperties: [String: Any] = [
            kCGImagePropertyGIFDictionary as String: [
                kCGImagePropertyGIFDelayTime as String: delay,
                kCGImagePropertyGIFUnclampedDelayTime as String: delay,
            ]
        ]
        CGImageDestinationAddImage(dest, image, frameProperties as CFDictionary)
    }
}
