import AVFoundation
import CapsoTestSupport
import CoreMedia
import Foundation
import ScreenCaptureKit
import Testing
@testable import RecordingKit

@Suite("RecordingKit Performance Benchmarks", .serialized)
struct RecordingKitPerformanceBenchmarks {
    private static func makeFloatAudioBuffer(frames: Int = 1024, channels: UInt32 = 2, planar: Bool = true) throws -> CMSampleBuffer {
        try makeAudioSampleBuffer(
            sampleRate: 48_000,
            channels: channels,
            frameCount: frames,
            pts: CMTime(value: 48_000, timescale: 48_000),
            value: { frame, ch in (ch == 0 && frame == frames / 2) ? 0.8 : 0.25 },
            interleaved: !planar
        )
    }

    private static func makeTimelineWith50Pauses() -> PauseTimeline {
        let timeline = PauseTimeline()
        for p in 0..<50 {
            let start = CMTime(value: Int64(p * 10 + 5), timescale: 1)
            let end = CMTime(value: Int64(p * 10 + 7), timescale: 1)
            timeline.pause(at: start)
            timeline.resume(at: end)
        }
        return timeline
    }

    @Test("Benchmark: PauseTimeline.adjustedTime & audioSegments (50 pauses, 50_000 frames)")
    func benchPauseTimelineMultiPause() {
        let timeline = Self.makeTimelineWith50Pauses()
        let iterations = 50_000
        var checksum: Int64 = 0
        let adjUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
            for i in 0..<iterations {
                let pts = CMTime(value: Int64(600 * 60 + i), timescale: 60)
                if let adj = timeline.adjustedTime(for: pts) {
                    checksum &+= adj.value
                }
            }
        }
        blackBox(checksum)
        #expect(checksum > 0)
        let adjNs = (adjUs * 1_000.0) / Double(iterations)

        var segChecksum = 0
        let dur = CMTime(value: 1024, timescale: 48_000)
        let segUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
            for i in 0..<iterations {
                let pts = CMTime(value: Int64(600 * 48_000 + i * 1024), timescale: 48_000)
                let segs = timeline.audioSegments(pts: pts, duration: dur, sampleCount: 1024)
                segChecksum &+= segs.count
            }
        }
        blackBox(segChecksum)
        #expect(segChecksum == iterations)
        let segNs = (segUs * 1_000.0) / Double(iterations)

        print(String(format: "[BENCH][RecordingKit] PauseTimeline (50 pauses): adjustedTime=%.1f ns/call, audioSegments=%.1f ns/call",
                     adjNs, segNs))
    }

    @Test("Benchmark: PauseTimeline.audioSegments (0 pauses, 100_000 audio buffers)")
    func benchPauseTimelineNoPause() {
        let timeline = PauseTimeline()
        let iterations = 100_000
        let dur = CMTime(value: 1024, timescale: 48_000)
        var segChecksum = 0
        let elapsedUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
            for i in 0..<iterations {
                let pts = CMTime(value: Int64(i * 1024), timescale: 48_000)
                let segs = timeline.audioSegments(pts: pts, duration: dur, sampleCount: 1024)
                segChecksum &+= segs.count
            }
        }
        blackBox(segChecksum)
        #expect(segChecksum == iterations)
        print(String(format: "[BENCH][RecordingKit] PauseTimeline.audioSegments (0 pauses): %.1f ns/call",
                     (elapsedUs * 1_000.0) / Double(iterations)))
    }

    @Test("Benchmark: AudioLevel.peakDecibels + AudioActivityMonitor.needsMicrophonePeak")
    func benchAudioLevelAndMonitor() throws {
        let buf = try Self.makeFloatAudioBuffer(frames: 1024, channels: 2, planar: true)
        let iterations = 20_000
        var peakSum: Float = 0
        let peakUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
            for _ in 0..<iterations {
                if let db = AudioLevel.peakDecibels(of: buf) {
                    peakSum += db
                }
            }
        }
        blackBox(peakSum)
        #expect(peakSum.isFinite && peakSum < 0)
        let peakNs = (peakUs * 1_000.0) / Double(iterations)

        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: false, at: Date())
        monitor.microphoneBuffer(peak: .measured(-12), at: Date())
        let checkIterations = 200_000
        var needCount = 0
        let checkUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
            for _ in 0..<checkIterations {
                if monitor.needsMicrophonePeak { needCount += 1 }
            }
        }
        blackBox(needCount)
        #expect(needCount == 0)
        let checkNs = (checkUs * 1_000.0) / Double(checkIterations)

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
        var checksum = 0
        let elapsedUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
            for _ in 0..<iterations {
                if let clean = RecordingWriter.createCleanAudioBuffer(buf, segment: seg, formatDesc: formatDesc, asbd: asbd) {
                    checksum &+= CMSampleBufferGetNumSamples(clean)
                }
            }
        }
        blackBox(checksum)
        #expect(checksum == iterations * 1024)
        print(String(format: "[BENCH][RecordingKit] createCleanAudioBuffer (1024 stereo planar): %.1f ns/call",
                     (elapsedUs * 1_000.0) / Double(iterations)))
    }

    @Test("Benchmark: StreamOutput.isCompleteVideoFrame vs bridged dictionary cast (100_000 frames)")
    func benchStreamOutputFrameStatusCheck() throws {
        let image = try makeBGRAPixelBuffer(width: 16, height: 16)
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
        var oldHits = 0
        let oldUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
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
        let newUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
            for _ in 0..<iterations {
                if StreamOutput.isCompleteVideoFrame(buf) {
                    newHits += 1
                }
            }
        }
        blackBox(oldHits)
        blackBox(newHits)
        #expect(oldHits == iterations)
        #expect(newHits == iterations)
        let oldNs = (oldUs * 1_000.0) / Double(iterations)
        let newNs = (newUs * 1_000.0) / Double(iterations)
        print(String(format: "[BENCH][RecordingKit] StreamOutput status check: bridged=%.1f ns/call, directCF=%.1f ns/call (%.1fx)",
                     oldNs, newNs, oldNs / max(newNs, 0.1)))
    }

    @Test("Benchmark: PauseTimeline.forEachAudioSegment (50 pauses, 50_000 audio buffers)")
    func benchPauseTimelineForEachAudioSegment() {
        let timeline = Self.makeTimelineWith50Pauses()
        let iterations = 50_000
        let dur = CMTime(value: 1024, timescale: 48_000)
        var totalSamples = 0
        let elapsedUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
            for i in 0..<iterations {
                let pts = CMTime(value: Int64(600 * 48_000 + i * 1024), timescale: 48_000)
                timeline.forEachAudioSegment(pts: pts, duration: dur, sampleCount: 1024) { seg in
                    totalSamples &+= seg.sampleRange.count
                }
            }
        }
        blackBox(totalSamples)
        #expect(totalSamples == iterations * 1024)
        print(String(format: "[BENCH][RecordingKit] PauseTimeline.forEachAudioSegment (50 pauses): %.1f ns/call",
                     (elapsedUs * 1_000.0) / Double(iterations)))
    }
}
