// Packages/ExportKit/Sources/ExportKit/GIFExporter.swift
import Accelerate
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import SharedKit
import UniformTypeIdentifiers

/// Single-pass animated GIF exporter supporting raw URLs as well as pre-built
/// `AVComposition` + optional `AVVideoComposition` (via `AVAssetReaderVideoCompositionOutput`)
/// with zero intermediate MP4 files.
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

    /// Encode an `AVAsset` (including `AVComposition`) with an optional `AVVideoComposition`
    /// to an animated GIF in a single decode pass.
    ///
    /// Decodes video sequentially via `AVAssetReader` (using `AVAssetReaderVideoCompositionOutput`
    /// when `videoComposition` is supplied, or `AVAssetReaderTrackOutput` otherwise), samples
    /// down to the target frame rate, and writes each kept frame as a standalone CPU-backed
    /// `CGImage` into `CGImageDestination` so ImageIO's final color quantization pass never
    /// dereferences evicted GPU/pixel-buffer memory.
    public static func export(
        asset: AVAsset,
        videoComposition: AVVideoComposition? = nil,
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        let tracker = ExportProgressTracker(progress: progress, status: status)
        tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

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

        let config = samplingConfig(for: quality, totalSeconds: totalSeconds)
        tracker.report(stage: .encoding, fraction: 0.06, forceEmit: true)

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let primaryTrack = videoTracks.first else {
            throw ExportError.frameExtractionFailed
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw ExportError.frameExtractionFailed
        }
        if let timeRange {
            reader.timeRange = timeRange
        }

        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        let effectiveVideoComposition: AVVideoComposition?
        let compositionTracks: [AVAssetTrack]
        if let videoComposition {
            effectiveVideoComposition = videoComposition
            compositionTracks = videoTracks
        } else {
            let preferredTransform = try await primaryTrack.load(.preferredTransform)
            if isIdentityTransform(preferredTransform) {
                effectiveVideoComposition = nil
                compositionTracks = []
            } else {
                let naturalSize = try await primaryTrack.load(.naturalSize)
                let nominalFrameRate = try await primaryTrack.load(.nominalFrameRate)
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
                    duration: instructionEnd
                )
                compositionTracks = [primaryTrack]
            }
        }

        let readerOutput: AVAssetReaderOutput
        if let effectiveVideoComposition {
            let compOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: compositionTracks,
                videoSettings: outputSettings
            )
            compOutput.videoComposition = effectiveVideoComposition
            compOutput.alwaysCopiesSampleData = false
            readerOutput = compOutput
        } else {
            let trackOutput = AVAssetReaderTrackOutput(
                track: primaryTrack,
                outputSettings: outputSettings
            )
            trackOutput.alwaysCopiesSampleData = false
            readerOutput = trackOutput
        }

        guard reader.canAdd(readerOutput) else {
            throw ExportError.frameExtractionFailed
        }
        reader.add(readerOutput)

        guard reader.startReading() else {
            throw ExportError.frameExtractionFailed
        }

        let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: "gif")
        defer { staging.cleanup() }
        let dest = try createGIFDestination(url: staging.stagingURL, estimatedFrameCount: config.estimatedFrameCount)

        var nextSampleTime: Double = 0
        var pendingImage: CGImage?
        var writtenCentiseconds = 0
        var emittedCount = 0
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        func writeFrame(_ image: CGImage, until end: Double) {
            let delay = max(2, Int((end * 100).rounded()) - writtenCentiseconds)
            addGifFrame(dest: dest, image: image, delay: Double(delay) / 100)
            writtenCentiseconds += delay
        }

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                throw ExportError.cancelled
            }

            let hasMore: Bool = autoreleasepool {
                guard let sampleBuffer = readerOutput.copyNextSampleBuffer() else { return false }

                let rawPTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                guard rawPTS.isFinite else { return true }
                let pts = max(0, rawPTS - startOffset)

                if pts < nextSampleTime { return true }

                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return true }
                guard let cgImage = makeStandaloneCGImage(
                    from: pixelBuffer,
                    maxWidth: config.maxWidth,
                    colorSpace: sRGB
                ) else { return true }

                if let prev = pendingImage {
                    writeFrame(prev, until: pts)
                    emittedCount += 1
                }

                pendingImage = cgImage
                nextSampleTime = Double(emittedCount + 1) / config.targetFps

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
        duration: CMTime
    ) -> AVMutableVideoComposition {
        let displayRect = CGRect(origin: .zero, size: naturalSize)
            .applying(preferredTransform)
            .standardized
        let renderSize = CGSize(
            width: max(2, Int(displayRect.width.rounded())),
            height: max(2, Int(displayRect.height.rounded()))
        )
        let fps = (nominalFrameRate.isFinite && nominalFrameRate > 0) ? nominalFrameRate : 30.0
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(fps.rounded()))))

        let finalTransform = preferredTransform.concatenating(
            CGAffineTransform(translationX: -displayRect.origin.x, y: -displayRect.origin.y)
        )
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layerInstruction.setTransform(finalTransform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layerInstruction]

        let composition = AVMutableVideoComposition()
        composition.renderSize = renderSize
        composition.frameDuration = frameDuration
        composition.instructions = [instruction]
        return composition
    }

    // MARK: - Shared Internal Helpers (also used by async HTML GIF pipeline)

    struct SamplingConfig: Sendable {
        let targetFps: Double
        let maxWidth: CGFloat
        let estimatedFrameCount: Int
    }

    static func samplingConfig(for quality: ExportQuality, totalSeconds: Double) -> SamplingConfig {
        let baseFps: Double
        let maxWidth: CGFloat
        switch quality {
        case .maximum:
            baseFps = 25
            maxWidth = 1920
        case .social:
            baseFps = 20
            maxWidth = 1080
        case .web:
            baseFps = 15
            maxWidth = 720
        }

        let maxTotalFrames = 600
        let estimatedRawFrameCount = max(1, Int(ceil(totalSeconds * baseFps)))
        let targetFps: Double
        if estimatedRawFrameCount > maxTotalFrames {
            targetFps = Double(maxTotalFrames) / totalSeconds
        } else {
            targetFps = baseFps
        }
        let estimatedFrameCount = max(1, Int(ceil(totalSeconds * targetFps)))
        return SamplingConfig(
            targetFps: targetFps,
            maxWidth: maxWidth,
            estimatedFrameCount: estimatedFrameCount
        )
    }

    static func createGIFDestination(url: URL, estimatedFrameCount: Int) throws -> CGImageDestination {
        let fileProperties: [String: Any] = [
            kCGImagePropertyGIFDictionary as String: [
                kCGImagePropertyGIFLoopCount as String: 0,
            ]
        ]
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.gif.identifier as CFString,
            estimatedFrameCount,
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

    /// Convert a `CVPixelBuffer` (BGRA from AVAssetReader or CIContext) into a fully
    /// self-contained `CGImage` with its own malloc'd RGBA8 sRGB pixel buffer.
    static func makeStandaloneCGImage(
        from pixelBuffer: CVPixelBuffer,
        maxWidth: CGFloat,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let scaleFactor: CGFloat
        if maxWidth > 0 && CGFloat(srcWidth) > maxWidth {
            scaleFactor = maxWidth / CGFloat(srcWidth)
        } else {
            scaleFactor = 1.0
        }
        let dstWidth = max(1, Int(round(CGFloat(srcWidth) * scaleFactor)))
        let dstHeight = max(1, Int(round(CGFloat(srcHeight) * scaleFactor)))

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let dstBytesPerRow = dstWidth * 4
        let dstByteCount = dstBytesPerRow * dstHeight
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
