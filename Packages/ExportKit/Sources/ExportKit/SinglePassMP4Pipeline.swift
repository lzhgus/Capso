import AVFoundation
import CoreMedia
import EditorKit
import Foundation
import os
import SharedKit

/// Writes an MP4 in one decode/encode pass: cuts, speed changes, compositing, scaling, codec
/// conversion and audio mix-down all happen between a single reader and writer.
enum SinglePassMP4Pipeline {
    typealias ProgressHandler = @Sendable (Double) -> Void
    typealias StatusHandler = @Sendable (ExportStatus) -> Void
    private typealias MixTrack = (track: AVAssetTrack, volume: Float)

    static func export(
        source: URL,
        trimRegions: [TrimRegion] = [],
        speedSegments: [RecordingEffectSegment] = [],
        timeRange: CMTimeRange? = nil,
        effects: FrameEffects? = nil,
        quality: ExportQuality,
        codec: VideoCodec,
        audioMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        precomputedNormalizationPlan: AudioNormalizationPlan? = nil,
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
        let isUncut = CompositionTimeline(keptRanges: keptRanges, speedSegments: speedSegments)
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
                    normalizeAudio: normalizeAudio,
                    precomputedNormalizationPlan: precomputedNormalizationPlan,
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
                    normalizeAudio: normalizeAudio,
                    precomputedNormalizationPlan: precomputedNormalizationPlan,
                    keptRanges: clip(keptRanges, to: playRange),
                    speedSegments: speedSegments,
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
        normalizeAudio: Bool,
        precomputedNormalizationPlan: AudioNormalizationPlan?,
        range: CMTimeRange,
        isFullRange: Bool,
        quality: ExportQuality,
        destination: URL,
        progress: ProgressHandler?,
        status: StatusHandler?
    ) async throws {
        status?(ExportStatus(stage: .encoding, fractionCompleted: 0.05))

        if audioTracks.count <= 1, !hasCustomVolume(audioTracks), !normalizeAudio {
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
        // Custom volumes and normalizing need the same treatment, since a copied track can't be changed.
        let videoOutput = AVAssetReaderTrackOutput(track: video.track, outputSettings: nil)
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: video.formatDescription
        )
        videoInput.transform = video.preferredTransform

        let readRange = isFullRange ? nil : range
        try await transcode(
            asset: asset,
            readRange: readRange,
            sessionRange: range,
            video: (videoOutput, videoInput),
            audioTracks: audioTracks,
            normalizationGain: normalizeAudio
                ? try await normalizationGain(
                    for: asset,
                    audioTracks: audioTracks,
                    timeRange: readRange,
                    precomputedPlan: precomputedNormalizationPlan
                ) : nil,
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
        normalizeAudio: Bool,
        precomputedNormalizationPlan: AudioNormalizationPlan?,
        keptRanges: [TrimRegion.TimeRange],
        speedSegments: [RecordingEffectSegment],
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
            let built = try await CompositionTimeline.buildComposition(
                from: asset, keptRanges: keptRanges, speedSegments: speedSegments
            )
            guard let track = try await built.composition.loadTracks(withMediaType: .video).first else {
                throw ExportError.frameExtractionFailed
            }
            workingAsset = built.composition
            videoTrack = track
            workingAudio = built.audioTracks.map { ($0.track, audioTracks[$0.sourceIndex].volume) }
            totalDuration = built.duration
            timeline = built.timeline
        }

        let contentSize = effects?.fullOutputSize ?? video.displaySize
        let targetSize = ExportEncodingProfile.targetDimensions(sourceSize: contentSize, quality: quality)
        let fps = effects?.frameRate(for: video, timeline: timeline)
            ?? (timeline.hasSpeedChanges ? video.steadyFPS : video.fps)

        // Direct decoupled Metal + NV12 + CVPixelBufferPool fast path for composited MP4 exports
        // (falls back automatically to AVMutableVideoComposition for rotated/retimed/non-Metal clips).
        if let effects,
           DirectMetalCompositedExporter.canUseDirectPipeline(
               videoTrack: videoTrack,
               preferredTransform: video.preferredTransform
           ) {
            let normGain: Float? = normalizeAudio
                ? try await normalizationGain(
                    for: workingAsset,
                    audioTracks: workingAudio,
                    timeRange: nil,
                    precomputedPlan: precomputedNormalizationPlan
                ) : nil

            let audioConfig: DirectMetalCompositedExporter.AudioLaneConfig?
            if workingAudio.contains(where: { $0.volume > 0 }) {
                let mix: AVAudioMix?
                if hasCustomVolume(workingAudio) {
                    let mutableMix = AVMutableAudioMix()
                    mutableMix.inputParameters = workingAudio.map { track, volume in
                        let parameters = AVMutableAudioMixInputParameters(track: track)
                        parameters.setVolume(volume, at: .zero)
                        return parameters
                    }
                    mix = mutableMix
                } else {
                    mix = nil
                }
                audioConfig = DirectMetalCompositedExporter.AudioLaneConfig(
                    tracks: workingAudio.map(\.track),
                    audioMix: mix,
                    audioTimePitchAlgorithm: .spectral,
                    pcmSettings: [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 48_000,
                        AVNumberOfChannelsKey: 2,
                        AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true,
                        AVLinearPCMIsNonInterleaved: false,
                        AVLinearPCMIsBigEndianKey: false,
                    ],
                    aacSettings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 48_000,
                        AVNumberOfChannelsKey: 2,
                        AVEncoderBitRateKey: ExportEncodingProfile.audioBitrate(quality: quality),
                    ],
                    postMixGain: normGain ?? 1.0,
                    applySoftLimiter: normGain != nil
                )
            } else {
                audioConfig = nil
            }

            let (renderCompositor, partitionedBlur) = effects.makeRenderContext(targetSize: targetSize)
            let frameDuration = 1.0 / max(1, fps)
            let resolvedTimeline = timeline
            let writerSettings = videoSettings(
                size: targetSize,
                fps: fps,
                quality: quality,
                codec: codec,
                colorProperties: FrameEffects.outputColorProperties
            )
            let fixedRate = effects.rendersAtFixedRate(resolvedTimeline)

            try await DirectMetalCompositedExporter.exportMP4(
                asset: workingAsset,
                videoTrack: videoTrack,
                sessionRange: CMTimeRange(start: .zero, duration: totalDuration),
                targetSize: targetSize,
                fps: fps,
                fixedFrameRate: fixedRate,
                videoWriterSettings: writerSettings,
                audioConfig: audioConfig,
                ciContext: ExportCIContext.shared,
                destination: destination,
                useRec709ColorSpace: true,
                composeFrame: { sourceImage, outputTime, _ in
                    effects.composeOutputFrame(
                        sourceImage,
                        compositor: renderCompositor,
                        partitionedBlur: partitionedBlur,
                        timeline: resolvedTimeline,
                        outputTime: outputTime,
                        frameDuration: frameDuration,
                        targetSize: targetSize
                    )
                },
                onProgress: { rawFraction in
                    let mapped = min(0.95, 0.05 + 0.9 * rawFraction)
                    progress?(mapped)
                    status?(ExportStatus(stage: .compositing, fractionCompleted: mapped))
                }
            )
            return
        }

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
                fps: fps
            )
            output = compositionOutput
            colorProperties = FrameEffects.outputColorProperties
        } else if timeline.hasSpeedChanges {
            // Read at a fixed rate: sped-up parts would otherwise pack in every source frame.
            let compositionOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [videoTrack],
                videoSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                ]
            )
            let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: workingAsset)
            composition.renderSize = video.displaySize
            composition.useFixedFrameRate(fps)
            compositionOutput.videoComposition = composition
            output = compositionOutput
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
            fps: fps,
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
            normalizationGain: normalizeAudio
                ? try await normalizationGain(
                    for: workingAsset,
                    audioTracks: workingAudio,
                    timeRange: nil,
                    precomputedPlan: precomputedNormalizationPlan
                ) : nil,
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
        normalizationGain: Float?,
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
        for (index, lane) in lanes.enumerated() {
            // Audio is changed in place, so it can't share memory with the reader.
            lane.output.alwaysCopiesSampleData = index > 0 && normalizationGain != nil
            lane.input.expectsMediaDataInRealTime = false
            guard reader.canAdd(lane.output), writer.canAdd(lane.input) else {
                throw ExportError.exportSessionFailed("Unsupported media configuration")
            }
            reader.add(lane.output)
            writer.add(lane.input)
        }

        let job = TranscodeJob(
            reader: reader, writer: writer, lanes: lanes, sessionRange: sessionRange, audioGain: normalizationGain
        )
        try await job.run { fraction in
            progress?(fraction)
            status?(ExportStatus(stage: stage, fractionCompleted: fraction))
        }
    }

    /// - Returns: `nil` if the audio is already fine as it is, or none is audible.
    private static func normalizationGain(
        for asset: AVAsset,
        audioTracks: [MixTrack],
        timeRange: CMTimeRange?,
        precomputedPlan: AudioNormalizationPlan? = nil
    ) async throws -> Float? {
        guard audioTracks.contains(where: { $0.volume > 0 }) else { return nil }
        if let precomputedPlan {
            return precomputedPlan.isIdentity ? nil : precomputedPlan.linearGain
        }
        let mix = audioTracks.enumerated().map { index, entry in
            AudioTrackMix(id: index, label: "", volume: Double(entry.volume))
        }
        do {
            let plan = try await AudioNormalizer.analyze(asset: asset, audioTracks: mix, timeRange: timeRange)
            return plan.isIdentity ? nil : plan.linearGain
        } catch {
            if Task.isCancelled || error is CancellationError { throw ExportError.cancelled }
            throw ExportError.exportSessionFailed(error.localizedDescription)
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
        // Keeps voices at their natural pitch where the speed changes.
        output.audioTimePitchAlgorithm = .spectral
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
    /// The average, which is low for a recording of a mostly still screen.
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

/// Event-driven reader-to-writer sample drainer on a private serial queue.
///
/// Uses `requestMediaDataWhenReady(on:)` + KVO on `writer.status` instead of `Thread.sleep`
/// polling, eliminating backpressure stalls and applying audio gain/limiting in place with
/// zero per-buffer heap allocations on contiguous `CMBlockBuffer`s.
private final class TranscodeJob: @unchecked Sendable {
    typealias Lane = (output: AVAssetReaderOutput, input: AVAssetWriterInput)

    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    /// The video lane comes first; its timestamps drive progress.
    private let lanes: [Lane]
    private let sessionRange: CMTimeRange
    /// Applied, with limiting, to every lane but the video's.
    private let audioGain: Float?
    private let queue = DispatchQueue(label: "com.capso.export.drain", qos: .userInitiated)
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    // Owned strictly by `queue`.
    private var activeLanes: Set<Int> = []
    private var reported: Double = 0.0
    private var completed = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var statusObservation: NSKeyValueObservation?
    private var audioScratch: [Float] = []

    init(
        reader: AVAssetReader, writer: AVAssetWriter, lanes: [Lane], sessionRange: CMTimeRange, audioGain: Float?
    ) {
        self.reader = reader
        self.writer = writer
        self.lanes = lanes
        self.sessionRange = sessionRange
        self.audioGain = audioGain
    }

    deinit {
        statusObservation?.invalidate()
    }

    func run(onProgress: @escaping @Sendable (Double) -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    if self.completed || self.cancelled.withLock({ $0 }) {
                        self.cancelOnQueue()
                        cont.resume(throwing: ExportError.cancelled)
                        return
                    }
                    self.continuation = cont
                    self.startOnQueue(onProgress: onProgress)
                }
            }
            await writer.finishWriting()
            try checkCancelled()
            guard writer.status == .completed else { throw writerError() }
        } onCancel: {
            cancelled.withLock { $0 = true }
            queue.async { [self] in
                self.cancelOnQueue()
            }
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

    private func startOnQueue(onProgress: @escaping @Sendable (Double) -> Void) {
        guard !completed else { return }
        if cancelled.withLock({ $0 }) {
            cancelOnQueue()
            return
        }
        guard writer.startWriting() else {
            failOnQueue(writerError())
            return
        }
        guard reader.startReading() else {
            failOnQueue(readerError())
            return
        }
        writer.startSession(atSourceTime: sessionRange.start)

        activeLanes = Set(lanes.indices)
        guard !activeLanes.isEmpty else {
            finishSuccessfullyOnQueue()
            return
        }

        statusObservation = writer.observe(\.status, options: [.new]) { [weak self] _, _ in
            guard let self else { return }
            self.queue.async { [self] in
                guard !self.completed, self.writer.status != .writing else { return }
                if self.writer.status == .cancelled || self.cancelled.withLock({ $0 }) {
                    self.cancelOnQueue()
                } else {
                    self.failOnQueue(self.writerError())
                }
            }
        }

        for index in lanes.indices {
            let lane = lanes[index]
            lane.input.requestMediaDataWhenReady(on: queue) { [self] in
                self.drainLaneOnQueue(index: index, onProgress: onProgress)
            }
        }
    }

    private func drainLaneOnQueue(index: Int, onProgress: (Double) -> Void) {
        guard !completed, activeLanes.contains(index) else { return }
        let lane = lanes[index]
        while lane.input.isReadyForMoreMediaData {
            if cancelled.withLock({ $0 }) {
                cancelOnQueue()
                return
            }
            guard writer.status == .writing else {
                failOnQueue(writerError())
                return
            }
            let keepGoing: Bool = autoreleasepool {
                guard let sample = lane.output.copyNextSampleBuffer() else {
                    lane.input.markAsFinished()
                    activeLanes.remove(index)
                    if activeLanes.isEmpty {
                        finishSuccessfullyOnQueue()
                    }
                    return false
                }
                if index > 0, let audioGain {
                    AudioMixHelper.applyPostMixGainInPlace(
                        audioGain,
                        to: sample,
                        applySoftLimiter: true,
                        scratchBuffer: &audioScratch
                    )
                }
                guard lane.input.append(sample) else {
                    failOnQueue(writerError())
                    return false
                }
                if index == 0 {
                    let elapsed = CMSampleBufferGetPresentationTimeStamp(sample) - sessionRange.start
                    let fraction = 0.05 + 0.9 * elapsed.seconds / sessionRange.duration.seconds
                    if fraction.isFinite, fraction >= reported + 0.01 {
                        reported = min(0.95, fraction)
                        onProgress(reported)
                    }
                }
                return true
            }
            if !keepGoing { return }
        }
    }

    private func finishSuccessfullyOnQueue() {
        guard !completed else { return }
        completed = true
        statusObservation?.invalidate()
        statusObservation = nil
        if reader.status == .failed {
            if writer.status == .writing { writer.cancelWriting() }
            let cont = continuation
            continuation = nil
            cont?.resume(throwing: readerError())
            return
        }
        writer.endSession(atSourceTime: sessionRange.end)
        let cont = continuation
        continuation = nil
        cont?.resume()
    }

    private func cancelOnQueue() {
        guard !completed else { return }
        completed = true
        statusObservation?.invalidate()
        statusObservation = nil
        for index in activeLanes {
            if writer.status == .writing {
                lanes[index].input.markAsFinished()
            }
        }
        activeLanes.removeAll()
        if reader.status == .reading { reader.cancelReading() }
        if writer.status == .writing { writer.cancelWriting() }
        let cont = continuation
        continuation = nil
        cont?.resume(throwing: ExportError.cancelled)
    }

    private func failOnQueue(_ error: Error) {
        guard !completed else { return }
        completed = true
        statusObservation?.invalidate()
        statusObservation = nil
        for index in activeLanes {
            if writer.status == .writing {
                lanes[index].input.markAsFinished()
            }
        }
        activeLanes.removeAll()
        if reader.status == .reading { reader.cancelReading() }
        if writer.status == .writing { writer.cancelWriting() }
        let cont = continuation
        continuation = nil
        cont?.resume(throwing: error)
    }
}
