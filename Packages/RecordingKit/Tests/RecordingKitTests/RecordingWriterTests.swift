import AVFoundation
import Dispatch
import Foundation
import Testing
import os
@testable import RecordingKit

@Suite("Recording writer", .serialized)
struct RecordingWriterTests {
    private final class FirstFrame: @unchecked Sendable {
        var times: [TimeInterval] = []
    }

    private func makeVideo(at pts: CMTime, luma: UInt8 = 64) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, 160, 120, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels
        )
        let image = try #require(pixels)
        CVPixelBufferLockBaseAddress(image, [])
        for plane in 0..<2 {
            memset(CVPixelBufferGetBaseAddressOfPlane(image, plane), plane == 0 ? Int32(luma) : 128,
                   CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane))
        }
        CVPixelBufferUnlockBaseAddress(image, [])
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

    @Test("The screen track can be read across edits without frame reordering")
    func noFrameReordering() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("screen_\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = RecordingWriter()
        try writer.setup(
            outputURL: url, config: RecordingConfig(windowID: 1, fps: 30, captureSystemAudio: false),
            videoWidth: 160, videoHeight: 120, pauseTimeline: PauseTimeline(), onFirstVideoFrame: nil
        )
        writer.activate(at: .zero)
        for i in 0..<60 {
            let pts = CMTime(value: Int64(i), timescale: 30)
            writer.appendVideo(try makeVideo(at: pts, luma: UInt8(64 + i)))
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = writer.deactivate(at: CMTime(value: 2, timescale: 1))
        try await writer.finalize()
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let reordered = try await track.load(.requiresFrameReordering)
        #expect(!reordered)
    }

    @Test("Early and late images both cover a static recording from activation to stop", arguments: [true, false])
    func stillWindow(early: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("still_\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let origin = FirstFrame()
        let writer = RecordingWriter()
        try writer.setup(
            outputURL: url, config: RecordingConfig(windowID: 1, fps: 30, captureSystemAudio: false),
            videoWidth: 160, videoHeight: 120, pauseTimeline: PauseTimeline(),
            onFirstVideoFrame: { origin.times.append($0) }
        )
        let start = CMTime(value: 100, timescale: 1)
        if early {
            writer.appendVideo(try makeVideo(at: start - CMTime(value: 2, timescale: 1)))
            writer.appendVideo(try makeVideo(at: start - CMTime(value: 1, timescale: 1), luma: 200))
        }
        #expect(!writer.hasWrittenFrames)
        writer.activate(at: start)
        #expect(origin.times == [100])
        if !early { writer.appendVideo(try makeVideo(at: start + CMTime(value: 2, timescale: 1), luma: 200)) }
        #expect(writer.hasWrittenFrames)
        #expect(writer.deactivate(at: start + CMTime(value: 12, timescale: 1)) == 12)
        let sealed = await withCheckedContinuation { continuation in
            writer.finishAgentWriting { continuation.resume(returning: $0) }
        }
        #expect(sealed == .sealed)
        #expect(origin.times == [100])
        try await checkMovie(url, duration: 12, frames: [(0, 200), (12 - 1.0 / 30, 200)])
    }

    @Test("The last change holds through a static tail and a stop during pause", arguments: [true, false], [true, false])
    func staticTail(paused: Bool, audioEnabled: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tail_\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let timeline = PauseTimeline()
        let writer = RecordingWriter()
        try writer.setup(
            outputURL: url, config: RecordingConfig(windowID: 1, fps: 30, captureSystemAudio: audioEnabled),
            videoWidth: 160, videoHeight: 120, pauseTimeline: timeline, onFirstVideoFrame: nil
        )
        func at(_ second: Int64) -> CMTime { CMTime(value: 100 + second, timescale: 1) }
        writer.activate(at: at(0))
        writer.appendVideo(try makeVideo(at: at(0)))
        writer.appendVideo(try makeVideo(at: at(1), luma: 200))
        if paused {
            timeline.pause(at: at(5))
            writer.appendVideo(try makeVideo(at: at(6)))
        }
        let duration = paused ? 5.0 : 9.0
        #expect(writer.deactivate(at: at(9)) == duration)
        writer.appendVideo(try makeVideo(at: at(10)))
        try await writer.finalize()
        try await checkMovie(url, duration: duration, frames: [(0, 64), (1, 200), (duration - 1.0 / 30, 200)])
    }

    @Test("Paused, queued and previously displayed frames cannot seed the static hold", arguments: [true, false])
    func pauseBoundary(staticAfterResume: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("boundary_\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let timeline = PauseTimeline()
        let writer = RecordingWriter()
        try writer.setup(
            outputURL: url, config: RecordingConfig(windowID: 1, fps: 30, captureSystemAudio: false),
            videoWidth: 160, videoHeight: 120, pauseTimeline: timeline, onFirstVideoFrame: nil
        )
        writer.activate(at: at(0))
        writer.appendVideo(try makeVideo(at: at(0)))
        timeline.pause(at: at(2))
        // Delivery while paused, even with a timestamp outside the pause.
        writer.appendVideo(try makeVideo(at: at(1), luma: 200), receivedAt: at(3))
        timeline.resume(at: at(5))
        // Callback stalled on the writer lock, or a late SCK frame with a newer PTS.
        writer.appendVideo(CapturedVideoFrame(buffer: try makeVideo(at: at(5), luma: 200),
                                              displayedAt: nil, receivedAt: at(4)))
        writer.appendVideo(CapturedVideoFrame(buffer: try makeVideo(at: at(6), luma: 200),
                                              displayedAt: at(4), receivedAt: at(7)))
        writer.appendVideo(try makeVideo(at: at(4), luma: 200), receivedAt: at(7))
        var frames = [(0.0, 64)]
        if !staticAfterResume {
            writer.appendVideo(try makeVideo(at: at(7), luma: 120), displayedAt: at(7), receivedAt: at(8))
            frames.append((4, 120))
        }
        #expect(writer.deactivate(at: at(9)) == 6)
        try await writer.finalize()
        frames.append((6 - 1.0 / 30, staticAfterResume ? 64 : 120))
        try await checkMovie(url, duration: 6, frames: frames)
    }

    @Test("The first accepted image fills back to activation after repeated pressure", arguments: [2, 5])
    func startupPressure(count: Int) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = Backpressure()
        let writer = try movie(gate, at: url)
        writer.activate(at: at(0))
        gate.block(100)
        for index in 0..<count {
            writer.appendVideo(try makeVideo(at: at(Int64(index)), luma: index == count - 1 ? 160 : 64))
        }
        #expect(!writer.hasWrittenFrames)
        gate.block(0)
        writer.appendVideo(try makeVideo(at: at(6), luma: 200))
        _ = writer.deactivate(at: at(9))
        try await writer.finalize()
        try await checkMovie(url, duration: 9, frames: [(0, 160), (6, 200), (9 - 1.0 / 30, 200)])
    }

    private func unwritableMovie(at url: URL) throws -> RecordingWriter {
        let gate = Backpressure()
        gate.block(.max)
        let writer = try movie(gate, at: url, audio: true)
        writer.activate(at: at(0))
        writer.appendVideo(try makeVideo(at: at(1)))
        writer.appendSystemAudio(try makeAudio(at: at(0), frames: 4800, planar: false))
        _ = writer.deactivate(at: at(9))
        return writer
    }

    @Test("A user recording without an accepted video frame cannot go to the editor")
    func userPressureWithoutVideo() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try unwritableMovie(at: url)
        do {
            try await writer.finalize()
            Issue.record("An audio-only movie was accepted")
        } catch RecordingError.noFramesCaptured {}
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor
    @Test("An agent recording without an accepted video frame cannot enter history or recovery")
    func agentPressureWithoutVideo() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: url)
        }
        let writer = try unwritableMovie(at: url)
        let source = AgentRecordingSource(agentName: "Atlas", appName: "Canvas",
                                          bundleID: "test.canvas", windowTitle: "Drawing")
        InterruptedRecording.mark(url, agentSource: source, defaults: defaults)
        let result = RecordingResult(fileURL: url, duration: 9, format: .video, size: .zero)
        do {
            _ = try await AgentRecordingStop.finish(result, hasFrames: writer.hasVideoFrames, defaults: defaults,
                stopStream: { $0(true) }, finishWriter: writer.finishAgentWriting)
            Issue.record("An audio-only movie was accepted")
        } catch RecordingError.noFramesCaptured {}
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(defaults.string(forKey: InterruptedRecording.key) == nil)
        #expect(defaults.dictionary(forKey: "pendingAgentRecordingSaves") == nil)
    }

    @Test("Cancelling the caller does not discard the pending change or the hold")
    func cancelledPressure() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = Backpressure()
        let writer = try movie(gate, at: url)
        writer.activate(at: at(0))
        writer.appendVideo(try makeVideo(at: at(0)))
        gate.block(4)
        writer.appendVideo(try makeVideo(at: at(1), luma: 200))
        _ = writer.deactivate(at: at(9))
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await writer.finalize()
        }.value
        try await checkMovie(url, duration: 9, frames: [(0, 64), (1, 200), (9 - 1.0 / 30, 200)])
    }

    /// Simulate backpressure without bypassing the encoder's own readiness.
    private final class Backpressure: Sendable {
        private let remaining = OSAllocatedUnfairLock(initialState: 0)

        func block(_ checks: Int) {
            remaining.withLock { $0 = checks }
        }

        func ready(_ input: AVAssetWriterInput) -> Bool {
            remaining.withLock {
                guard $0 > 0 else { return true }
                $0 -= 1
                return false
            } && input.isReadyForMoreMediaData
        }
    }

    private func movie(_ gate: Backpressure, at url: URL, audio: Bool = false) throws -> RecordingWriter {
        let writer = RecordingWriter(videoReady: gate.ready)
        try writer.setup(
            outputURL: url, config: RecordingConfig(windowID: 1, fps: 30, captureSystemAudio: audio),
            videoWidth: 160, videoHeight: 120, pauseTimeline: PauseTimeline(), onFirstVideoFrame: nil
        )
        return writer
    }

    private func at(_ second: Int64) -> CMTime { CMTime(value: 100 + second, timescale: 1) }

    @Test("The only image survives backpressure at activation and at stop")
    func blockedEarlyImage() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = Backpressure()
        let writer = try movie(gate, at: url)
        writer.appendVideo(try makeVideo(at: at(-1), luma: 200))
        gate.block(3)
        writer.activate(at: at(0))
        #expect(!writer.hasWrittenFrames)
        _ = writer.deactivate(at: at(9))
        try #require(writer.hasVideoFrames)
        let sealed = await withCheckedContinuation { continuation in
            writer.finishAgentWriting { continuation.resume(returning: $0) }
        }
        try #require(sealed == .sealed)
        try await checkMovie(url, duration: 9, frames: [(0, 200), (9 - 1.0 / 30, 200)])
    }

    @Test("The newest pending change keeps its timestamp and precedes the next image", arguments: [false, true])
    func blockedChange(nextImage: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = Backpressure()
        let writer = try movie(gate, at: url)
        writer.activate(at: at(0))
        writer.appendVideo(try makeVideo(at: at(0)))
        gate.block(100)
        writer.appendVideo(try makeVideo(at: at(1), luma: 96))
        writer.appendVideo(try makeVideo(at: at(2), luma: 160))
        // Neither out-of-order samples nor buffers delivered after stop replace the pending frame.
        writer.appendVideo(try makeVideo(at: at(1), luma: 32))
        gate.block(0)
        if nextImage { writer.appendVideo(try makeVideo(at: at(4), luma: 200)) }
        _ = writer.deactivate(at: at(9))
        writer.appendVideo(try makeVideo(at: at(10), luma: 32))
        try await writer.finalize()
        var frames: [(Double, Int)] = [(0, 64), (2, 160)]
        if nextImage { frames.append((4, 200)) }
        frames.append((9 - 1.0 / 30, nextImage ? 200 : 160))
        try await checkMovie(url, duration: 9, frames: frames)
    }

    @Test("The final hold waits for video readiness even with an unused audio input", arguments: [false, true])
    func blockedTail(audio: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = Backpressure()
        let writer = try movie(gate, at: url, audio: audio)
        writer.activate(at: at(0))
        writer.appendVideo(try makeVideo(at: at(0)))
        writer.appendVideo(try makeVideo(at: at(1), luma: 200))
        _ = writer.deactivate(at: at(9))
        gate.block(3)
        try await writer.finalize()
        try await checkMovie(url, duration: 9, frames: [(0, 64), (1, 200), (9 - 1.0 / 30, 200)])
    }

    @Test("Permanent backpressure still seals the frames already written")
    func blockedUntilTimeout() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = Backpressure()
        let writer = try movie(gate, at: url)
        writer.activate(at: at(0))
        writer.appendVideo(try makeVideo(at: at(0)))
        writer.appendVideo(try makeVideo(at: at(1)))
        gate.block(.max)
        writer.appendVideo(try makeVideo(at: at(3), luma: 200))
        _ = writer.deactivate(at: at(9))
        let start = ContinuousClock.now
        let sealed = await withCheckedContinuation { continuation in
            writer.finishAgentWriting { continuation.resume(returning: $0) }
        }
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .seconds(2))
        #expect(elapsed < .seconds(5))
        #expect(sealed == .sealed)
        let asset = AVURLAsset(url: url)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
    }

    // copyNextSampleBuffer can block waiting for the decoder. Keep the entire
    // read on a dispatch queue, including resumptions after loading the track.
    // DispatchQueue itself only conforms to TaskExecutor from macOS 15.4.
    private final class MovieReaderExecutor: TaskExecutor {
        private let queue = DispatchQueue(label: "RecordingWriterTests.reader")

        func enqueue(_ job: consuming ExecutorJob) {
            let pending = UnownedJob(job)
            queue.async { pending.runSynchronously(on: self.asUnownedTaskExecutor()) }
        }
    }

    private func checkMovie(_ url: URL, duration: Double, frames: [(Double, Int)]) async throws {
        try await withTaskExecutorPreference(MovieReaderExecutor()) {
            try await Self.readMovie(url, duration: duration, frames: frames)
        }
    }

    /// Check actual decoded frames and seek into the tail to rule out an empty edit.
    private static func readMovie(_ url: URL, duration: Double, frames: [(Double, Int)]) async throws {
        let asset = AVURLAsset(url: url)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let range = try await video.load(.timeRange)
        #expect(range.start == .zero)
        #expect(abs(range.duration.seconds - duration) < 0.01)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        reader.add(output)
        try #require(reader.startReading())
        for (time, luma) in frames {
            let sample = try #require(output.copyNextSampleBuffer())
            #expect(abs(sample.presentationTimeStamp.seconds - time) < 0.01)
            let image = try #require(sample.imageBuffer)
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(image, 0))
            #expect(abs(Int(base.load(as: UInt8.self)) - luma) < 5)
        }
        #expect(output.copyNextSampleBuffer() == nil)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        _ = try await generator.image(at: CMTime(seconds: duration - 0.05, preferredTimescale: 600))
    }

    @Test("An activated recording without a complete image still fails with noFramesCaptured")
    func emptyStream() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("empty_\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = RecordingWriter()
        let timeline = PauseTimeline()
        try writer.setup(
            outputURL: url, config: RecordingConfig(windowID: 1, fps: 30, captureSystemAudio: false),
            videoWidth: 160, videoHeight: 120, pauseTimeline: timeline, onFirstVideoFrame: nil
        )
        writer.activate(at: .zero)
        timeline.pause(at: CMTime(value: 1, timescale: 1))
        writer.appendVideo(try makeVideo(at: CMTime(value: 2, timescale: 1)))
        _ = writer.deactivate(at: CMTime(value: 3, timescale: 1))
        #expect(!writer.hasWrittenFrames)
        #expect(!writer.hasVideoFrames)
        let result = RecordingResult(fileURL: url, duration: 1, format: .video, size: .zero)
        do {
            _ = try await AgentRecordingStop.finish(result, hasFrames: writer.hasVideoFrames,
                stopStream: { $0(true) }, finishWriter: { done in
                    Issue.record("An empty recording must not be finalized")
                    done(.noFrames)
                })
            Issue.record("Expected noFramesCaptured")
        } catch RecordingError.noFramesCaptured {}
    }

    @Test("Video and both audio tracks share the same origin and skip the same pause", arguments: [false, true])
    func pausedRecording(lateStaticImage: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("writer_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let start = CMTime(value: 1_000 * 48_000, timescale: 48_000)
        func at(_ samples: Int) -> CMTime { start + CMTime(value: CMTimeValue(samples), timescale: 48_000) }

        let timeline = PauseTimeline()

        let firstFrame = FirstFrame()
        let writer = RecordingWriter()
        var config = RecordingConfig(windowID: 1)
        config.captureMicrophone = true
        try writer.setup(
            outputURL: url, config: config, videoWidth: 160, videoHeight: 120,
            pauseTimeline: timeline, onFirstVideoFrame: { firstFrame.times.append($0) }
        )
        writer.activate(at: start)

        // Audio from before activation must not start the file.
        writer.appendSystemAudio(try makeAudio(at: at(-1600), frames: 1600, planar: true))
        for frame in 0..<90 {
            // Deliver the pre-pause video before opening the pause, including
            // the last buffer that straddles its start.
            if frame == 30 { timeline.pause(at: at(48_100)) }
            if frame == 60 { timeline.resume(at: at(96_100)) }
            let pts = at(frame * 1600)
            if !lateStaticImage || frame == 15 {
                writer.appendVideo(try makeVideo(at: pts))
            }
            writer.appendSystemAudio(try makeAudio(at: pts, frames: 1600, planar: true))
            writer.appendMicAudio(try makeAudio(at: pts, frames: 1600, planar: false))
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = writer.deactivate(at: at(144_000))
        try await writer.finalize()
        #expect(writer.error == nil)
        #expect(firstFrame.times == [1000])

        let asset = AVURLAsset(url: url)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let videoDuration = try await video.load(.timeRange).duration.seconds
        #expect(abs(videoDuration - 2) < 0.1)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(audio.count == 2)
        for track in audio {
            let range = try await track.load(.timeRange)
            #expect(abs(range.start.seconds) < 0.05)
            #expect(abs(range.duration.seconds - 2) < 0.1)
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
}
