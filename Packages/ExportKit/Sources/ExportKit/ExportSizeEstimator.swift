import CoreGraphics
import Foundation
import os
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

    private struct LocaleByteFormatCache {
        var needsRefresh: Bool
        var decimalSeparator: String
        var kbSuffix: String
        var mbSuffix: String
        var gbSuffix: String
        var supportsFastASCII: Bool
        var fallback: ByteCountFormatter
    }

    private static let formatCache: OSAllocatedUnfairLock<LocaleByteFormatCache> = {
        let lock = OSAllocatedUnfairLock(uncheckedState: makeLocaleCache())
        _ = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            lock.withLockUnchecked { $0.needsRefresh = true }
        }
        return lock
    }()

    private static func makeLocaleCache() -> LocaleByteFormatCache {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false

        // Probe exact localized unit suffixes from ByteCountFormatter once per locale.
        let kbSample = formatter.string(fromByteCount: 1_000)
        let mbSample = formatter.string(fromByteCount: 1_200_000)
        let gbSample = formatter.string(fromByteCount: 1_250_000_000)

        let supportsASCII = kbSample.hasPrefix("1")
            && mbSample.hasPrefix("1")
            && gbSample.hasPrefix("1")
            && mbSample.count >= 4
            && gbSample.count >= 5
            && mbSample.dropFirst(2).hasPrefix("2")
            && gbSample.dropFirst(2).hasPrefix("25")

        let decimalSep: String
        let kbSuffix: String
        let mbSuffix: String
        let gbSuffix: String
        if supportsASCII {
            kbSuffix = String(kbSample.dropFirst(1))
            let mbAfter1 = mbSample.dropFirst(1)
            decimalSep = String(mbAfter1.prefix(1))
            let mbAfterDigit = mbAfter1.dropFirst(2) // drop separator + "2"
            mbSuffix = String(mbAfterDigit)
            let gbAfterDigits = gbSample.dropFirst(4) // drop "1" + sep + "25"
            gbSuffix = String(gbAfterDigits)
        } else {
            decimalSep = "."
            kbSuffix = " KB"
            mbSuffix = " MB"
            gbSuffix = " GB"
        }

        return LocaleByteFormatCache(
            needsRefresh: false,
            decimalSeparator: decimalSep,
            kbSuffix: kbSuffix,
            mbSuffix: mbSuffix,
            gbSuffix: gbSuffix,
            supportsFastASCII: supportsASCII,
            fallback: formatter
        )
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
        return formatByteCount(bytes)
    }

    static func formatByteCount(_ bytes: Int64) -> String {
        formatCache.withLockUnchecked { cache in
            if cache.needsRefresh {
                cache = makeLocaleCache()
            }
            guard cache.supportsFastASCII, bytes >= 1_000, bytes < 999_995_000_000 else {
                return "~" + cache.fallback.string(fromByteCount: bytes)
            }

            if bytes < 999_500 {
                // Decimal KB rounded to nearest integer (matches ByteCountFormatter .file).
                let kb = (bytes + 500) / 1_000
                return "~\(kb)\(cache.kbSuffix)"
            }
            if bytes < 999_950_000 {
                // Decimal MB with up to 1 fractional digit (trailing .0 omitted).
                let tenths = (bytes + 50_000) / 100_000
                let whole = tenths / 10
                let frac = tenths % 10
                if frac == 0 {
                    return "~\(whole)\(cache.mbSuffix)"
                }
                return "~\(whole)\(cache.decimalSeparator)\(frac)\(cache.mbSuffix)"
            }
            // Decimal GB with up to 2 fractional digits (trailing zeros omitted).
            let hundredths = (bytes + 5_000_000) / 10_000_000
            let whole = hundredths / 100
            let frac = hundredths % 100
            if frac == 0 {
                return "~\(whole)\(cache.gbSuffix)"
            }
            if frac % 10 == 0 {
                return "~\(whole)\(cache.decimalSeparator)\(frac / 10)\(cache.gbSuffix)"
            }
            if frac < 10 {
                return "~\(whole)\(cache.decimalSeparator)0\(frac)\(cache.gbSuffix)"
            }
            return "~\(whole)\(cache.decimalSeparator)\(frac)\(cache.gbSuffix)"
        }
    }
}
