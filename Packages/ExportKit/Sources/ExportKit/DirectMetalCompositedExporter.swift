// Packages/ExportKit/Sources/ExportKit/DirectMetalCompositedExporter.swift

import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import EditorKit
import Foundation
import Metal
import os
import SharedKit

/// Direct decoupled Metal + `CVPixelBufferPool` export pipeline for composited MP4 & GIF exports.
///
/// Replaces synchronous `AVMutableVideoComposition(applyingCIFiltersWithHandler:)` + 32BGRA
/// `AVAssetReaderVideoCompositionOutput` staging on eligible single-video compositions with:
/// - Native `NV12` (`420YpCbCr8BiPlanarVideoRange`) hardware decode via `AVAssetReaderTrackOutput`
///   with `alwaysCopiesSampleData = false`:
///   - In 1:1 source-cadence mode (`!fixedFrameRate`), every decoded `CMSampleBuffer` is rendered
///     immediately into an independent output `CVPixelBufferPool` surface and released inside
///     `autoreleasepool` before the next decode or writer handoff.
///   - In fixed-frame-rate / retimed / timed-overlay mode (`fixedFrameRate`), `NV12FrameSampler`
///     clones each decoded `CVPixelBuffer` into its own independent `CVPixelBufferPool` inside
///     `autoreleasepool` and immediately releases the decoder-vended `CMSampleBuffer`, guaranteeing
///     zero VideoToolbox / `FigVideoMediaConverter` decoder buffers are ever retained across
///     `copyNextSampleBuffer()` calls.
/// - Metal GPU compositing (`CIContext.render(to:bounds:colorSpace:)`) into
///   `AVAssetWriterInputPixelBufferAdaptor.pixelBufferPool` (MP4) or directly into
///   `StreamingGIFWriter`'s BGRA8 ring buffer (GIF).
/// - Bounded condition-signaled `DirectVideoWriterFeeder` overlapping hardware VideoToolbox decode,
///   Metal GPU compositing, hardware VideoToolbox H.264/HEVC encoding, and independent audio
///   mixing/AAC encoding with zero busy-spin.
enum DirectMetalCompositedExporter {

    /// Audio track configuration for a decoupled audio reader/writer lane.
    struct AudioLaneConfig: @unchecked Sendable {
        let tracks: [AVAssetTrack]
        let audioMix: AVAudioMix?
        let audioTimePitchAlgorithm: AVAudioTimePitchAlgorithm?
        let pcmSettings: [String: Any]
        let aacSettings: [String: Any]
        let postMixGain: Float
        let applySoftLimiter: Bool
    }

    /// Returns `true` when the direct Metal + `NV12` pipeline can safely execute for this video track.
    /// Non-identity transforms (rotated/mirrored clips), multi-segment spliced `AVCompositionTrack`s
    /// (middle cuts), time-scaled `AVCompositionTrack`s (`scaleTimeRange` speed ramps / freeze frames),
    /// or non-Metal environments fall back automatically to `AVMutableVideoComposition` (which avoids
    /// macOS MediaToolbox's multi-`videomediaconverter` splice stall on `AVAssetReaderTrackOutput`
    /// while still using target-scaled GPU `FrameCompositor`).
    static func canUseDirectPipeline(
        videoTrack: AVAssetTrack? = nil,
        preferredTransform: CGAffineTransform
    ) -> Bool {
        guard MTLCreateSystemDefaultDevice() != nil else { return false }
        guard isIdentityTransform(preferredTransform) else { return false }
        if let compTrack = videoTrack as? AVCompositionTrack {
            let nonEmptySegments = compTrack.segments.filter { !$0.isEmpty }
            if nonEmptySegments.count > 1 {
                return false
            }
            let hasScaledSegment = nonEmptySegments.contains { segment in
                let srcDur = segment.timeMapping.source.duration.seconds
                let dstDur = segment.timeMapping.target.duration.seconds
                guard srcDur.isFinite, dstDur.isFinite, srcDur > 0, dstDur > 0 else { return true }
                return abs(srcDur - dstDur) > 1e-3
            }
            if hasScaledSegment {
                return false
            }
        }
        return true
    }

    private static func isIdentityTransform(_ transform: CGAffineTransform) -> Bool {
        let eps: CGFloat = 1e-4
        return abs(transform.a - 1) <= eps
            && abs(transform.b) <= eps
            && abs(transform.c) <= eps
            && abs(transform.d - 1) <= eps
            && abs(transform.tx) <= eps
            && abs(transform.ty) <= eps
    }

    // MARK: - Direct Metal MP4 Export

    static func exportMP4(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        sessionRange: CMTimeRange,
        targetSize: CGSize,
        fps: Double,
        fixedFrameRate: Bool,
        videoWriterSettings: [String: Any],
        audioConfig: AudioLaneConfig?,
        ciContext: CIContext,
        destination: URL,
        useRec709ColorSpace: Bool = true,
        composeFrame: @escaping @Sendable (_ sourceImage: CIImage, _ outputTime: TimeInterval, _ previousOutputTime: TimeInterval) -> CIImage,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        if Task.isCancelled { throw ExportError.cancelled }

        let outW = max(2, Int(targetSize.width.rounded()))
        let outH = max(2, Int(targetSize.height.rounded()))
        let alignedSize = CGSize(width: outW, height: outH)
        let outputRect = CGRect(origin: .zero, size: alignedSize)

        let videoReader: AVAssetReader
        let writer: AVAssetWriter
        do {
            videoReader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        // Native NV12 hardware decode (2.67x less memory bandwidth than 32BGRA staging).
        // `alwaysCopiesSampleData = false` is 100% safe in BOTH modes because:
        // - In 1:1 mode (`!fixedFrameRate`), we hold at most 1 decoded CMSampleBuffer inside
        //   `autoreleasepool`, render immediately into our independent output `CVPixelBufferPool`,
        //   and release the decoded sample BEFORE the next decode or writer handoff.
        // - In `fixedFrameRate` mode, `NV12FrameSampler` clones every decoded frame into its own
        //   independent owned `CVPixelBufferPool` inside `autoreleasepool` and releases the
        //   decoder-vended `CMSampleBuffer` BEFORE returning — holding ZERO decoder pool buffers
        //   across `copyNextSampleBuffer()` calls.
        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ]
        )
        videoOutput.alwaysCopiesSampleData = false
        guard videoReader.canAdd(videoOutput) else {
            throw ExportError.exportSessionFailed("Could not add NV12 video track output.")
        }
        videoReader.add(videoOutput)

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoWriterSettings)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw ExportError.exportSessionFailed("Could not add video writer input.")
        }
        writer.add(videoInput)

        let adaptorAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outW,
            kCVPixelBufferHeightKey as String: outH,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: adaptorAttributes
        )

        // Independent audio reader eliminates lock contention and demuxer interleaving stalls
        // between hardware video decoding and PCM audio mixing.
        var audioReader: AVAssetReader?
        var audioPair: (output: AVAssetReaderAudioMixOutput, input: AVAssetWriterInput)?
        if let audioConfig, !audioConfig.tracks.isEmpty {
            let aReader: AVAssetReader
            do {
                aReader = try AVAssetReader(asset: asset)
            } catch {
                throw ExportError.exportSessionFailed(error.localizedDescription)
            }
            let aOut = AVAssetReaderAudioMixOutput(
                audioTracks: audioConfig.tracks,
                audioSettings: audioConfig.pcmSettings
            )
            aOut.audioMix = audioConfig.audioMix
            if let algo = audioConfig.audioTimePitchAlgorithm {
                aOut.audioTimePitchAlgorithm = algo
            }
            aOut.alwaysCopiesSampleData = true
            guard aReader.canAdd(aOut) else {
                throw ExportError.exportSessionFailed("Could not add audio mix output.")
            }
            aReader.add(aOut)

            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioConfig.aacSettings)
            aIn.expectsMediaDataInRealTime = false
            guard writer.canAdd(aIn) else {
                throw ExportError.exportSessionFailed("Could not add audio writer input.")
            }
            writer.add(aIn)

            audioReader = aReader
            audioPair = (aOut, aIn)
        }

        guard writer.startWriting() else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer failed to start.")
        }
        guard videoReader.startReading() else {
            writer.cancelWriting()
            throw ExportError.exportSessionFailed(videoReader.error?.localizedDescription ?? "Video reader failed to start.")
        }
        if let aReader = audioReader, !aReader.startReading() {
            videoReader.cancelReading()
            writer.cancelWriting()
            throw ExportError.exportSessionFailed(aReader.error?.localizedDescription ?? "Audio reader failed to start.")
        }
        writer.startSession(atSourceTime: sessionRange.start)

        let hasExplicitColorPrimaries = await Self.trackHasExplicitColorPrimaries(videoTrack)

        let colorSpace: CGColorSpace = {
            if useRec709ColorSpace, let cs = CGColorSpace(name: CGColorSpace.itur_709) {
                return cs
            }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()

        let videoFeeder = DirectVideoWriterFeeder(
            writer: writer,
            input: videoInput,
            adaptor: pixelBufferAdaptor,
            maxBufferedFrames: 3
        )
        videoFeeder.start()

        let ciContextBox = UncheckedSendableBox(ciContext)
        let videoOutputBox = UncheckedSendableBox(videoOutput)
        let adaptorBox = UncheckedSendableBox(pixelBufferAdaptor)
        let writerBox = UncheckedSendableBox(writer)
        let audioPairBox: UncheckedSendableBox<(output: AVAssetReaderAudioMixOutput, input: AVAssetWriterInput)>? =
            audioPair.map(UncheckedSendableBox.init)

        let totalDuration = max(0.001, sessionRange.duration.seconds)
        let startSeconds = sessionRange.start.seconds.isFinite ? sessionRange.start.seconds : 0
        let safeFPS = (fps.isFinite && fps > 0) ? fps : 30.0
        let frameDurationSec = 1.0 / safeFPS
        let fixedTimescale = max(1, CMTimeScale(safeFPS.rounded()))

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                // Decoupled audio lane driven purely by AVAssetWriterInput backpressure.
                if let audioPairBox, let audioConfig {
                    group.addTask {
                        try await DirectAudioLaneDrainer.drain(
                            writer: writerBox.value,
                            output: audioPairBox.value.output,
                            input: audioPairBox.value.input,
                            postMixGain: audioConfig.postMixGain,
                            applySoftLimiter: audioConfig.applySoftLimiter
                        )
                    }
                }

                // Decoupled NV12 decode + Metal GPU compositing lane feeding the bounded writer ring.
                group.addTask {
                    try await ExportBlockingExecutor.media.run { flag in
                        let vOut = videoOutputBox.value
                        let ctx = ciContextBox.value
                        let adaptor = adaptorBox.value

                        var lastReportedFraction: Double = 0
                        var lastOutputTimeSec: Double = 0
                        var hasEmittedAny = false

                        enum ReadStep {
                            case frame(buffer: CVPixelBuffer, pts: CMTime, outputTimeSec: Double)
                            case skip
                            case eof
                        }

                        func reportProgress(_ outputTimeSec: Double) {
                            let frac = min(1.0, max(0.0, (outputTimeSec - startSeconds) / totalDuration))
                            if frac.isFinite, (!hasEmittedAny || frac >= lastReportedFraction + 0.01) {
                                hasEmittedAny = true
                                lastReportedFraction = frac
                                onProgress(frac)
                            }
                        }

                        if fixedFrameRate {
                            var sampler = NV12FrameSampler(output: vOut)
                            defer { sampler.releaseAll() }

                            var frameIndex: Int64 = 0
                            while true {
                                try flag.checkCancellation()
                                try videoFeeder.throwIfFailed()

                                let pts = sessionRange.start + CMTime(value: frameIndex, timescale: fixedTimescale)
                                let outputTimeSec = pts.seconds
                                if frameIndex > 0 && outputTimeSec >= startSeconds + totalDuration - 1e-4 {
                                    break
                                }

                                guard let sampled = sampler.sample(at: outputTimeSec) else {
                                    break
                                }
                                let prevTimeSec = frameIndex == 0 ? outputTimeSec : max(startSeconds, outputTimeSec - frameDurationSec)

                                let dstBuffer: CVPixelBuffer = try autoreleasepool {
                                    let dst = try Self.allocateOutputPixelBuffer(
                                        from: adaptor.pixelBufferPool,
                                        width: outW,
                                        height: outH,
                                        tagRec709: useRec709ColorSpace
                                    )
                                    let srcCI = Self.makeSourceCIImage(
                                        from: sampled.pixelBuffer,
                                        hasExplicitColorPrimaries: hasExplicitColorPrimaries
                                    )
                                    let composedCI = composeFrame(srcCI, outputTimeSec, prevTimeSec)
                                    ctx.render(
                                        composedCI,
                                        to: dst,
                                        bounds: outputRect,
                                        colorSpace: colorSpace
                                    )
                                    return dst
                                }

                                try videoFeeder.enqueueBlocking(
                                    pixelBuffer: dstBuffer,
                                    pts: pts,
                                    cancellationFlag: flag
                                )
                                reportProgress(outputTimeSec)
                                frameIndex += 1
                            }
                        } else {
                            var firstFrame = true
                            while true {
                                try flag.checkCancellation()
                                try videoFeeder.throwIfFailed()

                                // Decode NV12 sample -> render immediately into independent output
                                // CVPixelBufferPool -> exit autoreleasepool to release decoded
                                // CMSampleBuffer BEFORE writer enqueue or next decode.
                                let step: ReadStep = try autoreleasepool {
                                    guard let sample = vOut.copyNextSampleBuffer() else {
                                        return .eof
                                    }
                                    guard let pb = CMSampleBufferGetImageBuffer(sample) else {
                                        return .skip
                                    }
                                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                                    let outputTimeSec = pts.seconds.isFinite ? pts.seconds : lastOutputTimeSec
                                    let prevTimeSec = firstFrame ? outputTimeSec : max(startSeconds, outputTimeSec - frameDurationSec)
                                    firstFrame = false
                                    lastOutputTimeSec = outputTimeSec

                                    let dst = try Self.allocateOutputPixelBuffer(
                                        from: adaptor.pixelBufferPool,
                                        width: outW,
                                        height: outH,
                                        tagRec709: useRec709ColorSpace
                                    )
                                    let srcCI = Self.makeSourceCIImage(
                                        from: pb,
                                        hasExplicitColorPrimaries: hasExplicitColorPrimaries
                                    )
                                    let composedCI = composeFrame(srcCI, outputTimeSec, prevTimeSec)
                                    ctx.render(
                                        composedCI,
                                        to: dst,
                                        bounds: outputRect,
                                        colorSpace: colorSpace
                                    )
                                    return .frame(buffer: dst, pts: pts, outputTimeSec: outputTimeSec)
                                }

                                switch step {
                                case .eof:
                                    break
                                case .skip:
                                    continue
                                case .frame(let buffer, let pts, let outputTimeSec):
                                    guard pts.isValid else { continue }
                                    try videoFeeder.enqueueBlocking(
                                        pixelBuffer: buffer,
                                        pts: pts,
                                        cancellationFlag: flag
                                    )
                                    reportProgress(outputTimeSec)
                                    continue
                                }
                                break
                            }
                        }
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
            videoReader.cancelReading()
            audioReader?.cancelReading()
            writer.cancelWriting()
            throw ExportError.cancelled
        } catch {
            await videoFeeder.cancelAndDrain()
            videoReader.cancelReading()
            audioReader?.cancelReading()
            writer.cancelWriting()
            throw error
        }

        if Task.isCancelled {
            videoReader.cancelReading()
            audioReader?.cancelReading()
            writer.cancelWriting()
            throw ExportError.cancelled
        }

        if videoReader.status == .failed {
            audioReader?.cancelReading()
            writer.cancelWriting()
            throw ExportError.exportSessionFailed(videoReader.error?.localizedDescription ?? "Video reader failed.")
        }
        if let aReader = audioReader, aReader.status == .failed {
            videoReader.cancelReading()
            writer.cancelWriting()
            throw ExportError.exportSessionFailed(aReader.error?.localizedDescription ?? "Audio reader failed.")
        }
        if videoReader.status == .reading { videoReader.cancelReading() }
        if let aReader = audioReader, aReader.status == .reading { aReader.cancelReading() }

        if sessionRange.end.isValid && !sessionRange.end.isIndefinite {
            let maxPTS = videoFeeder.lastAppendedPTS
            let endTime = maxPTS.isValid ? CMTimeMaximum(sessionRange.end, maxPTS) : sessionRange.end
            writer.endSession(atSourceTime: endTime)
        }
        await writer.finishWriting()
        if Task.isCancelled {
            throw ExportError.cancelled
        }
        guard writer.status == .completed else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer did not complete.")
        }
    }

    // MARK: - Direct Metal GIF Export

    static func exportGIF(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        timeRange: CMTimeRange? = nil,
        plan: GIFExportPlan,
        totalSeconds: Double,
        useIndependentFrameTiming: Bool,
        ciContext: CIContext,
        destination: URL,
        composeFrame: @escaping @Sendable (_ sourceImage: CIImage, _ outputTime: TimeInterval, _ previousOutputTime: TimeInterval) -> CIImage,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        if Task.isCancelled { throw ExportError.cancelled }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw ExportError.frameExtractionFailed
        }
        if let timeRange {
            reader.timeRange = timeRange
        }

        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ]
        )
        // Safe in both modes: 1:1 cadence releases each decoded CMSampleBuffer inside
        // `autoreleasepool`, and `NV12FrameSampler` clones decoded pixels into its own
        // independent `CVPixelBufferPool` before returning (0 decoder buffers ever held across reads).
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw ExportError.frameExtractionFailed
        }
        reader.add(videoOutput)

        let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: "gif")
        defer { staging.cleanup() }

        let readerBox = UncheckedSendableBox(reader)
        let outputBox = UncheckedSendableBox(videoOutput)
        let ciContextBox = UncheckedSendableBox(ciContext)
        let stagingURL = staging.stagingURL
        let startOffset = timeRange.map { max(0, CMTimeGetSeconds($0.start)) } ?? 0
        let outW = plan.targetWidth
        let outH = plan.targetHeight
        let outputRect = CGRect(x: 0, y: 0, width: outW, height: outH)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let hasExplicitColorPrimaries = await Self.trackHasExplicitColorPrimaries(videoTrack)
        let frameDurationSec = plan.frameDuration.seconds > 0 ? plan.frameDuration.seconds : (1.0 / max(1.0, plan.targetFps))

        tracker.report(stage: .compositing, fraction: 0.06, forceEmit: true)

        do {
            try await ExportBlockingExecutor.media.run { flag in
                let reader = readerBox.value
                let vOut = outputBox.value
                let ctx = ciContextBox.value

                guard reader.startReading() else {
                    throw ExportError.frameExtractionFailed
                }
                defer {
                    if reader.status == .reading {
                        reader.cancelReading()
                    }
                }

                let gifWriter = try StreamingGIFWriter(
                    url: stagingURL,
                    plan: plan,
                    totalSeconds: totalSeconds
                )
                defer { gifWriter.discard() }

                if useIndependentFrameTiming {
                    var sampler = NV12FrameSampler(output: vOut, startOffset: startOffset)
                    defer { sampler.releaseAll() }

                    for sampleIndex in 0..<plan.maxFrameCount {
                        if flag.isCancelled {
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
                        guard let sampled = sampler.sample(at: pts) else {
                            break
                        }
                        guard let frame = gifWriter.dequeueFrameBuffer() else { break }

                        let prevPTS = max(0, pts - frameDurationSec)
                        autoreleasepool {
                            let srcCI = Self.makeSourceCIImage(
                                from: sampled.pixelBuffer,
                                hasExplicitColorPrimaries: hasExplicitColorPrimaries
                            )
                            let finalCI = composeFrame(srcCI, pts + startOffset, prevPTS + startOffset)
                            ctx.render(
                                finalCI,
                                toBitmap: frame.bytes,
                                rowBytes: outW * 4,
                                bounds: outputRect,
                                format: .BGRA8,
                                colorSpace: sRGB
                            )
                        }
                        if !gifWriter.append(frame, at: pts) {
                            break
                        }
                        tracker.reportPTS(
                            pts,
                            totalDuration: totalSeconds,
                            stage: .compositing,
                            startFraction: 0.06,
                            endFraction: 0.96
                        )
                    }
                } else {
                    var nextSampleTime: Double = 0
                    while reader.status == .reading {
                        if flag.isCancelled {
                            reader.cancelReading()
                            throw ExportError.cancelled
                        }
                        if gifWriter.isAtFrameLimit {
                            break
                        }

                        let keepReading: Bool = autoreleasepool {
                            guard let sampleBuffer = vOut.copyNextSampleBuffer() else { return false }
                            let rawPTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                            guard rawPTS.isFinite else { return true }
                            let pts = max(0, rawPTS - startOffset)
                            // Skip frames before next GIF cadence step with ZERO GPU compositing work.
                            if pts < nextSampleTime { return true }

                            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return true }
                            guard let frame = gifWriter.dequeueFrameBuffer() else { return false }

                            let prevPTS = max(0, pts - frameDurationSec)
                            let srcCI = Self.makeSourceCIImage(
                                from: pixelBuffer,
                                hasExplicitColorPrimaries: hasExplicitColorPrimaries
                            )
                            let finalCI = composeFrame(srcCI, pts + startOffset, prevPTS + startOffset)
                            ctx.render(
                                finalCI,
                                toBitmap: frame.bytes,
                                rowBytes: outW * 4,
                                bounds: outputRect,
                                format: .BGRA8,
                                colorSpace: sRGB
                            )
                            let accepted = gifWriter.append(frame, at: pts)
                            if accepted {
                                nextSampleTime = plan.nextSampleTime(after: pts, emittedCount: gifWriter.emittedCount)
                            }
                            tracker.reportPTS(
                                pts,
                                totalDuration: totalSeconds,
                                stage: .compositing,
                                startFraction: 0.06,
                                endFraction: 0.96
                            )
                            return true
                        }
                        if !keepReading { break }
                    }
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

    // MARK: - Private Helpers

    private static func allocateOutputPixelBuffer(
        from pool: CVPixelBufferPool?,
        width: Int,
        height: Int,
        tagRec709: Bool = false
    ) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        if let pool {
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
            if status == kCVReturnSuccess, let pb = pixelBuffer {
                if tagRec709 { Self.attachRec709ColorProperties(to: pb) }
                return pb
            }
        }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else {
            throw ExportError.frameExtractionFailed
        }
        if tagRec709 { Self.attachRec709ColorProperties(to: pb) }
        return pb
    }

    private static func trackHasExplicitColorPrimaries(_ track: AVAssetTrack) async -> Bool {
        guard let descriptions = try? await track.load(.formatDescriptions),
              let desc = descriptions.first else {
            return false
        }
        return CMFormatDescriptionGetExtension(
            desc,
            extensionKey: kCMFormatDescriptionExtension_ColorPrimaries
        ) != nil
    }

    private static let rec709ColorSpace = CGColorSpace(name: CGColorSpace.itur_709)

    private static func makeSourceCIImage(
        from pixelBuffer: CVPixelBuffer,
        hasExplicitColorPrimaries: Bool
    ) -> CIImage {
        // Untagged SD NV12 buffers otherwise default to NTSC SMPTE-C primaries in CoreImage,
        // shifting pure green toward yellow/red compared to Rec. 709 composition rendering.
        if !hasExplicitColorPrimaries, let rec709 = rec709ColorSpace {
            return CIImage(cvPixelBuffer: pixelBuffer, options: [.colorSpace: rec709])
        }
        return CIImage(cvPixelBuffer: pixelBuffer)
    }

    private static func attachRec709ColorProperties(to pixelBuffer: CVPixelBuffer) {
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            .shouldPropagate
        )
    }

    /// Monotonic frame sampler over an `AVAssetReaderTrackOutput` that clones every decoded
    /// `CVPixelBuffer` into its own independent `CVPixelBufferPool` inside `autoreleasepool`
    /// and releases the decoder-vended `CMSampleBuffer` immediately before returning.
    ///
    /// Guarantees **zero** VideoToolbox / `FigVideoMediaConverter` decoder buffers are ever
    /// retained across `copyNextSampleBuffer()` calls, preventing decoder pool starvation on
    /// multi-segment / `scaleTimeRange` `AVMutableComposition`s under concurrent load.
    private struct NV12FrameSampler {
        struct Sample {
            let pts: Double
            let pixelBuffer: CVPixelBuffer
        }

        private struct PoolSpec: Equatable {
            let width: Int
            let height: Int
            let pixelFormat: OSType
        }

        private let output: AVAssetReaderOutput
        private let startOffset: Double
        private var ownedPool: CVPixelBufferPool?
        private var ownedPoolSpec: PoolSpec?
        private var current: Sample?
        private var next: Sample?
        private var exhausted = false

        init(output: AVAssetReaderOutput, startOffset: Double = 0) {
            self.output = output
            self.startOffset = startOffset
            self.next = readNext()
            if self.next == nil { self.exhausted = true }
        }

        mutating func sample(at outputTime: Double) -> Sample? {
            if current == nil {
                guard let first = next else { return nil }
                current = first
                next = nil
                next = readNext()
                if next == nil { exhausted = true }
            }

            while !exhausted, let upcoming = next, upcoming.pts <= outputTime + 1e-4 {
                current = upcoming
                next = nil
                next = readNext()
                if next == nil { exhausted = true }
            }
            return current
        }

        mutating func releaseAll() {
            current = nil
            next = nil
            ownedPool = nil
            ownedPoolSpec = nil
            exhausted = true
        }

        private mutating func readNext() -> Sample? {
            while true {
                enum Step {
                    case found(Sample)
                    case skip
                    case end
                }
                let step: Step = autoreleasepool {
                    guard let sb = output.copyNextSampleBuffer() else { return .end }
                    guard let srcPB = CMSampleBufferGetImageBuffer(sb) else { return .skip }
                    let raw = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                    let pts = raw.isFinite ? max(0, raw - startOffset) : 0
                    guard let ownedPB = clonePixelBuffer(srcPB) else { return .skip }
                    return .found(Sample(pts: pts, pixelBuffer: ownedPB))
                }
                switch step {
                case .found(let s): return s
                case .skip: continue
                case .end: return nil
                }
            }
        }

        private mutating func clonePixelBuffer(_ src: CVPixelBuffer) -> CVPixelBuffer? {
            let width = CVPixelBufferGetWidth(src)
            let height = CVPixelBufferGetHeight(src)
            let format = CVPixelBufferGetPixelFormatType(src)
            guard width > 0, height > 0 else { return nil }

            let spec = PoolSpec(width: width, height: height, pixelFormat: format)
            if ownedPool == nil || ownedPoolSpec != spec {
                var newPool: CVPixelBufferPool?
                let poolAttrs: [String: Any] = [
                    kCVPixelBufferPoolMinimumBufferCountKey as String: 3,
                ]
                let pixelAttrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: format,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                ]
                if CVPixelBufferPoolCreate(
                    kCFAllocatorDefault,
                    poolAttrs as CFDictionary,
                    pixelAttrs as CFDictionary,
                    &newPool
                ) == kCVReturnSuccess {
                    ownedPool = newPool
                    ownedPoolSpec = spec
                } else {
                    ownedPool = nil
                    ownedPoolSpec = nil
                }
            }

            var dstOpt: CVPixelBuffer?
            if let pool = ownedPool {
                CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstOpt)
            }
            if dstOpt == nil {
                let pixelAttrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: format,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                ]
                CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    width,
                    height,
                    format,
                    pixelAttrs as CFDictionary,
                    &dstOpt
                )
            }
            guard let dst = dstOpt else { return nil }

            guard CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
            guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(dst, []) }

            if CVPixelBufferIsPlanar(src) {
                let planeCount = CVPixelBufferGetPlaneCount(src)
                guard planeCount == CVPixelBufferGetPlaneCount(dst) else { return nil }
                for plane in 0..<planeCount {
                    guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                          let dstBase = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else {
                        return nil
                    }
                    let srcBPR = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
                    let dstBPR = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
                    let planeHeight = min(
                        CVPixelBufferGetHeightOfPlane(src, plane),
                        CVPixelBufferGetHeightOfPlane(dst, plane)
                    )
                    let copyBPR = min(srcBPR, dstBPR)
                    guard copyBPR > 0, planeHeight > 0 else { continue }
                    if srcBPR == dstBPR {
                        memcpy(dstBase, srcBase, srcBPR * planeHeight)
                    } else {
                        for row in 0..<planeHeight {
                            memcpy(
                                dstBase.advanced(by: row * dstBPR),
                                srcBase.advanced(by: row * srcBPR),
                                copyBPR
                            )
                        }
                    }
                }
            } else {
                guard let srcBase = CVPixelBufferGetBaseAddress(src),
                      let dstBase = CVPixelBufferGetBaseAddress(dst) else {
                    return nil
                }
                let srcBPR = CVPixelBufferGetBytesPerRow(src)
                let dstBPR = CVPixelBufferGetBytesPerRow(dst)
                let copyBPR = min(srcBPR, dstBPR)
                guard copyBPR > 0 else { return nil }
                if srcBPR == dstBPR {
                    memcpy(dstBase, srcBase, srcBPR * height)
                } else {
                    for row in 0..<height {
                        memcpy(
                            dstBase.advanced(by: row * dstBPR),
                            srcBase.advanced(by: row * srcBPR),
                            copyBPR
                        )
                    }
                }
            }

            CVBufferPropagateAttachments(src, dst)
            return dst
        }
    }

    /// Bounded zero-spin event-driven video feeder connecting the GPU worker thread to
    /// `AVAssetWriterInputPixelBufferAdaptor` via `requestMediaDataWhenReady(on:)` + `NSCondition`
    /// + KVO on `writer.status`.
    private final class DirectVideoWriterFeeder: @unchecked Sendable {
        private struct QueuedFrame {
            let pixelBuffer: CVPixelBuffer
            let pts: CMTime
        }

        private let queue = DispatchQueue(label: "com.capso.exportkit.direct.metal.writer", qos: .userInitiated)
        private let condition = NSCondition()
        private let writer: AVAssetWriter
        private let input: AVAssetWriterInput
        private let adaptor: AVAssetWriterInputPixelBufferAdaptor
        private let maxBufferedFrames: Int

        private var pendingFrames: [QueuedFrame] = []
        private var producerFinished = false
        private var finished = false
        private var inputMarkedFinished = false
        private var terminatedError: Error?
        private var completionWaiter: CheckedContinuation<Void, Error>?
        private var lastAppendedPTSStorage: CMTime = .invalid
        // Owned strictly by `queue`.
        private var statusObservation: NSKeyValueObservation?

        var lastAppendedPTS: CMTime {
            condition.lock()
            defer { condition.unlock() }
            return lastAppendedPTSStorage
        }

        init(
            writer: AVAssetWriter,
            input: AVAssetWriterInput,
            adaptor: AVAssetWriterInputPixelBufferAdaptor,
            maxBufferedFrames: Int
        ) {
            self.writer = writer
            self.input = input
            self.adaptor = adaptor
            self.maxBufferedFrames = max(1, maxBufferedFrames)
        }

        deinit {
            statusObservation?.invalidate()
        }

        func throwIfFailed() throws {
            condition.lock()
            let err = terminatedError
            condition.unlock()
            if let err { throw err }
        }

        func start() {
            queue.async { [self] in
                condition.lock()
                let active = !finished && terminatedError == nil
                condition.unlock()
                guard active else { return }

                if writer.status != .writing {
                    handleWriterNotWritingOnQueue()
                    return
                }

                statusObservation = writer.observe(\.status, options: [.new]) { [weak self] _, _ in
                    guard let self else { return }
                    guard self.writer.status != .writing else { return }
                    // Immediately signal condition so drainOnQueue (if waiting for a frame) wakes
                    // without waiting for `queue`.
                    let err: Error = self.writer.status == .cancelled
                        ? ExportError.cancelled
                        : ExportError.exportSessionFailed(
                            self.writer.error?.localizedDescription ?? "Writer failed during direct Metal export."
                        )
                    self.condition.lock()
                    let shouldBroadcast = !self.finished && self.terminatedError == nil
                    if shouldBroadcast {
                        self.terminatedError = err
                        self.pendingFrames.removeAll()
                        self.condition.broadcast()
                    }
                    self.condition.unlock()
                    if shouldBroadcast {
                        self.queue.async { [self] in
                            self.failOnQueue(err)
                        }
                    }
                }

                input.requestMediaDataWhenReady(on: queue) { [self] in
                    self.drainOnQueue()
                }
            }
        }

        /// Enqueues an output `CVPixelBuffer` from the GPU executor thread, sleeping on
        /// `NSCondition` only when the bounded ring is full, and waking the consumer immediately.
        func enqueueBlocking(
            pixelBuffer: CVPixelBuffer,
            pts: CMTime,
            cancellationFlag: ExportCancellationFlag
        ) throws {
            condition.lock()
            while pendingFrames.count >= maxBufferedFrames && terminatedError == nil && !finished {
                if cancellationFlag.isCancelled {
                    condition.unlock()
                    cancel()
                    throw ExportError.cancelled
                }
                condition.wait(until: Date(timeIntervalSinceNow: 0.02))
            }
            if let err = terminatedError {
                condition.unlock()
                throw err
            }
            if cancellationFlag.isCancelled {
                condition.unlock()
                cancel()
                throw ExportError.cancelled
            }
            pendingFrames.append(QueuedFrame(pixelBuffer: pixelBuffer, pts: pts))
            condition.signal()
            condition.unlock()
        }

        func finish() async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    condition.lock()
                    let immediate: Result<Void, Error>?
                    if let err = terminatedError {
                        immediate = .failure(err)
                    } else if Task.isCancelled {
                        immediate = .failure(ExportError.cancelled)
                    } else if finished {
                        immediate = .success(())
                    } else {
                        producerFinished = true
                        completionWaiter = cont
                        condition.broadcast()
                        immediate = nil
                    }
                    condition.unlock()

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
            condition.lock()
            if terminatedError == nil && !finished {
                terminatedError = ExportError.cancelled
            }
            pendingFrames.removeAll()
            let c = completionWaiter
            completionWaiter = nil
            condition.broadcast()
            condition.unlock()

            c?.resume(throwing: ExportError.cancelled)
            queue.async { [self] in
                self.finalizeCancellationOnQueue()
            }
        }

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
            condition.lock()
            if terminatedError == nil && !finished {
                terminatedError = ExportError.cancelled
            }
            finished = true
            pendingFrames.removeAll()
            let shouldMark = !inputMarkedFinished
            inputMarkedFinished = true
            let c = completionWaiter
            completionWaiter = nil
            condition.broadcast()
            condition.unlock()

            if shouldMark, writer.status == .writing {
                input.markAsFinished()
            }
            c?.resume(throwing: ExportError.cancelled)
        }

        private func handleWriterNotWritingOnQueue() {
            if writer.status == .cancelled {
                failOnQueue(ExportError.cancelled)
            } else {
                failOnQueue(ExportError.exportSessionFailed(
                    writer.error?.localizedDescription ?? "Writer failed during direct Metal export."
                ))
            }
        }

        private func drainOnQueue() {
            while true {
                condition.lock()
                if finished {
                    condition.unlock()
                    return
                }
                if let err = terminatedError {
                    condition.unlock()
                    failOnQueue(err)
                    return
                }
                condition.unlock()

                guard writer.status == .writing else {
                    handleWriterNotWritingOnQueue()
                    return
                }
                guard input.isReadyForMoreMediaData else {
                    // Return cleanly; AVAssetWriterInput will invoke us again when ready.
                    return
                }

                // Wait (0% CPU) until a frame is queued, producer finishes, or an error/cancel fires.
                condition.lock()
                while pendingFrames.isEmpty && !producerFinished && !finished && terminatedError == nil {
                    condition.wait(until: Date(timeIntervalSinceNow: 0.05))
                    if writer.status != .writing {
                        break
                    }
                }
                if finished {
                    condition.unlock()
                    return
                }
                if let err = terminatedError {
                    condition.unlock()
                    failOnQueue(err)
                    return
                }
                if !pendingFrames.isEmpty {
                    let frame = pendingFrames.removeFirst()
                    condition.signal()
                    condition.unlock()

                    guard writer.status == .writing else {
                        handleWriterNotWritingOnQueue()
                        return
                    }
                    let appended: Bool = autoreleasepool {
                        adaptor.append(frame.pixelBuffer, withPresentationTime: frame.pts)
                    }
                    if !appended {
                        failOnQueue(ExportError.exportSessionFailed(
                            writer.error?.localizedDescription ?? "Failed to append composited frame."
                        ))
                        return
                    }
                    if frame.pts.isValid {
                        condition.lock()
                        if !lastAppendedPTSStorage.isValid || CMTimeCompare(frame.pts, lastAppendedPTSStorage) > 0 {
                            lastAppendedPTSStorage = frame.pts
                        }
                        condition.unlock()
                    }
                    continue
                }
                if producerFinished {
                    finished = true
                    let shouldMark = !inputMarkedFinished
                    inputMarkedFinished = true
                    let c = completionWaiter
                    completionWaiter = nil
                    condition.broadcast()
                    condition.unlock()

                    statusObservation?.invalidate()
                    statusObservation = nil
                    if shouldMark, writer.status == .writing {
                        input.markAsFinished()
                    }
                    c?.resume()
                    return
                }
                condition.unlock()
            }
        }

        private func failOnQueue(_ error: Error) {
            statusObservation?.invalidate()
            statusObservation = nil
            condition.lock()
            if finished {
                condition.unlock()
                return
            }
            if terminatedError == nil {
                terminatedError = error
            }
            let effectiveError = terminatedError ?? error
            finished = true
            pendingFrames.removeAll()
            let shouldMark = !inputMarkedFinished
            inputMarkedFinished = true
            let c = completionWaiter
            completionWaiter = nil
            condition.broadcast()
            condition.unlock()

            if shouldMark, writer.status == .writing {
                input.markAsFinished()
            }
            c?.resume(throwing: effectiveError)
        }
    }

    /// Lock-free event-driven audio drainer backed by its own `AVAssetReader`.
    private enum DirectAudioLaneDrainer {
        private final class State: @unchecked Sendable {
            let queue = DispatchQueue(label: "com.capso.exportkit.direct.metal.audio", qos: .userInitiated)
            let writer: AVAssetWriter
            let output: AVAssetReaderAudioMixOutput
            let input: AVAssetWriterInput
            let postMixGain: Float
            let applySoftLimiter: Bool
            let continuation: CheckedContinuation<Void, Error>
            var completed = false
            var audioScratch: [Float] = []
            var statusObservation: NSKeyValueObservation?

            init(
                writer: AVAssetWriter,
                output: AVAssetReaderAudioMixOutput,
                input: AVAssetWriterInput,
                postMixGain: Float,
                applySoftLimiter: Bool,
                continuation: CheckedContinuation<Void, Error>
            ) {
                self.writer = writer
                self.output = output
                self.input = input
                self.postMixGain = postMixGain
                self.applySoftLimiter = applySoftLimiter
                self.continuation = continuation
            }

            deinit {
                statusObservation?.invalidate()
            }

            func start() {
                queue.async { [self] in
                    guard !completed else { return }
                    if writer.status != .writing {
                        handleWriterNotWriting()
                        return
                    }
                    statusObservation = writer.observe(\.status, options: [.new]) { [weak self] _, _ in
                        guard let self else { return }
                        self.queue.async { [self] in
                            guard !self.completed, self.writer.status != .writing else { return }
                            self.handleWriterNotWriting()
                        }
                    }
                    input.requestMediaDataWhenReady(on: queue) { [self] in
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
                        writer.error?.localizedDescription ?? "Writer failed during audio export."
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
                        guard let rawAudio = output.copyNextSampleBuffer() else {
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
            postMixGain: Float,
            applySoftLimiter: Bool
        ) async throws {
            let slot = LockedSlot<State>()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let state = State(
                        writer: writer,
                        output: output,
                        input: input,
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
}
