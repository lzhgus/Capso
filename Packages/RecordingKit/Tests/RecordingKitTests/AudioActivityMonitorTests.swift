import Testing
import CoreMedia
import Foundation
@testable import RecordingKit

@Suite("Audio activity monitor")
struct AudioActivityMonitorTests {
    private let t0 = Date(timeIntervalSinceReferenceDate: 0)

    private func feed(_ monitor: AudioActivityMonitor, mic decibels: Float?, from start: TimeInterval, to end: TimeInterval) {
        let sample: AudioActivityMonitor.MicrophonePeakSample = decibels.map { .measured($0) } ?? .unknownFormat
        for t in stride(from: start, to: end, by: 0.02) {
            monitor.microphoneBuffer(peak: sample, at: t0 + t)
        }
    }

    @Test("A speaking microphone raises nothing")
    func audibleMicrophone() {
        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: false, at: t0)
        feed(monitor, mic: -90, from: 0, to: 3)
        feed(monitor, mic: -30, from: 3, to: 20)
        #expect(monitor.newIssues(at: t0 + 20).isEmpty)
    }

    @Test("A silent microphone is reported once after the silence window")
    func silentMicrophone() {
        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: false, at: t0)
        feed(monitor, mic: -160, from: 0, to: 20)

        #expect(monitor.newIssues(at: t0 + AudioActivityMonitor.silenceWindow - 0.1).isEmpty)
        #expect(monitor.newIssues(at: t0 + AudioActivityMonitor.silenceWindow) == [.microphoneSilent])
        #expect(monitor.newIssues(at: t0 + 20).isEmpty)
    }

    @Test("Buffers in an unknown format are not treated as silence")
    func unknownFormat() {
        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: false, at: t0)
        feed(monitor, mic: nil, from: 0, to: 20)
        #expect(monitor.newIssues(at: t0 + 20).isEmpty)
    }

    @Test("Sources that stop delivering are reported once each")
    func stalledSources() {
        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: true, at: t0)
        feed(monitor, mic: -30, from: 0, to: 2)
        monitor.systemAudioBuffer(at: t0 + 4)

        #expect(monitor.newIssues(at: t0 + 6).isEmpty)
        #expect(monitor.newIssues(at: t0 + 7.1) == [.microphoneStopped])
        #expect(monitor.newIssues(at: t0 + 9.1) == [.systemAudioStopped])
        #expect(monitor.newIssues(at: t0 + 30).isEmpty)
    }

    @Test("A source that never delivers is reported")
    func neverDelivered() {
        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: false, expectSystemAudio: true, at: t0)
        #expect(monitor.newIssues(at: t0 + 5.1) == [.systemAudioStopped])
    }

    @Test("Peak measurement is no longer needed once speech is heard and resets on restart")
    func needsMicrophonePeakStopsAfterSpeech() {
        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: false, at: t0)
        #expect(monitor.needsMicrophonePeak == true)

        monitor.microphoneBuffer(peak: .measured(-95), at: t0 + 0.5)
        #expect(monitor.needsMicrophonePeak == true)

        monitor.microphoneBuffer(peak: .measured(-20), at: t0 + 1.0)
        #expect(monitor.needsMicrophonePeak == false)

        // Passing unknownFormat after speech is heard still updates last-buffer timestamp (no stall).
        monitor.microphoneBuffer(peak: .unknownFormat, at: t0 + 4.0)
        #expect(monitor.newIssues(at: t0 + 8.5).isEmpty)

        // Restarting a fresh recording resets needsMicrophonePeak.
        monitor.start(expectMicrophone: true, expectSystemAudio: false, at: t0 + 10.0)
        #expect(monitor.needsMicrophonePeak == true)
    }

    @Test("Peak calculation stops after silence warning while stall detection continues")
    func needsMicrophonePeakStopsAfterSilenceWarning() {
        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: false, at: t0)
        feed(monitor, mic: -140, from: 0, to: AudioActivityMonitor.silenceWindow + 0.1)

        #expect(monitor.needsMicrophonePeak == true)
        #expect(monitor.newIssues(at: t0 + AudioActivityMonitor.silenceWindow) == [.microphoneSilent])
        #expect(monitor.needsMicrophonePeak == false)

        // Feeding skipped peak samples keeps lastMicrophoneBuffer fresh without re-reporting silence.
        monitor.microphoneBuffer(peak: .skipped, at: t0 + AudioActivityMonitor.silenceWindow + 2.0)
        #expect(monitor.newIssues(at: t0 + AudioActivityMonitor.silenceWindow + 4.0).isEmpty)

        // If mic stops arriving for > stallTimeout, stall detection still fires.
        #expect(monitor.newIssues(at: t0 + AudioActivityMonitor.silenceWindow + 7.5) == [.microphoneStopped])
    }

    @Test("Pausing beyond stallTimeout and resuming does not trigger false stall or premature silence")
    func pauseSuspendsStallAndSilenceTimers() {
        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: true, at: t0)
        monitor.microphoneBuffer(peak: .measured(-120), at: t0 + 1.0)
        monitor.systemAudioBuffer(at: t0 + 1.0)

        // Pause at t = 2s for 15s (well over both 5s stall and 8s silence windows).
        monitor.pause(at: t0 + 2.0)
        #expect(monitor.newIssues(at: t0 + 10.0).isEmpty)

        monitor.resume(at: t0 + 17.0)
        // Immediately after resume (effective active time is still ~2s), no false stall or silence!
        #expect(monitor.newIssues(at: t0 + 17.5).isEmpty)

        // Feeding buffers after resume keeps everything healthy until 8s of active silence accrues.
        monitor.microphoneBuffer(peak: .measured(-120), at: t0 + 18.0)
        monitor.systemAudioBuffer(at: t0 + 18.0)
        #expect(monitor.newIssues(at: t0 + 22.0).isEmpty)
        // Active elapsed = (23.0 - 15.0) = 8.0s -> silence fires on schedule.
        monitor.microphoneBuffer(peak: .measured(-120), at: t0 + 22.9)
        monitor.systemAudioBuffer(at: t0 + 22.9)
        #expect(monitor.newIssues(at: t0 + 23.0) == [.microphoneSilent])
    }

    @Test("Late audio buffers arriving while paused do not pollute microphoneHeard or delay stall detection")
    func lateBuffersWhilePausedAreIgnored() {
        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: true, at: t0)
        monitor.microphoneBuffer(peak: .measured(-120), at: t0 + 1.0)
        monitor.systemAudioBuffer(at: t0 + 1.0)

        // Pause at t = 2s.
        monitor.pause(at: t0 + 2.0)
        #expect(monitor.needsMicrophonePeak == false)

        // Simulate late buffers from the stream callback race arriving AFTER pause(at:).
        monitor.microphoneBuffer(peak: .measured(-10), at: t0 + 10.0)
        monitor.microphoneBuffer(peak: .unknownFormat, at: t0 + 10.5)
        monitor.systemAudioBuffer(at: t0 + 11.0)

        // Resume at t = 12s (pause duration = 10s).
        monitor.resume(at: t0 + 12.0)
        // microphoneHeard must still be false so silence detection still works.
        #expect(monitor.needsMicrophonePeak == true)

        // Effective last buffer timestamp shifted from t=1.0 by +10.0 -> t=11.0.
        // Without ignoring late buffers, last timestamps would have been t=20.5/t=21.0 and delayed stall alerts.
        // At t = 16.1 (5.1s after shifted last buffer t=11.0), both sources must report stalled on time!
        let issues = monitor.newIssues(at: t0 + 16.1)
        #expect(issues.contains(.microphoneStopped))
        #expect(issues.contains(.systemAudioStopped))
    }

    @Test("Late audible mic buffer while paused does not suppress microphoneSilent after resume")
    func lateAudibleMicBufferWhilePausedDoesNotSuppressSilenceWarning() {
        let monitor = AudioActivityMonitor()
        monitor.start(expectMicrophone: true, expectSystemAudio: false, at: t0)
        monitor.microphoneBuffer(peak: .measured(-120), at: t0 + 1.0)

        monitor.pause(at: t0 + 2.0)
        // Late loud buffer during pause must be ignored.
        monitor.microphoneBuffer(peak: .measured(-5), at: t0 + 5.0)
        monitor.resume(at: t0 + 12.0)

        // Feed silent mic buffers after resume until active elapsed reaches silenceWindow (8s -> t = 18.0).
        monitor.microphoneBuffer(peak: .measured(-120), at: t0 + 14.0)
        monitor.microphoneBuffer(peak: .measured(-120), at: t0 + 17.5)
        #expect(monitor.newIssues(at: t0 + 18.0) == [.microphoneSilent])
    }

    @Test("Peak level of float PCM buffers", arguments: [
        (Float(1.0), Float(0)),
        (Float(-0.5), Float(-6.0206)),
        (Float(0), Float(-160)),
    ])
    func peakLevel(sample: Float, expected: Float) throws {
        let buffer = try makeFloatBuffer(samples: [0, sample * 0.1, sample, 0])
        let peak = try #require(AudioLevel.peakDecibels(of: buffer))
        #expect(abs(peak - expected) < 0.01)
    }

    @Test("Peak level safely falls back on non-contiguous / padded planar buffers without reading padding bytes")
    func peakLevelPaddedBufferSafety() throws {
        // Stereo planar Float32 (4 frames/channel = 16 bytes/channel = 32 expected bytes),
        // backed by a 48-byte CMBlockBuffer containing 16 bytes of garbage/NaN padding between planes.
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &format)
        let left: [Float] = [0.0, 0.1, 0.2, 0.0]
        let right: [Float] = [0.0, 0.0, 0.0, -0.5]
        // Create two separate CMBlockBuffers concatenated via CMBlockBufferAppendBufferReference
        // so `lengthAtOffset < totalLength` (non-contiguous), exercising the AudioBufferList fallback.
        func makeBlock(_ floats: [Float]) throws -> CMBlockBuffer {
            let bytes = floats.count * MemoryLayout<Float>.size
            var b: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: bytes,
                blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &b
            )
            let block = try #require(b)
            _ = floats.withUnsafeBytes {
                CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
            }
            return block
        }
        let combined = try makeBlock(left)
        let rightBlock = try makeBlock(right)
        CMBlockBufferAppendBufferReference(combined, targetBBuf: rightBlock, offsetToData: 0, dataLength: right.count * 4, flags: 0)

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48000),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        let formatDesc = try #require(format)
        var buffer: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: nil, dataBuffer: combined, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: formatDesc,
            sampleCount: 4,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &buffer
        )
        let sampleBuf = try #require(buffer)
        let peak = try #require(AudioLevel.peakDecibels(of: sampleBuf))
        // Peak is |-0.5| in the second (non-contiguous) plane -> -6.0206 dBFS.
        #expect(abs(peak - (-6.0206)) < 0.02)
    }

    private func makeFloatBuffer(samples: [Float]) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &format)
        let bytes = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
                                           blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                           dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
                                           blockBufferOut: &block)
        _ = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!,
                                          offsetIntoDestination: 0, dataLength: bytes)
        }
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block!, formatDescription: try #require(format),
            sampleCount: samples.count, presentationTimeStamp: .zero,
            packetDescriptions: nil, sampleBufferOut: &buffer)
        return try #require(buffer)
    }
}
