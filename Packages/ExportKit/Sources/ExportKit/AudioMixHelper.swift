// Packages/ExportKit/Sources/ExportKit/AudioMixHelper.swift
import Accelerate
import AVFoundation
import CoreMedia
import EditorKit
import Foundation
import MediaToolbox
import os
import SharedKit

/// Semantic role of an audio track in a recording or composition.
public enum AudioTrackRole: String, Sendable, Equatable {
    case system
    case microphone
}

/// Per-track configuration for building an `AVMutableAudioMix`.
public struct AudioMixTrackDescriptor: @unchecked Sendable {
    public let track: AVAssetTrack
    public let role: AudioTrackRole
    public let preservesPitch: Bool
    public let trackVolumeMultiplier: Double

    public init(
        track: AVAssetTrack,
        role: AudioTrackRole,
        preservesPitch: Bool = true,
        trackVolumeMultiplier: Double = 1.0
    ) {
        self.track = track
        self.role = role
        self.preservesPitch = preservesPitch
        self.trackVolumeMultiplier = trackVolumeMultiplier
    }
}

/// Result of constructing an `AVAudioMix` for single-track stereo downmix.
public struct BuiltAudioMix {
    /// Configured `AVMutableAudioMix` with per-track volumes, mute, pitch mode, and ducking ramps.
    public let audioMix: AVMutableAudioMix?
    /// Additional linear gain applied to the post-mix Float32 PCM stream when a track gain
    /// or loudness normalization exceeds `1.0` (avoiding `AVAudioMix`'s 1.0 ceiling).
    public let postMixGain: Float
    /// Applied loudness normalization gain in dB (`0.0` when normalization is disabled or silent).
    public let appliedLoudnessGainDB: Double

    public init(
        audioMix: AVMutableAudioMix?,
        postMixGain: Float = 1.0,
        appliedLoudnessGainDB: Double = 0.0
    ) {
        self.audioMix = audioMix
        self.postMixGain = postMixGain
        self.appliedLoudnessGainDB = appliedLoudnessGainDB
    }
}

/// Unified multi-track audio mixing helper shared across MP4, Cut, Compositor, and M4A exporters.
///
/// Mixes multiple source audio tracks (typically track 0 = system audio, track 1 = microphone)
/// into a single stereo 48 kHz AAC stream so shared exports play reliably in Slack, Linear,
/// browsers, and macOS QuickLook/Services.
public enum AudioMixHelper {
    public static let standardSampleRate: Double = 48_000
    public static let standardChannelCount: Int = 2

    /// Interleaved 32-bit float stereo 48 kHz PCM settings used with `AVAssetReaderAudioMixOutput`.
    public static var pcmMixSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: standardSampleRate,
            AVNumberOfChannelsKey: standardChannelCount,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
    }

    /// Stereo 48 kHz AAC encoder settings scaled to the requested `ExportQuality`.
    public static func aacOutputSettings(for quality: ExportQuality = .maximum) -> [String: Any] {
        let bitRate: Int = switch quality {
        case .maximum: 256_000
        case .social: 192_000
        case .web: 128_000
        }
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: standardSampleRate,
            AVNumberOfChannelsKey: standardChannelCount,
            AVEncoderBitRateKey: bitRate,
        ]
    }

    /// Returns true if `AudioMixSettings` requires non-passthrough audio processing
    /// (custom volume, mute, ducking, or loudness normalization).
    public static func requiresAudioProcessing(
        settings: AudioMixSettings,
        duckingRamps: [AudioVolumeRamp]
    ) -> Bool {
        if settings.systemMuted || settings.microphoneMuted { return true }
        if abs(settings.systemVolume - 1.0) > 1e-4 { return true }
        if abs(settings.microphoneVolume - 1.0) > 1e-4 { return true }
        if settings.normalizeLoudness { return true }
        if settings.duckingEnabled && !duckingRamps.isEmpty { return true }
        return false
    }

    /// Parses a track title string (e.g., `"System Audio"` or `"Microphone"`) into
    /// an `AudioTrackRole`, or `nil` when unrecognized.
    public static func role(fromTrackTitle title: String) -> AudioTrackRole? {
        let lowered = title.lowercased()
        if lowered.contains("mic") {
            return .microphone
        }
        if lowered.contains("system") {
            return .system
        }
        return nil
    }

    /// Resolves semantic roles for each audio track by inspecting its title metadata
    /// (`AVMetadataIdentifier.commonIdentifierTitle`, e.g., `"System Audio"` vs `"Microphone"`).
    ///
    /// Falls back to positional convention (`0 -> .system`, `>= 1 -> .microphone`) only when a
    /// track carries no recognizable role metadata (such as legacy or external untagged files).
    public static func resolveTrackRoles(for audioTracks: [AVAssetTrack]) async -> [AudioTrackRole] {
        var roles: [AudioTrackRole] = []
        roles.reserveCapacity(audioTracks.count)
        for (index, track) in audioTracks.enumerated() {
            let fallback: AudioTrackRole = index == 0 ? .system : .microphone
            if let metadataRole = await roleFromMetadata(of: track) {
                roles.append(metadataRole)
            } else {
                roles.append(fallback)
            }
        }
        return roles
    }

    private static func roleFromMetadata(of track: AVAssetTrack) async -> AudioTrackRole? {
        let commonItems = (try? await track.load(.commonMetadata)) ?? []
        if let role = await roleFromMetadataItems(commonItems) {
            return role
        }
        let allItems = (try? await track.load(.metadata)) ?? []
        if let role = await roleFromMetadataItems(allItems) {
            return role
        }
        return nil
    }

    private static func roleFromMetadataItems(_ items: [AVMetadataItem]) async -> AudioTrackRole? {
        let titleItems = AVMetadataItem.metadataItems(
            from: items,
            filteredByIdentifier: .commonIdentifierTitle
        )
        let candidates: [AVMetadataItem]
        if !titleItems.isEmpty {
            candidates = titleItems
        } else {
            candidates = items.filter { item in
                item.identifier == .commonIdentifierTitle
                    || item.commonKey == .commonKeyTitle
                    || item.identifier == .quickTimeUserDataTrackName
                    || item.identifier == .quickTimeMetadataDisplayName
            }
        }
        for item in candidates {
            if let title = try? await item.load(.stringValue),
               let parsed = role(fromTrackTitle: title) {
                return parsed
            }
        }
        return nil
    }

    /// Resolves source-time relative ducking attenuation ramps (`[0, 1]` multipliers)
    /// for `settings`. If `providedRamps` is non-empty, returns it directly; otherwise,
    /// when `settings.duckingEnabled` is true and both a system track and a microphone track
    /// exist (resolved via metadata with positional fallback), analyzes microphone RMS activity
    /// via `TimelineMediaAnalyzer` + `AudioDuckingPlanner`.
    static func resolveDuckingRampsThrowing(
        asset: AVAsset,
        audioTracks: [AVAssetTrack],
        trackRoles: [AudioTrackRole]? = nil,
        settings: AudioMixSettings,
        providedRamps: [AudioVolumeRamp] = [],
        waveformExtractor: (@Sendable (URL, Int) async throws -> [AudioWaveformTrack])? = nil,
        onFallbackStarted: (@Sendable () -> Void)? = nil
    ) async throws -> [AudioVolumeRamp] {
        try Task.checkCancellation()
        guard settings.duckingEnabled, !settings.systemMuted, !settings.microphoneMuted else {
            return []
        }
        if !providedRamps.isEmpty {
            return providedRamps
        }
        guard audioTracks.count >= 2 else {
            return []
        }

        let roles: [AudioTrackRole]
        if let trackRoles, trackRoles.count == audioTracks.count {
            roles = trackRoles
        } else {
            roles = await resolveTrackRoles(for: audioTracks)
        }
        try Task.checkCancellation()
        guard roles.contains(.system),
              let micIndex = roles.firstIndex(of: .microphone) else {
            return []
        }
        let micAssetTrack = audioTracks[micIndex]

        if let urlAsset = asset as? AVURLAsset {
            do {
                let waveforms: [AudioWaveformTrack]
                if let waveformExtractor {
                    waveforms = try await waveformExtractor(
                        urlAsset.url,
                        TimelineMediaAnalysisOptions.maxWaveformBucketCount
                    )
                } else {
                    let analyzer = TimelineMediaAnalyzer()
                    waveforms = try await analyzer.extractWaveforms(
                        url: urlAsset.url,
                        bucketCount: TimelineMediaAnalysisOptions.maxWaveformBucketCount
                    )
                }
                try Task.checkCancellation()
                if let micTrack = waveforms.first(where: { $0.trackID == micAssetTrack.trackID })
                    ?? (micIndex < waveforms.count ? waveforms[micIndex] : nil) {
                    let plan = AudioDuckingPlanner.planDucking(
                        microphoneTrack: micTrack,
                        settings: settings
                    )
                    return normalizedRelativeRamps(from: plan)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Only fall back to direct PCM RMS analysis on genuine extraction errors, never on cancellation.
                try Task.checkCancellation()
            }
        }

        try Task.checkCancellation()
        onFallbackStarted?()

        // Fallback for non-URL AVAssets (e.g., in-memory compositions): measure mic track directly.
        let duration: Double
        do {
            duration = try await asset.load(.duration).seconds
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return []
        }
        try Task.checkCancellation()
        guard duration.isFinite, duration > 0 else { return [] }
        let assetBox = UncheckedSendableBox(asset)
        let trackBox = UncheckedSendableBox(micAssetTrack)
        let micBuckets = try await ExportBlockingExecutor.audio.run { flag in
            try extractMicrophoneRMSBuckets(
                asset: assetBox.value,
                track: trackBox.value,
                duration: duration,
                bucketCount: TimelineMediaAnalysisOptions.maxWaveformBucketCount,
                cancellationFlag: flag
            )
        }
        try Task.checkCancellation()
        guard !micBuckets.isEmpty else { return [] }
        let plan = AudioDuckingPlanner.planDucking(
            microphoneBuckets: micBuckets,
            duration: duration,
            settings: settings
        )
        return normalizedRelativeRamps(from: plan)
    }

    /// Converts absolute `DuckingPlan.volumeRamps` (scaled by `plan.baseVolume`) into relative
    /// `[0, 1]` multipliers so `AudioMixHelper.buildAudioMix` applies `settings.systemVolume` once.
    public static func normalizedRelativeRamps(from plan: DuckingPlan) -> [AudioVolumeRamp] {
        guard plan.baseVolume > 1e-6, !plan.volumeRamps.isEmpty else { return [] }
        let invBase = 1.0 / plan.baseVolume
        return plan.volumeRamps.map { ramp in
            AudioVolumeRamp(
                startTime: ramp.startTime,
                endTime: ramp.endTime,
                startVolume: min(1.0, max(0.0, ramp.startVolume * invBase)),
                endVolume: min(1.0, max(0.0, ramp.endVolume * invBase))
            )
        }
    }

    struct PreMixLoudnessMeasurement: Sendable, Equatable {
        let rms: Double
        let peak: Double
    }

    /// Invokes `body` with a contiguous Float32 sample view of `blockBuffer`.
    /// Uses the zero-copy `CMBlockBufferGetDataPointer` fast path only when `lengthAtOffset >= totalLength`;
    /// otherwise safely copies into reusable `scratchBuffer` via `CMBlockBufferCopyDataBytes`
    /// to prevent out-of-bounds reads on multi-segment / non-contiguous `CMBlockBuffer`s.
    static func withFloat32Samples(
        in blockBuffer: CMBlockBuffer,
        scratchBuffer: inout [Float],
        _ body: (UnsafeBufferPointer<Float>) -> Void
    ) {
        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        if status == kCMBlockBufferNoErr,
           let rawPtr = dataPointer,
           totalLength >= MemoryLayout<Float>.size,
           lengthAtOffset >= totalLength {
            let floatCount = totalLength / MemoryLayout<Float>.size
            rawPtr.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
                body(UnsafeBufferPointer(start: floatPtr, count: floatCount))
            }
            return
        }

        let byteLength = CMBlockBufferGetDataLength(blockBuffer)
        let floatCount = byteLength / MemoryLayout<Float>.size
        guard floatCount > 0 else { return }

        if scratchBuffer.count < floatCount {
            scratchBuffer = [Float](repeating: 0, count: floatCount)
        }
        let copyBytes = floatCount * MemoryLayout<Float>.size
        let copyStatus = scratchBuffer.withUnsafeMutableBytes { rawDest -> OSStatus in
            guard let dest = rawDest.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: copyBytes,
                destination: dest
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }
        scratchBuffer.withUnsafeBufferPointer { fullBuf in
            guard let base = fullBuf.baseAddress else { return }
            body(UnsafeBufferPointer(start: base, count: floatCount))
        }
    }

    /// Computes a safe loudness normalization gain in dB from measured linear RMS and peak values
    /// without clipping above `-1.0 dBFS`, clamped to `[-24, +18] dB`.
    public static func computeLoudnessGainDB(
        rms: Double,
        peak: Double,
        targetDBFS: Double
    ) -> Double {
        guard rms.isFinite, peak.isFinite, targetDBFS.isFinite, rms > 1e-6, peak > 1e-6 else {
            return 0.0
        }
        let rmsDBFS = 20.0 * log10(rms)
        let peakDBFS = 20.0 * log10(peak)
        let desiredGain = targetDBFS - rmsDBFS
        let maxSafeGain = -1.0 - peakDBFS
        let clampedGain = min(desiredGain, maxSafeGain)
        return min(18.0, max(-24.0, clampedGain))
    }

    static func extractMicrophoneRMSBuckets(
        asset: AVAsset,
        track: AVAssetTrack,
        duration: TimeInterval,
        bucketCount: Int,
        cancellationFlag: ExportCancellationFlag? = nil,
        onSampleBufferRead: (@Sendable () -> Void)? = nil
    ) throws -> [Float] {
        try cancellationFlag?.checkCancellation()
        try Task.checkCancellation()
        guard bucketCount > 0, let reader = try? AVAssetReader(asset: asset) else { return [] }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        var sumSquares = [Double](repeating: 0, count: bucketCount)
        var counts = [Int](repeating: 0, count: bucketCount)
        var scratchBuffer: [Float] = []
        let bucketDuration = duration / Double(bucketCount)
        guard bucketDuration > 0 else { return [] }
        let invBucketDuration = 1.0 / bucketDuration
        let sampleRate = 16_000.0

        while reader.status == .reading {
            try cancellationFlag?.checkCancellation()
            try Task.checkCancellation()
            let keepGoing: Bool = autoreleasepool {
                guard let sampleBuffer = output.copyNextSampleBuffer() else { return false }
                onSampleBufferRead?()
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
                guard pts.isFinite, let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                    return true
                }
                withFloat32Samples(in: blockBuffer, scratchBuffer: &scratchBuffer) { floats in
                    guard let base = floats.baseAddress, !floats.isEmpty else { return }
                    let totalCount = floats.count
                    var offset = 0
                    while offset < totalCount {
                        let t = pts + Double(offset) / sampleRate
                        let rawBucket = Int(t * invBucketDuration)
                        let bucketIdx = min(bucketCount - 1, max(0, rawBucket))

                        let chunkEnd: Int
                        if bucketIdx >= bucketCount - 1 {
                            chunkEnd = totalCount
                        } else if rawBucket < 0 {
                            let samplesUntilBoundary = Int(ceil((bucketDuration - pts) * sampleRate))
                            chunkEnd = min(totalCount, max(offset + 1, samplesUntilBoundary))
                        } else {
                            let nextBoundaryTime = Double(bucketIdx + 1) * bucketDuration
                            var candidate = Int(ceil((nextBoundaryTime - pts) * sampleRate))
                            candidate = min(totalCount, max(offset + 1, candidate))
                            while candidate > offset + 1 {
                                let prevT = pts + Double(candidate - 1) / sampleRate
                                if Int(prevT * invBucketDuration) > bucketIdx {
                                    candidate -= 1
                                } else {
                                    break
                                }
                            }
                            while candidate < totalCount {
                                let curT = pts + Double(candidate) / sampleRate
                                if Int(curT * invBucketDuration) <= bucketIdx {
                                    candidate += 1
                                } else {
                                    break
                                }
                            }
                            chunkEnd = candidate
                        }

                        let chunkCount = chunkEnd - offset
                        var chunkSumSq: Float = 0
                        vDSP_svesq(base.advanced(by: offset), 1, &chunkSumSq, vDSP_Length(chunkCount))
                        sumSquares[bucketIdx] += Double(chunkSumSq)
                        counts[bucketIdx] += chunkCount
                        offset = chunkEnd
                    }
                }
                return true
            }
            try cancellationFlag?.checkCancellation()
            try Task.checkCancellation()
            if !keepGoing { break }
        }

        try cancellationFlag?.checkCancellation()
        try Task.checkCancellation()
        return (0..<bucketCount).map { idx in
            guard counts[idx] > 0 else { return 0 }
            return Float(sqrt(sumSquares[idx] / Double(counts[idx])))
        }
    }

    /// Builds an `AVMutableAudioMix` and post-mix gain factor for explicit per-track
    /// descriptors (role and pitch-preservation algorithm).
    ///
    /// - `.system` tracks are controlled by `systemVolume`, `systemMuted`, and `duckingRamps`.
    /// - `.microphone` tracks are controlled by `microphoneVolume` and `microphoneMuted`.
    /// - When `applyPostMixGainTap` is `true` and `postMixGain > 1.0001`, attaches a safe
    ///   `MTAudioProcessingTap` onto each track's `AVMutableAudioMixInputParameters` so live
    ///   `AVPlayer` preview reproduces gains above 100% (matching export).
    public static func buildAudioMix(
        for descriptors: [AudioMixTrackDescriptor],
        settings: AudioMixSettings = .default,
        duckingRamps: [AudioVolumeRamp] = [],
        loudnessGainDB: Double? = nil,
        totalDuration: TimeInterval? = nil,
        applyPostMixGainTap: Bool = false
    ) -> BuiltAudioMix {
        guard !descriptors.isEmpty else {
            return BuiltAudioMix(audioMix: nil, postMixGain: 1.0, appliedLoudnessGainDB: 0.0)
        }

        let appliedDB = loudnessGainDB ?? 0.0
        let loudnessLinear: Double
        if appliedDB.isFinite, abs(appliedDB) > 1e-4 {
            loudnessLinear = min(8.0, max(0.0, pow(10.0, appliedDB / 20.0)))
        } else {
            loudnessLinear = 1.0
        }

        // Compute desired linear gain per track based on semantic role.
        var desiredGains: [Double] = []
        desiredGains.reserveCapacity(descriptors.count)
        for descriptor in descriptors {
            let baseGain: Double
            switch descriptor.role {
            case .system:
                baseGain = settings.systemMuted ? 0.0 : max(0.0, settings.systemVolume)
            case .microphone:
                baseGain = settings.microphoneMuted ? 0.0 : max(0.0, settings.microphoneVolume)
            }
            desiredGains.append(baseGain * max(0.0, descriptor.trackVolumeMultiplier) * loudnessLinear)
        }

        // AVAudioMix clamps track volumes to [0, 1]. Normalize by maxGain (> 1)
        // and carry the remaining boost in `postMixGain` for PCM scaling (or a live
        // preview `MTAudioProcessingTap` when `applyPostMixGainTap` is enabled).
        let maxTrackGain = max(1.0, desiredGains.max() ?? 1.0)
        let postMixGain = Float(maxTrackGain)
        let shouldAttachTap = applyPostMixGainTap && postMixGain > 1.0001

        let sanitizedRamps: [AudioVolumeRamp]
        if settings.duckingEnabled, !settings.systemMuted, !duckingRamps.isEmpty {
            sanitizedRamps = sanitizeRamps(duckingRamps, maxDuration: totalDuration)
        } else {
            sanitizedRamps = []
        }

        let mix = AVMutableAudioMix()
        var parameters: [AVAudioMixInputParameters] = []
        parameters.reserveCapacity(descriptors.count)

        for (index, descriptor) in descriptors.enumerated() {
            let trackParams = AVMutableAudioMixInputParameters(track: descriptor.track)
            trackParams.audioTimePitchAlgorithm = descriptor.preservesPitch ? .timeDomain : .varispeed

            let normalizedGain = Float(min(1.0, max(0.0, desiredGains[index] / maxTrackGain)))
            trackParams.setVolume(normalizedGain, at: .zero)

            if descriptor.role == .system, !sanitizedRamps.isEmpty, normalizedGain > 0 {
                var previousEndCM: CMTime = .zero
                for ramp in sanitizedRamps {
                    let rawStartCM = CMTime(seconds: ramp.startTime, preferredTimescale: 600)
                    let startCM = CMTimeCompare(rawStartCM, previousEndCM) < 0 ? previousEndCM : rawStartCM
                    let endCM = CMTime(seconds: ramp.endTime, preferredTimescale: 600)
                    guard CMTimeCompare(endCM, startCM) > 0 else { continue }

                    let startVol = min(1.0, max(0.0, normalizedGain * max(0.0, ramp.startVolume)))
                    let endVol = min(1.0, max(0.0, normalizedGain * max(0.0, ramp.endVolume)))
                    trackParams.setVolumeRamp(
                        fromStartVolume: startVol,
                        toEndVolume: endVol,
                        timeRange: CMTimeRange(start: startCM, end: endCM)
                    )
                    previousEndCM = endCM
                }
            }

            if shouldAttachTap, let tap = makePostMixGainTap(gain: postMixGain) {
                trackParams.audioTapProcessor = tap
            }

            parameters.append(trackParams)
        }

        mix.inputParameters = parameters
        return BuiltAudioMix(
            audioMix: mix,
            postMixGain: postMixGain,
            appliedLoudnessGainDB: appliedDB
        )
    }

    /// Builds an `AVMutableAudioMix` and post-mix gain factor for the given audio tracks.
    ///
    /// When `trackRoles` is provided (for example from `resolveTrackRoles(for:)`), each track
    /// is mapped according to its resolved role; otherwise falls back to positional convention
    /// (`0 -> .system`, `>= 1 -> .microphone`).
    public static func buildAudioMix(
        for audioTracks: [AVAssetTrack],
        trackRoles: [AudioTrackRole]? = nil,
        settings: AudioMixSettings = .default,
        duckingRamps: [AudioVolumeRamp] = [],
        loudnessGainDB: Double? = nil,
        preservesPitch: Bool = true,
        totalDuration: TimeInterval? = nil,
        applyPostMixGainTap: Bool = false
    ) -> BuiltAudioMix {
        let descriptors = audioTracks.enumerated().map { index, track in
            let role: AudioTrackRole
            if let trackRoles, index < trackRoles.count {
                role = trackRoles[index]
            } else {
                role = index == 0 ? .system : .microphone
            }
            return AudioMixTrackDescriptor(
                track: track,
                role: role,
                preservesPitch: preservesPitch
            )
        }
        return buildAudioMix(
            for: descriptors,
            settings: settings,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB,
            totalDuration: totalDuration,
            applyPostMixGainTap: applyPostMixGainTap
        )
    }

    /// Builds a live-preview `AVMutableAudioMix` that applies `postMixGain > 1.0` via
    /// `MTAudioProcessingTap` so gains above 100% preview identically to exported audio.
    public static func buildLivePreviewAudioMix(
        for audioTracks: [AVAssetTrack],
        trackRoles: [AudioTrackRole]? = nil,
        settings: AudioMixSettings = .default,
        duckingRamps: [AudioVolumeRamp] = [],
        loudnessGainDB: Double? = nil,
        preservesPitch: Bool = true,
        totalDuration: TimeInterval? = nil
    ) -> AVMutableAudioMix? {
        buildAudioMix(
            for: audioTracks,
            trackRoles: trackRoles,
            settings: settings,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB,
            preservesPitch: preservesPitch,
            totalDuration: totalDuration,
            applyPostMixGainTap: true
        ).audioMix
    }

    /// Returns a mutable copy of `audioMix` with `audioTimePitchAlgorithm` updated to `algorithm`
    /// on every track's input parameters while preserving `trackID`, volume settings/ramps, and
    /// any attached `audioTapProcessor` (`MTAudioProcessingTap`).
    public static func applyingAudioTimePitchAlgorithm(
        _ algorithm: AVAudioTimePitchAlgorithm,
        to audioMix: AVAudioMix
    ) -> AVMutableAudioMix {
        let updatedMix = (audioMix.mutableCopy() as? AVMutableAudioMix) ?? AVMutableAudioMix()
        updatedMix.inputParameters = audioMix.inputParameters.map { params in
            guard let mutableParams = params.mutableCopy() as? AVMutableAudioMixInputParameters else {
                return params
            }
            mutableParams.audioTimePitchAlgorithm = algorithm
            return mutableParams
        }
        return updatedMix
    }

    /// Maps source-time ducking ramps through compiled timeline slices (handling trims,
    /// speed segments, and freeze frames) into a complete output-composition-time volume
    /// envelope, emitting base-volume (`1.0`) intervals so `AVAudioMix` restores full gain
    /// immediately after cut or freeze boundaries that remove a release ramp.
    public static func mapRampsToOutputTime(
        _ ramps: [AudioVolumeRamp],
        slices: [CompositionTimelineSlice]
    ) -> [AudioVolumeRamp] {
        guard !ramps.isEmpty, !slices.isEmpty else { return [] }

        let sourceRamps = sanitizeRamps(ramps, maxDuration: nil)
        guard !sourceRamps.isEmpty else { return [] }

        let videoSlices = slices
            .filter { $0.kind == .video && $0.rate > 0 }
            .sorted { $0.outputStart < $1.outputStart }
        guard !videoSlices.isEmpty else { return [] }

        let eps: TimeInterval = 1e-6
        var mapped: [AudioVolumeRamp] = []
        mapped.reserveCapacity(sourceRamps.count + videoSlices.count)

        var rampCursor = 0
        var prevSliceSourceStart = -Double.infinity

        for slice in videoSlices {
            let sliceSourceEnd = slice.sourceEnd
            guard sliceSourceEnd > slice.sourceStart + eps else { continue }

            // Maintain O(S + R) two-pointer sweep for monotonic slices; binary search back if reordered.
            if slice.sourceStart < prevSliceSourceStart - eps {
                var lo = 0
                var hi = sourceRamps.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if sourceRamps[mid].endTime <= slice.sourceStart + eps {
                        lo = mid + 1
                    } else {
                        hi = mid
                    }
                }
                rampCursor = lo
            } else {
                while rampCursor < sourceRamps.count && sourceRamps[rampCursor].endTime <= slice.sourceStart + eps {
                    rampCursor += 1
                }
            }
            prevSliceSourceStart = slice.sourceStart

            var sourceCursor = slice.sourceStart
            let invRate = 1.0 / slice.rate

            var idx = rampCursor
            while idx < sourceRamps.count {
                let ramp = sourceRamps[idx]
                if ramp.startTime >= sliceSourceEnd - eps { break }
                if ramp.endTime <= sourceCursor + eps {
                    idx += 1
                    continue
                }

                let overlapStart = max(ramp.startTime, sourceCursor)
                let overlapEnd = min(ramp.endTime, sliceSourceEnd)
                guard overlapEnd > overlapStart + eps else {
                    idx += 1
                    continue
                }

                if overlapStart > sourceCursor + eps {
                    let outCursor = slice.outputStart + (sourceCursor - slice.sourceStart) * invRate
                    let outOverlapStart = slice.outputStart + (overlapStart - slice.sourceStart) * invRate
                    if outOverlapStart > outCursor + eps {
                        mapped.append(
                            AudioVolumeRamp(
                                startTime: outCursor,
                                endTime: outOverlapStart,
                                startVolume: 1.0,
                                endVolume: 1.0
                            )
                        )
                    }
                }

                let rampDuration = ramp.endTime - ramp.startTime
                let t0 = rampDuration > 0 ? Float((overlapStart - ramp.startTime) / rampDuration) : 0
                let t1 = rampDuration > 0 ? Float((overlapEnd - ramp.startTime) / rampDuration) : 1
                let v0 = ramp.startVolume + (ramp.endVolume - ramp.startVolume) * t0
                let v1 = ramp.startVolume + (ramp.endVolume - ramp.startVolume) * t1

                let outOverlapStart = slice.outputStart + (overlapStart - slice.sourceStart) * invRate
                let outOverlapEnd = slice.outputStart + (overlapEnd - slice.sourceStart) * invRate
                if outOverlapEnd > outOverlapStart + eps {
                    mapped.append(
                        AudioVolumeRamp(
                            startTime: outOverlapStart,
                            endTime: outOverlapEnd,
                            startVolume: v0,
                            endVolume: v1
                        )
                    )
                }

                sourceCursor = overlapEnd
                idx += 1
            }

            if sourceCursor < sliceSourceEnd - eps {
                let outCursor = slice.outputStart + (sourceCursor - slice.sourceStart) * invRate
                let outEnd = slice.outputEnd
                if outEnd > outCursor + eps {
                    mapped.append(
                        AudioVolumeRamp(
                            startTime: outCursor,
                            endTime: outEnd,
                            startVolume: 1.0,
                            endVolume: 1.0
                        )
                    )
                }
            }
        }

        // Fast-path skip of redundant sort when emitted output intervals are already strictly ordered.
        let sanitized: [AudioVolumeRamp]
        var alreadyClean = !mapped.isEmpty
        var cursorCheck: TimeInterval = 0.0
        for ramp in mapped {
            if !ramp.startTime.isFinite || !ramp.endTime.isFinite
                || ramp.startTime < cursorCheck - 1e-9
                || ramp.endTime <= ramp.startTime + 1e-4 {
                alreadyClean = false
                break
            }
            cursorCheck = ramp.endTime
        }
        if alreadyClean {
            sanitized = mapped
        } else {
            sanitized = sanitizeRamps(mapped, maxDuration: nil)
        }
        guard !sanitized.isEmpty else { return [] }

        var coalesced: [AudioVolumeRamp] = []
        coalesced.reserveCapacity(sanitized.count)
        for ramp in sanitized {
            if let prev = coalesced.last,
               abs(prev.startVolume - prev.endVolume) < 1e-5,
               abs(ramp.startVolume - ramp.endVolume) < 1e-5,
               abs(prev.endVolume - ramp.startVolume) < 1e-5,
               abs(ramp.startTime - prev.endTime) < 1e-4 {
                coalesced[coalesced.count - 1] = AudioVolumeRamp(
                    startTime: prev.startTime,
                    endTime: ramp.endTime,
                    startVolume: prev.startVolume,
                    endVolume: ramp.endVolume
                )
            } else {
                coalesced.append(ramp)
            }
        }

        let hasAttenuation = coalesced.contains { ramp in
            ramp.startVolume < 1.0 - 1e-4 || ramp.endVolume < 1.0 - 1e-4
        }
        guard hasAttenuation else { return [] }

        return coalesced
    }

    /// Cancellable primitive measuring integrated pre-mix linear RMS and peak of `audioTracks`
    /// through `audioMix` scaled by `preGain`, safely handling non-contiguous `CMBlockBuffer`s.
    static func measurePreMixLoudness(
        asset: AVAsset,
        audioTracks: [AVAssetTrack],
        audioMix: AVAudioMix?,
        preGain: Float = 1.0,
        cancellationFlag: ExportCancellationFlag? = nil,
        onSampleBufferRead: (@Sendable () -> Void)? = nil
    ) throws -> PreMixLoudnessMeasurement {
        try cancellationFlag?.checkCancellation()
        try Task.checkCancellation()
        guard !audioTracks.isEmpty else {
            return PreMixLoudnessMeasurement(rms: 0, peak: 0)
        }
        let effectivePreGain = preGain.isFinite ? max(0.0, Double(preGain)) : 1.0
        guard effectivePreGain > 1e-6 else {
            return PreMixLoudnessMeasurement(rms: 0, peak: 0)
        }
        guard let reader = try? AVAssetReader(asset: asset) else {
            return PreMixLoudnessMeasurement(rms: 0, peak: 0)
        }

        let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: pcmMixSettings)
        output.audioMix = audioMix
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            return PreMixLoudnessMeasurement(rms: 0, peak: 0)
        }
        reader.add(output)
        guard reader.startReading() else {
            return PreMixLoudnessMeasurement(rms: 0, peak: 0)
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        var sumSquares: Double = 0.0
        var totalSamples: Int = 0
        var peak: Float = 0.0
        var scratchBuffer: [Float] = []

        while reader.status == .reading {
            try cancellationFlag?.checkCancellation()
            try Task.checkCancellation()
            let hasMore: Bool = autoreleasepool {
                guard let buffer = output.copyNextSampleBuffer() else { return false }
                onSampleBufferRead?()
                guard let blockBuffer = CMSampleBufferGetDataBuffer(buffer) else { return true }
                accumulateLoudnessStats(
                    from: blockBuffer,
                    scratchBuffer: &scratchBuffer,
                    sumSquares: &sumSquares,
                    totalSamples: &totalSamples,
                    peak: &peak
                )
                return true
            }
            try cancellationFlag?.checkCancellation()
            try Task.checkCancellation()
            if !hasMore { break }
        }

        try cancellationFlag?.checkCancellation()
        try Task.checkCancellation()
        guard totalSamples > 0 else {
            return PreMixLoudnessMeasurement(rms: 0, peak: 0)
        }
        let rms = sqrt(sumSquares / Double(totalSamples)) * effectivePreGain
        let scaledPeak = Double(peak) * effectivePreGain
        return PreMixLoudnessMeasurement(rms: rms, peak: scaledPeak)
    }

    static func accumulateLoudnessStats(
        from blockBuffer: CMBlockBuffer,
        scratchBuffer: inout [Float],
        sumSquares: inout Double,
        totalSamples: inout Int,
        peak: inout Float
    ) {
        withFloat32Samples(in: blockBuffer, scratchBuffer: &scratchBuffer) { floatBuf in
            guard let floatPtr = floatBuf.baseAddress, !floatBuf.isEmpty else { return }
            var chunkSumSq: Float = 0
            vDSP_svesq(floatPtr, 1, &chunkSumSq, vDSP_Length(floatBuf.count))
            sumSquares += Double(chunkSumSq)
            totalSamples += floatBuf.count

            var chunkPeak: Float = 0
            vDSP_maxmgv(floatPtr, 1, &chunkPeak, vDSP_Length(floatBuf.count))
            if chunkPeak > peak {
                peak = chunkPeak
            }
        }
    }

    static func measureLoudnessGainDBThrowing(
        asset: AVAsset,
        audioTracks: [AVAssetTrack],
        audioMix: AVAudioMix?,
        targetDBFS: Double,
        preGain: Float = 1.0
    ) async throws -> Double {
        let assetBox = UncheckedSendableBox(asset)
        let tracksBox = UncheckedSendableBox(audioTracks)
        let mixBox = UncheckedSendableBox(audioMix)
        let measurement = try await ExportBlockingExecutor.audio.run { flag in
            try measurePreMixLoudness(
                asset: assetBox.value,
                audioTracks: tracksBox.value,
                audioMix: mixBox.value,
                preGain: preGain,
                cancellationFlag: flag
            )
        }
        return computeLoudnessGainDB(
            rms: measurement.rms,
            peak: measurement.peak,
            targetDBFS: targetDBFS
        )
    }

    /// Vectorized SIMD + vDSP implementation of `AudioGainLimiter.processBuffer` with
    /// bit-identical soft-knee limiting above `-3 dBFS` and exact `NaN`/`±Inf` clamping to `0`.
    static func applySoftLimiter(
        to floatPtr: UnsafeMutablePointer<Float>,
        count: Int,
        gain: Float
    ) {
        guard count > 0 else { return }
        var multiplier = gain
        let vCount = vDSP_Length(count)
        vDSP_vsmul(floatPtr, 1, &multiplier, floatPtr, 1, vCount)

        let knee = AudioGainLimiter.kneeStartLinear
        // Pure-vDSP fast path (NEON/AMX in both Debug and Release):
        // If max(|x_i|) <= knee AND sum(x_i^2) is finite, then every sample is mathematically
        // guaranteed finite and within the linear region [-knee, +knee] (NaN/±Inf make sumSq non-finite).
        var maxMag: Float = 0
        var sumSq: Float = 0
        vDSP_maxmgv(floatPtr, 1, &maxMag, vCount)
        vDSP_svesq(floatPtr, 1, &sumSq, vCount)
        if maxMag <= knee && sumSq.isFinite {
            return
        }

        let ceiling = AudioGainLimiter.ceilingLinear
        let headroom = ceiling - knee
        let kneeVec = SIMD4<Float>(repeating: knee)

        @inline(__always)
        func limitOne(_ x: Float) -> Float {
            guard x.isFinite else { return 0 }
            let mag = abs(x)
            guard mag > knee else { return x }
            let limited = knee + headroom * tanhf((mag - knee) / headroom)
            return copysignf(min(limited, ceiling), x)
        }

        var i = 0
        let vecEnd = count & ~3
        while i < vecEnd {
            let v = SIMD4<Float>(floatPtr[i], floatPtr[i + 1], floatPtr[i + 2], floatPtr[i + 3])
            // `abs(v) .<= kneeVec` is false for NaN, ±Inf, and |v| > knee.
            if !all(abs(v) .<= kneeVec) {
                floatPtr[i] = limitOne(v[0])
                floatPtr[i + 1] = limitOne(v[1])
                floatPtr[i + 2] = limitOne(v[2])
                floatPtr[i + 3] = limitOne(v[3])
            }
            i &+= 4
        }
        while i < count {
            let x = floatPtr[i]
            if !(abs(x) <= knee) {
                floatPtr[i] = limitOne(x)
            }
            i &+= 1
        }
    }

    /// Mutates a caller-owned (`alwaysCopiesSampleData == true`) Float32 PCM `CMSampleBuffer`
    /// in place with zero `CMBlockBuffer`/`CMSampleBuffer` allocations on contiguous buffers.
    static func applyPostMixGainInPlace(
        _ gain: Float,
        to sampleBuffer: CMSampleBuffer,
        applySoftLimiter: Bool = false,
        scratchBuffer: inout [Float]
    ) {
        guard applySoftLimiter || abs(gain - 1.0) > 1e-4 else { return }
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var lengthAtOffset = 0
        var totalLength = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPtr
        )
        if status == kCMBlockBufferNoErr,
           let rawPtr = dataPtr,
           totalLength >= MemoryLayout<Float>.size,
           lengthAtOffset >= totalLength,
           Int(bitPattern: rawPtr) % MemoryLayout<Float>.alignment == 0 {
            let floatCount = totalLength / MemoryLayout<Float>.size
            rawPtr.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
                if applySoftLimiter {
                    self.applySoftLimiter(to: floatPtr, count: floatCount, gain: gain)
                } else {
                    var multiplier = gain
                    var low: Float = -1.0
                    var high: Float = 1.0
                    vDSP_vsmul(floatPtr, 1, &multiplier, floatPtr, 1, vDSP_Length(floatCount))
                    vDSP_vclip(floatPtr, 1, &low, &high, floatPtr, 1, vDSP_Length(floatCount))
                }
            }
            return
        }

        // Fallback for non-contiguous multi-segment CMBlockBuffer using reusable scratch buffer.
        let totalBytes = CMBlockBufferGetDataLength(blockBuffer)
        let floatCount = totalBytes / MemoryLayout<Float>.size
        guard floatCount > 0 else { return }
        if scratchBuffer.count < floatCount {
            scratchBuffer = [Float](repeating: 0, count: floatCount)
        }
        let copyBytes = floatCount * MemoryLayout<Float>.size
        let copied = scratchBuffer.withUnsafeMutableBytes { raw -> OSStatus in
            guard let dest = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: copyBytes, destination: dest)
        }
        guard copied == kCMBlockBufferNoErr else { return }
        scratchBuffer.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            if applySoftLimiter {
                self.applySoftLimiter(to: ptr, count: floatCount, gain: gain)
            } else {
                var multiplier = gain
                var low: Float = -1.0
                var high: Float = 1.0
                vDSP_vsmul(ptr, 1, &multiplier, ptr, 1, vDSP_Length(floatCount))
                vDSP_vclip(ptr, 1, &low, &high, ptr, 1, vDSP_Length(floatCount))
            }
        }
        _ = scratchBuffer.withUnsafeBytes { raw -> OSStatus in
            guard let src = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: src,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: copyBytes
            )
        }
    }

    /// Scales a Float32 PCM `CMSampleBuffer` in-place copy by `gain`, clamping to `[-1, 1]`
    /// (or applying `AudioGainLimiter`'s soft-knee -1 dBFS limiter when `applySoftLimiter` is true).
    /// Returns the original buffer untouched when `gain` is effectively `1.0` and `applySoftLimiter` is false.
    public static func applyPostMixGain(
        _ gain: Float,
        to sampleBuffer: CMSampleBuffer,
        applySoftLimiter: Bool = false
    ) -> CMSampleBuffer {
        guard applySoftLimiter || abs(gain - 1.0) > 1e-4 else { return sampleBuffer }
        guard let sourceBlock = CMSampleBufferGetDataBuffer(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            return sampleBuffer
        }

        let totalBytes = CMBlockBufferGetDataLength(sourceBlock)
        guard totalBytes >= MemoryLayout<Float>.size else { return sampleBuffer }

        var newBlock: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalBytes,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalBytes,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &newBlock
        )
        guard allocStatus == kCMBlockBufferNoErr, let destBlock = newBlock else {
            return sampleBuffer
        }

        var destPtr: UnsafeMutablePointer<Int8>?
        var destLen = 0
        guard CMBlockBufferGetDataPointer(
            destBlock,
            atOffset: 0,
            lengthAtOffsetOut: &destLen,
            totalLengthOut: nil,
            dataPointerOut: &destPtr
        ) == kCMBlockBufferNoErr, let dstRaw = destPtr else {
            return sampleBuffer
        }

        guard CMBlockBufferCopyDataBytes(
            sourceBlock,
            atOffset: 0,
            dataLength: totalBytes,
            destination: dstRaw
        ) == kCMBlockBufferNoErr else {
            return sampleBuffer
        }

        let floatCount = totalBytes / MemoryLayout<Float>.size
        dstRaw.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
            if applySoftLimiter {
                self.applySoftLimiter(to: floatPtr, count: floatCount, gain: gain)
            } else {
                var multiplier = gain
                var low: Float = -1.0
                var high: Float = 1.0
                vDSP_vsmul(floatPtr, 1, &multiplier, floatPtr, 1, vDSP_Length(floatCount))
                vDSP_vclip(floatPtr, 1, &low, &high, floatPtr, 1, vDSP_Length(floatCount))
            }
        }

        let sampleCount = CMSampleBufferGetNumSamples(sampleBuffer)

        // Stack-allocated fast path for single-timing / single-size PCM buffers (99.9% of cases),
        // avoiding two heap array allocations and two extra CoreMedia count queries per buffer.
        var singleTiming = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .invalid,
            decodeTimeStamp: .invalid
        )
        var timingNeeded = 0
        let timingStatus = CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: 1,
            arrayToFill: &singleTiming,
            entriesNeededOut: &timingNeeded
        )
        var singleSize = 0
        var sizeNeeded = 0
        let sizeStatus = CMSampleBufferGetSampleSizeArray(
            sampleBuffer,
            entryCount: 1,
            arrayToFill: &singleSize,
            entriesNeededOut: &sizeNeeded
        )

        if timingStatus == noErr && timingNeeded <= 1 && sizeStatus == noErr && sizeNeeded <= 1 {
            if timingNeeded == 0 {
                singleTiming = CMSampleTimingInfo(
                    duration: CMSampleBufferGetDuration(sampleBuffer),
                    presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                    decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(sampleBuffer)
                )
            }
            if sizeNeeded == 0 {
                singleSize = CMSampleBufferGetSampleSize(sampleBuffer, at: 0)
            }
            var outputBuffer: CMSampleBuffer?
            let createStatus = CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: destBlock,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: formatDesc,
                sampleCount: sampleCount,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &singleTiming,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &singleSize,
                sampleBufferOut: &outputBuffer
            )
            if createStatus == noErr, let outputBuffer {
                return outputBuffer
            }
            return sampleBuffer
        }

        let timingCount = max(1, timingNeeded)
        var timings = Array(
            repeating: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid),
            count: timingCount
        )
        if timingNeeded > 0 {
            CMSampleBufferGetSampleTimingInfoArray(
                sampleBuffer,
                entryCount: timingNeeded,
                arrayToFill: &timings,
                entriesNeededOut: nil
            )
        } else {
            timings[0] = CMSampleTimingInfo(
                duration: CMSampleBufferGetDuration(sampleBuffer),
                presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(sampleBuffer)
            )
        }

        let sizeCount = max(1, sizeNeeded)
        var sizes = Array(repeating: 0, count: sizeCount)
        if sizeNeeded > 0 {
            CMSampleBufferGetSampleSizeArray(
                sampleBuffer,
                entryCount: sizeNeeded,
                arrayToFill: &sizes,
                entriesNeededOut: nil
            )
        } else {
            sizes[0] = CMSampleBufferGetSampleSize(sampleBuffer, at: 0)
        }

        var outputBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: destBlock,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: sampleCount,
            sampleTimingEntryCount: timingCount,
            sampleTimingArray: &timings,
            sampleSizeEntryCount: sizeCount,
            sampleSizeArray: &sizes,
            sampleBufferOut: &outputBuffer
        )

        if createStatus == noErr, let outputBuffer {
            return outputBuffer
        }
        return sampleBuffer
    }

    /// Applies `gain` in-place to Float32 PCM buffers in an `AudioBufferList` (supporting both
    /// non-interleaved and interleaved channel layouts) and clips samples to `[-1.0, 1.0]`.
    public static func applyPostMixGain(
        _ gain: Float,
        to bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int
    ) {
        guard gain.isFinite, abs(gain - 1.0) > 1e-4, frameCount > 0 else { return }

        var multiplier = gain
        var low: Float = -1.0
        var high: Float = 1.0
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        for buffer in buffers {
            guard let rawData = buffer.mData else { continue }
            let availableFloats = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let channels = max(1, Int(buffer.mNumberChannels))
            let sampleCount = min(availableFloats, frameCount * channels)
            guard sampleCount > 0 else { continue }

            let floatPtr = rawData.assumingMemoryBound(to: Float.self)
            vDSP_vsmul(floatPtr, 1, &multiplier, floatPtr, 1, vDSP_Length(sampleCount))
            vDSP_vclip(floatPtr, 1, &low, &high, floatPtr, 1, vDSP_Length(sampleCount))
        }
    }

    // MARK: - Private Helpers

    private final class PostMixGainTapContext {
        let gain: Float
        var isFloat32: Bool = true

        init(gain: Float) {
            self.gain = gain
        }
    }

    private static let postMixTapGains = OSAllocatedUnfairLock(initialState: [UInt: Float]())

    /// Returns the linear gain factor if `tap` was created by `AudioMixHelper`, or `nil` otherwise.
    public static func postMixGain(of tap: MTAudioProcessingTap) -> Float? {
        let key = UInt(bitPattern: Unmanaged.passUnretained(tap).toOpaque())
        return postMixTapGains.withLock { $0[key] }
    }

    private static func makePostMixGainTap(gain: Float) -> MTAudioProcessingTap? {
        guard gain.isFinite, gain > 1.0001 else { return nil }

        let context = PostMixGainTapContext(gain: gain)
        let tapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
            guard let clientInfo else { return }
            _ = Unmanaged<PostMixGainTapContext>.fromOpaque(clientInfo).retain()
            tapStorageOut.pointee = clientInfo
        }
        let tapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
            let key = UInt(bitPattern: Unmanaged.passUnretained(tap).toOpaque())
            AudioMixHelper.postMixTapGains.withLock { _ = $0.removeValue(forKey: key) }
            let storage = MTAudioProcessingTapGetStorage(tap)
            Unmanaged<PostMixGainTapContext>.fromOpaque(storage).release()
        }
        let tapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, processingFormat in
            let storage = MTAudioProcessingTapGetStorage(tap)
            let ctx = Unmanaged<PostMixGainTapContext>.fromOpaque(storage).takeUnretainedValue()
            let asbd = processingFormat.pointee
            ctx.isFloat32 = (asbd.mFormatID == kAudioFormatLinearPCM)
                && ((asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0)
                && (asbd.mBitsPerChannel == 32)
        }
        let tapProcess: MTAudioProcessingTapProcessCallback = { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
            var sourceFlags: MTAudioProcessingTapFlags = 0
            var sourceFrames: CMItemCount = 0
            let status = MTAudioProcessingTapGetSourceAudio(
                tap,
                numberFrames,
                bufferListInOut,
                &sourceFlags,
                nil,
                &sourceFrames
            )
            numberFramesOut.pointee = sourceFrames
            flagsOut.pointee = sourceFlags
            guard status == noErr, sourceFrames > 0 else { return }

            let storage = MTAudioProcessingTapGetStorage(tap)
            let ctx = Unmanaged<PostMixGainTapContext>.fromOpaque(storage).takeUnretainedValue()
            guard ctx.isFloat32 else { return }

            AudioMixHelper.applyPostMixGain(
                ctx.gain,
                to: bufferListInOut,
                frameCount: Int(sourceFrames)
            )
        }

        return withExtendedLifetime(context) {
            var callbacks = MTAudioProcessingTapCallbacks(
                version: kMTAudioProcessingTapCallbacksVersion_0,
                clientInfo: Unmanaged.passUnretained(context).toOpaque(),
                init: tapInit,
                finalize: tapFinalize,
                prepare: tapPrepare,
                unprepare: nil,
                process: tapProcess
            )
            var tapOut: MTAudioProcessingTap?
            let status = MTAudioProcessingTapCreate(
                kCFAllocatorDefault,
                &callbacks,
                kMTAudioProcessingTapCreationFlag_PostEffects,
                &tapOut
            )
            guard status == noErr, let createdTap = tapOut else { return nil }
            let key = UInt(bitPattern: Unmanaged.passUnretained(createdTap).toOpaque())
            postMixTapGains.withLock { $0[key] = gain }
            return createdTap
        }
    }

    private static func sanitizeRamps(
        _ ramps: [AudioVolumeRamp],
        maxDuration: TimeInterval?
    ) -> [AudioVolumeRamp] {
        let sorted = ramps
            .filter { $0.startTime.isFinite && $0.endTime.isFinite && $0.endTime > $0.startTime }
            .sorted { lhs, rhs in
                if lhs.startTime == rhs.startTime {
                    return lhs.endTime < rhs.endTime
                }
                return lhs.startTime < rhs.startTime
            }

        var result: [AudioVolumeRamp] = []
        var cursor: TimeInterval = 0.0

        for ramp in sorted {
            let clampedStart = max(cursor, max(0.0, ramp.startTime))
            let clampedEnd = maxDuration.map { min($0, ramp.endTime) } ?? ramp.endTime
            guard clampedEnd > clampedStart + 1e-4 else { continue }

            // Interpolate startVolume if we trimmed the leading overlap.
            let originalDuration = ramp.endTime - ramp.startTime
            let fraction = originalDuration > 0 ? Float((clampedStart - ramp.startTime) / originalDuration) : 0
            let adjustedStartVol = ramp.startVolume + (ramp.endVolume - ramp.startVolume) * fraction
            let endFraction = originalDuration > 0 ? Float((clampedEnd - ramp.startTime) / originalDuration) : 1
            let adjustedEndVol = ramp.startVolume + (ramp.endVolume - ramp.startVolume) * endFraction

            result.append(
                AudioVolumeRamp(
                    startTime: clampedStart,
                    endTime: clampedEnd,
                    startVolume: adjustedStartVol,
                    endVolume: adjustedEndVol
                )
            )
            cursor = clampedEnd
        }

        return result
    }
}
