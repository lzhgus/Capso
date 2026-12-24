// Packages/ExportKit/Sources/ExportKit/ExportProgressHelper.swift
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import SharedKit
import VideoToolbox

/// Thread-safe, monotonically non-decreasing progress & status reporter shared
/// across all export pipelines (`AVAssetExportSession`, `AVAssetReader`/`Writer`, GIF, M4A).
final class ExportProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastFraction: Double = 0.0
    private let progressHandler: (@Sendable (Double) -> Void)?
    private let statusHandler: (@Sendable (ExportStatus) -> Void)?

    init(
        progress: (@Sendable (Double) -> Void)?,
        status: (@Sendable (ExportStatus) -> Void)?
    ) {
        self.progressHandler = progress
        self.statusHandler = status
    }

    func report(stage: ExportStage, fraction: Double, forceEmit: Bool = false) {
        let clamped = min(1.0, max(0.0, fraction.isFinite ? fraction : 0.0))
        let emitted: Double?
        lock.lock()
        let next = max(lastFraction, clamped)
        if forceEmit || next > lastFraction || (lastFraction == 0.0 && clamped == 0.0) {
            lastFraction = next
            emitted = next
        } else {
            emitted = nil
        }
        lock.unlock()

        if let value = emitted {
            statusHandler?(ExportStatus(stage: stage, fractionCompleted: value))
            progressHandler?(value)
        }
    }

    func reportPTS(
        _ ptsSeconds: Double,
        startSeconds: Double = 0,
        totalDuration: Double,
        stage: ExportStage = .encoding,
        startFraction: Double = 0.05,
        endFraction: Double = 0.96,
        minStep: Double = 0.005
    ) {
        guard totalDuration > 0, ptsSeconds.isFinite else { return }
        let normalized = min(1.0, max(0.0, (ptsSeconds - startSeconds) / totalDuration))
        let mapped = startFraction + normalized * max(0.0, endFraction - startFraction)

        let emitted: Double?
        lock.lock()
        let next = max(lastFraction, min(1.0, mapped))
        if next - lastFraction >= minStep || lastFraction < startFraction {
            lastFraction = next
            emitted = next
        } else {
            emitted = nil
        }
        lock.unlock()

        if let value = emitted {
            statusHandler?(ExportStatus(stage: stage, fractionCompleted: value))
            progressHandler?(value)
        }
    }

    func finish() {
        lock.lock()
        lastFraction = 1.0
        lock.unlock()
        statusHandler?(ExportStatus(stage: .finalizing, fractionCompleted: 1.0))
        progressHandler?(1.0)
    }
}

/// Unchecked sendable box used strictly for reading thread-safe properties
/// (such as `AVAssetExportSession.progress`) or passing immutable thread-safe
/// CoreImage contexts (`CIContext`) across `@Sendable` boundaries in Swift 6.
final class UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) {
        self.value = value
    }
}

/// Thread-safe mutable slot for sharing a cancellation handle between a
/// continuation body and `withTaskCancellationHandler`'s `onCancel` closure.
final class LockedSlot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value?
    private var cancelled = false

    func store(_ value: Value) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        storage = value
        return cancelled
    }

    func markCancelledAndTake() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        return storage
    }
}

/// Safely stages export output to a unique sibling temporary file in the destination's
/// parent directory and atomically commits it into place only after export finalization.
///
/// This prevents exporters from deleting an existing destination (including overwriting
/// an imported local source video when `destination == source`) before reading finishes,
/// and leaves any pre-existing destination intact if export fails or is cancelled.
public struct ExportStagingFile: Sendable {
    public let destination: URL
    public let stagingURL: URL

    static func prepare(
        for destination: URL,
        fallbackExtension: String? = nil
    ) throws -> ExportStagingFile {
        let parentDir = destination.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw ExportError.exportSessionFailed("Could not prepare export directory: \(error.localizedDescription)")
        }

        return ExportStagingFile(destination: destination, fallbackExtension: fallbackExtension)
    }

    /// Reserve a unique sibling path when the encoder already prepares its output directory.
    public init(destination: URL, fallbackExtension: String? = nil) {
        self.destination = destination
        let rawExt = destination.pathExtension
        let ext = rawExt.isEmpty ? (fallbackExtension ?? "") : rawExt
        let fileName = ext.isEmpty
            ? ".capso-export-\(UUID().uuidString)"
            : ".capso-export-\(UUID().uuidString).\(ext)"
        stagingURL = destination.deletingLastPathComponent().appendingPathComponent(fileName)
    }

    /// Atomically commits `stagingURL` to `destination` via `replaceItemAt` when
    /// `destination` already exists, or `moveItem` when creating a new file.
    public func commit() throws {
        let fm = FileManager.default
        let destinationPath = destination.path(percentEncoded: false)
        do {
            if fm.fileExists(atPath: destinationPath) {
                _ = try fm.replaceItemAt(destination, withItemAt: stagingURL)
            } else {
                try fm.moveItem(at: stagingURL, to: destination)
            }
        } catch {
            throw ExportError.exportSessionFailed("Could not finalize exported file: \(error.localizedDescription)")
        }
    }

    /// Removes only the temporary staging file, never `destination`.
    public func cleanup() {
        try? FileManager.default.removeItem(at: stagingURL)
    }
}

/// Runs an `AVAssetExportSession` while polling `.progress` at a fixed interval
/// (default 150ms) and cancelling the poll task cleanly on completion or error.
enum ExportSessionRunner {
    static func export(
        session: AVAssetExportSession,
        to destination: URL,
        as fileType: AVFileType,
        stage: ExportStage = .encoding,
        startFraction: Double = 0.08,
        endFraction: Double = 0.98,
        pollIntervalMilliseconds: UInt64 = 150,
        tracker: ExportProgressTracker
    ) async throws {
        let fallbackExtension: String? = switch fileType {
        case .mp4: "mp4"
        case .mov: "mov"
        case .m4a: "m4a"
        default: nil
        }
        let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: fallbackExtension)
        defer { staging.cleanup() }

        tracker.report(stage: stage, fraction: startFraction, forceEmit: true)

        let sessionBox = UncheckedSendableBox(session)
        let pollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(pollIntervalMilliseconds))
                guard !Task.isCancelled else { break }
                let raw = Double(sessionBox.value.progress)
                if raw.isFinite, raw > 0 {
                    let mapped = startFraction + min(1.0, max(0.0, raw)) * (endFraction - startFraction)
                    tracker.report(stage: stage, fraction: mapped)
                }
            }
        }
        defer { pollTask.cancel() }

        do {
            try await session.export(to: staging.stagingURL, as: fileType)
        } catch is CancellationError {
            throw ExportError.cancelled
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }

        if Task.isCancelled {
            throw ExportError.cancelled
        }

        try staging.commit()
    }
}

/// Shared video encoding settings and safe codec fallback (HEVC -> H.264).
enum VideoCodecSettings {
    /// Returns true if this Mac has any VideoToolbox HEVC encoder (hardware preferred, software fallback).
    static func isHEVCEncoderAvailable() -> Bool {
        if VideoCodec.isHardwareHEVCSupported {
            return true
        }
        var encoderList: CFArray?
        let status = VTCopyVideoEncoderList(nil, &encoderList)
        guard status == noErr, let entries = encoderList as? [[String: Any]] else {
            return false
        }
        let codecKey = kVTVideoEncoderList_CodecType as String
        return entries.contains { entry in
            guard let entryCodec = entry[codecKey] as? NSNumber else { return false }
            return CMVideoCodecType(entryCodec.uint32Value) == kCMVideoCodecType_HEVC
        }
    }

    /// Resolves the requested codec to an encoder available on this machine,
    /// falling back safely from `.hevc` to `.h264` if HEVC is unavailable.
    static func resolvedCodec(for requested: VideoCodec) -> VideoCodec {
        switch requested {
        case .h264:
            return .h264
        case .hevc:
            return isHEVCEncoderAvailable() ? .hevc : .h264
        }
    }

    /// Computes even-aligned target video dimensions honoring `ExportQuality` max width.
    static func targetSize(for naturalSize: CGSize, quality: ExportQuality) -> CGSize {
        let absWidth = abs(naturalSize.width)
        let absHeight = abs(naturalSize.height)
        guard absWidth > 0, absHeight > 0 else {
            return CGSize(width: 2, height: 2)
        }

        let maxWidth: CGFloat? = switch quality {
        case .maximum: nil
        case .social: 1920
        case .web: 1280
        }

        let scale: CGFloat
        if let maxWidth, absWidth > maxWidth {
            scale = maxWidth / absWidth
        } else {
            scale = 1.0
        }

        let scaledW = absWidth * scale
        let scaledH = absHeight * scale
        let evenW = max(2, Int((scaledW / 2.0).rounded()) * 2)
        let evenH = max(2, Int((scaledH / 2.0).rounded()) * 2)
        return CGSize(width: CGFloat(evenW), height: CGFloat(evenH))
    }

    /// Computes oriented display size after applying a video track's `preferredTransform`.
    static func orientedSize(naturalSize: CGSize, preferredTransform: CGAffineTransform) -> CGSize {
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        return CGSize(width: abs(transformed.width), height: abs(transformed.height))
    }

    /// Returns true if `transform` is effectively the identity transform within floating-point tolerance.
    static func isIdentityTransform(_ transform: CGAffineTransform) -> Bool {
        let eps: CGFloat = 1e-4
        return abs(transform.a - 1) <= eps
            && abs(transform.b) <= eps
            && abs(transform.c) <= eps
            && abs(transform.d - 1) <= eps
            && abs(transform.tx) <= eps
            && abs(transform.ty) <= eps
    }

    static func videoOutputSettings(
        size: CGSize,
        fps: Double,
        quality: ExportQuality,
        codec: VideoCodec
    ) -> [String: Any] {
        let evenW = max(2, Int((abs(size.width) / 2.0).rounded()) * 2)
        let evenH = max(2, Int((abs(size.height) / 2.0).rounded()) * 2)
        let effectiveFPS = max(1.0, min(120.0, fps.isFinite && fps > 0 ? fps : 30.0))

        // Bits-per-pixel-per-frame baseline tuned per quality preset.
        let bpp: Double = switch quality {
        case .maximum: 0.22
        case .social: 0.14
        case .web: 0.09
        }
        let rawH264Bitrate = Double(evenW * evenH) * effectiveFPS * bpp
        let clampedH264Bitrate = min(30_000_000.0, max(250_000.0, rawH264Bitrate))

        switch codec {
        case .h264:
            return [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: evenW,
                AVVideoHeightKey: evenH,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(clampedH264Bitrate),
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoExpectedSourceFrameRateKey: Int(effectiveFPS.rounded()),
                ] as [String: Any],
            ]
        case .hevc:
            let hevcBitrate = max(200_000.0, clampedH264Bitrate * 0.65)
            return [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: evenW,
                AVVideoHeightKey: evenH,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(hevcBitrate),
                    AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                    AVVideoExpectedSourceFrameRateKey: Int(effectiveFPS.rounded()),
                ] as [String: Any],
            ]
        }
    }

    /// Creates a configured video `AVAssetWriterInput` with safe HEVC -> H.264 fallback.
    static func makeVideoWriterInput(
        for writer: AVAssetWriter,
        size: CGSize,
        fps: Double,
        quality: ExportQuality,
        requestedCodec: VideoCodec,
        colorProperties: [String: Any]? = nil
    ) throws -> (input: AVAssetWriterInput, resolvedCodec: VideoCodec) {
        let initialCodec = resolvedCodec(for: requestedCodec)
        var initialSettings = videoOutputSettings(
            size: size,
            fps: fps,
            quality: quality,
            codec: initialCodec
        )
        if let colorProperties {
            initialSettings[AVVideoColorPropertiesKey] = colorProperties
        }

        if writer.canApply(outputSettings: initialSettings, forMediaType: .video) {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: initialSettings)
            input.expectsMediaDataInRealTime = false
            return (input, initialCodec)
        }

        // Safe fallback to H.264 if HEVC settings were rejected by the writer.
        if initialCodec != .h264 {
            var fallbackSettings = videoOutputSettings(
                size: size,
                fps: fps,
                quality: quality,
                codec: .h264
            )
            if let colorProperties {
                fallbackSettings[AVVideoColorPropertiesKey] = colorProperties
            }
            if writer.canApply(outputSettings: fallbackSettings, forMediaType: .video) {
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: fallbackSettings)
                input.expectsMediaDataInRealTime = false
                return (input, .h264)
            }
        }

        throw ExportError.exportSessionFailed("Could not configure video encoder settings for \(requestedCodec.displayName).")
    }

    /// Returns whether the source video track's codec matches the requested `VideoCodec`.
    static func sourceTrack(_ track: AVAssetTrack, matches requestedCodec: VideoCodec) async -> Bool {
        guard let descriptions = try? await track.load(.formatDescriptions),
              let first = descriptions.first else {
            return requestedCodec == .h264
        }
        let subType = CMFormatDescriptionGetMediaSubType(first)
        switch requestedCodec {
        case .h264:
            return subType == kCMVideoCodecType_H264
        case .hevc:
            return subType == kCMVideoCodecType_HEVC || subType == kCMVideoCodecType_HEVCWithAlpha
        }
    }
}
