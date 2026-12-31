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
                ? normalizationGain(for: asset, audioTracks: audioTracks, timeRange: readRange) : nil,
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

        let contentSize = effects?.compositor.outputSize ?? video.displaySize
        let targetSize = ExportEncodingProfile.targetDimensions(sourceSize: contentSize, quality: quality)
        let timing = await effects?.timing(for: video, timeline: timeline)
        timing?.extendShortTail(of: videoTrack, duration: totalDuration.seconds)
        let fps = timing?.fps ?? (timeline.hasSpeedChanges ? video.steadyFPS : video.fps)
        let output: AVAssetReaderOutput
        var encodedSize = targetSize
        var transform = CGAffineTransform.identity
        var colorProperties: [String: Any]?

        if let effects, let timing {
            let compositionOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [videoTrack],
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            )
            compositionOutput.videoComposition = try await effects.makeVideoComposition(
                for: workingAsset,
                timeline: timeline,
                targetSize: targetSize,
                timing: timing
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
            timing: timing,
            audioTracks: workingAudio,
            normalizationGain: normalizeAudio
                ? normalizationGain(for: workingAsset, audioTracks: workingAudio, timeRange: nil) : nil,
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
        timing: FrameEffects.Timing? = nil,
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
            reader: reader, writer: writer, lanes: lanes, sessionRange: sessionRange, audioGain: normalizationGain,
            timing: timing
        )
        try await job.run { fraction in
            progress?(fraction)
            status?(ExportStatus(stage: stage, fractionCompleted: fraction))
        }
    }

    /// - Returns: `nil` if the audio is already fine as it is, or none is audible.
    private static func normalizationGain(
        for asset: AVAsset, audioTracks: [MixTrack], timeRange: CMTimeRange?
    ) async throws -> Float? {
        guard audioTracks.contains(where: { $0.volume > 0 }) else { return nil }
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

/// One outstanding pull per output. A slow synchronous read must not stop
/// the other input from feeding the writer, or prevent cancellation.
private final class SamplePull: @unchecked Sendable {
    enum State {
        case idle, reading, ready(CMSampleBuffer?)
    }

    private let output: AVAssetReaderOutput
    private let queue = DispatchQueue(label: "com.capso.export.read", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock<State>(uncheckedState: .idle)

    init(_ output: AVAssetReaderOutput) {
        self.output = output
    }

    /// Called only by the writer queue. The sample changes owners under the lock.
    func poll(group: DispatchGroup, wake: DispatchSemaphore) -> State {
        let previous = state.withLockUnchecked { slot in
            let previous = slot
            switch previous {
            case .idle: slot = .reading
            case .reading: break
            case .ready: slot = .idle
            }
            return previous
        }
        if case .idle = previous {
            queue.async(group: group) { [self] in
                let sample = output.copyNextSampleBuffer()
                state.withLockUnchecked { $0 = .ready(sample) }
                wake.signal()
            }
        }
        return previous
    }
}

/// Drains reader outputs into writer inputs on a private queue.
///
/// `@unchecked Sendable`: each output belongs to one SamplePull. Only the drain
/// queue operates the writer until it hands off finalization to the awaiting task.
final class TranscodeJob: @unchecked Sendable {
    typealias Lane = (output: AVAssetReaderOutput, input: AVAssetWriterInput)

    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    /// The video lane comes first; its timestamps drive progress.
    private let lanes: [Lane]
    private let timing: FrameEffects.Timing?
    private let sessionRange: CMTimeRange
    /// Applied, with limiting, to every lane but the video's.
    private let audioGain: Float?
    private let queue = DispatchQueue(label: "com.capso.export.drain", qos: .userInitiated)
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    private let reads = DispatchGroup()
    private let inputReady = DispatchSemaphore(value: 0)

    init(
        reader: AVAssetReader, writer: AVAssetWriter, lanes: [Lane], sessionRange: CMTimeRange, audioGain: Float?,
        timing: FrameEffects.Timing?
    ) {
        self.timing = timing
        self.reader = reader
        self.writer = writer
        self.lanes = lanes
        self.sessionRange = sessionRange
        self.audioGain = audioGain
    }

    func run(onProgress: @escaping @Sendable (Double) -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    continuation.resume(with: Result { try self.drain(onProgress: onProgress) })
                }
            }
            onProgress(0.95)
            await writer.finishWriting()
            try checkCancelled()
            guard writer.status == .completed else { throw writerError() }
        } onCancel: {
            cancelled.withLock { $0 = true }
            inputReady.signal()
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
            // AVAssetReader forbids cancelReading during copyNextSampleBuffer.
            // Stop writing and release staging immediately, then retire the reader
            // once all in-flight pulls have returned.
            if writer.status == .writing { writer.cancelWriting() }
            nonisolated(unsafe) let retiringReader = reader
            reads.notify(queue: queue) {
                if retiringReader.status == .reading { retiringReader.cancelReading() }
            }
            throw error
        }
    }

    /// Pulls one sample per lane in turn so the reader's buffers stay balanced.
    private func pump(onProgress: (Double) -> Void) throws {
        // Video and audio share this queue. Either input can unblock the writer.
        // Observe before checking readiness so a transition cannot be missed.
        let observations = lanes.map { lane in
            lane.input.observe(\.isReadyForMoreMediaData, options: [.new]) { [inputReady] _, change in
                if change.newValue == true { inputReady.signal() }
            }
        }
        defer { observations.forEach { $0.invalidate() } }

        let pulls = lanes.map { SamplePull($0.output) }
        var pendingJoins = Set(timing?.joins.values.map { $0 } ?? [])
        var active = Set(lanes.indices)
        var reported = 0.0
        var lastReport = SuspendingClock.now
        while !active.isEmpty {
            try checkCancelled()
            // A failed writer never becomes ready again, so waiting on it would hang.
            guard writer.status == .writing else { throw writerError() }

            var idle = true
            for index in lanes.indices where active.contains(index) {
                let lane = lanes[index]
                guard lane.input.isReadyForMoreMediaData else { continue }
                guard case let .ready(next) = pulls[index].poll(group: reads, wake: inputReady) else { continue }
                idle = false
                try autoreleasepool {
                    guard let sample = next else {
                        lane.input.markAsFinished()
                        active.remove(index)
                        return
                    }
                    if index == 0, timing?.holdsPreviousFrame(at: sample.presentationTimeStamp.seconds) == true {
                        return
                    }
                    if index > 0, let audioGain { try applyGainAndLimiter(to: sample, gain: audioGain) }
                    var frame = sample
                    if index == 0, !pendingJoins.isEmpty, let join = timing?.join(at: sample.presentationTimeStamp.seconds) {
                        pendingJoins.remove(join)
                        // Do not hold the pre-cut picture until the next grid tick.
                        let start = CMTime(seconds: join, preferredTimescale: 600_000)
                        if start != sample.presentationTimeStamp {
                            var info = CMSampleTimingInfo(
                                duration: sample.duration + (sample.presentationTimeStamp - start),
                                presentationTimeStamp: start, decodeTimeStamp: .invalid
                            )
                            var copy: CMSampleBuffer?
                            guard CMSampleBufferCreateCopyWithNewTiming(
                                allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1,
                                sampleTimingArray: &info, sampleBufferOut: &copy
                            ) == noErr, let copy else { throw ExportError.frameExtractionFailed }
                            frame = copy
                        }
                    }
                    guard lane.input.append(frame) else { throw writerError() }
                    guard index == 0 else { return }
                    let elapsed = CMSampleBufferGetPresentationTimeStamp(sample) - sessionRange.start
                    let fraction = 0.05 + 0.9 * elapsed.seconds / sessionRange.duration.seconds
                    // One percent can take minutes on long projects. Report actual
                    // advances during slow encodes, never while the writer is stuck.
                    if fraction.isFinite, fraction > reported,
                       fraction >= reported + 0.01 || lastReport.duration(to: .now) >= .seconds(10) {
                        lastReport = .now
                        reported = min(0.95, fraction)
                        onProgress(reported)
                    }
                }
            }
            if idle {
                // Writer failure may never signal readiness. Recheck its status periodically.
                _ = inputReady.wait(timeout: .now() + .milliseconds(50))
            }
        }
        // A missing final tick must never prolong a clear frame across a cut.
        guard pendingJoins.isEmpty else { throw ExportError.frameExtractionFailed }
    }

    /// Changes the Float32 samples in place, keeping the buffer's timing and format.
    private func applyGainAndLimiter(to sample: CMSampleBuffer, gain: Float) throws {
        guard let data = CMSampleBufferGetDataBuffer(sample) else { return }
        var samples = [Float](repeating: 0, count: CMBlockBufferGetDataLength(data) / MemoryLayout<Float>.size)
        guard !samples.isEmpty else { return }
        let byteCount = samples.count * MemoryLayout<Float>.size
        var status = CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: byteCount, destination: &samples)
        guard status == kCMBlockBufferNoErr else {
            throw ExportError.exportSessionFailed("Could not read audio samples")
        }
        samples.withUnsafeMutableBufferPointer { AudioGainLimiter.processBuffer($0, gain: gain) }
        status = CMBlockBufferReplaceDataBytes(
            with: samples, blockBuffer: data, offsetIntoDestination: 0, dataLength: byteCount
        )
        guard status == kCMBlockBufferNoErr else {
            throw ExportError.exportSessionFailed("Could not write audio samples")
        }
    }
}
