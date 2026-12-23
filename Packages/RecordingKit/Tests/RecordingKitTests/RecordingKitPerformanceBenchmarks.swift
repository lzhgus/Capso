import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import Testing
@testable import RecordingKit

@Suite("RecordingKit Performance Benchmarks", .serialized)
struct RecordingKitPerformanceBenchmarks {
    private static func makeFloatAudioBuffer(frames: Int = 1024, channels: UInt32 = 2, planar: Bool = true) throws -> CMSampleBuffer {
        let layoutFlag: AudioFormatFlags = planar ? kAudioFormatFlagIsNonInterleaved : 0
        let bytesPerFrame: UInt32 = planar ? 4 : (4 * channels)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | layoutFlag,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format
        )
        let totalFloats = frames * Int(channels)
        var samples = [Float](repeating: 0.25, count: totalFloats)
        samples[frames / 2] = 0.8
        let byteLen = totalFloats * 4
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: byteLen,
            blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: byteLen,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        let data = try #require(block)
        _ = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: data, offsetIntoDestination: 0, dataLength: byteLen)
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: CMTime(value: 48_000, timescale: 48_000),
            decodeTimeStamp: .invalid
        )
        var buffer: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: nil, dataBuffer: data, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format,
            sampleCount: frames,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &buffer
        )
        return try #require(buffer)
    }

    @Test("Benchmark: PauseTimeline.adjustedTime & audioSegments (50 pauses, 50_000 frames)")
    func benchPauseTimelineMultiPause() {
        let timeline = PauseTimeline()
        for p in 0..<50 {
            let start = CMTime(value: Int64(p * 10 + 5), timescale: 1)
            let end = CMTime(value: Int64(p * 10 + 7), timescale: 1)
            timeline.pause(at: start)
            timeline.resume(at: end)
        }

        let iterations = 50_000
        let clock = ContinuousClock()
        var checksum: Int64 = 0
        let elapsedAdj = clock.measure {
            for i in 0..<iterations {
                let pts = CMTime(value: Int64(600 * 60 + i), timescale: 60)
                if let adj = timeline.adjustedTime(for: pts) {
                    checksum &+= adj.value
                }
            }
        }
        #expect(checksum > 0)
        let adjNs = (Double(elapsedAdj.components.seconds) * 1e9
            + Double(elapsedAdj.components.attoseconds) / 1e9) / Double(iterations)

        var segChecksum = 0
        let dur = CMTime(value: 1024, timescale: 48_000)
        let elapsedSeg = clock.measure {
            for i in 0..<iterations {
                let pts = CMTime(value: Int64(600 * 48_000 + i * 1024), timescale: 48_000)
                let segs = timeline.audioSegments(pts: pts, duration: dur, sampleCount: 1024)
                segChecksum &+= segs.count
            }
        }
        #expect(segChecksum == iterations)
        let segNs = (Double(elapsedSeg.components.seconds) * 1e9
            + Double(elapsedSeg.components.attoseconds) / 1e9) / Double(iterations)

        print(String(format: "[BENCH][RecordingKit] PauseTimeline (50 pauses): adjustedTime=%.1f ns/call, audioSegments=%.1f ns/call",
                     adjNs, segNs))
    }

    @Test("Benchmark: PauseTimeline.audioSegments (0 pauses, 100_000 audio buffers)")
    func benchPauseTimelineNoPause() {
        let timeline = PauseTimeline()
        let iterations = 100_000
        let dur = CMTime(value: 1024, timescale: 48_000)
        let clock = ContinuousClock()
        var segChecksum = 0
        let elapsed = clock.measure {
            for i in 0..<iterations {
                let pts = CMTime(value: Int64(i * 1024), timescale: 48_000)
                let segs = timeline.audioSegments(pts: pts, duration: dur, sampleCount: 1024)
                segChecksum &+= segs.count
            }
        }
        #expect(segChecksum == iterations)
        let ns = (Double(elapsed.components.seconds) * 1e9
            + Double(elapsed.components.attoseconds) / 1e9) / Double(iterations)
        print(String(format: "[BENCH][RecordingKit] PauseTimeline.audioSegments (0 pauses): %.1f ns/call", ns))
    }

    @Test("Benchmark: AudioLevel.peakDecibels + AudioActivityMonitor.needsMicrophonePeak")
    func benchAudioLevelAndMonitor() throws {
        let buf = try Self.makeFloatAudioBuffer(frames: 1024, channels: 2, planar: true)
        let iterations = 20_000
        let clock = ContinuousClock()
        var peakSum: Float = 0
        let elapsedPeak = clock.measure {
            for _ in 0..<iterations {
                if let db = AudioLevel.peakDecibels(of: buf) {
                    peakSum += db
                }
            }
        }
        #expect(peakSum.isFinite && peakSum < 0)
        let peakNs = (Double(elapsedPeak.components.seconds) * 1e9
            + Double(elapsedPeak.components.attoseconds) / 1e9) / Double(iterations)

        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: false, at: Date())
        monitor.microphoneBuffer(peak: .measured(-12), at: Date())
        let checkIterations = 200_000
        var needCount = 0
        let elapsedCheck = clock.measure {
            for _ in 0..<checkIterations {
                if monitor.needsMicrophonePeak { needCount += 1 }
            }
        }
        #expect(needCount == 0)
        let checkNs = (Double(elapsedCheck.components.seconds) * 1e9
            + Double(elapsedCheck.components.attoseconds) / 1e9) / Double(checkIterations)

        print(String(format: "[BENCH][RecordingKit] AudioLevel.peakDecibels=%.1f ns/call, needsMicrophonePeak=%.1f ns/call",
                     peakNs, checkNs))
    }

    @Test("Benchmark: RecordingWriter.createCleanAudioBuffer (48kHz stereo planar 1024 samples)")
    func benchCreateCleanAudioBuffer() throws {
        let buf = try Self.makeFloatAudioBuffer(frames: 1024, channels: 2, planar: true)
        let formatDesc = try #require(CMSampleBufferGetFormatDescription(buf))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)).pointee
        let seg = PauseTimeline.AudioSegment(sampleRange: 0..<1024, presentationTime: CMTime(value: 1, timescale: 1))

        let iterations = 10_000
        let clock = ContinuousClock()
        var checksum = 0
        let elapsed = clock.measure {
            for _ in 0..<iterations {
                if let clean = RecordingWriter.createCleanAudioBuffer(buf, segment: seg, formatDesc: formatDesc, asbd: asbd) {
                    checksum &+= CMSampleBufferGetNumSamples(clean)
                }
            }
        }
        #expect(checksum == iterations * 1024)
        let ns = (Double(elapsed.components.seconds) * 1e9
            + Double(elapsed.components.attoseconds) / 1e9) / Double(iterations)
        print(String(format: "[BENCH][RecordingKit] createCleanAudioBuffer (1024 stereo planar): %.1f ns/call", ns))
    }

    @Test("Benchmark: Phase 3 AudioBlockBufferPool vs unpooled malloc/free CMBlockBuffer (8KB, 16KB & 32KB 48kHz audio chunks)")
    func benchAudioBlockBufferPoolBeforeVsAfter() throws {
        for frames in [1024, 2048, 4096] {
            let buf = try Self.makeFloatAudioBuffer(frames: frames, channels: 2, planar: true)
            let formatDesc = try #require(CMSampleBufferGetFormatDescription(buf))
            let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)).pointee
            let seg = PauseTimeline.AudioSegment(sampleRange: 0..<frames, presentationTime: CMTime(value: 1, timescale: 1))
            let sourceBlock = try #require(CMSampleBufferGetDataBuffer(buf))
            let totalCopyBytes = frames * 2 * 4

            // Helper reproducing the exact BEFORE implementation (per-chunk CMBlockBufferCreateWithMemoryBlock malloc/free).
            func unpooledCreateCleanAudioBuffer() -> CMSampleBuffer? {
                var block: CMBlockBuffer?
                guard CMBlockBufferCreateWithMemoryBlock(
                    allocator: nil, memoryBlock: nil, blockLength: totalCopyBytes,
                    blockAllocator: nil, customBlockSource: nil,
                    offsetToData: 0, dataLength: totalCopyBytes,
                    flags: kCMBlockBufferAssureMemoryNowFlag,
                    blockBufferOut: &block
                ) == noErr, let block else { return nil }

                var destination: UnsafeMutablePointer<CChar>?
                guard CMBlockBufferGetDataPointer(
                    block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &destination
                ) == noErr, let destination else { return nil }

                var srcLen = 0
                var srcPtr: UnsafeMutablePointer<CChar>?
                if CMBlockBufferGetDataPointer(
                    sourceBlock, atOffset: 0, lengthAtOffsetOut: &srcLen, totalLengthOut: nil, dataPointerOut: &srcPtr
                ) == noErr, let srcPtr, srcLen >= totalCopyBytes {
                    memcpy(destination, srcPtr, totalCopyBytes)
                } else {
                    guard CMBlockBufferCopyDataBytes(sourceBlock, atOffset: 0, dataLength: totalCopyBytes, destination: destination) == noErr else { return nil }
                }

                var timing = CMSampleTimingInfo(
                    duration: CMTime(value: 1, timescale: 48_000),
                    presentationTimeStamp: seg.presentationTime,
                    decodeTimeStamp: .invalid
                )
                var result: CMSampleBuffer?
                guard CMSampleBufferCreate(
                    allocator: nil, dataBuffer: block, dataReady: true,
                    makeDataReadyCallback: nil, refcon: nil,
                    formatDescription: formatDesc,
                    sampleCount: frames,
                    sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                    sampleSizeEntryCount: 0, sampleSizeArray: nil,
                    sampleBufferOut: &result
                ) == noErr else { return nil }
                return result
            }

            let pool = RecordingWriter.AudioBlockBufferPool(maxSlotsPerBucket: 16)
            // Warmup 1 buffer so pool has 1 resident slot (steady state during recording).
            _ = RecordingWriter.createCleanAudioBuffer(buf, segment: seg, formatDesc: formatDesc, asbd: asbd, pool: pool)
            _ = unpooledCreateCleanAudioBuffer()

            let iterations = 10_000
            let clock = ContinuousClock()
            var beforeSum = 0
            let beforeElapsed = clock.measure {
                for _ in 0..<iterations {
                    if let clean = unpooledCreateCleanAudioBuffer() {
                        beforeSum &+= CMSampleBufferGetNumSamples(clean)
                    }
                }
            }
            var afterSum = 0
            let afterElapsed = clock.measure {
                for _ in 0..<iterations {
                    if let clean = RecordingWriter.createCleanAudioBuffer(buf, segment: seg, formatDesc: formatDesc, asbd: asbd, pool: pool) {
                        afterSum &+= CMSampleBufferGetNumSamples(clean)
                    }
                }
            }
            #expect(beforeSum == iterations * frames)
            #expect(afterSum == iterations * frames)
            let stats = pool.stats
            #expect(stats.inFlightCount == 0)
            #expect(stats.misses == 1)
            #expect(stats.hits == iterations)

            let beforeNs = (Double(beforeElapsed.components.seconds) * 1e9 + Double(beforeElapsed.components.attoseconds) / 1e9) / Double(iterations)
            let afterNs = (Double(afterElapsed.components.seconds) * 1e9 + Double(afterElapsed.components.attoseconds) / 1e9) / Double(iterations)
            print(String(
                format: "[BENCH][RecordingKit][P3] createCleanAudioBuffer (%d stereo planar, %dB, 1-in-flight): BEFORE(malloc/free)=%.1f ns/call | AFTER(Pool)=%.1f ns/call | speedup=%.2fx (allocs: %d -> %d)",
                frames, totalCopyBytes, beforeNs, afterNs, beforeNs / max(afterNs, 0.1), iterations, stats.misses
            ))

            // Realistic queued AAC pipeline (8 buffers in flight simultaneously before recycling)
            let queueDepth = 8
            let queuedPool = RecordingWriter.AudioBlockBufferPool(maxSlotsPerBucket: 16, maxTotalPooledBytes: 1024 * 1024)
            // Warmup queueDepth slots
            do {
                var warm: [CMSampleBuffer] = []
                for _ in 0..<queueDepth {
                    if let c = RecordingWriter.createCleanAudioBuffer(buf, segment: seg, formatDesc: formatDesc, asbd: asbd, pool: queuedPool) {
                        warm.append(c)
                    }
                }
                warm.removeAll()
            }

            let batches = 1_250 // 10,000 total buffers in batches of 8
            var ringBefore = [CMSampleBuffer?](repeating: nil, count: queueDepth)
            var beforeQSum = 0
            let beforeQElapsed = clock.measure {
                for b in 0..<batches {
                    for s in 0..<queueDepth {
                        ringBefore[s] = nil
                        let clean = unpooledCreateCleanAudioBuffer()
                        ringBefore[s] = clean
                        if let clean { beforeQSum &+= CMSampleBufferGetNumSamples(clean) }
                    }
                    if b == batches - 1 { ringBefore = [CMSampleBuffer?](repeating: nil, count: queueDepth) }
                }
            }
            var ringAfter = [CMSampleBuffer?](repeating: nil, count: queueDepth)
            var afterQSum = 0
            let afterQElapsed = clock.measure {
                for b in 0..<batches {
                    for s in 0..<queueDepth {
                        ringAfter[s] = nil
                        let clean = RecordingWriter.createCleanAudioBuffer(buf, segment: seg, formatDesc: formatDesc, asbd: asbd, pool: queuedPool)
                        ringAfter[s] = clean
                        if let clean { afterQSum &+= CMSampleBufferGetNumSamples(clean) }
                    }
                    if b == batches - 1 { ringAfter = [CMSampleBuffer?](repeating: nil, count: queueDepth) }
                }
            }
            let totalQueued = batches * queueDepth
            #expect(beforeQSum == totalQueued * frames)
            #expect(afterQSum == totalQueued * frames)
            #expect(queuedPool.stats.inFlightCount == 0)
            #expect(queuedPool.stats.misses == queueDepth)
            let beforeQNs = (Double(beforeQElapsed.components.seconds) * 1e9 + Double(beforeQElapsed.components.attoseconds) / 1e9) / Double(totalQueued)
            let afterQNs = (Double(afterQElapsed.components.seconds) * 1e9 + Double(afterQElapsed.components.attoseconds) / 1e9) / Double(totalQueued)
            print(String(
                format: "[BENCH][RecordingKit][P3] createCleanAudioBuffer (%d stereo planar, %dB, 8-in-flight): BEFORE(malloc/free)=%.1f ns/call | AFTER(Pool)=%.1f ns/call | speedup=%.2fx (allocs: %d -> %d)",
                frames, totalCopyBytes, beforeQNs, afterQNs, beforeQNs / max(afterQNs, 0.1), totalQueued, queuedPool.stats.misses
            ))
        }
    }

    @Test("Benchmark: StreamOutput.isCompleteVideoFrame vs bridged dictionary cast (100_000 frames)")
    func benchStreamOutputFrameStatusCheck() throws {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &pb)
        let image = try #require(pb)
        var fmt: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &fmt)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: image, formatDescription: try #require(fmt),
            sampleTiming: &timing, sampleBufferOut: &sample
        )
        let buf = try #require(sample)
        // Populate realistic SCStream sample attachment dictionary (status + scale + rects + displayTime).
        let attachments = try #require(CMSampleBufferGetSampleAttachmentsArray(buf, createIfNecessary: true))
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        let setVal: (SCStreamFrameInfo, AnyObject) -> Void = { key, value in
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(key.rawValue as CFString).toOpaque(),
                Unmanaged.passUnretained(value).toOpaque()
            )
        }
        setVal(.status, NSNumber(value: SCFrameStatus.complete.rawValue))
        setVal(.scaleFactor, NSNumber(value: 2.0))
        setVal(.displayTime, NSNumber(value: 123456789))
        setVal(.contentScale, NSNumber(value: 2.0))
        setVal(.contentRect, CGRect(x: 0, y: 0, width: 1920, height: 1080).dictionaryRepresentation)

        let iterations = 100_000
        let clock = ContinuousClock()
        var oldHits = 0
        let oldElapsed = clock.measure {
            for _ in 0..<iterations {
                if let att = CMSampleBufferGetSampleAttachmentsArray(buf, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                   let sv = att.first?[.status] as? Int,
                   let st = SCFrameStatus(rawValue: sv), st == .complete {
                    oldHits += 1
                }
            }
        }
        var newHits = 0
        let newElapsed = clock.measure {
            for _ in 0..<iterations {
                if StreamOutput.isCompleteVideoFrame(buf) {
                    newHits += 1
                }
            }
        }
        #expect(oldHits == iterations)
        #expect(newHits == iterations)
        let oldNs = (Double(oldElapsed.components.seconds) * 1e9 + Double(oldElapsed.components.attoseconds) / 1e9) / Double(iterations)
        let newNs = (Double(newElapsed.components.seconds) * 1e9 + Double(newElapsed.components.attoseconds) / 1e9) / Double(iterations)
        print(String(format: "[BENCH][RecordingKit] StreamOutput status check: bridged=%.1f ns/call, directCF=%.1f ns/call (%.1fx)",
                     oldNs, newNs, oldNs / max(newNs, 0.1)))
    }

    @Test("Benchmark: PauseTimeline.forEachAudioSegment (50 pauses, 50_000 audio buffers)")
    func benchPauseTimelineForEachAudioSegment() {
        let timeline = PauseTimeline()
        for p in 0..<50 {
            timeline.pause(at: CMTime(value: Int64(p * 10 + 5), timescale: 1))
            timeline.resume(at: CMTime(value: Int64(p * 10 + 7), timescale: 1))
        }
        let iterations = 50_000
        let dur = CMTime(value: 1024, timescale: 48_000)
        let clock = ContinuousClock()
        var totalSamples = 0
        let elapsed = clock.measure {
            for i in 0..<iterations {
                let pts = CMTime(value: Int64(600 * 48_000 + i * 1024), timescale: 48_000)
                timeline.forEachAudioSegment(pts: pts, duration: dur, sampleCount: 1024) { seg in
                    totalSamples &+= seg.sampleRange.count
                }
            }
        }
        #expect(totalSamples == iterations * 1024)
        let ns = (Double(elapsed.components.seconds) * 1e9 + Double(elapsed.components.attoseconds) / 1e9) / Double(iterations)
        print(String(format: "[BENCH][RecordingKit] PauseTimeline.forEachAudioSegment (50 pauses): %.1f ns/call", ns))
    }
}
