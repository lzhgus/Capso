import AVFoundation
import CoreMedia
import Foundation

/// Builds short `.mov` fixtures that mirror Capso's real recording pipeline:
/// H.264 video + up to two AAC audio tracks in a QuickTime container.
enum DualAudioFixture {
    enum FixtureError: Error {
        case writerSetupFailed
        case pixelBufferCreateFailed
        case audioFormatCreateFailed
        case blockBufferCreateFailed
        case sampleBufferCreateFailed
        case writerFinishFailed(Error?)
    }

    /// - Parameters:
    ///   - frameTimes: Presentation times; defaults to an even 30 fps. Sparse times mimic
    ///     a static screen, where the recorder only writes frames that changed.
    ///   - audioRange: The part of the recording covered by audio; defaults to all of it.
    ///   - audioRanges: Like `audioRange`, but one per track.
    ///   - color: Solid frame colour (RGB, 0–1) at a given time.
    ///   - audio: Sample value (-1...1) for a track index at a given time; silent by default.
    static func make(audioTrackCount: Int = 2,
                     durationSeconds: Double = 0.5,
                     width: Int = 160,
                     height: Int = 120,
                     transform: CGAffineTransform = .identity,
                     frameTimes: [Double]? = nil,
                     audioRange: ClosedRange<Double>? = nil,
                     audioRanges: [ClosedRange<Double>]? = nil,
                     maxKeyFrameInterval: Int? = nil,
                     interruptedMovie: URL? = nil,
                     centerStripe: Bool = false,
                     color: @escaping (Double) -> (r: Double, g: Double, b: Double) = { _ in (0, 0, 0) },
                     audio: (Int, Double) -> Float = { _, _ in 0 }) async throws -> URL {
        precondition((0...2).contains(audioTrackCount))

        let url = interruptedMovie ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-fixture-\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        if interruptedMovie != nil {
            writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        }
        let fps: Int32 = 30

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        if let maxKeyFrameInterval {
            videoSettings[AVVideoCompressionPropertiesKey] = [AVVideoMaxKeyFrameIntervalKey: maxKeyFrameInterval]
        }
        if interruptedMovie != nil {
            videoSettings[AVVideoCompressionPropertiesKey] = [
                AVVideoMaxKeyFrameIntervalKey: 60, AVVideoAllowFrameReorderingKey: false
            ]
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = transform
        guard writer.canAdd(videoInput) else { throw FixtureError.writerSetupFailed }
        writer.add(videoInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        var audioInputs: [AVAssetWriterInput] = []
        for _ in 0..<audioTrackCount {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw FixtureError.writerSetupFailed }
            writer.add(input)
            audioInputs.append(input)
        }

        let pbAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        guard writer.startWriting() else { throw FixtureError.writerSetupFailed }
        writer.startSession(atSourceTime: .zero)

        let frameCount = max(1, Int(Double(fps) * durationSeconds))
        let times = frameTimes?.map { CMTime(seconds: $0, preferredTimescale: 600) }
            ?? (0..<frameCount).map { CMTime(value: CMTimeValue($0), timescale: fps) }

        // Feed every track in turn: a writer stalls one that runs too far ahead of the others.
        typealias Append = () throws -> Bool
        var lanes: [(input: AVAssetWriterInput, pending: ArraySlice<Append>)] = []
        lanes.append((videoInput, times.map { pts in
            {
                let pb = try makePixelBuffer(width: width, height: height, centerStripe: centerStripe, color: color(pts.seconds))
                return pbAdaptor.append(pb, withPresentationTime: pts)
            }
        }[...]))
        for (track, input) in audioInputs.enumerated() {
            let samples = try makeAudio(range: audioRanges?[track] ?? audioRange ?? 0...durationSeconds) { audio(track, $0) }
            lanes.append((input, samples.map { sample in { input.append(sample) } }[...]))
        }
        while !lanes.isEmpty {
            var idle = true
            for index in lanes.indices.reversed() where lanes[index].input.isReadyForMoreMediaData {
                idle = false
                if let append = lanes[index].pending.popFirst() {
                    guard try append() else { throw FixtureError.writerFinishFailed(writer.error) }
                } else {
                    if interruptedMovie == nil { lanes[index].input.markAsFinished() }
                    lanes.remove(at: index)
                }
            }
            if idle {
                guard writer.status == .writing else { throw FixtureError.writerFinishFailed(writer.error) }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        // In the exit test all three inputs are still open when the process dies.
        if interruptedMovie != nil {
            // Wait for delivery if Darwin returns from raise before killing the child.
            raise(SIGKILL)
            try await Task.sleep(for: .seconds(2))
            throw FixtureError.writerFinishFailed(nil)
        }
        writer.endSession(atSourceTime: CMTime(seconds: durationSeconds, preferredTimescale: 600))

        // Blocking here instead would starve the cooperative pool when tests run in parallel.
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw FixtureError.writerFinishFailed(writer.error)
        }
        return url
    }

    // MARK: - Helpers

    private static func makePixelBuffer(
        width: Int, height: Int, centerStripe: Bool, color: (r: Double, g: Double, b: Double)
    ) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true,
             kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &pb)
        guard status == kCVReturnSuccess, let pb else {
            throw FixtureError.pixelBufferCreateFailed
        }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = CVPixelBufferGetBaseAddress(pb)!
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let bgra = [color.b, color.g, color.r, 1].map { UInt8($0 * 255) }
        for row in 0..<height {
            memset_pattern4(base + row * bpr, bgra, width * 4)
            if centerStripe && width >= 8 {
                memset(base + row * bpr + (width / 2 - 4) * 4, 255, 8 * 4)
            }
        }
        return pb
    }

    private static func makeAudio(
        range: ClosedRange<Double>, value: (Double) -> Float
    ) throws -> [CMSampleBuffer] {
        let sampleRate: Float64 = 48_000
        let channels: UInt32 = 2
        let bytesPerFrame: UInt32 = 4 * channels  // Float32 interleaved

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        let formatStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &format
        )
        guard formatStatus == noErr, let format else {
            throw FixtureError.audioFormatCreateFailed
        }

        let firstFrame = Int(sampleRate * range.lowerBound)
        let totalFrames = Int(sampleRate * range.upperBound) - firstFrame
        let chunkFrames = 1024
        var written = 0
        var samples: [CMSampleBuffer] = []
        while written < totalFrames {
            let frames = min(chunkFrames, totalFrames - written)
            let dataSize = frames * Int(bytesPerFrame)

            var block: CMBlockBuffer?
            let blockStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil, blockLength: dataSize,
                blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: dataSize,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &block
            )
            guard blockStatus == kCMBlockBufferNoErr, let block else {
                throw FixtureError.blockBufferCreateFailed
            }
            let pcm = (0..<frames).flatMap { frame -> [Float] in
                let sample = value(Double(firstFrame + written + frame) / sampleRate)
                return [sample, sample]
            }
            guard CMBlockBufferReplaceDataBytes(
                with: pcm, blockBuffer: block, offsetIntoDestination: 0, dataLength: dataSize
            ) == kCMBlockBufferNoErr else {
                throw FixtureError.blockBufferCreateFailed
            }

            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                presentationTimeStamp: CMTime(value: CMTimeValue(firstFrame + written),
                                              timescale: CMTimeScale(sampleRate)),
                decodeTimeStamp: .invalid
            )
            var sampleSize = Int(bytesPerFrame)
            var sample: CMSampleBuffer?
            let sbStatus = CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: block, dataReady: true,
                makeDataReadyCallback: nil, refcon: nil,
                formatDescription: format,
                sampleCount: CMItemCount(frames),
                sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                sampleBufferOut: &sample
            )
            guard sbStatus == noErr, let sample else {
                throw FixtureError.sampleBufferCreateFailed
            }

            samples.append(sample)
            written += frames
        }
        return samples
    }
}
