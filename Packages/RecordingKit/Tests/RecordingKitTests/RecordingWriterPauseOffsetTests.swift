// Packages/RecordingKit/Tests/RecordingKitTests/RecordingWriterPauseOffsetTests.swift

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import RecordingKit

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
            windowID: 0,
            fps: fps,
            captureSystemAudio: true,
            captureMicrophone: true
        )

        let writer = RecordingWriter()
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
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            let sysAudio = try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts)
            let micAudio = try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts)
            writer.appendSystemAudio(sysAudio)
            writer.appendMicAudio(micAudio)
            try await Task.sleep(for: .milliseconds(8))
        }
        try #require(writer.hasWrittenFrames)

        // Pause for 3.0s (t = 2.0 ... 4.9): buffers arriving while paused must be ignored
        writer.pause()
        for index in 20..<50 {
            let pts = CMTime(value: Int64(index), timescale: CMTimeScale(fps))
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
            writer.appendMicAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: pts))
        }

        // Resume at t = 5.0
        writer.resume()

        // Audio arriving after resume BEFORE the first post-resume video frame must be dropped
        // so it cannot write at the uncompensated 5.0s PTS and stretch track duration.
        let earlyAudioPTS = CMTime(value: 50, timescale: CMTimeScale(fps))
        writer.appendSystemAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: earlyAudioPTS))
        writer.appendMicAudio(try makeSilentAudioBuffer(format: audioFormat, numSamples: samplesPerAudioChunk, pts: earlyAudioPTS))

        // Segment 2: 2.0s write (t = 5.0 ... 6.9)
        for index in 50..<70 {
            let pts = CMTime(value: Int64(index), timescale: CMTimeScale(fps))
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
        let config = RecordingConfig(windowID: 0, fps: fps, captureSystemAudio: false, captureMicrophone: false)

        let writer = RecordingWriter()
        try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
        writer.activate()

        // Host-clock-like base timestamp (1000.0s)
        let baseSeconds = 1000

        // Write 1.0s (1000.0 ... 1000.9)
        for i in 0..<10 {
            let pts = CMTime(value: Int64(baseSeconds * fps + i), timescale: CMTimeScale(fps))
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            try await Task.sleep(for: .milliseconds(8))
        }

        // Pause 2.0s -> resume at 1003.0, write 1.0s (1003.0 ... 1003.9)
        writer.pause()
        writer.resume()
        for i in 30..<40 {
            let pts = CMTime(value: Int64(baseSeconds * fps + i), timescale: CMTimeScale(fps))
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: frameDuration))
            try await Task.sleep(for: .milliseconds(8))
        }

        // Pause 4.0s -> resume at 1008.0, write 1.0s (1008.0 ... 1008.9)
        writer.pause()
        writer.resume()
        for i in 80..<90 {
            let pts = CMTime(value: Int64(baseSeconds * fps + i), timescale: CMTimeScale(fps))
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
        let config = RecordingConfig(windowID: 0, fps: fps, captureSystemAudio: true, captureMicrophone: false)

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

    @Test("Pause and resume before first frame does not accumulate spurious offset")
    @MainActor
    func pauseBeforeFirstFrameLeavesZeroOffset() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_prestart_pause_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let config = RecordingConfig(windowID: 0, fps: 10, captureSystemAudio: false, captureMicrophone: false)
        let writer = RecordingWriter()
        try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)

        writer.activate()
        writer.pause()
        writer.resume()

        let frameDuration = CMTime(value: 1, timescale: 10)
        for i in 0..<5 {
            let pts = CMTime(value: Int64(100 + i), timescale: 10)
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
            cameraDeviceID: "cam-test",
            fps: fps,
            captureMicrophone: true,
            codec: .h264
        )
        let writer = RecordingWriter()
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
            writer.appendVideo(try makeNV12VideoFrame(pts: pts, duration: .invalid))
            writer.appendMicAudio(try makeSilentAudioBuffer(format: monoFormat, numSamples: 4800, pts: pts))
            try await Task.sleep(for: .milliseconds(8))
        }

        // Pause 2.0s -> resume at 3.0s, write 1.0s
        writer.pause()
        writer.resume()
        for index in 30..<40 {
            let pts = CMTime(value: Int64(index), timescale: CMTimeScale(fps))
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
}
