// Packages/ExportKit/Sources/ExportKit/MP4Exporter.swift
import Foundation
import AVFoundation
import SharedKit

enum MP4Exporter {
    static func export(
        source: URL,
        quality: ExportQuality,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        progress: (@Sendable (Double) -> Void)?,
        status: (@Sendable (ExportStatus) -> Void)?
    ) async throws -> URL {
        let asset = AVURLAsset(url: source)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        status?(ExportStatus(stage: .preparing, fractionCompleted: 0))

        // Recordings that captured system audio + microphone end up with two
        // AAC tracks in the container. Passthrough export preserves both tracks,
        // but most consumer tools (Slack, Linear, macOS Services) only read the
        // first one — so the shared file sounds silent even though both tracks
        // are present. Merge them into a single mixed track. (issue #55)
        if audioTracks.count > 1 {
            status?(ExportStatus(stage: .encoding, fractionCompleted: 0.05))
            return try await exportWithMergedAudio(
                asset: asset,
                audioTracks: audioTracks,
                destination: destination,
                progress: progress,
                status: status
            )
        }

        let presetName = switch quality {
        case .maximum: AVAssetExportPresetPassthrough
        case .social: AVAssetExportPreset1920x1080
        case .web: AVAssetExportPreset1280x720
        }

        // For social/web, check if source is already <= target resolution.
        // If so, use passthrough to avoid unnecessary re-encode.
        let effectivePreset: String
        if quality != .maximum {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            if let track = tracks.first {
                let size = try await track.load(.naturalSize)
                let targetWidth: CGFloat = quality == .social ? 1920 : 1280
                if size.width <= targetWidth {
                    effectivePreset = AVAssetExportPresetPassthrough
                } else {
                    effectivePreset = presetName
                }
            } else {
                effectivePreset = presetName
            }
        } else {
            effectivePreset = presetName
        }

        guard let session = AVAssetExportSession(asset: asset, presetName: effectivePreset) else {
            throw ExportError.exportSessionFailed("Could not create export session with preset \(effectivePreset)")
        }

        session.shouldOptimizeForNetworkUse = true
        if let timeRange {
            session.timeRange = timeRange
            status?(ExportStatus(stage: .trimming, fractionCompleted: 0.1))
        }
        status?(ExportStatus(stage: .encoding, fractionCompleted: 0.12))

        // AVAssetExportSession cannot overwrite existing files
        try? FileManager.default.removeItem(at: destination)

        do {
            try await session.export(to: destination, as: .mp4)
        } catch is CancellationError {
            throw ExportError.cancelled
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }

        status?(ExportStatus(stage: .finalizing, fractionCompleted: 1.0))
        progress?(1.0)
        return destination
    }

    /// A small MP4 that plays `playbackRate` times as fast as the source:
    /// video re-encoded as H.264 at a low bitrate (screen text stays
    /// readable), every audio track mixed into one AAC track with voices
    /// kept at their pitch.
    static func exportCompact(
        source: URL,
        quality: ExportQuality,
        playbackRate: Double,
        destination: URL,
        timeRange: CMTimeRange?,
        progress: (@Sendable (Double) -> Void)?,
        status: (@Sendable (ExportStatus) -> Void)?
    ) async throws -> URL {
        status?(ExportStatus(stage: .preparing, fractionCompleted: 0))
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration)
        let range = timeRange ?? CMTimeRange(start: .zero, duration: duration)
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.exportSessionFailed("The recording has no video")
        }

        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw ExportError.exportSessionFailed("Could not add video track")
        }
        try videoTrack.insertTimeRange(range, of: sourceVideo, at: .zero)
        var audioTracks: [AVAssetTrack] = []
        for sourceAudio in try await asset.loadTracks(withMediaType: .audio) {
            guard let track = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { continue }
            try track.insertTimeRange(range, of: sourceAudio, at: .zero)
            audioTracks.append(track)
        }
        guard playbackRate.isFinite, playbackRate > 0 else {
            throw ExportError.exportSessionFailed("Invalid playback rate \(playbackRate)")
        }
        let rate = playbackRate
        let spedUpDuration = CMTimeMultiplyByFloat64(range.duration, multiplier: 1 / rate)
        guard spedUpDuration.isValid, spedUpDuration.seconds > 0 else {
            throw ExportError.exportSessionFailed("Nothing to export")
        }
        composition.scaleTimeRange(
            CMTimeRange(start: .zero, duration: range.duration),
            toDuration: spedUpDuration
        )

        let naturalSize = try await sourceVideo.load(.naturalSize)
        let transform = try await sourceVideo.load(.preferredTransform)
        let shown = CGRect(origin: .zero, size: naturalSize).applying(transform)
        // The quality setting caps the width; it never scales up.
        let maxWidth: CGFloat = switch quality {
        case .maximum: .greatestFiniteMagnitude
        case .social: 1920
        case .web: 1280
        }
        let scale = min(1, maxWidth / max(abs(shown.width), 1))
        let width = max(2, Int((abs(shown.width) * scale).rounded()) & ~1)
        let height = max(2, Int((abs(shown.height) * scale).rounded()) & ~1)

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: width, height: height)
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: spedUpDuration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        layer.setTransform(
            transform
                .concatenating(CGAffineTransform(translationX: -shown.minX, y: -shown.minY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale)),
            at: .zero
        )
        instruction.layerInstructions = [layer]
        videoComposition.instructions = [instruction]

        try? FileManager.default.removeItem(at: destination)
        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: composition)
            writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        let videoOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [videoTrack],
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ]
        )
        videoOutput.videoComposition = videoComposition
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw ExportError.exportSessionFailed("Could not add video reader output")
        }
        reader.add(videoOutput)

        // About 1.2 Mbit/s for a 1470x956 screen; measured to keep text sharp.
        let bitrate = min(2_500_000, max(600_000, Int(Double(width * height) * 0.85)))
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ])
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw ExportError.exportSessionFailed("Could not add video writer input")
        }
        writer.add(videoInput)

        var audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        if !audioTracks.isEmpty {
            let audioOutput = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false,
            ])
            audioOutput.audioTimePitchAlgorithm = .spectral
            audioOutput.alwaysCopiesSampleData = false
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ])
            audioInput.expectsMediaDataInRealTime = false
            // Never hand back a silent copy of a recording that has sound.
            guard reader.canAdd(audioOutput), writer.canAdd(audioInput) else {
                throw ExportError.exportSessionFailed("Could not set up the audio track")
            }
            reader.add(audioOutput)
            writer.add(audioInput)
            audioPair = (audioOutput, audioInput)
        }

        guard reader.startReading() else {
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed to start")
        }
        guard writer.startWriting() else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer failed to start")
        }
        writer.startSession(atSourceTime: .zero)
        status?(ExportStatus(stage: .encoding, fractionCompleted: 0.1))

        try await runDrain(writer: writer, videoPair: (videoOutput, videoInput), audioPair: audioPair)
        progress?(0.9)
        status?(ExportStatus(stage: .finalizing, fractionCompleted: 0.9))

        if reader.status == .failed {
            writer.cancelWriting()
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed")
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer did not complete")
        }

        status?(ExportStatus(stage: .finalizing, fractionCompleted: 1.0))
        progress?(1.0)
        return destination
    }

    /// Merge multiple source audio tracks into a single AAC track using
    /// `AVAssetReaderAudioMixOutput` (which sums/mixes all supplied tracks
    /// to PCM) and re-encode through `AVAssetWriter`. Video is passed
    /// through uncompressed.
    private static func exportWithMergedAudio(
        asset: AVURLAsset,
        audioTracks: [AVAssetTrack],
        destination: URL,
        progress: (@Sendable (Double) -> Void)?,
        status: (@Sendable (ExportStatus) -> Void)?
    ) async throws -> URL {
        try? FileManager.default.removeItem(at: destination)

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true
        status?(ExportStatus(stage: .encoding, fractionCompleted: 0.1))

        // Video track: read compressed samples, write them through unchanged.
        var videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        if let sourceVideo = try await asset.loadTracks(withMediaType: .video).first {
            let output = AVAssetReaderTrackOutput(track: sourceVideo, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                throw ExportError.exportSessionFailed("Could not add video reader output")
            }
            reader.add(output)

            let formatDescriptions = try await sourceVideo.load(.formatDescriptions)
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: nil,
                sourceFormatHint: formatDescriptions.first
            )
            input.expectsMediaDataInRealTime = false
            input.transform = try await sourceVideo.load(.preferredTransform)
            guard writer.canAdd(input) else {
                throw ExportError.exportSessionFailed("Could not add video writer input")
            }
            writer.add(input)
            videoPair = (output, input)
        }

        // Audio: mix all source tracks into a single PCM stream, encode as AAC.
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let audioOutput = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: pcmSettings)
        audioOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(audioOutput) else {
            throw ExportError.exportSessionFailed("Could not add audio mix output")
        }
        reader.add(audioOutput)

        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 256_000,
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else {
            throw ExportError.exportSessionFailed("Could not add audio writer input")
        }
        writer.add(audioInput)

        guard reader.startReading() else {
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed to start")
        }
        guard writer.startWriting() else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer failed to start")
        }
        writer.startSession(atSourceTime: .zero)

        // Round-robin drain on a dedicated thread so the reader's internal
        // buffers for both tracks stay balanced. AVFoundation types aren't
        // Sendable, so wrap the work in a non-Sendable closure via a
        // continuation rather than a Swift Task.
        try await runDrain(writer: writer, videoPair: videoPair, audioPair: (audioOutput, audioInput))
        progress?(0.9)
        status?(ExportStatus(stage: .finalizing, fractionCompleted: 0.9))

        if reader.status == .failed {
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "Reader failed")
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "Writer did not complete")
        }

        status?(ExportStatus(stage: .finalizing, fractionCompleted: 1.0))
        progress?(1.0)
        return destination
    }

    /// Round-robin pull from each reader output into the matching writer input
    /// until both sources are drained. Runs on a private dispatch queue so the
    /// caller's actor isn't blocked.
    private static func runDrain(
        writer: AVAssetWriter,
        videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
        audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
    ) async throws {
        let queue = DispatchQueue(label: "com.capso.mp4exporter.drain")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                var videoDone = videoPair == nil
                var audioDone = audioPair == nil
                while !videoDone || !audioDone {
                    var madeProgress = false
                    if !videoDone, let pair = videoPair, pair.input.isReadyForMoreMediaData {
                        if let buffer = pair.output.copyNextSampleBuffer() {
                            if !pair.input.append(buffer) {
                                pair.input.markAsFinished()
                                audioPair?.input.markAsFinished()
                                cont.resume(throwing: ExportError.exportSessionFailed(
                                    "Failed to append video sample"))
                                return
                            }
                            madeProgress = true
                        } else {
                            pair.input.markAsFinished()
                            videoDone = true
                            madeProgress = true
                        }
                    }
                    if !audioDone, let pair = audioPair, pair.input.isReadyForMoreMediaData {
                        if let buffer = pair.output.copyNextSampleBuffer() {
                            if !pair.input.append(buffer) {
                                pair.input.markAsFinished()
                                videoPair?.input.markAsFinished()
                                cont.resume(throwing: ExportError.exportSessionFailed(
                                    "Failed to append audio sample"))
                                return
                            }
                            madeProgress = true
                        } else {
                            pair.input.markAsFinished()
                            audioDone = true
                            madeProgress = true
                        }
                    }
                    if !madeProgress {
                        // A failed writer never becomes ready again.
                        if writer.status == .failed {
                            cont.resume(throwing: ExportError.exportSessionFailed(
                                writer.error?.localizedDescription ?? "Writer failed"))
                            return
                        }
                        Thread.sleep(forTimeInterval: 0.001)
                    }
                }
                cont.resume()
            }
        }
    }
}
