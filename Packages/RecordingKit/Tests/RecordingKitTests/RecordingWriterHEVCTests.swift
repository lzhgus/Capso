// Packages/RecordingKit/Tests/RecordingKitTests/RecordingWriterHEVCTests.swift

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
import enum SharedKit.VideoCodec
@testable import RecordingKit

@Suite("RecordingWriter HEVC support")
struct RecordingWriterHEVCTests {

    @Test("effectiveCodec selects HEVC only when requested and hardware-supported")
    func effectiveCodecSelection() {
        #expect(RecordingWriter.effectiveCodec(for: .h264, hevcSupported: true) == .h264)
        #expect(RecordingWriter.effectiveCodec(for: .h264, hevcSupported: false) == .h264)
        #expect(RecordingWriter.effectiveCodec(for: .hevc, hevcSupported: true) == .hevc)
        #expect(RecordingWriter.effectiveCodec(for: .hevc, hevcSupported: false) == .h264)
    }

    @Test("videoOutputSettings configures HEVC Main AutoLevel with ~0.65x bitrate and falls back safely to H.264")
    func videoOutputSettingsForHEVCAndFallback() throws {
        let h264Settings = RecordingWriter.videoOutputSettings(
            width: 1920,
            height: 1080,
            fps: 30,
            codec: .h264,
            hevcSupported: true
        )
        let hevcSettings = RecordingWriter.videoOutputSettings(
            width: 1920,
            height: 1080,
            fps: 30,
            codec: .hevc,
            hevcSupported: true
        )
        let fallbackSettings = RecordingWriter.videoOutputSettings(
            width: 1920,
            height: 1080,
            fps: 30,
            codec: .hevc,
            hevcSupported: false
        )

        #expect(h264Settings[AVVideoCodecKey] as? AVVideoCodecType == .h264)
        #expect(hevcSettings[AVVideoCodecKey] as? AVVideoCodecType == .hevc)
        #expect(fallbackSettings[AVVideoCodecKey] as? AVVideoCodecType == .h264)

        let h264Props = try #require(h264Settings[AVVideoCompressionPropertiesKey] as? [String: Any])
        let hevcProps = try #require(hevcSettings[AVVideoCompressionPropertiesKey] as? [String: Any])
        let fallbackProps = try #require(fallbackSettings[AVVideoCompressionPropertiesKey] as? [String: Any])

        #expect(hevcProps[AVVideoProfileLevelKey] as? String == (kVTProfileLevel_HEVC_Main_AutoLevel as String))
        #expect(hevcProps[AVVideoAllowFrameReorderingKey] as? Bool == false)
        #expect(fallbackProps[AVVideoProfileLevelKey] as? String == AVVideoProfileLevelH264HighAutoLevel)

        let h264Bitrate = try #require(h264Props[AVVideoAverageBitRateKey] as? Int)
        let hevcBitrate = try #require(hevcProps[AVVideoAverageBitRateKey] as? Int)
        let fallbackBitrate = try #require(fallbackProps[AVVideoAverageBitRateKey] as? Int)

        let ratio = Double(hevcBitrate) / Double(h264Bitrate)
        #expect(abs(ratio - 0.65) < 0.01, "Expected HEVC bitrate ~0.65x H.264, got ratio \(ratio)")
        #expect(fallbackBitrate == h264Bitrate)
    }

    @Test("RecordingWriter writes a valid HEVC movie when hardware HEVC is available")
    @MainActor
    func endToEndHEVCWrite() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_hevc_test_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let config = RecordingConfig(
            target: .window(windowID: 0),
            profile: .init(format: .mp4, resolution: .original, fps: 30),
            captureSystemAudio: false,
            captureMicrophone: false,
            showCursor: true,
            codec: .hevc
        )
        let writer = RecordingWriter()
        try writer.setup(outputURL: url, config: config, videoWidth: 320, videoHeight: 240)
        let expectedCodec: VideoCodec = VideoCodec.hevc.isHardwareSupported ? .hevc : .h264
        #expect(writer.activeCodec == expectedCodec)

        writer.activate()
        let frameDuration = CMTime(value: 1, timescale: 30)
        for index in 0..<10 {
            let pts = CMTime(value: Int64(index), timescale: 30)
            writer.appendVideo(try makeNV12Frame(width: 320, height: 240, pts: pts, duration: frameDuration))
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(writer.hasWrittenFrames)

        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)

        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        try #require(videoTracks.count == 1)
        let formatDescriptions = try await videoTracks[0].load(.formatDescriptions)
        let desc = try #require(formatDescriptions.first)
        let expectedSubType: FourCharCode = expectedCodec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        #expect(CMFormatDescriptionGetMediaSubType(desc) == expectedSubType)

        let duration = try await asset.load(.duration).seconds
        #expect(duration > 0.1)
    }

    @Test("RecordingWriter safely falls back to H.264 when HEVC hardware support is unavailable")
    @MainActor
    func endToEndHEVCFallbackToH264() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_hevc_fallback_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let config = RecordingConfig(
            target: .window(windowID: 0),
            profile: .init(format: .mp4, resolution: .original, fps: 30),
            captureSystemAudio: false,
            captureMicrophone: false,
            showCursor: true,
            codec: .hevc
        )
        let writer = RecordingWriter()
        try writer.setup(
            outputURL: url,
            config: config,
            videoWidth: 320,
            videoHeight: 240,
            hevcSupported: false
        )
        #expect(writer.activeCodec == .h264)

        writer.activate()
        let frameDuration = CMTime(value: 1, timescale: 30)
        for index in 0..<6 {
            let pts = CMTime(value: Int64(index), timescale: 30)
            writer.appendVideo(try makeNV12Frame(width: 320, height: 240, pts: pts, duration: frameDuration))
            try await Task.sleep(for: .milliseconds(10))
        }
        writer.deactivate()
        await writer.finalize()
        #expect(writer.error == nil)

        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let desc = try #require(try await videoTracks[0].load(.formatDescriptions).first)
        #expect(CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_H264)
    }

    // MARK: - Helpers

    private func makeNV12Frame(
        width: Int,
        height: Int,
        pts: CMTime,
        duration: CMTime
    ) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &buffer
        )
        try #require(status == kCVReturnSuccess)
        let image = try #require(buffer)
        try #require(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        for plane in 0..<CVPixelBufferGetPlaneCount(image) {
            if let base = CVPixelBufferGetBaseAddressOfPlane(image, plane) {
                let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                let planeHeight = CVPixelBufferGetHeightOfPlane(image, plane)
                memset(base, plane == 0 ? 64 : 128, bytesPerRow * planeHeight)
            }
        }
        return try CMSampleBuffer(
            imageBuffer: image,
            formatDescription: CMVideoFormatDescription(imageBuffer: image),
            sampleTiming: CMSampleTimingInfo(
                duration: duration,
                presentationTimeStamp: pts,
                decodeTimeStamp: .invalid
            )
        )
    }
}
