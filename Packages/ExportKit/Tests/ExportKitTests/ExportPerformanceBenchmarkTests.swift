import Accelerate
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import SharedKit
import Testing
import UniformTypeIdentifiers

@testable import EditorKit
@testable import ExportKit

/// Legacy ImageIO-backed GIF writer retained strictly for A/B microbenchmark comparisons
/// against `StreamingGIFWriter`.
private struct LegacyGIFFrameWriter {
    private var destination: CGImageDestination?
    private let plan: GIFExportPlan
    private let totalSeconds: Double
    private var pendingImage: CGImage?
    private(set) var writtenCentiseconds: Int = 0
    private(set) var emittedCount: Int = 0

    init(url: URL, plan: GIFExportPlan, totalSeconds: Double) throws {
        self.destination = try Self.createGIFDestination(
            url: url,
            estimatedFrameCount: plan.maxFrameCount
        )
        self.plan = plan
        self.totalSeconds = totalSeconds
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
        Self.addGifFrame(dest: activeDest, image: image, delay: Double(delayCentiseconds) / 100.0)
        writtenCentiseconds += delayCentiseconds
        emittedCount += 1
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

/// Reproducible microbenchmarks and end-to-end multi-frame export benchmarks for ExportKit.
/// Uses `ContinuousClock` and opaque checksum accumulators to prevent dead-code elimination.
@Suite("ExportKit Performance Benchmarks", .serialized)
struct ExportPerformanceBenchmarkTests {

    private static func ms(_ duration: Duration) -> Double {
        let comps = duration.components
        return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1e15
    }

    private static func makeSyntheticVideo(
        width: Int,
        height: Int,
        fps: Int32,
        frameCount: Int,
        maxKeyFrameInterval: Int? = nil,
        movingFramePredicate: (Int) -> Bool = { _ in true }
    ) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-bench-\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: 8_000_000,
            AVVideoExpectedSourceFrameRateKey: Int(fps),
        ]
        if let maxKeyFrameInterval {
            compressionProps[AVVideoMaxKeyFrameIntervalKey] = maxKeyFrameInterval
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compressionProps,
        ])
        videoInput.expectsMediaDataInRealTime = false
        writer.add(videoInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        guard writer.startWriting() else { throw DualAudioFixture.FixtureError.writerSetupFailed }
        writer.startSession(atSourceTime: .zero)

        let frameDuration = CMTime(value: 1, timescale: fps)
        var reusableBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            ] as CFDictionary,
            &reusableBuffer
        )
        guard status == kCVReturnSuccess, let pb = reusableBuffer else {
            throw DualAudioFixture.FixtureError.pixelBufferCreateFailed
        }

        var lastDrawnIndex = -1
        for i in 0..<frameCount {
            if i == 0 || movingFramePredicate(i) || lastDrawnIndex < 0 {
                drawPattern(into: pb, width: width, height: height, frameIndex: i)
                lastDrawnIndex = i
            }
            while !videoInput.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(1))
            }
            let pts = CMTimeMultiply(frameDuration, multiplier: Int32(i))
            guard adaptor.append(pb, withPresentationTime: pts) else {
                throw DualAudioFixture.FixtureError.writerFinishFailed(writer.error)
            }
        }

        videoInput.markAsFinished()
        writer.endSession(atSourceTime: CMTimeMultiply(frameDuration, multiplier: Int32(frameCount)))
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw DualAudioFixture.FixtureError.writerFinishFailed(writer.error)
        }
        return url
    }

    /// Paints a realistic rich-color UI frame quickly using row templates + memcpy.
    private static func drawPattern(into pb: CVPixelBuffer, width: Int, height: Int, frameIndex: Int) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let barY = (frameIndex * 11) % max(1, height - 32)
        let rowBytes = width * 4

        var headerRow = [UInt8](repeating: 255, count: rowBytes)
        var bodyRowA = [UInt8](repeating: 255, count: rowBytes)
        var bodyRowB = [UInt8](repeating: 255, count: rowBytes)
        var barRow = [UInt8](repeating: 255, count: rowBytes)

        let accentR = UInt8((60 + frameIndex * 17) % 256)
        let accentG = UInt8((120 + frameIndex * 13) % 256)
        let accentB = UInt8((230 - (frameIndex * 9) % 200))
        let shift = (frameIndex * 7) % 256

        for x in 0..<width {
            let off = x * 4
            let gx = UInt8((x * 220) / max(1, width))
            headerRow[off] = UInt8((40 + Int(gx) / 2) & 0xFF)
            headerRow[off + 1] = UInt8((30 + Int(gx) / 3) & 0xFF)
            headerRow[off + 2] = UInt8((60 + Int(gx)) & 0xFF)

            let block = ((x / 64) & 1) == 0
            bodyRowA[off] = block ? 46 : 62
            bodyRowA[off + 1] = block ? 40 : 54
            bodyRowA[off + 2] = block ? 38 : 50

            bodyRowB[off] = block ? 62 : 46
            bodyRowB[off + 1] = block ? 54 : 40
            bodyRowB[off + 2] = block ? 50 : 38

            if x > width / 8 && x < (width * 7) / 8 {
                barRow[off] = accentB &+ UInt8((x + shift) & 0x1F)
                barRow[off + 1] = accentG &+ UInt8((x >> 2) & 0x1F)
                barRow[off + 2] = accentR
            } else {
                barRow[off] = 46
                barRow[off + 1] = 40
                barRow[off + 2] = 38
            }
        }

        headerRow.withUnsafeBytes { hPtr in
            bodyRowA.withUnsafeBytes { aPtr in
                bodyRowB.withUnsafeBytes { bPtr in
                    barRow.withUnsafeBytes { barPtr in
                        guard let hBase = hPtr.baseAddress,
                              let aBase = aPtr.baseAddress,
                              let bBase = bPtr.baseAddress,
                              let barBase = barPtr.baseAddress else { return }
                        let headerLimit = height / 10
                        for y in 0..<height {
                            let dst = base.advanced(by: y * bpr)
                            if y >= barY && y < barY + 28 {
                                memcpy(dst, barBase, rowBytes)
                            } else if y < headerLimit {
                                memcpy(dst, hBase, rowBytes)
                            } else if ((y / 64) & 1) == 0 {
                                memcpy(dst, aBase, rowBytes)
                            } else {
                                memcpy(dst, bBase, rowBytes)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func makePCMBuffer(frameCount: Int, amplitude: Float, peakSpike: Bool) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else {
            throw DualAudioFixture.FixtureError.writerSetupFailed
        }

        let byteCount = frameCount * 8
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let block else {
            throw DualAudioFixture.FixtureError.writerSetupFailed
        }

        var ptr: UnsafeMutablePointer<Int8>?
        var len = 0
        guard CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: &len, totalLengthOut: nil, dataPointerOut: &ptr
        ) == kCMBlockBufferNoErr, let ptr else {
            throw DualAudioFixture.FixtureError.writerSetupFailed
        }

        ptr.withMemoryRebound(to: Float.self, capacity: frameCount * 2) { samples in
            for i in 0..<frameCount {
                let v = amplitude * sin(Float(i) * 0.057595865)
                samples[i * 2] = v
                samples[i * 2 + 1] = -v
            }
            if peakSpike && frameCount > 10 {
                samples[10] = 0.95
                samples[11] = -0.95
            }
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sampleSize = 8
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: CMItemCount(frameCount),
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sb
        ) == noErr, let sb else {
            throw DualAudioFixture.FixtureError.writerSetupFailed
        }
        return sb
    }

    private static var shouldRunMicrobenchmarks: Bool {
        ProcessInfo.processInfo.environment["EXPORTKIT_RUN_BENCHMARKS"] == "1"
    }

    private static var shouldRunHeavyVideoBenchmarks: Bool {
        if ProcessInfo.processInfo.environment["EXPORTKIT_RUN_VIDEO_BENCHMARKS"] == "1" {
            return true
        }
        return ProcessInfo.processInfo.arguments.contains {
            $0.contains("ExportPerformanceBenchmarkTests")
        }
    }

    @Test(
        "Microbenchmarks: timeline, ramps, audio limiter, size estimator, direct GIF encoder",
        .enabled(if: ExportPerformanceBenchmarkTests.shouldRunMicrobenchmarks),
        .timeLimit(.minutes(1))
    )
    func runMicrobenchmarks() async throws {
        let clock = ContinuousClock()
        var report: [String] = []
        func emit(_ line: String) {
            report.append(line)
            print(line)
        }

        // 1. CompositionTimeline lookup (100,000 queries across 500 segments)
        do {
            var segments: [CompositionTimeline.Segment] = []
            segments.reserveCapacity(500)
            for i in 0..<500 {
                segments.append(CompositionTimeline.Segment(
                    compositionStart: Double(i) * 2.0,
                    sourceStart: Double(i) * 3.0,
                    duration: 2.0,
                    speed: 1.5
                ))
            }
            let timeline = CompositionTimeline(segments: segments)
            let queryCount = 100_000
            let step = timeline.totalDuration / Double(queryCount)
            var sink = 0.0
            // Warmup
            for i in 0..<1000 {
                sink += timeline.sourceTime(forCompositionTime: Double(i) * step)
            }
            let start = clock.now
            for i in 0..<queryCount {
                let t = Double(i) * step
                sink += timeline.sourceTime(forCompositionTime: t)
                sink += timeline.previousSourceTime(forCompositionTime: t, frameDuration: 1.0 / 60.0)
            }
            let elapsed = Self.ms(clock.now - start)
            #expect(sink > 0)
            emit(String(format: "BENCH_TIMELINE_LOOKUP_MS=%.3f (queries=%d, sink=%.1f)", elapsed, queryCount * 2, sink))
        }

        // 2. AudioMixHelper.mapRampsToOutputTime (500 slices x 1,000 ramps)
        do {
            var slices: [CompositionTimelineSlice] = []
            slices.reserveCapacity(500)
            var outCursor = 0.0
            for i in 0..<500 {
                let srcStart = Double(i) * 3.0
                let srcEnd = srcStart + 2.0
                let rate = (i % 3 == 0) ? 2.0 : 1.0
                let outDur = (srcEnd - srcStart) / rate
                slices.append(CompositionTimelineSlice(
                    kind: .video,
                    sourceStart: srcStart,
                    sourceEnd: srcEnd,
                    outputStart: outCursor,
                    outputEnd: outCursor + outDur,
                    rate: rate
                ))
                outCursor += outDur
            }
            var ramps: [AudioVolumeRamp] = []
            ramps.reserveCapacity(1_000)
            for i in 0..<1_000 {
                let t = Double(i) * 1.45
                ramps.append(AudioVolumeRamp(
                    startTime: t,
                    endTime: t + 0.8,
                    startVolume: 0.25,
                    endVolume: 0.25
                ))
            }
            var totalCount = 0
            let iterations = 20
            _ = AudioMixHelper.mapRampsToOutputTime(ramps, slices: slices)
            let start = clock.now
            for _ in 0..<iterations {
                let mapped = AudioMixHelper.mapRampsToOutputTime(ramps, slices: slices)
                totalCount += mapped.count
            }
            let elapsed = Self.ms(clock.now - start) / Double(iterations)
            #expect(totalCount > 0)
            emit(String(format: "BENCH_MAP_RAMPS_MS=%.3f (mapped=%d)", elapsed, totalCount / iterations))
        }

        // 3. AudioMixHelper.applyPostMixGain (soft limiter & hard clip, 1000 buffers x 1024 stereo frames)
        do {
            let quietBuf = try Self.makePCMBuffer(frameCount: 1024, amplitude: 0.25, peakSpike: false)
            let peakBuf = try Self.makePCMBuffer(frameCount: 1024, amplitude: 0.5, peakSpike: true)
            let iterations = 1_000

            var softSink = 0
            _ = AudioMixHelper.applyPostMixGain(1.8, to: quietBuf, applySoftLimiter: true)
            let startSoft = clock.now
            for i in 0..<iterations {
                let input = (i % 10 == 0) ? peakBuf : quietBuf
                let out = AudioMixHelper.applyPostMixGain(1.8, to: input, applySoftLimiter: true)
                softSink += CMSampleBufferGetNumSamples(out)
            }
            let softMs = Self.ms(clock.now - startSoft)
            #expect(softSink == iterations * 1024)
            emit(String(format: "BENCH_AUDIO_SOFT_LIMITER_MS=%.3f (buffers=%d)", softMs, iterations))

            var clipSink = 0
            let startClip = clock.now
            for _ in 0..<iterations {
                let out = AudioMixHelper.applyPostMixGain(1.8, to: quietBuf, applySoftLimiter: false)
                clipSink += CMSampleBufferGetNumSamples(out)
            }
            let clipMs = Self.ms(clock.now - startClip)
            #expect(clipSink == iterations * 1024)
            emit(String(format: "BENCH_AUDIO_HARD_CLIP_MS=%.3f (buffers=%d)", clipMs, iterations))

            // In-place drainer fast path (zero CMBlockBuffer/CMSampleBuffer alloc)
            let ownedBuf = try Self.makePCMBuffer(frameCount: 1024, amplitude: 0.25, peakSpike: false)
            var inPlaceScratch: [Float] = []
            var inPlaceSink = 0
            let startInPlace = clock.now
            for _ in 0..<iterations {
                AudioMixHelper.applyPostMixGainInPlace(1.001, to: ownedBuf, applySoftLimiter: true, scratchBuffer: &inPlaceScratch)
                inPlaceSink += CMSampleBufferGetNumSamples(ownedBuf)
            }
            let inPlaceMs = Self.ms(clock.now - startInPlace)
            #expect(inPlaceSink == iterations * 1024)
            emit(String(format: "BENCH_AUDIO_INPLACE_SOFT_LIMITER_MS=%.3f (buffers=%d)", inPlaceMs, iterations))
        }

        // 4. ExportSizeEstimator.formattedEstimate (10,000 calls, warmed up)
        do {
            let iterations = 10_000
            _ = ExportSizeEstimator.formattedEstimate(
                duration: 10,
                sourceSize: CGSize(width: 2880, height: 1800),
                fps: 30,
                format: .mp4,
                quality: .social,
                codec: .h264,
                hasAudio: true
            )
            var charSink = 0
            let start = clock.now
            for i in 0..<iterations {
                let s = ExportSizeEstimator.formattedEstimate(
                    duration: Double(10 + (i % 50)),
                    sourceSize: CGSize(width: 2880, height: 1800),
                    fps: 30,
                    format: .mp4,
                    quality: .social,
                    codec: .h264,
                    hasAudio: true
                )
                charSink += s.utf8.count
            }
            let elapsed = Self.ms(clock.now - start)
            #expect(charSink > 0)
            emit(String(format: "BENCH_SIZE_FORMAT_MS=%.3f (calls=%d)", elapsed, iterations))
        }

        // 4b. Direct GIF Encoder (120 frames @ 720x405): ImageIO GIFFrameWriter (legacy) vs StreamingGIFWriter
        do {
            let w = 720
            let h = 405
            let frameCount = 120
            let plan = GIFExportPlan.make(
                sourceSize: CGSize(width: w, height: h),
                quality: .web,
                totalSeconds: Double(frameCount) / 15.0,
                maxFrames: frameCount
            )
            let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

            // Pre-build 8 distinct CVPixelBuffers representing a realistic screen recording (60% static / 40% motion)
            var uniqueBuffers: [CVPixelBuffer] = []
            uniqueBuffers.reserveCapacity(8)
            for idx in 0..<8 {
                var pbOpt: CVPixelBuffer?
                _ = CVPixelBufferCreate(
                    kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                    [kCVPixelBufferCGImageCompatibilityKey: true] as CFDictionary,
                    &pbOpt
                )
                let pb = try #require(pbOpt)
                Self.drawPattern(into: pb, width: w, height: h, frameIndex: idx)
                uniqueBuffers.append(pb)
            }

            // 4b-1: 60% static screen recording (120 frames @ 720x405)
            let legacyScreenURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-gif-legacy-screen-\(UUID().uuidString).gif")
            let fastScreenURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-gif-fast-screen-\(UUID().uuidString).gif")
            defer {
                try? FileManager.default.removeItem(at: legacyScreenURL)
                try? FileManager.default.removeItem(at: fastScreenURL)
            }

            let legacyScreenStart = clock.now
            do {
                var writer = try LegacyGIFFrameWriter(url: legacyScreenURL, plan: plan, totalSeconds: plan.totalSeconds)
                defer { writer.discard() }
                for i in 0..<frameCount {
                    let pb = uniqueBuffers[(i / 3) % uniqueBuffers.count]
                    let cg = try #require(LegacyGIFFrameWriter.makeStandaloneCGImage(from: pb, targetSize: plan.targetSize, colorSpace: sRGB))
                    _ = writer.append(cg, at: Double(i) / 15.0)
                }
                try writer.finalize()
            }
            let legacyScreenMs = Self.ms(clock.now - legacyScreenStart)

            let fastScreenStart = clock.now
            do {
                let writer = try StreamingGIFWriter(url: fastScreenURL, plan: plan, totalSeconds: plan.totalSeconds)
                defer { writer.discard() }
                for i in 0..<frameCount {
                    let pb = uniqueBuffers[(i / 3) % uniqueBuffers.count]
                    _ = writer.appendPixelBuffer(pb, at: Double(i) / 15.0)
                }
                try writer.finalize()
            }
            let fastScreenMs = Self.ms(clock.now - fastScreenStart)
            let fastSrc = try #require(CGImageSourceCreateWithURL(fastScreenURL as CFURL, nil))
            #expect(CGImageSourceGetCount(fastSrc) == frameCount)
            emit(String(
                format: "BENCH_GIF_ENCODER_SCREEN_MS: legacy=%.2f (%.1f fps) vs fast=%.2f (%.1f fps) -> %.1fx",
                legacyScreenMs, Double(frameCount) / (legacyScreenMs / 1000.0),
                fastScreenMs, Double(frameCount) / (fastScreenMs / 1000.0),
                legacyScreenMs / max(0.001, fastScreenMs)
            ))

            // 4b-2: 100% unique motion frames (120 frames @ 720x405, every frame different from previous)
            let legacyMotionURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-gif-legacy-motion-\(UUID().uuidString).gif")
            let fastMotionURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-gif-fast-motion-\(UUID().uuidString).gif")
            defer {
                try? FileManager.default.removeItem(at: legacyMotionURL)
                try? FileManager.default.removeItem(at: fastMotionURL)
            }

            let legacyMotionStart = clock.now
            do {
                var writer = try LegacyGIFFrameWriter(url: legacyMotionURL, plan: plan, totalSeconds: plan.totalSeconds)
                defer { writer.discard() }
                for i in 0..<frameCount {
                    let pb = uniqueBuffers[i % uniqueBuffers.count]
                    let cg = try #require(LegacyGIFFrameWriter.makeStandaloneCGImage(from: pb, targetSize: plan.targetSize, colorSpace: sRGB))
                    _ = writer.append(cg, at: Double(i) / 15.0)
                }
                try writer.finalize()
            }
            let legacyMotionMs = Self.ms(clock.now - legacyMotionStart)

            let fastMotionStart = clock.now
            do {
                let writer = try StreamingGIFWriter(url: fastMotionURL, plan: plan, totalSeconds: plan.totalSeconds)
                defer { writer.discard() }
                for i in 0..<frameCount {
                    let pb = uniqueBuffers[i % uniqueBuffers.count]
                    _ = writer.appendPixelBuffer(pb, at: Double(i) / 15.0)
                }
                try writer.finalize()
            }
            let fastMotionMs = Self.ms(clock.now - fastMotionStart)
            let fastMotionSrc = try #require(CGImageSourceCreateWithURL(fastMotionURL as CFURL, nil))
            #expect(CGImageSourceGetCount(fastMotionSrc) == frameCount)
            emit(String(
                format: "BENCH_GIF_ENCODER_MOTION_MS: legacy=%.2f (%.1f fps) vs fast=%.2f (%.1f fps) -> %.1fx",
                legacyMotionMs, Double(frameCount) / (legacyMotionMs / 1000.0),
                fastMotionMs, Double(frameCount) / (fastMotionMs / 1000.0),
                legacyMotionMs / max(0.001, fastMotionMs)
            ))
        }

        print("=== EXPORTKIT MICROBENCHMARK RESULTS ===")
        for line in report {
            print(line)
        }
        print("========================================")
    }

    @Test(
        "End-to-end multi-frame video/GIF export benchmarks",
        .enabled(if: ExportPerformanceBenchmarkTests.shouldRunHeavyVideoBenchmarks),
        .timeLimit(.minutes(2))
    )
    func runEndToEndVideoBenchmarks() async throws {
        let clock = ContinuousClock()
        var report: [String] = []
        func emit(_ line: String) {
            report.append(line)
            print(line)
        }

        // 5. GIF Export (realistic 1920x1080 -> .web 720x405, 60 frames @ 15fps = 4.0s, 60% static screen)
        do {
            let source = try await Self.makeSyntheticVideo(
                width: 1920,
                height: 1080,
                fps: 15,
                frameCount: 60,
                movingFramePredicate: { $0 % 5 == 0 || $0 % 5 == 1 }
            )
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-gif-screen-\(UUID().uuidString).gif")
            defer {
                try? FileManager.default.removeItem(at: source)
                try? FileManager.default.removeItem(at: dest)
            }

            let start = clock.now
            _ = try await GIFExporter.export(source: source, quality: .web, destination: dest)
            let elapsed = Self.ms(clock.now - start)
            let gifSource = try #require(CGImageSourceCreateWithURL(dest as CFURL, nil))
            let frames = CGImageSourceGetCount(gifSource)
            #expect(frames >= 50)
            let fps = Double(frames) / (elapsed / 1000.0)
            emit(String(format: "BENCH_GIF_SCREEN_MS=%.2f (frames=%d, ms/f=%.2f, fps=%.1f)", elapsed, frames, elapsed / Double(frames), fps))
        }

        // 6. GIF Export (full-motion 1920x1080 -> .web 720x405, 45 unique frames @ 15fps = 3.0s)
        do {
            let source = try await Self.makeSyntheticVideo(
                width: 1920,
                height: 1080,
                fps: 15,
                frameCount: 45,
                movingFramePredicate: { _ in true }
            )
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-gif-motion-\(UUID().uuidString).gif")
            defer {
                try? FileManager.default.removeItem(at: source)
                try? FileManager.default.removeItem(at: dest)
            }

            let start = clock.now
            _ = try await GIFExporter.export(source: source, quality: .web, destination: dest)
            let elapsed = Self.ms(clock.now - start)
            let gifSource = try #require(CGImageSourceCreateWithURL(dest as CFURL, nil))
            let frames = CGImageSourceGetCount(gifSource)
            #expect(frames >= 40)
            let fps = Double(frames) / (elapsed / 1000.0)
            emit(String(format: "BENCH_GIF_MOTION_MS=%.2f (frames=%d, ms/f=%.2f, fps=%.1f)", elapsed, frames, elapsed / Double(frames), fps))
        }

        // 7. Standard Composited MP4 Export (4K 3840x2160 -> .web 1280x720, 45 frames @ 30fps, background + shadow + blur + zoom)
        do {
            let source = try await Self.makeSyntheticVideo(
                width: 3840,
                height: 2160,
                fps: 30,
                frameCount: 45
            )
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-mp4-4k-web-\(UUID().uuidString).mp4")
            defer {
                try? FileManager.default.removeItem(at: source)
                try? FileManager.default.removeItem(at: dest)
            }

            var bg = BackgroundStyle.default
            bg.enabled = true
            bg.padding = 48
            bg.cornerRadius = 16
            bg.shadowEnabled = true
            let project = RecordingProject(
                sourceVideoURL: source,
                showsCursor: true,
                videoDuration: 1.5,
                videoSize: CGSize(width: 3840, height: 2160),
                recordingAreaSize: CGSize(width: 3840, height: 2160),
                backgroundStyle: bg
            )
            let cursorTimeline = SmoothedCursorTimeline(
                xs: (0...30).map { 0.2 + 0.6 * Double($0) / 30.0 },
                ys: (0...30).map { 0.3 + 0.4 * Double($0) / 30.0 },
                sampleInterval: 0.05,
                duration: 1.5
            )
            let zoom = ZoomInterpolator(
                segments: [ZoomSegment(startTime: 0.3, endTime: 1.2, zoomLevel: 1.8, focusMode: .manual(x: 0.5, y: 0.5))],
                frameSize: CGSize(width: 3840, height: 2160)
            )
            let blur = [
                RecordingEffectSegment(startTime: 0.0, endTime: 1.5, payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.1), radius: 18))),
            ]

            let start = clock.now
            _ = try await CompositorExporter.export(
                source: source,
                project: project,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoom,
                blurEffects: blur,
                destination: dest,
                quality: .web,
                codec: .h264
            )
            let elapsed = Self.ms(clock.now - start)
            let outAsset = AVURLAsset(url: dest)
            let track = try #require(try await outAsset.loadTracks(withMediaType: .video).first)
            let outSize = try await track.load(.naturalSize)
            #expect(outSize.width <= 1280)
            let fps = 45.0 / (elapsed / 1000.0)
            emit(String(format: "BENCH_MP4_4K_WEB_MS=%.2f (frames=45, ms/f=%.2f, fps=%.1f)", elapsed, elapsed / 45.0, fps))
        }

        // 8. Composited GIF Export (4K 3840x2160 -> .web 720px, 30 frames @ 15fps, background + shadow + rounded corners)
        do {
            let source = try await Self.makeSyntheticVideo(
                width: 3840,
                height: 2160,
                fps: 15,
                frameCount: 30,
                movingFramePredicate: { $0 % 3 == 0 }
            )
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-gif-4k-comp-\(UUID().uuidString).gif")
            defer {
                try? FileManager.default.removeItem(at: source)
                try? FileManager.default.removeItem(at: dest)
            }

            var bg = BackgroundStyle.default
            bg.enabled = true
            bg.padding = 48
            bg.cornerRadius = 16
            bg.shadowEnabled = true
            let project = RecordingProject(
                sourceVideoURL: source,
                showsCursor: false,
                videoDuration: 2.0,
                videoSize: CGSize(width: 3840, height: 2160),
                recordingAreaSize: CGSize(width: 3840, height: 2160),
                backgroundStyle: bg
            )

            let start = clock.now
            _ = try await CompositorExporter.exportGIF(
                source: source,
                project: project,
                destination: dest,
                quality: .web
            )
            let elapsed = Self.ms(clock.now - start)
            let gifSource = try #require(CGImageSourceCreateWithURL(dest as CFURL, nil))
            let frames = CGImageSourceGetCount(gifSource)
            #expect(frames >= 25)
            let fps = Double(frames) / (elapsed / 1000.0)
            emit(String(format: "BENCH_GIF_4K_COMP_MS=%.2f (frames=%d, ms/f=%.2f, fps=%.1f)", elapsed, frames, elapsed / Double(frames), fps))
        }

        // 9. CameraFrameSampler (90 frames @ 1280x720, sampled every 3rd frame + jump)
        do {
            let source = try await Self.makeSyntheticVideo(
                width: 1280,
                height: 720,
                fps: 30,
                frameCount: 90
            )
            defer { try? FileManager.default.removeItem(at: source) }

            let start = clock.now
            let sampler = try await CameraFrameSampler(url: source)
            var extentSink: CGFloat = 0
            for i in 0..<30 {
                if let img = sampler.frame(at: Double(i) * 0.1) {
                    extentSink += img.extent.width
                }
            }
            let elapsed = Self.ms(clock.now - start)
            #expect(extentSink > 0)
            emit(String(format: "BENCH_CAMERA_SAMPLER_MS=%.2f (queries=30, sink=%.0f)", elapsed, extentSink))
        }

        // 10. HTML Overlay GIF Export (960x540 -> .web 720x405, 30 frames @ 15fps)
        do {
            final class FastHTMLRasterizer: HTMLFrameRasterizing, @unchecked Sendable {
                func renderFrame(
                    payload: HTMLOverlayPayload,
                    localTime: TimeInterval,
                    duration: TimeInterval,
                    canvasSize: CGSize
                ) async throws -> CIImage {
                    CIImage(color: CIColor(red: 0.1, green: 0.6, blue: 1.0, alpha: 0.25))
                        .cropped(to: CGRect(origin: .zero, size: canvasSize))
                }
            }

            let source = try await Self.makeSyntheticVideo(
                width: 960,
                height: 540,
                fps: 15,
                frameCount: 30,
                movingFramePredicate: { $0 % 3 == 0 }
            )
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-gif-html-\(UUID().uuidString).gif")
            defer {
                try? FileManager.default.removeItem(at: source)
                try? FileManager.default.removeItem(at: dest)
            }

            var project = RecordingProject(
                sourceVideoURL: source,
                showsCursor: false,
                videoDuration: 2.0,
                videoSize: CGSize(width: 960, height: 540),
                recordingAreaSize: CGSize(width: 960, height: 540),
                backgroundStyle: BackgroundStyle(enabled: false)
            )
            project.effectSegments = [
                RecordingEffectSegment(
                    startTime: 0.0,
                    endTime: 2.0,
                    payload: .htmlOverlay(HTMLOverlayPayload(templateID: "bench", rect: .fullFrame))
                )
            ]

            let start = clock.now
            _ = try await CompositorExporter.exportGIF(
                source: source,
                project: project,
                destination: dest,
                quality: .web,
                htmlRasterizer: FastHTMLRasterizer()
            )
            let elapsed = Self.ms(clock.now - start)
            let gifSource = try #require(CGImageSourceCreateWithURL(dest as CFURL, nil))
            let frames = CGImageSourceGetCount(gifSource)
            #expect(frames >= 25)
            let fps = Double(frames) / (elapsed / 1000.0)
            emit(String(format: "BENCH_GIF_HTML_MS=%.2f (frames=%d, ms/f=%.2f, fps=%.1f)", elapsed, frames, elapsed / Double(frames), fps))
        }

        // 11. Single-Pass Cut + Speed + Audio Normalization MP4 Export (1920x1080 dual-audio -> .social)
        do {
            let source = try await DualAudioFixture.make(
                audioTrackCount: 2,
                durationSeconds: 2.0,
                width: 1920,
                height: 1080
            ) { t in (t < 1.0 ? 0.8 : 0.2, 0.4, t < 1.0 ? 0.2 : 0.9) }
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-cut-1080p-\(UUID().uuidString).mp4")
            defer {
                try? FileManager.default.removeItem(at: source)
                try? FileManager.default.removeItem(at: dest)
            }

            let start = clock.now
            _ = try await CutExporter.exportMP4(
                source: source,
                trimRegions: [TrimRegion(startTime: 0.5, endTime: 0.7)],
                speedSegments: [
                    RecordingEffectSegment(startTime: 1.0, endTime: 1.6, payload: .speed(SpeedEffectPayload(rate: 2.0))),
                ],
                quality: .social,
                codec: .h264,
                normalizeAudio: true,
                destination: dest
            )
            let elapsed = Self.ms(clock.now - start)
            let outAsset = AVURLAsset(url: dest)
            let dur = try await outAsset.load(.duration).seconds
            #expect(dur > 1.2)
            let fps = 45.0 / (elapsed / 1000.0)
            emit(String(format: "BENCH_CUT_1080P_MP4_MS=%.2f (frames~45, ms/f=%.2f, fps=%.1f)", elapsed, elapsed / 45.0, fps))
        }

        // 12. 4K -> 1080p (.social) Composited MP4 Export (45 frames @ 30fps, background + shadow + blur + zoom)
        do {
            let source = try await Self.makeSyntheticVideo(
                width: 3840,
                height: 2160,
                fps: 30,
                frameCount: 45
            )
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-mp4-4k-social-\(UUID().uuidString).mp4")
            defer {
                try? FileManager.default.removeItem(at: source)
                try? FileManager.default.removeItem(at: dest)
            }

            var bg = BackgroundStyle.default
            bg.enabled = true
            bg.padding = 48
            bg.cornerRadius = 16
            bg.shadowEnabled = true
            let project = RecordingProject(
                sourceVideoURL: source,
                showsCursor: true,
                videoDuration: 1.5,
                videoSize: CGSize(width: 3840, height: 2160),
                recordingAreaSize: CGSize(width: 3840, height: 2160),
                backgroundStyle: bg
            )
            let cursorTimeline = SmoothedCursorTimeline(
                xs: (0...30).map { 0.2 + 0.6 * Double($0) / 30.0 },
                ys: (0...30).map { 0.3 + 0.4 * Double($0) / 30.0 },
                sampleInterval: 0.05,
                duration: 1.5
            )
            let zoom = ZoomInterpolator(
                segments: [ZoomSegment(startTime: 0.3, endTime: 1.2, zoomLevel: 1.8, focusMode: .manual(x: 0.5, y: 0.5))],
                frameSize: CGSize(width: 3840, height: 2160)
            )
            let blur = [
                RecordingEffectSegment(startTime: 0.0, endTime: 1.5, payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.1), radius: 18))),
            ]

            let start = clock.now
            _ = try await CompositorExporter.export(
                source: source,
                project: project,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoom,
                blurEffects: blur,
                destination: dest,
                quality: .social,
                codec: .h264
            )
            let elapsed = Self.ms(clock.now - start)
            let outAsset = AVURLAsset(url: dest)
            let track = try #require(try await outAsset.loadTracks(withMediaType: .video).first)
            let outSize = try await track.load(.naturalSize)
            #expect(outSize.width <= 1920)
            let fps = 45.0 / (elapsed / 1000.0)
            emit(String(format: "BENCH_MP4_4K_SOCIAL_MS=%.2f (frames=45, ms/f=%.2f, fps=%.1f)", elapsed, elapsed / 45.0, fps))
        }

        // 13. Pre-Analyzed AudioNormalizationPlan Handoff Speedup (8s dual-audio MP4 passthrough normalize)
        do {
            let source = try await DualAudioFixture.make(
                audioTrackCount: 2,
                durationSeconds: 8.0,
                width: 320,
                height: 180,
                audio: { _, t in Float(0.08 * sin(2.0 * .pi * 440.0 * t)) }
            )
            let destUncached = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-norm-uncached-\(UUID().uuidString).mp4")
            let destPreanalyzed = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-norm-preanalyzed-\(UUID().uuidString).mp4")
            defer {
                try? FileManager.default.removeItem(at: source)
                try? FileManager.default.removeItem(at: destUncached)
                try? FileManager.default.removeItem(at: destPreanalyzed)
            }

            let store = AudioAnalysisStore()
            let precomputedPlan = try await store.normalizationPlan(for: source)

            let startUncached = clock.now
            _ = try await VideoExporter.export(
                source: source,
                options: ExportOptions(
                    format: .mp4,
                    quality: .maximum,
                    destination: destUncached,
                    normalizeAudio: true
                )
            )
            let uncachedMs = Self.ms(clock.now - startUncached)

            let startPreanalyzed = clock.now
            _ = try await VideoExporter.export(
                source: source,
                options: ExportOptions(
                    format: .mp4,
                    quality: .maximum,
                    destination: destPreanalyzed,
                    normalizeAudio: true,
                    precomputedNormalizationPlan: precomputedPlan
                )
            )
            let preanalyzedMs = Self.ms(clock.now - startPreanalyzed)
            emit(String(
                format: "BENCH_AUDIO_NORM_HANDOFF_MS: uncached=%.2f vs preanalyzed=%.2f -> %.2fx",
                uncachedMs, preanalyzedMs, uncachedMs / max(0.001, preanalyzedMs)
            ))
        }

        print("=== EXPORTKIT BENCHMARK RESULTS ===")
        for line in report {
            print(line)
        }
        print("===================================")
    }

    @Test(
        "Phase 3 Multi-Cut 4K Direct Metal & Single-Pass Audio Benchmarks",
        .enabled(if: ExportPerformanceBenchmarkTests.shouldRunHeavyVideoBenchmarks),
        .timeLimit(.minutes(2))
    )
    func runPhase3MultiCutAndAudioBenchmarks() async throws {
        let clock = ContinuousClock()
        var report: [String] = []
        func emit(_ line: String) {
            report.append(line)
            print(line)
        }

        // Shared 4K 120-frame (4.0s @ 30fps, 1s GOP) source with 2 middle cuts -> 3 kept segments (3.0s / ~90 frames)
        let source4K30 = try await Self.makeSyntheticVideo(
            width: 3840,
            height: 2160,
            fps: 30,
            frameCount: 120,
            maxKeyFrameInterval: 30
        )
        let source4K15 = try await Self.makeSyntheticVideo(
            width: 3840,
            height: 2160,
            fps: 15,
            frameCount: 60,
            maxKeyFrameInterval: 15,
            movingFramePredicate: { $0 % 3 == 0 }
        )
        let audioSource = try await DualAudioFixture.make(
            audioTrackCount: 2,
            durationSeconds: 10.0,
            width: 320,
            height: 180,
            audio: { track, t in
                let active = (t < 3.0) || (t >= 5.0 && t < 7.5) || (t >= 9.0)
                guard active else { return 0 }
                let freq = track == 0 ? 440.0 : 660.0
                return Float(0.08 * sin(2.0 * .pi * freq * t))
            }
        )
        defer {
            try? FileManager.default.removeItem(at: source4K30)
            try? FileManager.default.removeItem(at: source4K15)
            try? FileManager.default.removeItem(at: audioSource)
        }

        var bg = BackgroundStyle.default
        bg.enabled = true
        bg.padding = 48
        bg.cornerRadius = 16
        bg.shadowEnabled = true

        let trims30 = [
            TrimRegion(startTime: 1.0, endTime: 1.5),
            TrimRegion(startTime: 2.5, endTime: 3.0),
        ]
        let project30 = RecordingProject(
            sourceVideoURL: source4K30,
            showsCursor: true,
            videoDuration: 4.0,
            videoSize: CGSize(width: 3840, height: 2160),
            recordingAreaSize: CGSize(width: 3840, height: 2160),
            trimRegions: trims30,
            backgroundStyle: bg
        )
        let cursorTimeline = SmoothedCursorTimeline(
            xs: (0...80).map { 0.2 + 0.6 * Double($0) / 80.0 },
            ys: (0...80).map { 0.3 + 0.4 * Double($0) / 80.0 },
            sampleInterval: 0.05,
            duration: 4.0
        )
        let zoom = ZoomInterpolator(
            segments: [ZoomSegment(startTime: 0.3, endTime: 3.5, zoomLevel: 1.6, focusMode: .manual(x: 0.5, y: 0.5))],
            frameSize: CGSize(width: 3840, height: 2160)
        )
        let blur = [
            RecordingEffectSegment(
                startTime: 0.0,
                endTime: 4.0,
                payload: .blur(BlurEffectPayload(rect: NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.1), radius: 18))
            ),
        ]

        // Warm up VideoToolbox / Metal pipeline
        do {
            let warmDest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-p3-warm-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: warmDest) }
            _ = try await CompositorExporter.export(
                source: source4K30,
                project: project30,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoom,
                blurEffects: blur,
                destination: warmDest,
                quality: .web,
                codec: .h264
            )
        }

        // P3-1: Multi-Cut 4K -> 720p (.web) Composited MP4 (3 segments, ~90 frames)
        do {
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-p3-multicut-4k-720p-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: dest) }

            let start = clock.now
            _ = try await CompositorExporter.export(
                source: source4K30,
                project: project30,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoom,
                blurEffects: blur,
                destination: dest,
                quality: .web,
                codec: .h264
            )
            let elapsed = Self.ms(clock.now - start)
            let dur = try await AVURLAsset(url: dest).load(.duration).seconds
            #expect(dur > 2.8 && dur < 3.2)
            emit(String(
                format: "BENCH_P3_MULTICUT_4K_720P_MP4_MS=%.2f (segments=3, frames~90, ms/f=%.2f, fps=%.1f)",
                elapsed, elapsed / 90.0, 90.0 / (elapsed / 1000.0)
            ))
        }

        // P3-2: Multi-Cut 4K -> 1080p (.social) Composited MP4 (3 segments, ~90 frames)
        do {
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-p3-multicut-4k-1080p-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: dest) }

            let start = clock.now
            _ = try await CompositorExporter.export(
                source: source4K30,
                project: project30,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoom,
                blurEffects: blur,
                destination: dest,
                quality: .social,
                codec: .h264
            )
            let elapsed = Self.ms(clock.now - start)
            let dur = try await AVURLAsset(url: dest).load(.duration).seconds
            #expect(dur > 2.8 && dur < 3.2)
            emit(String(
                format: "BENCH_P3_MULTICUT_4K_1080P_MP4_MS=%.2f (segments=3, frames~90, ms/f=%.2f, fps=%.1f)",
                elapsed, elapsed / 90.0, 90.0 / (elapsed / 1000.0)
            ))
        }

        // P3-3: Multi-Cut 4K -> 720px (.web) Composited GIF (3 segments, ~45 frames @ 15fps)
        do {
            let trims15 = [
                TrimRegion(startTime: 1.0, endTime: 1.5),
                TrimRegion(startTime: 2.5, endTime: 3.0),
            ]
            let project15 = RecordingProject(
                sourceVideoURL: source4K15,
                showsCursor: false,
                videoDuration: 4.0,
                videoSize: CGSize(width: 3840, height: 2160),
                recordingAreaSize: CGSize(width: 3840, height: 2160),
                trimRegions: trims15,
                backgroundStyle: bg
            )
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("capso-bench-p3-multicut-4k-gif-\(UUID().uuidString).gif")
            defer { try? FileManager.default.removeItem(at: dest) }

            let start = clock.now
            _ = try await CompositorExporter.exportGIF(
                source: source4K15,
                project: project15,
                destination: dest,
                quality: .web
            )
            let elapsed = Self.ms(clock.now - start)
            let gifSrc = try #require(CGImageSourceCreateWithURL(dest as CFURL, nil))
            let frames = CGImageSourceGetCount(gifSrc)
            #expect(frames >= 38)
            emit(String(
                format: "BENCH_P3_MULTICUT_4K_WEB_GIF_MS=%.2f (segments=3, frames=%d, ms/f=%.2f, fps=%.1f)",
                elapsed, frames, elapsed / Double(frames), Double(frames) / (elapsed / 1000.0)
            ))
        }

        // P3-4: Editor -> Export Audio Pipeline (10s dual-audio, median of 3):
        // 4-pass legacy (waveform + norm + silence + export re-norm) vs 1-pass Unified + precomputed handoff
        do {
            let tracks = [
                AudioTrackMix(id: 0, label: "System Audio"),
                AudioTrackMix(id: 1, label: "Microphone"),
            ]

            // Warmup OS file cache & AudioToolbox AAC decoder/encoder
            _ = try await UnifiedAudioAnalyzer.analyze(
                url: audioSource,
                options: UnifiedAudioAnalysisOptions(
                    audioTracks: tracks,
                    waveformBucketCount: 240,
                    includeWaveform: true,
                    includeNormalization: true,
                    includeSilence: true,
                    includeRMSEnvelope: false
                )
            )

            var beforeRuns: [Double] = []
            var afterRuns: [Double] = []
            var analysisOnlyBeforeRuns: [Double] = []
            var analysisOnlyAfterRuns: [Double] = []

            for iter in 0..<3 {
                let destBefore = FileManager.default.temporaryDirectory
                    .appendingPathComponent("capso-bench-p3-audio-before-\(iter)-\(UUID().uuidString).mp4")
                let destAfter = FileManager.default.temporaryDirectory
                    .appendingPathComponent("capso-bench-p3-audio-after-\(iter)-\(UUID().uuidString).mp4")
                defer {
                    try? FileManager.default.removeItem(at: destBefore)
                    try? FileManager.default.removeItem(at: destAfter)
                }

                // Legacy 4-pass flow: waveform + normalize + silence + export re-normalize
                let beforeStart = clock.now
                let wfBefore = try await AudioWaveformExtractor.extract(from: audioSource, bucketCount: 240)
                let normBefore = try await AudioNormalizer.analyze(url: audioSource, audioTracks: tracks)
                let silBefore = try await SilenceDetector.detectSilences(in: audioSource, audioTracks: tracks)
                let analysisBeforeMs = Self.ms(clock.now - beforeStart)
                _ = try await VideoExporter.export(
                    source: audioSource,
                    options: ExportOptions(
                        format: .mp4,
                        quality: .maximum,
                        destination: destBefore,
                        audioMix: tracks,
                        normalizeAudio: true,
                        precomputedNormalizationPlan: nil
                    )
                )
                let totalBeforeMs = Self.ms(clock.now - beforeStart)

                // Single-pass Editor -> Export flow: UnifiedAudioAnalyzer (1 pass) + store cache + precomputed handoff
                let store = AudioAnalysisStore()
                let afterStart = clock.now
                let unified = try await UnifiedAudioAnalyzer.analyze(
                    url: audioSource,
                    options: UnifiedAudioAnalysisOptions(
                        audioTracks: tracks,
                        waveformBucketCount: 240,
                        keptRanges: nil,
                        silenceConfig: .default,
                        includeWaveform: true,
                        includeNormalization: true,
                        includeSilence: true,
                        includeRMSEnvelope: false
                    )
                )
                await store.cacheNormalizationPlan(unified.normalizationPlan, for: audioSource, audioTracks: tracks)
                let analysisAfterMs = Self.ms(clock.now - afterStart)
                let cachedPlan = await store.cachedNormalizationPlan(for: audioSource, audioTracks: tracks)
                _ = try await VideoExporter.export(
                    source: audioSource,
                    options: ExportOptions(
                        format: .mp4,
                        quality: .maximum,
                        destination: destAfter,
                        audioMix: tracks,
                        normalizeAudio: true,
                        precomputedNormalizationPlan: cachedPlan
                    )
                )
                let totalAfterMs = Self.ms(clock.now - afterStart)

                #expect(wfBefore.bucketCount == unified.waveform.bucketCount)
                #expect(abs(normBefore.gainDecibels - unified.normalizationPlan.gainDecibels) < 0.05)
                #expect(silBefore.count == unified.silenceRegions.count)
                #expect(cachedPlan == unified.normalizationPlan)

                beforeRuns.append(totalBeforeMs)
                afterRuns.append(totalAfterMs)
                analysisOnlyBeforeRuns.append(analysisBeforeMs)
                analysisOnlyAfterRuns.append(analysisAfterMs)
            }

            let medBefore = beforeRuns.sorted()[1]
            let medAfter = afterRuns.sorted()[1]
            let medAnaBefore = analysisOnlyBeforeRuns.sorted()[1]
            let medAnaAfter = analysisOnlyAfterRuns.sorted()[1]
            emit(String(
                format: "BENCH_P3_EDITOR_AUDIO_ANALYSIS_10S_MS: 3pass=%.2f vs 1pass=%.2f -> %.2fx",
                medAnaBefore, medAnaAfter, medAnaBefore / max(0.001, medAnaAfter)
            ))
            emit(String(
                format: "BENCH_P3_EDITOR_EXPORT_AUDIO_10S_MS: 4pass=%.2f vs 1pass=%.2f -> %.2fx",
                medBefore, medAfter, medBefore / max(0.001, medAfter)
            ))
        }

        print("=== PHASE 3 BENCHMARK RESULTS ===")
        for line in report {
            print(line)
        }
        print("=================================")
    }

    @Test("Vectorized soft-knee audio limiter matches AudioGainLimiter.processSample bit-for-bit")
    func vectorizedSoftLimiterMatchesScalarReference() {
        let input: [Float] = [
            0.0, -0.0, 0.1, -0.1, 0.35, -0.35, 0.5, -0.5,
            0.7079457, 0.7079458, 0.7079459, -0.7079459,
            0.85, -0.85, 1.0, -1.0, 2.5, -2.5, 100.0, -100.0,
            .nan, .infinity, -.infinity,
        ]
        #expect(input.count % 4 != 0)
        for gain in [Float(0.5), 1.0, 1.8, 4.0] {
            var ref = input
            ref.withUnsafeMutableBufferPointer { AudioGainLimiter.processBuffer($0, gain: gain) }

            var actual = input
            actual.withUnsafeMutableBufferPointer { buf in
                AudioMixHelper.applySoftLimiter(to: buf.baseAddress!, count: buf.count, gain: gain)
            }

            for i in ref.indices {
                #expect(actual[i] == ref[i], "Mismatch at index \(i) gain \(gain): \(actual[i]) vs \(ref[i])")
            }
        }
    }

    @Test("StreamingGIFWriter round-trips multi-color, solid, duplicate, and gradient frames cleanly through ImageIO")
    func streamingGIFWriterRoundTripAccuracy() throws {
        let width = 128
        let height = 96
        let plan = GIFExportPlan.make(
            sourceSize: CGSize(width: width, height: height),
            quality: .web,
            totalSeconds: 0.4,
            maxFrames: 4
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-fastgif-rt-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try StreamingGIFWriter(url: url, plan: plan, totalSeconds: 0.4)
        defer { writer.discard() }

        let f0 = try #require(writer.dequeueFrameBuffer())
        for i in 0..<(width * height) {
            f0.bytes[i * 4] = 0
            f0.bytes[i * 4 + 1] = 0
            f0.bytes[i * 4 + 2] = 255
            f0.bytes[i * 4 + 3] = 255
        }
        #expect(writer.append(f0, at: 0.0))

        let f1 = try #require(writer.dequeueFrameBuffer())
        memcpy(f1.bytes, f0.bytes, f0.byteCount)
        #expect(writer.append(f1, at: 0.1))

        let f2 = try #require(writer.dequeueFrameBuffer())
        for y in 0..<height {
            for x in 0..<width {
                let off = (y * width + x) * 4
                f2.bytes[off] = UInt8((x * 2) & 0xFF)
                f2.bytes[off + 1] = UInt8((y * 2) & 0xFF)
                f2.bytes[off + 2] = UInt8(((x + y) * 2) & 0xFF)
                f2.bytes[off + 3] = 255
            }
        }
        #expect(writer.append(f2, at: 0.2))

        let f3 = try #require(writer.dequeueFrameBuffer())
        for i in 0..<(width * height) {
            f3.bytes[i * 4] = 255
            f3.bytes[i * 4 + 1] = 0
            f3.bytes[i * 4 + 2] = 0
            f3.bytes[i * 4 + 3] = 255
        }
        #expect(writer.append(f3, at: 0.3))

        try writer.finalize()

        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        #expect(CGImageSourceGetCount(src) == 4)

        func samplePixel(_ img: CGImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8) {
            var px = [UInt8](repeating: 0, count: 4)
            let ctx = try #require(CGContext(
                data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(img, in: CGRect(x: -x, y: -y, width: img.width, height: img.height))
            return (px[0], px[1], px[2])
        }

        let img0 = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let img1 = try #require(CGImageSourceCreateImageAtIndex(src, 1, nil))
        let img2 = try #require(CGImageSourceCreateImageAtIndex(src, 2, nil))
        let img3 = try #require(CGImageSourceCreateImageAtIndex(src, 3, nil))
        #expect(img0.width == width && img0.height == height)
        #expect(img2.width == width && img2.height == height)

        let p0 = try samplePixel(img0, x: 64, y: 48)
        let p1 = try samplePixel(img1, x: 64, y: 48)
        let p3 = try samplePixel(img3, x: 64, y: 48)
        #expect(p0.r == 255 && p0.g == 0 && p0.b == 0)
        #expect(p1.r == 255 && p1.g == 0 && p1.b == 0)
        #expect(p3.r == 0 && p3.g == 0 && p3.b == 255)

        let pGrad = try samplePixel(img2, x: 100, y: 20)
        #expect(abs(Int(pGrad.b) - 200) <= 24, "Gradient blue channel mismatch: \(pGrad)")
    }

    @Test("ExportSizeEstimator fast formatter matches ByteCountFormatter exactly across byte ranges")
    func sizeFormatterMatchesByteCountFormatter() {
        let ref = ByteCountFormatter()
        ref.countStyle = .file
        ref.allowsNonnumericFormatting = false
        let samples: [Int64] = [
            0, 1, 512, 999, 1_000, 1_499, 1_501, 45_000, 512_345, 999_499,
            1_000_000, 1_049_999, 1_050_001, 12_340_000, 123_456_789,
            1_000_000_000, 1_049_999_999, 1_050_000_001, 1_200_000_000, 1_250_000_000,
            25_430_000_000, 1_500_000_000_000,
        ]
        for bytes in samples {
            let expected = "~" + ref.string(fromByteCount: bytes)
            let actual = ExportSizeEstimator.formatByteCount(bytes)
            #expect(actual == expected, "Mismatch for \(bytes) bytes: \(actual) vs \(expected)")
        }
    }

    @Test("StreamingGIFWriter closes file safely on cancelled finalize and empty finalize")
    func streamingGIFWriterSafeShutdownOnCancelledAndEmptyFinalize() throws {
        let plan = GIFExportPlan.make(
            sourceSize: CGSize(width: 64, height: 64),
            quality: .web,
            totalSeconds: 0.4,
            maxFrames: 4
        )
        let url1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-fastgif-cancel-\(UUID().uuidString).gif")
        let url2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-fastgif-empty-\(UUID().uuidString).gif")
        defer {
            try? FileManager.default.removeItem(at: url1)
            try? FileManager.default.removeItem(at: url2)
        }

        // 1. Cancelled finalize while workers + ioQueue flushes are in flight.
        let writer1 = try StreamingGIFWriter(url: url1, plan: plan, totalSeconds: 0.4)
        defer { writer1.discard() }
        for i in 0..<3 {
            let f = try #require(writer1.dequeueFrameBuffer())
            memset(f.bytes, Int32(40 + i * 50), f.byteCount)
            #expect(writer1.append(f, at: Double(i) * 0.1))
        }
        let flag = ExportCancellationFlag()
        flag.cancel()
        #expect(throws: ExportError.self) {
            try writer1.finalize(cancellationFlag: flag)
        }

        // 2. Empty finalize throws frameExtractionFailed and closes file safely.
        let writer2 = try StreamingGIFWriter(url: url2, plan: plan, totalSeconds: 0.4)
        defer { writer2.discard() }
        #expect(throws: ExportError.self) {
            try writer2.finalize()
        }
    }

    @Test("StreamingGIFWriter clears buffered payloads and rejects further appends on terminal write failure or cancellation")
    func streamingGIFWriterStopsAndClearsBuffersOnTerminalWriteFailure() async throws {
        final class FailingWriteCookie {
            var remainingHeaderWrites = 1
        }
        let cookie = FailingWriteCookie()
        let cookiePtr = Unmanaged.passRetained(cookie).toOpaque()

        guard let fp = funopen(
            cookiePtr,
            nil,
            { rawCookie, _, len -> Int32 in
                guard let rawCookie else { return -1 }
                let state = Unmanaged<FailingWriteCookie>.fromOpaque(rawCookie).takeUnretainedValue()
                if state.remainingHeaderWrites > 0 {
                    state.remainingHeaderWrites -= 1
                    return len
                }
                errno = ENOSPC
                return -1
            },
            nil,
            { rawCookie -> Int32 in
                if let rawCookie {
                    Unmanaged<FailingWriteCookie>.fromOpaque(rawCookie).release()
                }
                return 0
            }
        ) else {
            Unmanaged<FailingWriteCookie>.fromOpaque(cookiePtr).release()
            Issue.record("Failed to open funopen FILE*")
            return
        }

        let plan = GIFExportPlan.make(
            sourceSize: CGSize(width: 64, height: 64),
            quality: .web,
            totalSeconds: 1.0,
            maxFrames: 20
        )
        // Use unbuffered I/O (`bufferSize: 0`) so the very first frame write hits ENOSPC immediately.
        let writer = try StreamingGIFWriter(file: fp, plan: plan, totalSeconds: 1.0, bufferSize: 0)
        defer { writer.discard() }

        // Frame 0 + Frame 1 resolve frame 0's delay and trigger drainReadyFramesOnIOQueue -> ENOSPC.
        let f0 = try #require(writer.dequeueFrameBuffer())
        memset(f0.bytes, 10, f0.byteCount)
        #expect(writer.append(f0, at: 0.0))

        let f1 = try #require(writer.dequeueFrameBuffer())
        memset(f1.bytes, 90, f1.byteCount)
        #expect(writer.append(f1, at: 0.1))

        // Wait briefly for encode + ioQueue to observe ENOSPC and clear ready buffers.
        let deadline = ContinuousClock.now + .seconds(5)
        while !writer.hasWriteError && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(writer.hasWriteError, "Expected ioQueue write failure to set writeError")
        #expect(writer.bufferedPayloadCount == 0, "Expected readyPayloads to be cleared on write failure")
        #expect(writer.bufferedDelayCount == 0, "Expected readyDelays to be cleared on write failure")

        // Subsequent append (unique and duplicate) and appendPixelBuffer must immediately return false
        // without buffering additional frames.
        let f2 = try #require(writer.dequeueFrameBuffer())
        memset(f2.bytes, 180, f2.byteCount)
        #expect(writer.append(f2, at: 0.2) == false)

        let fDup = try #require(writer.dequeueFrameBuffer())
        memset(fDup.bytes, 90, fDup.byteCount)
        #expect(writer.append(fDup, at: 0.3) == false)

        var pbOpt: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_32BGRA,
            nil,
            &pbOpt
        )
        let pb = try #require(pbOpt)
        #expect(writer.appendPixelBuffer(pb, at: 0.4) == false)
        #expect(writer.bufferedPayloadCount == 0)
        #expect(writer.bufferedDelayCount == 0)

        do {
            try writer.finalize()
            Issue.record("Expected ExportError.gifCreationFailed from finalize after write error")
        } catch ExportError.gifCreationFailed {
            // Expected
        }

        // Cancelled / discarded writer also immediately returns false on append & appendPixelBuffer.
        let cancelURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-fastgif-reject-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: cancelURL) }
        let cancelledWriter = try StreamingGIFWriter(url: cancelURL, plan: plan, totalSeconds: 1.0)
        cancelledWriter.discard()
        let fAfterCancel = try #require(cancelledWriter.dequeueFrameBuffer())
        #expect(cancelledWriter.append(fAfterCancel, at: 0.0) == false)
        #expect(cancelledWriter.appendPixelBuffer(pb, at: 0.1) == false)
    }

    @Test("SinglePassMP4Pipeline exits promptly on immediate cancellation without continuation hang", .timeLimit(.minutes(1)))
    func singlePassMP4ImmediateCancellationDoesNotHang() async throws {
        let source = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 1.0)
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-cancel-race-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: dest)
        }

        // Repeatedly cancel immediately after launch to stress TranscodeJob.run cancellation interleaving.
        for _ in 0..<5 {
            let task = Task {
                try await SinglePassMP4Pipeline.export(
                    source: source,
                    trimRegions: [TrimRegion(startTime: 0.4, endTime: 0.6)],
                    quality: .web,
                    codec: .h264,
                    destination: dest,
                    progress: nil,
                    status: nil
                )
            }
            task.cancel()
            do {
                _ = try await task.value
            } catch ExportError.cancelled {
                // Expected
            } catch is CancellationError {
                // Acceptable
            }
        }
    }
}
