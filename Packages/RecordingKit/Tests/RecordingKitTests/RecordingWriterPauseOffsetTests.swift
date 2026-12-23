// Packages/RecordingKit/Tests/RecordingKitTests/RecordingWriterPauseOffsetTests.swift

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os
import ScreenCaptureKit
import Testing
@testable import RecordingKit

private final class TestClock: Sendable {
    private let current: OSAllocatedUnfairLock<CMTime>

    init(_ initial: CMTime = .zero) {
        self.current = OSAllocatedUnfairLock(initialState: initial)
    }

    func now() -> CMTime {
        current.withLock { $0 }
    }

    func set(_ time: CMTime) {
        current.withLock { $0 = time }
    }

    func advance(by delta: CMTime) {
        current.withLock { $0 = CMTimeAdd($0, delta) }
    }
}

@Suite("RecordingWriter pause/resume PTS offset")
struct RecordingWriterPauseOffsetTests {

    @Test("2s write -> 3s pause -> 2s resume produces ~4s output with monotonic PTS across video and both audio tracks")
    @MainActor
    func pauseResumeCompensatesVideoAndBothAudioTracks() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_pause_test_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let fps = 10
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps)) // 0.1s
        let config = RecordingConfig(
            target: .window(windowID: 0),
            profile: .init(format: .mp4, resolution: .original, fps: fps),
            captureSystemAudio: true,
            captureMicrophone: true,
            showCursor: true
        )

        let clock = TestClock(.zero)
        let writer = RecordingWriter(clock: { clock.now() })
        try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
        writer.activate()

        let audioFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: true
        ))
        let samplesPerAudioChunk = 4800 // 0.1s at 48kHz

        // Segment 1: 2.0s write (t = 0.0 ... 1.9)
        for index in 0..<20 {
            let pts = CMTime(value: Int64(index), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            let sysAudio = try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts)
            let micAudio = try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts)
            writer.appendSystemAudio(sysAudio)
            writer.appendMicAudio(micAudio)
            try await Task.sleep(for: .milliseconds(8))
        }
        try #require(writer.hasWrittenFrames)

        // Pause for 3.0s (t = 2.0 ... 5.0): buffers arriving while paused must be ignored
        clock.set(CMTime(value: 20, timescale: CMTimeScale(fps)))
        writer.pause()
        for index in 20..<50 {
            let pts = CMTime(value: Int64(index), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
            writer.appendMicAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
        }

        // Resume at t = 5.0: pause offset is immediately updated from the monotonic clock
        clock.set(CMTime(value: 50, timescale: CMTimeScale(fps)))
        writer.resume()

        // Audio arriving after resume BEFORE the first post-resume video frame is immediately
        // compensated to adjusted PTS 2.0s and written without stretching track duration.
        let earlyAudioPTS = CMTime(value: 50, timescale: CMTimeScale(fps))
        writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: earlyAudioPTS))
        writer.appendMicAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: earlyAudioPTS))

        // Segment 2: 2.0s write (t = 5.0 ... 6.9)
        for index in 50..<70 {
            let pts = CMTime(value: Int64(index), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            let sysAudio = try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts)
            let micAudio = try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts)
            writer.appendSystemAudio(sysAudio)
            writer.appendMicAudio(micAudio)
            try await Task.sleep(for: .milliseconds(8))
        }

        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)

        // Verify accumulated pause offset is ~3.0s
        #expect(abs(writer.currentPauseOffset.seconds - 3.0) < 0.05)

        // Inspect written file tracks and durations
        let asset = AVURLAsset(url: url)
        let totalDuration = try await asset.load(.duration).seconds
        #expect(abs(totalDuration - 4.0) < 0.25, "Expected ~4.0s total duration, got \(totalDuration)s")

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        try #require(videoTracks.count == 1)
        let videoTimeRange = try await videoTracks[0].load(.timeRange)
        #expect(abs(videoTimeRange.duration.seconds - 4.0) < 0.25)

        // Verify strictly monotonic video PTS and no 3-second stall gap
        let videoPTSList = try readTrackPresentationTimestamps(asset: asset, track: videoTracks[0])
        #expect(videoPTSList.count >= 35)
        for i in 1..<videoPTSList.count {
            let prev = videoPTSList[i - 1]
            let curr = videoPTSList[i]
            #expect(CMTimeCompare(curr, prev) > 0, "Non-monotonic video PTS at index \(i): \(curr.seconds) <= \(prev.seconds)")
            let delta = CMTimeSubtract(curr, prev).seconds
            #expect(delta < 0.5, "Unexpected stall gap of \(delta)s between video frames \(i - 1) and \(i)")
        }

        // Verify both audio tracks exist and were also compensated to ~4.0s (not 7.0s)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 2)
        for track in audioTracks {
            let range = try await track.load(.timeRange)
            #expect(abs(range.duration.seconds - 4.0) < 0.35, "Expected ~4.0s audio track, got \(range.duration.seconds)s")
        }
    }

    @Test("Multiple pause/resume cycles accumulate offsets accurately with host-clock starting PTS")
    @MainActor
    func multiplePausesWithHostClockBasePTS() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_multipause_test_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let fps = 10
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        let config = RecordingConfig(
            target: .window(windowID: 0),
            profile: .init(format: .mp4, resolution: .original, fps: fps),
            captureSystemAudio: false,
            captureMicrophone: false,
            showCursor: true
        )

        // Host-clock-like base timestamp (1000.0s)
        let baseSeconds = 1000
        let clock = TestClock(CMTime(value: Int64(baseSeconds * fps), timescale: CMTimeScale(fps)))
        let writer = RecordingWriter(clock: { clock.now() })
        try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
        writer.activate()

        // Write 1.0s (1000.0 ... 1000.9)
        for i in 0..<10 {
            let pts = CMTime(value: Int64(baseSeconds * fps + i), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            try await Task.sleep(for: .milliseconds(8))
        }

        // Pause 2.0s (1001.0 -> 1003.0), write 1.0s (1003.0 ... 1003.9)
        clock.set(CMTime(value: Int64(baseSeconds * fps + 10), timescale: CMTimeScale(fps)))
        writer.pause()
        clock.set(CMTime(value: Int64(baseSeconds * fps + 30), timescale: CMTimeScale(fps)))
        writer.resume()
        for i in 30..<40 {
            let pts = CMTime(value: Int64(baseSeconds * fps + i), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            try await Task.sleep(for: .milliseconds(8))
        }

        // Pause 4.0s (1004.0 -> 1008.0), write 1.0s (1008.0 ... 1008.9)
        clock.set(CMTime(value: Int64(baseSeconds * fps + 40), timescale: CMTimeScale(fps)))
        writer.pause()
        clock.set(CMTime(value: Int64(baseSeconds * fps + 80), timescale: CMTimeScale(fps)))
        writer.resume()
        for i in 80..<90 {
            let pts = CMTime(value: Int64(baseSeconds * fps + i), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            try await Task.sleep(for: .milliseconds(8))
        }

        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)
        #expect(abs(writer.currentPauseOffset.seconds - 6.0) < 0.05)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 3.0) < 0.25)

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let ptsList = try readTrackPresentationTimestamps(asset: asset, track: try #require(videoTracks.first))
        #expect(ptsList.count >= 25)
        for i in 1..<ptsList.count {
            #expect(CMTimeCompare(ptsList[i], ptsList[i - 1]) > 0)
            #expect(CMTimeSubtract(ptsList[i], ptsList[i - 1]).seconds < 0.5)
        }
    }

    @Test("Non-monotonic and duplicate PTS buffers are safely dropped without failing the writer")
    @MainActor
    func guardsAgainstNonMonotonicPTS() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_nonmonotonic_test_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let fps = 10
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        let config = RecordingConfig(
            target: .window(windowID: 0),
            profile: .init(format: .mp4, resolution: .original, fps: fps),
            captureSystemAudio: true,
            captureMicrophone: false,
            showCursor: true
        )

        let writer = RecordingWriter()
        try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
        writer.activate()

        let audioFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true
        ))

        // Start at t = 1.0s
        let t1 = CMTime(value: 10, timescale: 10)
        writer.appendVideo(try makeNV12VideoFrame(pts: t1, duration: frameDuration))
        try await Task.sleep(for: .milliseconds(8))

        // Pre-session audio (0.5s < 1.0s) and duplicate/backward video frames must be dropped
        writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: 1024, pts: CMTime(value: 5, timescale: 10)))
        writer.appendVideo(try makeNV12VideoFrame(pts: t1, duration: frameDuration)) // duplicate
        writer.appendVideo(try makeNV12VideoFrame(pts: CMTime(value: 8, timescale: 10), duration: frameDuration)) // backward

        // Valid monotonic frames
        for tick in 11...15 {
            let pts = CMTime(value: Int64(tick), timescale: 10)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: 4800, pts: pts))
            // Duplicate audio PTS should also be dropped safely
            writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: 4800, pts: pts))
            try await Task.sleep(for: .milliseconds(8))
        }

        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)

        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let ptsList = try readTrackPresentationTimestamps(asset: asset, track: try #require(videoTracks.first))
        #expect(ptsList.count >= 5)
        for i in 1..<ptsList.count {
            #expect(CMTimeCompare(ptsList[i], ptsList[i - 1]) > 0)
        }
    }

    @Test("Pause and resume before first frame with advancing clock does not accumulate spurious offset")
    @MainActor
    func pauseBeforeFirstFrameLeavesZeroOffset() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_prestart_pause_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let config = RecordingConfig(
            target: .window(windowID: 0),
            profile: .init(format: .mp4, resolution: .original, fps: 10),
            captureSystemAudio: false,
            captureMicrophone: false,
            showCursor: true
        )
        let clock = TestClock(CMTime(seconds: 10.0, preferredTimescale: 600))
        let writer = RecordingWriter(clock: { clock.now() })
        try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)

        writer.activate()
        writer.pause()
        clock.advance(by: CMTime(seconds: 3.0, preferredTimescale: 600))
        writer.resume()
        #expect(CMTimeCompare(writer.currentPauseOffset, .zero) == 0)

        let frameDuration = CMTime(value: 1, timescale: 10)
        for i in 0..<5 {
            let pts = CMTime(value: Int64(130 + i), timescale: 10)
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            try await Task.sleep(for: .milliseconds(8))
        }

        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)
        #expect(CMTimeCompare(writer.currentPauseOffset, .zero) == 0)
    }

    @Test("retimeSampleBuffer shifts PTS and valid DTS by exact offset")
    func retimeSampleBufferShiftsTiming() throws {
        let pts = CMTime(value: 50, timescale: 10)
        let dts = CMTime(value: 49, timescale: 10)
        let duration = CMTime(value: 1, timescale: 10)
        let sample = try makeNV12VideoFrame(pts: pts, duration: duration, dts: dts)

        let offset = CMTime(value: 30, timescale: 10)
        let retimed = try #require(RecordingWriter.retimeSampleBuffer(sample, subtracting: offset))

        #expect(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(retimed), CMTime(value: 20, timescale: 10)) == 0)
        #expect(CMTimeCompare(CMSampleBufferGetDecodeTimeStamp(retimed), CMTime(value: 19, timescale: 10)) == 0)
        #expect(CMTimeCompare(CMSampleBufferGetDuration(retimed), duration) == 0)
    }

    @Test("Invalid-duration video frames and mono microphone audio compensate pause offset cleanly")
    @MainActor
    func invalidDurationVideoAndMonoMicPauseCompensation() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_camera_pause_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let fps = 10
        let config = RecordingConfig(
            target: .cameraOnly(deviceID: "cam-test"),
            profile: .init(format: .mp4, resolution: .original, fps: fps),
            captureSystemAudio: false,
            captureMicrophone: true,
            showCursor: false,
            codec: .h264
        )
        let clock = TestClock(.zero)
        let writer = RecordingWriter(clock: { clock.now() })
        try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
        writer.activate()

        let monoFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: true
        ))

        // Write 1.0s with .invalid frame duration (matching AVCaptureVideoDataOutput / SCStream)
        for index in 0..<10 {
            let pts = CMTime(value: Int64(index), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: .invalid))
            writer.appendMicAudio(try makeSilentAudioBuffer(format: monoFormat, numSamples: 4800, pts: pts))
            try await Task.sleep(for: .milliseconds(8))
        }

        // Pause 2.0s (1.0s -> 3.0s), write 1.0s
        clock.set(CMTime(value: 10, timescale: CMTimeScale(fps)))
        writer.pause()
        clock.set(CMTime(value: 30, timescale: CMTimeScale(fps)))
        writer.resume()
        for index in 30..<40 {
            let pts = CMTime(value: Int64(index), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: .invalid))
            writer.appendMicAudio(try makeSilentAudioBuffer(format: monoFormat, numSamples: 4800, pts: pts))
            try await Task.sleep(for: .milliseconds(8))
        }

        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)
        #expect(abs(writer.currentPauseOffset.seconds - 2.0) < 0.05)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 2.0) < 0.25)

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 1)
        let audioDuration = try await audioTracks[0].load(.timeRange).duration.seconds
        #expect(abs(audioDuration - 2.0) < 0.35)
    }

    @Test("Sparse video on static desktop with continuous narration measures exact pause clock duration")
    @MainActor
    func sparseVideoStaticDesktopWithContinuousNarrationAcrossPause() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_sparse_video_pause_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let fps = 10
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        let config = RecordingConfig(
            target: .window(windowID: 0),
            profile: .init(format: .mp4, resolution: .original, fps: fps),
            captureSystemAudio: true,
            captureMicrophone: true,
            showCursor: true
        )

        let clock = TestClock(.zero)
        let writer = RecordingWriter(clock: { clock.now() })
        try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
        writer.activate()

        let audioFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: true
        ))
        let samplesPerAudioChunk = 4800 // 0.1s at 48kHz (10Hz)

        // Sparse video frames only at 0.0s and 1.0s, while continuous narration runs 0.0s ..< 10.0s.
        for tick in 0..<100 {
            let pts = CMTime(value: Int64(tick), timescale: CMTimeScale(fps))
            clock.set(pts)
            if tick == 0 || tick == 10 {
                writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            }
            writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
            writer.appendMicAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
            try await Task.sleep(for: .milliseconds(4))
        }

        // Pause at clock = 10.0s for exactly 5.0s, resume at clock = 15.0s.
        clock.set(CMTime(value: 100, timescale: CMTimeScale(fps)))
        writer.pause()
        for tick in 100..<150 {
            let pts = CMTime(value: Int64(tick), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
            writer.appendMicAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
        }
        clock.set(CMTime(value: 150, timescale: CMTimeScale(fps)))
        writer.resume()

        // Immediately append post-resume audio (15.0s ..< 17.0s) BEFORE any post-resume video frame.
        for tick in 150..<170 {
            let pts = CMTime(value: Int64(tick), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
            writer.appendMicAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
            try await Task.sleep(for: .milliseconds(4))
        }

        // Append resumed video frame at 17.0s and continue audio up to 18.0s.
        let resumedVideoPTS = CMTime(value: 170, timescale: CMTimeScale(fps))
        clock.set(resumedVideoPTS)
        writer.appendVideo(try makeNV12VideoFrame(pts: resumedVideoPTS, duration: frameDuration))
        for tick in 170..<180 {
            let pts = CMTime(value: Int64(tick), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
            writer.appendMicAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
            try await Task.sleep(for: .milliseconds(4))
        }

        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)

        // Offset must equal the actual 5.0s paused clock interval (NOT the 14s/16s video gap).
        #expect(abs(writer.currentPauseOffset.seconds - 5.0) < 0.05)

        let asset = AVURLAsset(url: url)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 2)
        for track in audioTracks {
            let range = try await track.load(.timeRange)
            #expect(
                abs(range.duration.seconds - 13.0) < 0.35,
                "Expected ~13.0s continuous audio across pause, got \(range.duration.seconds)s"
            )
            // Verify post-resume audio was written continuously across 10.0s..13.0s (no drop or gap).
            let audioRanges = try readAudioSampleRanges(asset: asset, track: track)
            let postResumeDuration = audioRanges
                .filter { $0.start >= 9.95 && $0.start <= 13.2 }
                .reduce(0.0) { $0 + $1.duration }
            #expect(
                postResumeDuration >= 2.7,
                "Expected ~3.0s of continuous post-resume audio across 10s..13s, got \(postResumeDuration)s"
            )
            for i in 1..<audioRanges.count {
                let prevEnd = audioRanges[i - 1].start + audioRanges[i - 1].duration
                let gap = audioRanges[i].start - prevEnd
                #expect(gap < 0.15, "Unexpected audio gap of \(gap)s at \(audioRanges[i].start)s")
            }
        }

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let videoPTS = try readTrackPresentationTimestamps(asset: asset, track: try #require(videoTracks.first))
        try #require(videoPTS.count == 3)
        #expect(abs(videoPTS[0].seconds - 0.0) < 0.05)
        #expect(abs(videoPTS[1].seconds - 1.0) < 0.05)
        #expect(abs(videoPTS[2].seconds - 12.0) < 0.05, "Resumed video frame at raw 17.0s - 5.0s pause must land at 12.0s, got \(videoPTS[2].seconds)s")
    }

    @Test("Repeated pause() and resume() calls are idempotent and do not reset start time or double-add offset")
    @MainActor
    func idempotentDoublePauseAndDoubleResume() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_idempotent_pause_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let fps = 10
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        let config = RecordingConfig(
            target: .window(windowID: 0),
            profile: .init(format: .mp4, resolution: .original, fps: fps),
            captureSystemAudio: false,
            captureMicrophone: false,
            showCursor: true
        )

        let clock = TestClock(.zero)
        let writer = RecordingWriter(clock: { clock.now() })
        try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
        writer.activate()

        // Write 1.0s (0.0 ... 0.9)
        for index in 0..<10 {
            let pts = CMTime(value: Int64(index), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            try await Task.sleep(for: .milliseconds(8))
        }

        // First pause at 1.0s; second pause at 4.0s must NOT overwrite pauseStartTime.
        clock.set(CMTime(seconds: 1.0, preferredTimescale: 600))
        writer.pause()
        clock.set(CMTime(seconds: 4.0, preferredTimescale: 600))
        writer.pause()

        // First resume at 6.0s -> offset = 6.0 - 1.0 = 5.0s.
        clock.set(CMTime(seconds: 6.0, preferredTimescale: 600))
        writer.resume()
        #expect(abs(writer.currentPauseOffset.seconds - 5.0) < 1e-4)

        // Second resume at 9.0s must NOT double-add offset.
        clock.set(CMTime(seconds: 9.0, preferredTimescale: 600))
        writer.resume()
        #expect(abs(writer.currentPauseOffset.seconds - 5.0) < 1e-4)

        // Write 1.0s post-resume (6.0 ... 6.9 -> adjusted 1.0 ... 1.9)
        for index in 60..<70 {
            let pts = CMTime(value: Int64(index), timescale: CMTimeScale(fps))
            clock.set(pts)
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            try await Task.sleep(for: .milliseconds(8))
        }

        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)
        #expect(abs(writer.currentPauseOffset.seconds - 5.0) < 1e-4)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 2.0) < 0.25)
    }

    // MARK: - Helpers

    private func makeNV12VideoFrame(
        width: Int = 160,
        height: Int = 120,
        pts: CMTime,
        duration: CMTime,
        dts: CMTime = .invalid
    ) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        let result = CVPixelBufferCreate(
            nil,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &buffer
        )
        try #require(result == kCVReturnSuccess)
        let image = try #require(buffer)
        try #require(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        for plane in 0..<CVPixelBufferGetPlaneCount(image) {
            if let base = CVPixelBufferGetBaseAddressOfPlane(image, plane) {
                let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                let planeHeight = CVPixelBufferGetHeightOfPlane(image, plane)
                memset(base, plane == 0 ? 16 : 128, bytesPerRow * planeHeight)
            }
        }
        return try CMSampleBuffer(
            imageBuffer: image,
            formatDescription: CMVideoFormatDescription(imageBuffer: image),
            sampleTiming: CMSampleTimingInfo(
                duration: duration,
                presentationTimeStamp: pts,
                decodeTimeStamp: dts
            )
        )
    }

    private func makeSilentAudioBuffer(
        format: AVAudioFormat,
        numSamples: Int,
        pts: CMTime
    ) throws -> CMSampleBuffer {
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        let silence = try CMBlockBuffer(length: numSamples * bytesPerFrame)
        try silence.fillDataBytes(with: 0)
        let timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(format.sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        return try CMSampleBuffer(
            dataBuffer: silence,
            formatDescription: format.formatDescription,
            numSamples: numSamples,
            sampleTimings: [timing],
            sampleSizes: [bytesPerFrame]
        )
    }

    private func readTrackPresentationTimestamps(asset: AVAsset, track: AVAssetTrack) throws -> [CMTime] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            ]
        )
        reader.add(output)
        try #require(reader.startReading())

        var timestamps: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if pts.isValid, !pts.isIndefinite {
                timestamps.append(pts)
            }
        }
        try #require(reader.status == .completed)
        return timestamps
    }

    private func readAudioSampleRanges(asset: AVAsset, track: AVAssetTrack) throws -> [(start: Double, duration: Double)] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
            ]
        )
        reader.add(output)
        try #require(reader.startReading())

        var ranges: [(start: Double, duration: Double)] = []
        while let sample = output.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let dur = CMSampleBufferGetDuration(sample)
            if pts.isValid, !pts.isIndefinite, dur.isValid, !dur.isIndefinite {
                ranges.append((start: pts.seconds, duration: dur.seconds))
            }
        }
        try #require(reader.status == .completed)
        return ranges
    }

    @Test("createCleanAudioBuffer writes adjustedPTS in a single pass preserving PCM data and format")
    func createCleanAudioBufferSinglePassTiming() throws {
        let audioFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: true
        ))
        let rawPTS = CMTime(value: 100, timescale: 10) // 10.0s
        let adjustedPTS = CMTime(value: 45, timescale: 10) // 4.5s
        let source = try makeSilentAudioBuffer(format: audioFormat, numSamples: 4800, pts: rawPTS)

        let clean = try #require(
            RecordingWriter.createCleanAudioBuffer(source, presentationTimeStamp: adjustedPTS)
        )
        #expect(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(clean), adjustedPTS) == 0)
        #expect(CMSampleBufferGetNumSamples(clean) == 4800)
        #expect(CMSampleBufferGetFormatDescription(clean) == CMSampleBufferGetFormatDescription(source))
        // Independent CMBlockBuffer copy (not sharing raw stream memory).
        #expect(CMSampleBufferGetDataBuffer(clean) !== CMSampleBufferGetDataBuffer(source))
    }

    @Test("StreamOutput pause flag short-circuits callbacks before inspection")
    func streamOutputPauseShortCircuit() throws {
        let output = StreamOutput()
        #expect(!output.isPaused)
        output.setPaused(true)
        #expect(output.isPaused)
        output.setPaused(false)
        #expect(!output.isPaused)
    }

    @Test("StreamOutput.isCompleteVideoFrame identifies complete vs non-complete attachments")
    func streamOutputCompleteVideoFrameCheck() throws {
        let completeBuf = try makeNV12VideoFrame(pts: .zero, duration: .invalid)
        #expect(!StreamOutput.isCompleteVideoFrame(completeBuf))

        let attachments = try #require(CMSampleBufferGetSampleAttachmentsArray(completeBuf, createIfNecessary: true))
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        let statusKey = Unmanaged.passUnretained(SCStreamFrameInfo.status.rawValue as CFString).toOpaque()

        // Non-complete status (idle = 2) -> false.
        let idleNum = NSNumber(value: SCFrameStatus.idle.rawValue)
        CFDictionarySetValue(dict, statusKey, Unmanaged.passUnretained(idleNum).toOpaque())
        #expect(!StreamOutput.isCompleteVideoFrame(completeBuf))

        // Complete status -> true.
        let completeNum = NSNumber(value: SCFrameStatus.complete.rawValue)
        CFDictionarySetValue(dict, statusKey, Unmanaged.passUnretained(completeNum).toOpaque())
        #expect(StreamOutput.isCompleteVideoFrame(completeBuf))
    }
}
