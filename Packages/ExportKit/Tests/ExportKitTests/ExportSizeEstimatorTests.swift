import CoreGraphics
import ExportKit
import SharedKit
import Testing

@Suite("Export size estimate")
struct ExportSizeEstimatorTests {
    private let retina = CGSize(width: 2880, height: 1800)

    private func bytes(
        duration: Double = 10,
        size: CGSize = CGSize(width: 2880, height: 1800),
        fps: Double = 30,
        format: ExportFormat = .mp4,
        quality: ExportQuality = .maximum,
        codec: VideoCodec = .h264,
        hasAudio: Bool = true
    ) -> Int64 {
        ExportSizeEstimator.estimateBytes(
            duration: duration, sourceSize: size, fps: fps, format: format,
            quality: quality, codec: codec, hasAudio: hasAudio
        )
    }

    @Test("Dimensions fit the quality's box", arguments: [
        (CGSize(width: 2880, height: 1800), ExportQuality.maximum, CGSize(width: 2880, height: 1800)),
        (CGSize(width: 2880, height: 1800), .social, CGSize(width: 1728, height: 1080)),
        (CGSize(width: 2880, height: 1800), .web, CGSize(width: 1152, height: 720)),
        (CGSize(width: 3840, height: 2160), .social, CGSize(width: 1920, height: 1080)),
        (CGSize(width: 1080, height: 1920), .social, CGSize(width: 608, height: 1080)),
        (CGSize(width: 640, height: 480), .web, CGSize(width: 640, height: 480)),
        (CGSize(width: 641, height: 481), .maximum, CGSize(width: 640, height: 480)),
        (CGSize(width: 641, height: 481), .web, CGSize(width: 640, height: 480)),
        (CGSize(width: 1, height: 1), .maximum, CGSize(width: 2, height: 2)),
        (CGSize(width: 10000, height: 4), .web, CGSize(width: 1280, height: 2)),
    ])
    func dimensions(source: CGSize, quality: ExportQuality, expected: CGSize) {
        #expect(ExportEncodingProfile.targetDimensions(sourceSize: source, quality: quality) == expected)
    }

    @Test("Maximum quality stays within what the encoders accept", arguments: [
        CGSize(width: 5200, height: 9246), CGSize(width: 6096, height: 10838),
        CGSize(width: 10838, height: 6096), CGSize(width: 20000, height: 100),
    ])
    func encoderLimit(source: CGSize) {
        let size = ExportEncodingProfile.targetDimensions(sourceSize: source, quality: .maximum)
        #expect(size.width * size.height <= 35_000_000 && max(size.width, size.height) <= 8192, "\(size)")
        #expect(size.width * size.height > 30_000_000 || max(size.width, size.height) > 8180, "\(size)")
        #expect(Int(size.width) % 2 == 0 && Int(size.height) % 2 == 0)
        #expect(abs(size.height - size.width * source.height / source.width) <= 4, "\(size)")
    }

    @Test("Sizes up to 4K, also reframed, are left alone", arguments: [
        CGSize(width: 3840, height: 2160), CGSize(width: 2920, height: 5192), CGSize(width: 3920, height: 6968),
        CGSize(width: 5120, height: 2880),
    ])
    func belowEncoderLimit(source: CGSize) {
        #expect(ExportEncodingProfile.targetDimensions(sourceSize: source, quality: .maximum) == source)
    }

    @Test("Bitrate follows the profile and stays within limits")
    func bitrate() {
        let hd = CGSize(width: 1920, height: 1080)
        func rate(_ size: CGSize, _ fps: Double, _ quality: ExportQuality, _ codec: VideoCodec) -> Int {
            ExportEncodingProfile.videoBitrate(outputSize: size, fps: fps, quality: quality, codec: codec)
        }
        #expect(rate(hd, 30, .maximum, .h264) == 8_709_120)
        #expect(rate(hd, 30, .maximum, .hevc) < rate(hd, 30, .maximum, .h264))
        #expect(rate(hd, 30, .maximum, .h264) > rate(hd, 30, .social, .h264))
        #expect(rate(hd, 30, .social, .h264) > rate(hd, 30, .web, .h264))
        let sixty = rate(hd, 60, .maximum, .h264)
        #expect(sixty > rate(hd, 30, .maximum, .h264) && sixty < 2 * rate(hd, 30, .maximum, .h264))
        #expect(rate(CGSize(width: 16, height: 16), 30, .web, .hevc) == 500_000)
        #expect(rate(CGSize(width: 7680, height: 4320), 120, .maximum, .h264) == 50_000_000)
    }

    @Test("MP4 estimates move the right way")
    func mp4Monotonic() {
        #expect(bytes(quality: .maximum) > bytes(quality: .social))
        #expect(bytes(quality: .social) > bytes(quality: .web))
        #expect(bytes(codec: .hevc) < bytes(codec: .h264))
        #expect(bytes(duration: 20) > bytes(duration: 10))
        #expect(bytes(hasAudio: true) > bytes(hasAudio: false))
    }

    @Test("GIF estimates are bounded by the frame cap")
    func gif() {
        #expect(bytes(format: .gif, quality: .maximum) > bytes(format: .gif, quality: .social))
        #expect(bytes(format: .gif, quality: .social) > bytes(format: .gif, quality: .web))
        #expect(bytes(duration: 600, format: .gif) == bytes(duration: 60, format: .gif))
        #expect(bytes(duration: 1, size: CGSize(width: 100, height: 100), format: .gif) == 45_000)
    }

    @Test("Invalid input estimates to zero")
    func invalid() {
        #expect(bytes(duration: 0) == 0)
        #expect(bytes(duration: -1) == 0)
        #expect(bytes(duration: .nan) == 0)
        #expect(bytes(size: .zero) == 0)
    }

    @Test("Formatted estimate is marked as approximate")
    func formatted() {
        let text = ExportSizeEstimator.formattedEstimate(
            duration: 10, sourceSize: retina, fps: 30, format: .mp4,
            quality: .maximum, codec: .h264, hasAudio: true
        )
        #expect(text.hasPrefix("~"))
        #expect(text.contains("MB"))
    }
}
