import AVFoundation
import Testing
@testable import RecordingKit

@Suite("Recording writer")
struct RecordingWriterTests {
    @Test("Consecutive microphone buffers produce a microphone track")
    func microphoneOnly() async throws {
        try await checkRecording(systemAudioFirst: false)
    }

    @Test("System audio before the first microphone buffer preserves both tracks")
    func systemAudioFirst() async throws {
        try await checkRecording(systemAudioFirst: true)
    }

    @MainActor
    private func checkRecording(systemAudioFirst: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let config = RecordingConfig(windowID: 0, captureSystemAudio: systemAudioFirst, captureMicrophone: true)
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
            if systemAudioFirst { writer.appendSystemAudio(sample) }
            writer.appendMicAudio(sample)
            // Real-time writer inputs can drop buffers if fed faster than the encoder.
            try await Task.sleep(for: .seconds(bufferDuration.seconds))
        }
        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(tracks.count == (systemAudioFirst ? 2 : 1))
        for track in tracks {
            let range = try await track.load(.timeRange)
            #expect(range.duration > bufferDuration)
        }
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
}
