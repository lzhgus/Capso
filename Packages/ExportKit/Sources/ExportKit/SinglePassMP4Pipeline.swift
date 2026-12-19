import AVFoundation
import CoreMedia
import EditorKit
import Foundation
import os
import SharedKit

/// Writes an MP4 in one decode/encode pass: cuts, compositing, scaling, codec
/// conversion and audio mix-down all happen between a single reader and writer.
enum SinglePassMP4Pipeline {
    typealias ProgressHandler = @Sendable (Double) -> Void
    typealias StatusHandler = @Sendable (ExportStatus) -> Void
    private typealias MixTrack = (track: AVAssetTrack, volume: Float)

    static func export(
        source: URL,
        trimRegions: [TrimRegion] = [],
        timeRange: CMTimeRange? = nil,
        effects: FrameEffects? = nil,
        quality: ExportQuality,
        codec: VideoCodec,
        audioMix: [AudioTrackMix] = [],
        destination: URL,
        progress: ProgressHandler?,
        status: StatusHandler?
    ) async throws -> URL {
        status?(ExportStatus(stage: .preparing, fractionCompleted: 0))

        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration)
        let video = try await SourceVideo.load(from: asset)
        let audioTracks: [MixTrack] = try await asset.loadTracks(withMediaType: .audio)
            .enumerated()
            .map { index, track in
                (track, audioMix.first { $0.id == index }?.effectiveVolume ?? 1)
            }
        let fullRange = CMTimeRange(start: .zero, duration: duration)
        let playRange = timeRange.map { fullRange.intersection($0) } ?? fullRange
        guard playRange.duration > .zero else {
            throw ExportError.exportSessionFailed("Nothing to export in the selected time range")
        }

        let keptRanges = TrimRegion.keptRanges(duration: duration.seconds, removing: trimRegions)
        let isUncut = CompositionTimeline(keptRanges: keptRanges)
            .isFullUnmodified(sourceDuration: duration.seconds)

        let canPassThrough = effects == nil && isUncut
            && video.mediaSubType == codec.mediaSubType
            && ExportEncodingProfile.targetDimensions(sourceSize: video.displaySize, quality: quality)
                == ExportEncodingProfile.targetDimensions(sourceSize: video.displaySize, quality: .maximum)

        try await ExportStaging.write(to: destination) { stagingURL in
            if canPassThrough {
                try await exportPassthrough(
                    asset: asset,
                    video: video,
                    audioTracks: audioTracks,
                    range: playRange,
                    isFullRange: playRange == fullRange,
                    quality: quality,
                    destination: stagingURL,
                    progress: progress,
                    status: status
                )
            } else {
                try await exportEncoded(
                    asset: asset,
                    video: video,
                    audioTracks: audioTracks,
                    keptRanges: clip(keptRanges, to: playRange),
                    isFullRange: isUncut && playRange == fullRange,
                    effects: effects,
                    quality: quality,
                    codec: codec,
                    destination: stagingURL,
                    progress: progress,
                    status: status
                )
            }
        }

        status?(ExportStatus(stage: .finalizing, fractionCompleted: 1.0))
        progress?(1.0)
        return destination
    }

    private static func clip(
        _ ranges: [TrimRegion.TimeRange],
        to limit: CMTimeRange
    ) -> [TrimRegion.TimeRange] {
        ranges.compactMap { range in
            let start = max(range.start, limit.start.seconds)
            let end = min(range.end, limit.end.seconds)
            return end > start ? TrimRegion.TimeRange(start: start, end: end) : nil
        }
    }

    // MARK: - Passthrough

    private static func exportPassthrough(
        asset: AVURLAsset,
        video: SourceVideo,
        audioTracks: [MixTrack],
        range: CMTimeRange,
        isFullRange: Bool,
        quality: ExportQuality,
        destination: URL,
        progress: ProgressHandler?,
        status: StatusHandler?
    ) async throws {
        status?(ExportStatus(stage: .encoding, fractionCompleted: 0.05))

        if audioTracks.count <= 1, !hasCustomVolume(audioTracks) {
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                throw ExportError.exportSessionFailed("Could not create passthrough export session")
            }
            session.shouldOptimizeForNetworkUse = true
            if !isFullRange { session.timeRange = range }
            do {
                try await session.export(to: destination, as: .mp4)
                try Task.checkCancellation()
            } catch {
                if Task.isCancelled || error is CancellationError { throw ExportError.cancelled }
                throw ExportError.exportSessionFailed(error.localizedDescription)
            }
            return
        }

        // Recordings with system audio + microphone carry two audio tracks, but most
        // consumer tools only read the first. Copy the video and mix the audio. (issue #55)
        // Custom volumes need the same treatment, since a copied track can't be attenuated.
        let videoOutput = AVAssetReaderTrackOutput(track: video.track, outputSettings: nil)
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: video.formatDescription
        )
        videoInput.transform = video.preferredTransform

        try await transcode(
            asset: asset,
            readRange: isFullRange ? nil : range,
            sessionRange: range,
            video: (videoOutput, videoInput),
            audioTracks: audioTracks,
            quality: quality,
            destination: destination,
            stage: .encoding,
            progress: progress,
            status: status
        )
    }

    // MARK: - Encode

    private static func exportEncoded(
        asset: AVURLAsset,
        video: SourceVideo,
        audioTracks: [MixTrack],
        keptRanges: [TrimRegion.TimeRange],
        isFullRange: Bool,
        effects: FrameEffects?,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL,
        progress: ProgressHandler?,
        status: StatusHandler?
    ) async throws {
        var workingAsset: AVAsset = asset
        var videoTrack = video.track
        var workingAudio = audioTracks
        var totalDuration = try await asset.load(.duration)
        var timeline = CompositionTimeline(keptRanges: keptRanges)

        if !isFullRange {
            status?(ExportStatus(stage: .trimming, fractionCompleted: 0.02))
            let built = try await CompositionTimeline.buildComposition(from: asset, keptRanges: keptRanges)
            guard let track = try await built.composition.loadTracks(withMediaType: .video).first else {
                throw ExportError.frameExtractionFailed
            }
            workingAsset = built.composition
            videoTrack = track
            workingAudio = built.audioTracks.map { ($0.track, audioTracks[$0.sourceIndex].volume) }
            totalDuration = built.duration
            timeline = built.timeline
        }

        let contentSize = effects?.compositor.outputSize ?? video.displaySize
        let targetSize = ExportEncodingProfile.targetDimensions(sourceSize: contentSize, quality: quality)
        let output: AVAssetReaderOutput
        var encodedSize = targetSize
        var transform = CGAffineTransform.identity
        var colorProperties: [String: Any]?

        if let effects {
            let compositionOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [videoTrack],
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            )
            compositionOutput.videoComposition = try await effects.makeVideoComposition(
                for: workingAsset,
                timeline: timeline,
                targetSize: targetSize,
                fps: video.fps
            )
            output = compositionOutput
            colorProperties = FrameEffects.outputColorProperties
        } else {
            output = AVAssetReaderTrackOutput(
                track: videoTrack,
                outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                ]
            )
            (encodedSize, transform) = video.encodingGeometry(forDisplaySize: targetSize)
        }

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings(
            size: encodedSize,
            fps: video.fps,
            quality: quality,
            codec: codec,
            colorProperties: colorProperties
        ))
        input.transform = transform

        try await transcode(
            asset: workingAsset,
            readRange: nil,
            sessionRange: CMTimeRange(start: .zero, duration: totalDuration),
            video: (output, input),
            audioTracks: workingAudio,
            quality: quality,
            destination: destination,
            stage: effects == nil ? .encoding : .compositing,
            progress: progress,
            status: status
        )
    }

    private static func videoSettings(
        size: CGSize,
        fps: Double,
        quality: ExportQuality,
        codec: VideoCodec,
        colorProperties: [String: Any]?
    ) -> [String: Any] {
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: ExportEncodingProfile.videoBitrate(
                outputSize: size, fps: fps, quality: quality, codec: codec
            ),
            AVVideoExpectedSourceFrameRateKey: max(1, Int(fps.rounded())),
        ]
        if codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        var settings: [String: Any] = [
            AVVideoCodecKey: codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: compression,
        ]
        settings[AVVideoColorPropertiesKey] = colorProperties
        return settings
    }

    // MARK: - Reader → writer

    private static func transcode(
        asset: AVAsset,
        readRange: CMTimeRange?,
        sessionRange: CMTimeRange,
        video: (output: AVAssetReaderOutput, input: AVAssetWriterInput),
        audioTracks: [MixTrack],
        quality: ExportQuality,
        destination: URL,
        stage: ExportStage,
        progress: ProgressHandler?,
        status: StatusHandler?
    ) async throws {
        if Task.isCancelled { throw ExportError.cancelled }

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
        if let readRange { reader.timeRange = readRange }
        writer.shouldOptimizeForNetworkUse = true

        var lanes = [video]
        if audioTracks.contains(where: { $0.volume > 0 }) {
            lanes.append(audioLane(tracks: audioTracks, quality: quality))
        }
        for lane in lanes {
            lane.output.alwaysCopiesSampleData = false
            lane.input.expectsMediaDataInRealTime = false
            guard reader.canAdd(lane.output), writer.canAdd(lane.input) else {
                throw ExportError.exportSessionFailed("Unsupported media configuration")
            }
            reader.add(lane.output)
            writer.add(lane.input)
        }

        let job = TranscodeJob(reader: reader, writer: writer, lanes: lanes, sessionRange: sessionRange)
        try await job.run { fraction in
            progress?(fraction)
            status?(ExportStatus(stage: stage, fractionCompleted: fraction))
        }
    }

    private static func hasCustomVolume(_ tracks: [MixTrack]) -> Bool {
        tracks.contains { abs($0.volume - 1) >= 0.001 }
    }

    /// Sums every audio track, at its own volume, into one 48 kHz stereo AAC track.
    private static func audioLane(
        tracks: [MixTrack],
        quality: ExportQuality
    ) -> (output: AVAssetReaderOutput, input: AVAssetWriterInput) {
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks.map(\.track), audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        if hasCustomVolume(tracks) {
            let mix = AVMutableAudioMix()
            mix.inputParameters = tracks.map { track, volume in
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.setVolume(volume, at: .zero)
                return parameters
            }
            output.audioMix = mix
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: ExportEncodingProfile.audioBitrate(quality: quality),
        ])
        return (output, input)
    }
}

// MARK: - SourceVideo

/// The properties of a recording's video track that the exporters need.
struct SourceVideo {
    let track: AVAssetTrack
    let naturalSize: CGSize
    let preferredTransform: CGAffineTransform
    let fps: Double
    let formatDescription: CMFormatDescription?

    static func load(from asset: AVAsset) async throws -> SourceVideo {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.frameExtractionFailed
        }
        let (naturalSize, transform, rate, formats) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions
        )
        return SourceVideo(
            track: track,
            naturalSize: naturalSize,
            preferredTransform: transform,
            fps: rate > 0 ? Double(rate) : 30,
            formatDescription: formats.first
        )
    }

    var mediaSubType: CMVideoCodecType? {
        formatDescription.map { CMFormatDescriptionGetMediaSubType($0) }
    }

    /// Size as displayed, after `preferredTransform`.
    var displaySize: CGSize {
        let rect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        return CGSize(width: rect.width, height: rect.height)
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

private extension VideoCodec {
    var mediaSubType: CMVideoCodecType {
        switch self {
        case .h264: kCMVideoCodecType_H264
        case .hevc: kCMVideoCodecType_HEVC
        }
    }
}

// MARK: - TranscodeJob

/// Drains reader outputs into writer inputs on a private queue.
///
/// `@unchecked Sendable`: the AVFoundation objects are only touched from `queue`
/// until draining ends, and from the awaiting task after that. Only the
/// lock-protected `cancelled` flag is shared.
private final class TranscodeJob: @unchecked Sendable {
    typealias Lane = (output: AVAssetReaderOutput, input: AVAssetWriterInput)

    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    /// The video lane comes first; its timestamps drive progress.
    private let lanes: [Lane]
    private let sessionRange: CMTimeRange
    private let queue = DispatchQueue(label: "com.capso.export.drain", qos: .userInitiated)
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    init(reader: AVAssetReader, writer: AVAssetWriter, lanes: [Lane], sessionRange: CMTimeRange) {
        self.reader = reader
        self.writer = writer
        self.lanes = lanes
        self.sessionRange = sessionRange
    }

    func run(onProgress: @escaping @Sendable (Double) -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    continuation.resume(with: Result { try self.drain(onProgress: onProgress) })
                }
            }
            await writer.finishWriting()
            try checkCancelled()
            guard writer.status == .completed else { throw writerError() }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func checkCancelled() throws {
        if cancelled.withLock({ $0 }) { throw ExportError.cancelled }
    }

    private func writerError() -> ExportError {
        .exportSessionFailed(writer.error?.localizedDescription ?? "Writer failed")
    }

    private func readerError() -> ExportError {
        .exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed")
    }

    private func drain(onProgress: (Double) -> Void) throws {
        do {
            try checkCancelled()
            guard writer.startWriting() else { throw writerError() }
            guard reader.startReading() else { throw readerError() }
            writer.startSession(atSourceTime: sessionRange.start)
            try pump(onProgress: onProgress)
            guard reader.status != .failed else { throw readerError() }
            writer.endSession(atSourceTime: sessionRange.end)
        } catch {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    /// Pulls one sample per lane in turn so the reader's buffers stay balanced.
    private func pump(onProgress: (Double) -> Void) throws {
        var active = Set(lanes.indices)
        var reported = 0.0
        while !active.isEmpty {
            try checkCancelled()
            // A failed writer never becomes ready again, so waiting on it would hang.
            guard writer.status == .writing else { throw writerError() }

            var idle = true
            for index in lanes.indices where active.contains(index) {
                let lane = lanes[index]
                guard lane.input.isReadyForMoreMediaData else { continue }
                idle = false
                try autoreleasepool {
                    guard let sample = lane.output.copyNextSampleBuffer() else {
                        lane.input.markAsFinished()
                        active.remove(index)
                        return
                    }
                    guard lane.input.append(sample) else { throw writerError() }
                    guard index == 0 else { return }
                    let elapsed = CMSampleBufferGetPresentationTimeStamp(sample) - sessionRange.start
                    let fraction = 0.05 + 0.9 * elapsed.seconds / sessionRange.duration.seconds
                    if fraction.isFinite, fraction >= reported + 0.01 {
                        reported = min(0.95, fraction)
                        onProgress(reported)
                    }
                }
            }
            if idle { Thread.sleep(forTimeInterval: 0.001) }
        }
    }
}
