import CoreGraphics
import Foundation
import SharedKit

/// Encoding parameters shared by the exporters and the size estimate.
public enum ExportEncodingProfile: Sendable {
    static let maxGIFFrames = 600

    static func gifLimits(quality: ExportQuality) -> (fps: Double, maxWidth: CGFloat) {
        switch quality {
        case .maximum: (25, 1920)
        case .social: (20, 1080)
        case .web: (15, 720)
        }
    }

    /// GIF pixel size: fits the longest edge within `maxWidth`, never upscaled, always even.
    static func gifDimensions(sourceSize: CGSize, maxWidth: CGFloat) -> CGSize {
        let longest = max(sourceSize.width, sourceSize.height)
        guard maxWidth > 0, longest > maxWidth else { return sourceSize }
        let scale = maxWidth / longest
        return CGSize(
            width: max(2, (sourceSize.width * scale / 2).rounded() * 2),
            height: max(2, (sourceSize.height * scale / 2).rounded() * 2)
        )
    }

    /// Limits of H.264 and HEVC level 6.2, rounded down.
    static let maxEncodedPixels: CGFloat = 35_000_000
    static let maxEncodedEdge: CGFloat = 8192

    /// Output pixel size: fitted to the quality's box, or to what the encoders accept at
    /// maximum quality. Never upscaled, always even.
    public static func targetDimensions(sourceSize: CGSize, quality: ExportQuality) -> CGSize {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return CGSize(width: 2, height: 2) }
        let box = switch quality {
        case .maximum: CGSize(width: maxEncodedEdge, height: maxEncodedEdge)
        case .social: CGSize(width: 1920, height: 1080)
        case .web: CGSize(width: 1280, height: 720)
        }
        var scale = min(1, box.width / sourceSize.width, box.height / sourceSize.height)
        if quality == .maximum {
            scale = min(scale, (maxEncodedPixels / (sourceSize.width * sourceSize.height)).squareRoot())
        }
        let rounding: FloatingPointRoundingRule =
            scale < 1 && quality != .maximum ? .toNearestOrAwayFromZero : .down
        func even(_ value: CGFloat) -> CGFloat {
            max(2, (value * scale / 2).rounded(rounding) * 2)
        }
        return CGSize(width: even(sourceSize.width), height: even(sourceSize.height))
    }

    public static func videoBitrate(
        outputSize: CGSize,
        fps: Double,
        quality: ExportQuality,
        codec: VideoCodec
    ) -> Int {
        let pixels = Double(outputSize.width * outputSize.height)
        let effectiveFPS = max(1, min(120, fps))
        let bitsPerPixel = switch quality {
        case .maximum: 0.14
        case .social: 0.10
        case .web: 0.075
        }
        let codecFactor = switch codec {
        case .h264: 1.0
        case .hevc: 0.62
        }
        let bitrate = pixels * 30 * pow(effectiveFPS / 30, 0.75) * bitsPerPixel * codecFactor
        return Int(max(500_000, min(50_000_000, bitrate)))
    }

    public static func audioBitrate(quality: ExportQuality) -> Int {
        switch quality {
        case .maximum: 256_000
        case .social: 192_000
        case .web: 128_000
        }
    }
}

public enum ExportSizeEstimator: Sendable {
    private static let containerOverhead = 1.02
    private static let gifBytesPerPixel = 0.18

    public static func estimateBytes(
        duration: TimeInterval,
        sourceSize: CGSize,
        fps: Double,
        format: ExportFormat,
        quality: ExportQuality,
        codec: VideoCodec,
        hasAudio: Bool
    ) -> Int64 {
        guard duration.isFinite, duration > 0, sourceSize.width > 0, sourceSize.height > 0 else { return 0 }

        switch format {
        case .mp4:
            let video = ExportEncodingProfile.videoBitrate(
                outputSize: ExportEncodingProfile.targetDimensions(sourceSize: sourceSize, quality: quality),
                fps: fps,
                quality: quality,
                codec: codec
            )
            let audio = hasAudio ? ExportEncodingProfile.audioBitrate(quality: quality) : 0
            return Int64(Double(video + audio) * duration / 8 * containerOverhead)
        case .gif:
            let limits = ExportEncodingProfile.gifLimits(quality: quality)
            let frameCount = min(
                Double(ExportEncodingProfile.maxGIFFrames),
                (duration * min(max(1, fps), limits.fps)).rounded(.up)
            )
            let size = ExportEncodingProfile.gifDimensions(sourceSize: sourceSize, maxWidth: limits.maxWidth)
            return Int64(frameCount * size.width * size.height * gifBytesPerPixel)
        case .m4a:
            let audio = ExportEncodingProfile.audioBitrate(quality: quality)
            return Int64(Double(audio) * duration / 8 * containerOverhead)
        }
    }

    public static func formattedEstimate(
        duration: TimeInterval,
        sourceSize: CGSize,
        fps: Double,
        format: ExportFormat,
        quality: ExportQuality,
        codec: VideoCodec,
        hasAudio: Bool
    ) -> String {
        let bytes = estimateBytes(
            duration: duration,
            sourceSize: sourceSize,
            fps: fps,
            format: format,
            quality: quality,
            codec: codec,
            hasAudio: hasAudio
        )
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return "~" + formatter.string(fromByteCount: bytes)
    }
}
