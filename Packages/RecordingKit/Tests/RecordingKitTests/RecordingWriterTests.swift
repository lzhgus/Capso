import AVFoundation
import Foundation
import Testing
@testable import RecordingKit

@Suite("Recording writer", .serialized)
struct RecordingWriterTests {
    private final class FirstFrame: @unchecked Sendable {
        var times: [TimeInterval] = []
    }

    @Test("Consecutive microphone buffers produce a microphone track with Microphone title metadata")
    func microphoneOnly() async throws {
        let titles = try await checkRecording(
            config: RecordingConfig(
                target: .window(windowID: 0),
                profile: .init(format: .mp4, resolution: .original, fps: 30),
                captureSystemAudio: false,
                captureMicrophone: true,
                showCursor: true
            )
        )
        #expect(titles == [RecordingWriter.microphoneTrackTitle])
    }

    @Test("Camera-only microphone recording tags its single audio track as Microphone")
    func cameraOnlyMicrophoneMetadata() async throws {
        let titles = try await checkRecording(
            config: RecordingConfig(
                target: .cameraOnly(deviceID: "cam-meta-test"),
                profile: .init(format: .mp4, resolution: .original, fps: 30),
                captureSystemAudio: false,
                captureMicrophone: true,
                showCursor: false
            )
        )
        #expect(titles == [RecordingWriter.microphoneTrackTitle])
    }

    @Test("System audio before the first microphone buffer preserves both tracks with role metadata")
    func systemAudioFirst() async throws {
        let titles = try await checkRecording(
            config: RecordingConfig(
                target: .window(windowID: 0),
                profile: .init(format: .mp4, resolution: .original, fps: 30),
                captureSystemAudio: true,
                captureMicrophone: true,
                showCursor: true
            )
        )
        #expect(titles == [RecordingWriter.systemAudioTrackTitle, RecordingWriter.microphoneTrackTitle])
    }

    @MainActor
    private func checkRecording(config: RecordingConfig) async throws -> [String] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = RecordingWriter()
        try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
        writer.activate()
        writer.appendVideo(try makeVideoFrame())
        try #require(writer.hasWrittenFrames)

        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true
        ))
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        let framesPerBuffer = 1024
        let bufferDuration = CMTime(value: Int64(framesPerBuffer), timescale: 48_000)
        let silence = try CMBlockBuffer(length: framesPerBuffer * bytesPerFrame)
        try silence.fillDataBytes(with: 0)
        for index in 0..<6 {
            let timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 48_000),
                presentationTimeStamp: CMTimeMultiply(bufferDuration, multiplier: Int32(index)),
                decodeTimeStamp: .invalid
            )
            let sample = try CMSampleBuffer(
                dataBuffer: silence, formatDescription: format.formatDescription,
                numSamples: framesPerBuffer, sampleTimings: [timing], sampleSizes: [bytesPerFrame]
            )
            if config.captureSystemAudio { writer.appendSystemAudio(sample) }
            if config.captureMicrophone { writer.appendMicAudio(sample) }
            try await Task.sleep(for: .seconds(bufferDuration.seconds))
        }
        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let expectedCount = (config.captureSystemAudio ? 1 : 0) + (config.captureMicrophone ? 1 : 0)
        #expect(tracks.count == expectedCount)
        var titles: [String] = []
        for track in tracks {
            let range = try await track.load(.timeRange)
            #expect(range.duration > bufferDuration)
            let commonMetadata = try await track.load(.commonMetadata)
            let titleItems = AVMetadataItem.metadataItems(
                from: commonMetadata,
                filteredByIdentifier: .commonIdentifierTitle
            )
            let title = try await titleItems.first?.load(.stringValue)
            titles.append(try #require(title))
        }
        return titles
    }

    private func makeVideoFrame() throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        let result = CVPixelBufferCreate(nil, 160, 120, kCVPixelFormatType_32BGRA, nil, &buffer)
        try #require(result == kCVReturnSuccess)
        let image = try #require(buffer)
        try #require(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let pixels = try #require(CVPixelBufferGetBaseAddress(image))
        memset(pixels, 0, CVPixelBufferGetDataSize(image))
        return try CMSampleBuffer(
            imageBuffer: image, formatDescription: CMVideoFormatDescription(imageBuffer: image),
            sampleTiming: CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 5), presentationTimeStamp: .zero, decodeTimeStamp: .invalid
            )
        )
    }

    private func makeVideo(at pts: CMTime) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, 160, 120, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels
        )
        let image = try #require(pixels)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var buffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: image, formatDescription: try #require(format),
            sampleTiming: &timing, sampleBufferOut: &buffer
        )
        return try #require(buffer)
    }

    /// Stereo Float32 whose samples count up, with the right channel offset by 10 000.
    private func makeAudio(at pts: CMTime, frames: Int, planar: Bool) throws -> CMSampleBuffer {
        let layoutFlag = planar ? kAudioFormatFlagIsNonInterleaved : 0
        let bytesPerFrame: UInt32 = planar ? 4 : 8
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | layoutFlag,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format
        )
        let left = (0..<frames).map(Float.init), right = left.map { $0 + 10_000 }
        let samples = planar ? left + right : zip(left, right).flatMap { [$0, $1] }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: samples.count * 4, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: samples.count * 4,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        let data = try #require(block)
        CMBlockBufferReplaceDataBytes(with: samples, blockBuffer: data, offsetIntoDestination: 0, dataLength: samples.count * 4)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: pts, decodeTimeStamp: .invalid
        )
        var buffer: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: nil, dataBuffer: data, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &buffer
        )
        return try #require(buffer)
    }

    @Test("Cutting an audio buffer keeps both channels lined up", arguments: [true, false])
    func audioCut(planar: Bool) throws {
        let buffer = try makeAudio(at: .zero, frames: 10, planar: planar)
        let format = try #require(CMSampleBufferGetFormatDescription(buffer))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        let start = CMTime(value: 5, timescale: 1)

        let cut = try #require(RecordingWriter.createCleanAudioBuffer(
            buffer, segment: .init(sampleRange: 3..<6, presentationTime: start), formatDesc: format, asbd: asbd
        ))
        #expect(CMSampleBufferGetNumSamples(cut) == 3)
        #expect(CMSampleBufferGetPresentationTimeStamp(cut) == start)
        #expect(CMSampleBufferGetDuration(cut) == CMTime(value: 3, timescale: 48_000))

        var samples = [Float](repeating: 0, count: 6)
        let data = try #require(CMSampleBufferGetDataBuffer(cut))
        #expect(CMBlockBufferGetDataLength(data) == 24)
        CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: 24, destination: &samples)
        #expect(samples == (planar ? [3, 4, 5, 10_003, 10_004, 10_005] : [3, 10_003, 4, 10_004, 5, 10_005]))
    }

    @Test("A paused second is missing from video and both audio tracks of the file")
    func pausedRecording() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("writer_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let start = CMTime(value: 1_000 * 48_000, timescale: 48_000)
        func at(_ samples: Int) -> CMTime { start + CMTime(value: CMTimeValue(samples), timescale: 48_000) }

        let timeline = PauseTimeline()
        timeline.pause(at: at(48_100))
        timeline.resume(at: at(96_100))

        let firstFrame = FirstFrame()
        let writer = RecordingWriter()
        let config = RecordingConfig(
            target: .window(windowID: 1),
            profile: .init(format: .mp4, resolution: .original, fps: 30),
            captureSystemAudio: true,
            captureMicrophone: true,
            showCursor: true
        )
        try writer.setup(
            outputURL: url, config: config, videoWidth: 160, videoHeight: 120,
            pauseTimeline: timeline, onFirstVideoFrame: { firstFrame.times.append($0) }
        )
        writer.activate()

        // Audio from before the first frame must not start the file.
        writer.appendSystemAudio(try makeAudio(at: at(-1600), frames: 1600, planar: true))
        for frame in 0..<90 {
            let pts = at(frame * 1600)
            writer.appendVideo(try makeVideo(at: pts))
            writer.appendSystemAudio(try makeAudio(at: pts, frames: 1600, planar: true))
            writer.appendMicAudio(try makeAudio(at: pts, frames: 1600, planar: false))
            try await Task.sleep(for: .milliseconds(5))
        }
        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)
        #expect(firstFrame.times == [1000])

        let asset = AVURLAsset(url: url)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let videoDuration = try await video.load(.timeRange).duration.seconds
        #expect(abs(videoDuration - 2) < 0.1)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(audio.count == 2)
        for track in audio {
            let duration = try await track.load(.timeRange).duration.seconds
            #expect(abs(duration - 2) < 0.1)
        }
        #expect(try await titles(of: audio) == ["System Audio", "Microphone"])
    }

    private func titles(of tracks: [AVAssetTrack]) async throws -> [String?] {
        var titles: [String?] = []
        for track in tracks {
            titles.append(try await title(in: track.load(.commonMetadata)))
        }
        return titles
    }

    private func title(in metadata: [AVMetadataItem]) async throws -> String? {
        try await AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle)
            .first?.load(.stringValue)
    }

    @Test("Each audio source has its own track title", arguments: [
        (RecordingAudioTrackMetadata.systemAudio, "System Audio"),
        (.microphone, "Microphone"),
    ])
    func trackTitleMetadata(source: RecordingAudioTrackMetadata, expected: String) async throws {
        #expect(try await title(in: source.items) == expected)
    }

    @Test("AudioBlockBufferPool reuses backing blocks across sequential audio chunks and respects CoreMedia ownership lifetimes")
    func audioBlockBufferPoolReuseAndLifetimes() throws {
        let pool = RecordingWriter.AudioBlockBufferPool(maxSlotsPerBucket: 4, maxTotalPooledBytes: 64 * 1024)
        let source = try makeAudio(at: .zero, frames: 1024, planar: true)
        let format = try #require(CMSampleBufferGetFormatDescription(source))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        let seg = PauseTimeline.AudioSegment(sampleRange: 0..<1024, presentationTime: CMTime(value: 1, timescale: 1))

        // 1. Sequential creation & release hits the pool after the first miss.
        for _ in 0..<20 {
            autoreleasepool {
                let clean = RecordingWriter.createCleanAudioBuffer(source, segment: seg, formatDesc: format, asbd: asbd, pool: pool)
                #expect(clean != nil)
            }
        }
        let seqStats = pool.stats
        #expect(seqStats.misses == 1)
        #expect(seqStats.hits == 19)
        #expect(seqStats.inFlightCount == 0)
        #expect(seqStats.pooledCount == 1)

        // 2. Simultaneous retention hands out distinct backing pointers without aliasing, and recycles all on release.
        do {
            var retained: [CMSampleBuffer] = []
            var pointers = Set<UInt>()
            for i in 0..<6 {
                let pts = CMTime(value: Int64(i * 1024), timescale: 48_000)
                let clean = try #require(RecordingWriter.createCleanAudioBuffer(
                    source, presentationTimeStamp: pts, pool: pool
                ))
                let block = try #require(CMSampleBufferGetDataBuffer(clean))
                #expect(CMBlockBufferGetDataLength(block) == 1024 * 2 * 4)
                var lenAtOffset = 0
                var totalLen = 0
                var ptr: UnsafeMutablePointer<CChar>?
                #expect(CMBlockBufferGetDataPointer(
                    block, atOffset: 0, lengthAtOffsetOut: &lenAtOffset, totalLengthOut: &totalLen, dataPointerOut: &ptr
                ) == noErr)
                #expect(lenAtOffset == 8192)
                #expect(totalLen == 8192)
                if let ptr {
                    pointers.insert(UInt(bitPattern: ptr))
                } else {
                    Issue.record("Expected non-nil data pointer")
                }
                retained.append(clean)
            }
            #expect(pointers.count == 6)
            #expect(pool.stats.inFlightCount == 6)

            // Verify CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer succeeds with exact byte sizes.
            var ablSize = 0
            CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                retained[0], bufferListSizeNeededOut: &ablSize, bufferListOut: nil,
                bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                flags: 0, blockBufferOut: nil
            )
            let rawABL = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { rawABL.deallocate() }
            var retainedBlock: CMBlockBuffer?
            let ablStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                retained[0], bufferListSizeNeededOut: nil,
                bufferListOut: rawABL.assumingMemoryBound(to: AudioBufferList.self),
                bufferListSize: ablSize, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                flags: 0, blockBufferOut: &retainedBlock
            )
            #expect(ablStatus == noErr)
            #expect(retainedBlock != nil)
            let ablPtr = UnsafeMutableAudioBufferListPointer(rawABL.assumingMemoryBound(to: AudioBufferList.self))
            #expect(ablPtr.count == 2)
            #expect(ablPtr[0].mDataByteSize == 4096)
            #expect(ablPtr[1].mDataByteSize == 4096)
            retainedBlock = nil
            retained.removeAll()
        }
        // Bounded cap: 6 buffers were freed, maxSlotsPerBucket == 4 so at most 4 remain pooled.
        #expect(pool.stats.inFlightCount == 0)
        #expect(pool.stats.pooledCount == 4)

        // 3. Oversized allocation (> 64 KB) bypasses pool and frees cleanly on deallocation.
        do {
            let big = try #require(pool.makeBlockBuffer(dataLength: 80_000))
            #expect(CMBlockBufferGetDataLength(big.blockBuffer) == 80_000)
            #expect(pool.stats.inFlightCount == 1)
            #expect(pool.stats.oversizedCount == 1)
        }
        #expect(pool.stats.inFlightCount == 0)
        #expect(pool.stats.pooledCount == 4)

        // 4. Pool outlives caller reference when a CMSampleBuffer is still alive (no use-after-free),
        //    and deallocates cleanly with zero retain cycle once the final buffer is released.
        final class DeinitFlag: @unchecked Sendable { var called = false }
        let coreDeinitFlag = DeinitFlag()
        var orphanSample: CMSampleBuffer?
        do {
            let ephemeralPool = RecordingWriter.AudioBlockBufferPool(
                maxSlotsPerBucket: 2,
                onCoreDeinitForTesting: { coreDeinitFlag.called = true }
            )
            orphanSample = RecordingWriter.createCleanAudioBuffer(
                source, segment: .init(sampleRange: 10..<20, presentationTime: .zero),
                formatDesc: format, asbd: asbd, pool: ephemeralPool
            )
        }
        #expect(!coreDeinitFlag.called)
        do {
            let orphan = try #require(orphanSample)
            let orphanBlock = try #require(CMSampleBufferGetDataBuffer(orphan))
            #expect(CMBlockBufferGetDataLength(orphanBlock) == 80)
            var checkSamples = [Float](repeating: -1, count: 20)
            #expect(CMBlockBufferCopyDataBytes(orphanBlock, atOffset: 0, dataLength: 80, destination: &checkSamples) == noErr)
            #expect(checkSamples[0] == 10)
            #expect(checkSamples[10] == 10_010)
        }
        orphanSample = nil
        #expect(coreDeinitFlag.called)

        // 5. Direct CFAllocatorAllocate on bucket deallocator returns nil without touching inFlightCount.
        let directAlloc = CFAllocatorAllocate(pool.bucketAllocatorsForTesting[0], 123, 0)
        #expect(directAlloc == nil)
        #expect(pool.stats.inFlightCount == 0)

        pool.drain()
        #expect(pool.stats.pooledCount == 0)
        #expect(pool.stats.pooledBytes == 0)
    }

    @Test("AudioBlockBufferPool handles concurrent multi-thread acquire and release without races or leaks")
    func audioBlockBufferPoolConcurrentStress() async throws {
        let pool = RecordingWriter.AudioBlockBufferPool(maxSlotsPerBucket: 8, maxTotalPooledBytes: 256 * 1024)
        let source = try makeAudio(at: .zero, frames: 512, planar: false)
        let format = try #require(CMSampleBufferGetFormatDescription(source))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        let seg = PauseTimeline.AudioSegment(sampleRange: 0..<512, presentationTime: .zero)

        nonisolated(unsafe) let sharedSource = source
        let sharedFormat = format
        await withTaskGroup(of: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    var ok = 0
                    for _ in 0..<100 {
                        if let buf = RecordingWriter.createCleanAudioBuffer(
                            sharedSource, segment: seg, formatDesc: sharedFormat, asbd: asbd, pool: pool
                        ), CMSampleBufferGetNumSamples(buf) == 512 {
                            ok += 1
                        }
                    }
                    return ok
                }
            }
            var total = 0
            for await c in group { total += c }
            #expect(total == 800)
        }
        #expect(pool.stats.inFlightCount == 0)
        #expect(pool.stats.hits > 0)
        #expect(pool.stats.pooledCount <= 8)
    }
}
