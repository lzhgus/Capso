// Packages/ExportKit/Sources/ExportKit/ExportProgressHelper.swift
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import SharedKit
import VideoToolbox

extension BoundedBlockingExecutor {
    /// Dedicated executor for synchronous audio PCM analysis (`AudioAnalysisStore`, `AudioMixHelper`)
    /// so live editor ducking/loudness previews never queue behind long GIF/MP4 exports.
    static let exportAudio = BoundedBlockingExecutor(
        maxConcurrentOperations: 2,
        queueLabel: "com.capso.exportkit.audio.executor"
    )

    /// Dedicated executor for synchronous video/GIF decode, CoreImage rendering, and ImageIO finalize.
    static let exportMedia = BoundedBlockingExecutor(
        maxConcurrentOperations: 2,
        queueLabel: "com.capso.exportkit.media.executor"
    )
}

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

/// Safely stages export output in a hidden sibling folder (or lone sibling file when
/// initialized directly) in the destination's parent directory and atomically commits it into
/// place only after export finalization.
///
/// Using a hidden sibling folder for `prepare(for:fallbackExtension:)` ensures that any
/// `.sb-*` or ImageIO/AVFoundation scratch files created next to the output are wiped cleanly
/// on failure, cancellation, or completion, while leaving any pre-existing destination intact.
public struct ExportStagingFile: Sendable {
    public let destination: URL
    public let stagingURL: URL
    private let stagingDirectory: URL?

    static func prepare(
        for destination: URL,
        fallbackExtension: String? = nil
    ) throws -> ExportStagingFile {
        let fm = FileManager.default
        let parentDir = destination.deletingLastPathComponent()
        let folder = parentDir.appendingPathComponent(
            ".capso-export-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch {
            throw ExportError.exportSessionFailed("Could not prepare export directory: \(error.localizedDescription)")
        }

        let rawExt = destination.pathExtension
        let ext = rawExt.isEmpty ? (fallbackExtension ?? "tmp") : rawExt
        let fileURL = folder.appendingPathComponent("export.\(ext)")
        return ExportStagingFile(
            destination: destination,
            stagingURL: fileURL,
            stagingDirectory: folder
        )
    }

    private init(destination: URL, stagingURL: URL, stagingDirectory: URL?) {
        self.destination = destination
        self.stagingURL = stagingURL
        self.stagingDirectory = stagingDirectory
    }

    /// Reserve a unique sibling path when the encoder already prepares its output directory.
    public init(destination: URL, fallbackExtension: String? = nil) {
        self.destination = destination
        let rawExt = destination.pathExtension
        let ext = rawExt.isEmpty ? (fallbackExtension ?? "") : rawExt
        let fileName = ext.isEmpty
            ? ".capso-export-\(UUID().uuidString)"
            : ".capso-export-\(UUID().uuidString).\(ext)"
        self.stagingURL = destination.deletingLastPathComponent().appendingPathComponent(fileName)
        self.stagingDirectory = nil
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

    /// Removes the temporary staging folder (including any `.sb-*` scratch files) or lone
    /// staging file, never `destination`.
    public func cleanup() {
        try? FileManager.default.removeItem(at: stagingDirectory ?? stagingURL)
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
    static func resolvedCodec(
        for requested: VideoCodec,
        hevcEncoderAvailable: () -> Bool = isHEVCEncoderAvailable
    ) -> VideoCodec {
        switch requested {
        case .h264:
            return .h264
        case .hevc:
            return hevcEncoderAvailable() ? .hevc : .h264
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

/// The properties of a recording's video track shared across MP4, Cut, Compositor, and GIF exporters.
struct SourceVideo {
    let track: AVAssetTrack
    let naturalSize: CGSize
    let preferredTransform: CGAffineTransform
    /// The average frame rate, which can be low for a recording of a mostly still screen.
    let fps: Double
    /// The rate at which the video's closest frames follow each other, for rendering at an
    /// even rate without dropping movement.
    let steadyFPS: Double
    let formatDescription: CMFormatDescription?

    static func load(from asset: AVAsset) async throws -> SourceVideo {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.frameExtractionFailed
        }
        let (naturalSize, transform, rate, minFrameDuration, formats) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .minFrameDuration, .formatDescriptions
        )
        let fps = rate > 0 ? Double(rate) : 30
        let peakFPS = minFrameDuration.seconds > 0 ? 1 / minFrameDuration.seconds : fps
        return SourceVideo(
            track: track,
            naturalSize: naturalSize,
            preferredTransform: transform,
            fps: fps,
            // Capped, as uneven timing can bring two frames arbitrarily close.
            steadyFPS: max(fps, min(60, peakFPS)),
            formatDescription: formats.first
        )
    }

    var mediaSubType: CMVideoCodecType? {
        formatDescription.map { CMFormatDescriptionGetMediaSubType($0) }
    }

    /// Size as displayed, after `preferredTransform`.
    var displaySize: CGSize {
        let rect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        return CGSize(width: abs(rect.width), height: abs(rect.height))
    }

    /// Writer inputs take pre-rotation dimensions plus a transform, whose translation
    /// has to shrink along with the frame.
    func encodingGeometry(forDisplaySize target: CGSize) -> (size: CGSize, transform: CGAffineTransform) {
        let display = displaySize
        var transform = preferredTransform
        transform.tx *= target.width / display.width
        transform.ty *= target.height / display.height
        let isQuarterTurn = abs(transform.a) < 0.01 && abs(transform.d) < 0.01
        let size = isQuarterTurn ? CGSize(width: target.height, height: target.width) : target
        return (size, transform)
    }
}

extension VideoCodec {
    var mediaSubType: CMVideoCodecType {
        switch self {
        case .h264: kCMVideoCodecType_H264
        case .hevc: kCMVideoCodecType_HEVC
        }
    }
}
