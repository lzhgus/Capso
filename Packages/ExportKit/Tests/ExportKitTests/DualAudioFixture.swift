import AVFoundation
import CoreMedia
import Foundation
import os

/// Builds short `.mov` fixtures that mirror Capso's real recording pipeline:
/// H.264 video + one or two AAC audio tracks in a QuickTime container.
enum DualAudioFixture {
    enum FixtureError: Error {
        case writerSetupFailed
        case pixelBufferCreateFailed
        case audioFormatCreateFailed
        case blockBufferCreateFailed
        case sampleBufferCreateFailed
        case writerFinishFailed(Error?)
    }

    static func make(audioTrackCount: Int = 2,
                     durationSeconds: Double = 0.5) async throws -> URL {
        precondition((1...2).contains(audioTrackCount))

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-fixture-\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let width = 160
        let height = 120
        let fps: Int32 = 30

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        videoInput.expectsMediaDataInRealTime = false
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

        let frameDuration = CMTime(value: 1, timescale: fps)
        let frameCount = max(1, Int(Double(fps) * durationSeconds))
        let audioFormat = try makeSilenceAudioFormat()
        let totalAudioFrames = Int(48_000.0 * durationSeconds)

        let slot = OSAllocatedUnfairLock<WriterState?>(initialState: nil)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let state = WriterState(
                    writer: writer,
                    videoInput: videoInput,
                    pbAdaptor: pbAdaptor,
                    width: width,
                    height: height,
                    frameDuration: frameDuration,
                    frameCount: frameCount,
                    audioInputs: audioInputs,
                    audioFormat: audioFormat,
                    totalAudioFrames: totalAudioFrames,
                    continuation: continuation
                )
                let alreadyCancelled = slot.withLock { current -> Bool in
                    if Task.isCancelled { return true }
                    current = state
                    return false
                }
                if alreadyCancelled {
                    state.cancel()
                } else {
                    state.start()
                }
            }
        } onCancel: {
            slot.withLock { current -> WriterState? in
                let s = current
                current = nil
                return s
            }?.cancel()
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw FixtureError.writerFinishFailed(writer.error)
        }
        return url
    }

    /// Drives video + all audio tracks via `requestMediaDataWhenReady(on:)` on
    /// a single serial queue so AVAssetWriter can interleave tracks without
    /// deadlocking or blocking Swift's cooperative thread pool.
    private final class WriterState: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.capso.exportkit.dualaudiofixture")
        let writer: AVAssetWriter
        let videoInput: AVAssetWriterInput
        let pbAdaptor: AVAssetWriterInputPixelBufferAdaptor
        let width: Int
        let height: Int
        let frameDuration: CMTime
        let frameCount: Int
        let audioInputs: [AVAssetWriterInput]
        let audioFormat: CMAudioFormatDescription
        let totalAudioFrames: Int
        let continuation: CheckedContinuation<Void, Error>

        var videoIndex = 0
        var videoDone = false
        var audioWritten: [Int]
        var audioDone: [Bool]
        var completed = false
        var statusObservation: NSKeyValueObservation?

        init(
            writer: AVAssetWriter,
            videoInput: AVAssetWriterInput,
            pbAdaptor: AVAssetWriterInputPixelBufferAdaptor,
            width: Int,
            height: Int,
            frameDuration: CMTime,
            frameCount: Int,
            audioInputs: [AVAssetWriterInput],
            audioFormat: CMAudioFormatDescription,
            totalAudioFrames: Int,
            continuation: CheckedContinuation<Void, Error>
        ) {
            self.writer = writer
            self.videoInput = videoInput
            self.pbAdaptor = pbAdaptor
            self.width = width
            self.height = height
            self.frameDuration = frameDuration
            self.frameCount = frameCount
            self.audioInputs = audioInputs
            self.audioFormat = audioFormat
            self.totalAudioFrames = totalAudioFrames
            self.continuation = continuation
            self.audioWritten = Array(repeating: 0, count: audioInputs.count)
            self.audioDone = Array(repeating: false, count: audioInputs.count)
        }

        deinit {
            statusObservation?.invalidate()
        }

        func start() {
            queue.async { [self] in
                guard !completed else { return }
                if writer.status != .writing {
                    fail(FixtureError.writerFinishFailed(writer.error))
                    return
                }
                statusObservation = writer.observe(\.status, options: [.new]) { [weak self] _, _ in
                    guard let self else { return }
                    self.queue.async { [self] in
                        guard !self.completed, self.writer.status != .writing else { return }
                        self.fail(FixtureError.writerFinishFailed(self.writer.error))
                    }
                }
                videoInput.requestMediaDataWhenReady(on: queue) { [self] in
                    guard !completed, !videoDone else { return }
                    while videoInput.isReadyForMoreMediaData {
                        guard writer.status == .writing else {
                            fail(FixtureError.writerFinishFailed(writer.error))
                            return
                        }
                        if videoIndex >= frameCount {
                            videoInput.markAsFinished()
                            videoDone = true
                            checkFinished()
                            return
                        }
                        do {
                            let pb = try DualAudioFixture.makeBlackPixelBuffer(width: width, height: height)
                            let pts = CMTimeMultiply(frameDuration, multiplier: Int32(videoIndex))
                            if !pbAdaptor.append(pb, withPresentationTime: pts) {
                                fail(FixtureError.writerFinishFailed(writer.error))
                                return
                            }
                            videoIndex += 1
                        } catch {
                            fail(error)
                            return
                        }
                    }
                }

                for trackIndex in audioInputs.indices {
                    audioInputs[trackIndex].requestMediaDataWhenReady(on: queue) { [self] in
                        guard !completed, !audioDone[trackIndex] else { return }
                        let input = audioInputs[trackIndex]
                        let chunkFrames = 1024
                        while input.isReadyForMoreMediaData {
                            guard writer.status == .writing else {
                                fail(FixtureError.writerFinishFailed(writer.error))
                                return
                            }
                            let written = audioWritten[trackIndex]
                            if written >= totalAudioFrames {
                                input.markAsFinished()
                                audioDone[trackIndex] = true
                                checkFinished()
                                return
                            }
                            let frames = min(chunkFrames, totalAudioFrames - written)
                            do {
                                let sample = try DualAudioFixture.makeSilenceSampleBuffer(
                                    format: audioFormat,
                                    startFrame: written,
                                    frameCount: frames
                                )
                                if !input.append(sample) {
                                    fail(FixtureError.sampleBufferCreateFailed)
                                    return
                                }
                                audioWritten[trackIndex] = written + frames
                            } catch {
                                fail(error)
                                return
                            }
                        }
                    }
                }
            }
        }

        func cancel() {
            queue.async { [self] in
                guard !completed else { return }
                completed = true
                statusObservation?.invalidate()
                statusObservation = nil
                if writer.status == .writing {
                    if !videoDone { videoInput.markAsFinished(); videoDone = true }
                    for i in audioInputs.indices where !audioDone[i] {
                        audioInputs[i].markAsFinished()
                        audioDone[i] = true
                    }
                }
                writer.cancelWriting()
                continuation.resume(throwing: CancellationError())
            }
        }

        private func fail(_ error: Error) {
            guard !completed else { return }
            completed = true
            statusObservation?.invalidate()
            statusObservation = nil
            if writer.status == .writing {
                if !videoDone {
                    videoInput.markAsFinished()
                    videoDone = true
                }
                for i in audioInputs.indices where !audioDone[i] {
                    audioInputs[i].markAsFinished()
                    audioDone[i] = true
                }
            }
            continuation.resume(throwing: error)
        }

        private func checkFinished() {
            guard !completed, videoDone, audioDone.allSatisfy({ $0 }) else { return }
            completed = true
            statusObservation?.invalidate()
            statusObservation = nil
            continuation.resume()
        }
    }

    // MARK: - Helpers

    private static func makeBlackPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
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
        memset(base, 0, bpr * height)
        return pb
    }

    private static func makeSilenceAudioFormat() throws -> CMAudioFormatDescription {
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
        return format
    }

    private static func makeSilenceSampleBuffer(
        format: CMAudioFormatDescription,
        startFrame: Int,
        frameCount: Int
    ) throws -> CMSampleBuffer {
        let sampleRate: Float64 = 48_000
        let bytesPerFrame = 8  // 2ch Float32 interleaved
        let dataSize = frameCount * bytesPerFrame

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
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: block,
                                   offsetIntoDestination: 0, dataLength: dataSize)

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: CMTime(value: CMTimeValue(startFrame),
                                          timescale: CMTimeScale(sampleRate)),
            decodeTimeStamp: .invalid
        )
        var sampleSize = bytesPerFrame
        var sample: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format,
            sampleCount: CMItemCount(frameCount),
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sample
        )
        guard sbStatus == noErr, let sample else {
            throw FixtureError.sampleBufferCreateFailed
        }
        return sample
    }
}
