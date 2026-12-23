// Packages/ExportKit/Sources/ExportKit/M4AExporter.swift
import AVFoundation
import CoreMedia
import EditorKit
import Foundation
import SharedKit

/// Exports mixed, optionally trimmed/retimed audio from a recording directly to a single-track stereo `.m4a` file.
public enum M4AExporter {
    public static func export(
        source: URL,
        quality: ExportQuality = .maximum,
        destination: URL,
        timeRange: CMTimeRange? = nil,
        trimRegions: [TrimRegion] = [],
        speedSegments: [SpeedSegment] = [],
        freezeFrameSegments: [FreezeFrameSegment] = [],
        audioMix: AudioMixSettings = .default,
        trackMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        precomputedNormalizationPlan: AudioNormalizationPlan? = nil,
        mutedSourceRanges: [ClosedRange<TimeInterval>] = [],
        duckingRamps: [AudioVolumeRamp] = [],
        loudnessGainDB: Double? = nil,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else {
            throw ExportError.sourceFileNotFound
        }

        let tracker = ExportProgressTracker(progress: progress, status: status)
        tracker.report(stage: .preparing, fraction: 0.0, forceEmit: true)

        let asset = AVURLAsset(url: source)
        let hasTimelineEdits = timeRange != nil
            || !trimRegions.isEmpty
            || !speedSegments.isEmpty
            || !freezeFrameSegments.isEmpty
        if hasTimelineEdits {
            tracker.report(stage: .trimming, fraction: 0.04)
        }

        let built = try await ExportCompositionBuilder.build(
            asset: asset,
            timeRange: timeRange,
            trimRegions: trimRegions,
            speedSegments: speedSegments,
            freezeFrameSegments: freezeFrameSegments,
            audioMixSettings: audioMix,
            trackMix: trackMix,
            normalizeAudio: normalizeAudio,
            precomputedNormalizationPlan: precomputedNormalizationPlan,
            mutedSourceRanges: mutedSourceRanges,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB
        )

        return try await export(
            builtComposition: built,
            quality: quality,
            destination: destination,
            tracker: tracker
        )
    }

    static func export(
        builtComposition built: BuiltExportComposition,
        quality: ExportQuality,
        destination: URL,
        tracker: ExportProgressTracker
    ) async throws -> URL {
        guard !built.audioTracks.isEmpty else {
            throw ExportError.exportSessionFailed("Source file contains no audio tracks.")
        }

        let staging = try ExportStagingFile.prepare(for: destination, fallbackExtension: "m4a")
        defer { staging.cleanup() }

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: built.composition)
            writer = try AVAssetWriter(outputURL: staging.stagingURL, fileType: .m4a)
        } catch {
            throw ExportError.exportSessionFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        let audioOutput = AVAssetReaderAudioMixOutput(
            audioTracks: built.audioTracks,
            audioSettings: AudioMixHelper.pcmMixSettings
        )
        audioOutput.audioMix = built.audioMix
        audioOutput.alwaysCopiesSampleData = built.applyNormalizationLimiter || abs(built.postMixAudioGain - 1.0) > 1e-4
        guard reader.canAdd(audioOutput) else {
            throw ExportError.exportSessionFailed("Could not add audio mix output for M4A export.")
        }
        reader.add(audioOutput)

        let audioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: AudioMixHelper.aacOutputSettings(for: quality)
        )
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else {
            throw ExportError.exportSessionFailed("Could not add AAC audio input for M4A export.")
        }
        writer.add(audioInput)

        guard reader.startReading() else {
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "M4A audio reader failed to start.")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "M4A audio writer failed to start.")
        }
        writer.startSession(atSourceTime: .zero)
        tracker.report(stage: .encoding, fraction: 0.08, forceEmit: true)

        let totalDuration = max(0.001, built.outputDuration)
        let postMixGain = built.postMixAudioGain

        do {
            try await AssetReaderWriterDrainer.drain(
                reader: reader,
                writer: writer,
                videoPair: nil,
                audioPair: (audioOutput, audioInput),
                postMixAudioGain: postMixGain,
                applyAudioSoftLimiter: built.applyNormalizationLimiter,
                startSeconds: 0.0,
                totalDuration: totalDuration,
                stage: .encoding,
                tracker: tracker,
                queueLabel: "com.capso.m4aexporter.drain"
            )
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }

        if Task.isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            throw ExportError.cancelled
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw ExportError.exportSessionFailed(reader.error?.localizedDescription ?? "M4A audio reader failed.")
        }

        tracker.report(stage: .finalizing, fraction: 0.97)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.exportSessionFailed(writer.error?.localizedDescription ?? "M4A writer did not complete.")
        }

        try staging.commit()
        tracker.finish()
        return destination
    }
}
