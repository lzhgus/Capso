import Foundation
import AVFoundation
import CoreGraphics

public enum VideoThumbnail {
    public static func extractThumbnail(
        from url: URL,
        at time: CMTime = CMTime(seconds: 0.5, preferredTimescale: 600)
    ) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

        do {
            let (image, _) = try await generator.image(at: time)
            return image
        } catch {
            return nil
        }
    }

    public static func fileSize(at url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? Int64) ?? 0
    }

    public static func formattedFileSize(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }

    public static func formattedDuration(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
