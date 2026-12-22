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
