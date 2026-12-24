import AVFoundation
import CapsoTestSupport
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
        try await withTemporaryDirectory(prefix: "capso-writer") { dir in
            let url = dir.url(named: "recording.mov")
            let writer = RecordingWriter()
            try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
            writer.activate()
            writer.appendVideo(try makeVideoFrame())
            try #require(writer.hasWrittenFrames)

            let framesPerBuffer = 1024
            let bufferDuration = CMTime(value: Int64(framesPerBuffer), timescale: 48_000)
            for index in 0..<6 {
                let sample = try makeAudioSampleBuffer(
                    sampleRate: 48_000,
                    channels: 2,
                    frameCount: framesPerBuffer,
                    pts: CMTimeMultiply(bufferDuration, multiplier: Int32(index)),
                    value: 0,
                    interleaved: true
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
                let title = try await metadataTitle(in: track.load(.commonMetadata))
                titles.append(try #require(title))
            }
            return titles
        }
    }

    private func makeVideoFrame() throws -> CMSampleBuffer {
        let image = try makeBGRAPixelBuffer(width: 160, height: 120, fill: .clear)
        return try CMSampleBuffer(
            imageBuffer: image, formatDescription: CMVideoFormatDescription(imageBuffer: image),
            sampleTiming: CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 5), presentationTimeStamp: .zero, decodeTimeStamp: .invalid
            )
        )
    }

    /// Stereo Float32 whose samples count up, with the right channel offset by 10 000.
    private func makeAudio(at pts: CMTime, frames: Int, planar: Bool) throws -> CMSampleBuffer {
        try makeAudioSampleBuffer(
            sampleRate: 48_000,
            channels: 2,
            frameCount: frames,
            pts: pts,
            value: { frame, ch in Float(frame) + (ch == 1 ? 10_000 : 0) },
            interleaved: !planar
        )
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
        try await withTemporaryDirectory(prefix: "capso-writer-paused") { dir in
            let url = dir.url(named: "paused.mov")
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
                writer.appendVideo(try makeNV12VideoSampleBuffer(pts: pts))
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
            #expect(try await audioTrackTitles(of: audio) == ["System Audio", "Microphone"])
        }
    }

    @Test("Each audio source has its own track title", arguments: [
        (RecordingAudioTrackMetadata.systemAudio, "System Audio"),
        (.microphone, "Microphone"),
    ])
    func trackTitleMetadata(source: RecordingAudioTrackMetadata, expected: String) async throws {
        #expect(try await metadataTitle(in: source.items) == expected)
    }

    @Test("createCleanAudioBuffer produces independent CoreMedia-owned buffers with exact planar ABL layout")
    func cleanAudioBufferOwnershipAndPlanarLayout() throws {
        let source = try makeAudio(at: .zero, frames: 1024, planar: true)
        let format = try #require(CMSampleBufferGetFormatDescription(source))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee

        // Simultaneous retention hands out distinct backing pointers without aliasing.
        var retained: [CMSampleBuffer] = []
        var pointers = Set<UInt>()
        for i in 0..<6 {
            let pts = CMTime(value: Int64(i * 1024), timescale: 48_000)
            let clean = try #require(RecordingWriter.createCleanAudioBuffer(
                source, segment: .init(sampleRange: 0..<1024, presentationTime: pts), formatDesc: format, asbd: asbd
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

        // Large (> 64 KB) audio chunk copies cleanly without truncation.
        let largeSource = try makeAudio(at: .zero, frames: 10_000, planar: true)
        let largeFormat = try #require(CMSampleBufferGetFormatDescription(largeSource))
        let largeASBD = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(largeFormat)).pointee
        let largeClean = try #require(RecordingWriter.createCleanAudioBuffer(
            largeSource, segment: .init(sampleRange: 0..<10_000, presentationTime: .zero),
            formatDesc: largeFormat, asbd: largeASBD
        ))
        let largeBlock = try #require(CMSampleBufferGetDataBuffer(largeClean))
        #expect(CMBlockBufferGetDataLength(largeBlock) == 80_000)
    }

    @Test("createCleanAudioBuffer handles concurrent multi-thread creation without races")
    func cleanAudioBufferConcurrentStress() async throws {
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
                            sharedSource, segment: seg, formatDesc: sharedFormat, asbd: asbd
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
    }
}
