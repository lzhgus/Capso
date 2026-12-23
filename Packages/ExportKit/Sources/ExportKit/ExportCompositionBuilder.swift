// Packages/ExportKit/Sources/ExportKit/ExportCompositionBuilder.swift
import AVFoundation
import CoreGraphics
import CoreMedia
import EditorKit
import Foundation

/// Output of `ExportCompositionBuilder.build(...)`: a single `AVMutableComposition`
/// with trims, speed segments, freeze frames, and a unified `AVAudioMix` applied.
public struct BuiltExportComposition {
    public let composition: AVMutableComposition
    public let videoTrack: AVMutableCompositionTrack?
    public let audioTracks: [AVMutableCompositionTrack]
    public let audioMix: AVMutableAudioMix?
    public let postMixAudioGain: Float
    public let applyNormalizationLimiter: Bool
    public let appliedLoudnessGainDB: Double
    public let slices: [CompositionTimelineSlice]
    public let timelineMap: TimelineMap
    public let outputDuration: TimeInterval
    public let naturalSize: CGSize
    public let preferredTransform: CGAffineTransform
    public let nominalFrameRate: Float
    public let isIdentityTimeline: Bool

    /// Display-oriented dimensions accounting for `preferredTransform`.
    public var orientedSize: CGSize {
        VideoCodecSettings.orientedSize(naturalSize: naturalSize, preferredTransform: preferredTransform)
    }
}

/// Unified single-pass composition builder applying `TrimRegion`, `SpeedSegment`,
/// `FreezeFrameSegment`, and `AudioMixSettings` in one `AVMutableComposition` + `AVAudioMix`.
public enum ExportCompositionBuilder {
    private static let epsilon: TimeInterval = 1e-4

    private struct AudioTrackChannel {
        let sourceTrack: AVAssetTrack
        let sourceTimeRange: CMTimeRange
        let role: AudioTrackRole
        let trackVolumeMultiplier: Double
        let primaryTrack: AVMutableCompositionTrack
        let primaryPreservesPitch: Bool
        let varispeedTrack: AVMutableCompositionTrack?
    }

    /// Builds an `EditorKit.TimelineMap` combining optional `timeRange`, `trimRegions`,
    /// `speedSegments`, and `freezeFrameSegments` so editor preview and export share
    /// identical timing and lookup semantics.
    public static func buildTimelineMap(
        sourceDuration: TimeInterval,
        timeRange: CMTimeRange? = nil,
        trimRegions: [TrimRegion] = [],
        speedSegments: [SpeedSegment] = [],
        freezeFrameSegments: [FreezeFrameSegment] = []
    ) -> TimelineMap {
        guard sourceDuration.isFinite, sourceDuration > epsilon else {
            return TimelineMap(sourceDuration: 0)
        }

        var effectiveTrims = trimRegions
        if let timeRange {
            let rangeStart = max(0, timeRange.start.seconds)
            let rangeEnd = min(sourceDuration, timeRange.end.seconds)
            guard rangeEnd > rangeStart + epsilon else {
                return TimelineMap(sourceDuration: 0)
            }
            if rangeStart > epsilon {
                effectiveTrims.append(TrimRegion(startTime: 0, endTime: rangeStart))
            }
            if rangeEnd < sourceDuration - epsilon {
                effectiveTrims.append(TrimRegion(startTime: rangeEnd, endTime: sourceDuration))
            }
        }

        return TimelineMap(
            sourceDuration: sourceDuration,
            trimRegions: effectiveTrims,
            speedSegments: speedSegments,
            freezeFrames: freezeFrameSegments
        )
    }

    /// Builds a single `AVMutableComposition` + `AVMutableAudioMix` applying all
    /// timeline edits (trims, speed segments, freeze frames) and audio mix settings.
    public static func build(
        asset: AVAsset,
        timeRange: CMTimeRange? = nil,
        trimRegions: [TrimRegion] = [],
        speedSegments: [SpeedSegment] = [],
        freezeFrameSegments: [FreezeFrameSegment] = [],
        precomputedTimelineMap: TimelineMap? = nil,
        audioMixSettings: AudioMixSettings = .default,
        trackMix: [AudioTrackMix] = [],
        normalizeAudio: Bool = false,
        precomputedNormalizationPlan: AudioNormalizationPlan? = nil,
        mutedSourceRanges: [ClosedRange<TimeInterval>] = [],
        duckingRamps: [AudioVolumeRamp] = [],
        duckingRampsInSourceTime: Bool = true,
        loudnessGainDB: Double? = nil
    ) async throws -> BuiltExportComposition {
        let sourceDuration = try await asset.load(.duration).seconds
        guard sourceDuration.isFinite, sourceDuration > epsilon else {
            throw ExportError.exportSessionFailed("Source asset has zero or invalid duration.")
        }

        let timelineMap = precomputedTimelineMap ?? buildTimelineMap(
            sourceDuration: sourceDuration,
            timeRange: timeRange,
            trimRegions: trimRegions,
            speedSegments: speedSegments,
            freezeFrameSegments: freezeFrameSegments
        )
        let slices = timelineMap.slices

        guard !slices.isEmpty else {
            throw ExportError.exportSessionFailed("No media remains after applying trim regions.")
        }

        let sourceVideoTracks = try await asset.loadTracks(withMediaType: .video)
        let sourceAudioTracks = try await asset.loadTracks(withMediaType: .audio)
        let sourceAudioRoles = await AudioMixHelper.resolveTrackRoles(for: sourceAudioTracks)

        let composition = AVMutableComposition()
        let timescale: CMTimeScale = 600

        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let nominalFPS: Float
        let sourceVideoTimeRange: CMTimeRange?
        let compVideoTrack: AVMutableCompositionTrack?
        let frameStepSeconds: TimeInterval

        if let sourceVideo = sourceVideoTracks.first {
            let (loadedNaturalSize, loadedTransform, loadedFPS, loadedTimeRange, minFrameDuration) =
                try await sourceVideo.load(.naturalSize, .preferredTransform, .nominalFrameRate, .timeRange, .minFrameDuration)
            naturalSize = loadedNaturalSize
            preferredTransform = loadedTransform
            nominalFPS = loadedFPS > 0 ? loadedFPS : 30.0
            sourceVideoTimeRange = loadedTimeRange

            if minFrameDuration.isValid,
               !minFrameDuration.isIndefinite,
               minFrameDuration.seconds.isFinite,
               minFrameDuration.seconds > 0 {
                frameStepSeconds = minFrameDuration.seconds
            } else {
                frameStepSeconds = 1.0 / max(Double(nominalFPS), 1.0)
            }

            let track = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
            )
            track?.preferredTransform = preferredTransform
            compVideoTrack = track
        } else {
            naturalSize = .zero
            preferredTransform = .identity
            nominalFPS = 30.0
            sourceVideoTimeRange = nil
            compVideoTrack = nil
            frameStepSeconds = 1.0 / 30.0
        }

        // Determine whether slices require separate pitch-preserved (.timeDomain) and
        // varispeed (.varispeed) composition tracks so each speed segment honors its own
        // `preservesPitch` setting independently.
        let hasPitchPreservedSpeedSlice = slices.contains { slice in
            slice.kind == .video && abs(slice.rate - 1.0) > 0.001 && slice.preservesPitch
        }
        let hasVarispeedSpeedSlice = slices.contains { slice in
            slice.kind == .video && abs(slice.rate - 1.0) > 0.001 && !slice.preservesPitch
        }
        let hasMixedPitchModes = hasPitchPreservedSpeedSlice && hasVarispeedSpeedSlice
        let singleTrackPreservesPitch = !hasVarispeedSpeedSlice

        var audioChannels: [AudioTrackChannel] = []
        audioChannels.reserveCapacity(sourceAudioTracks.count)
        for (idx, sourceAudio) in sourceAudioTracks.enumerated() {
            let audioRange = try await sourceAudio.load(.timeRange)
            let role = idx < sourceAudioRoles.count ? sourceAudioRoles[idx] : (idx == 0 ? .system : .microphone)
            guard let primaryTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                continue
            }
            let varispeedTrack: AVMutableCompositionTrack?
            if hasMixedPitchModes {
                varispeedTrack = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                )
            } else {
                varispeedTrack = nil
            }
            let trackVolumeMultiplier = Double(trackMix.first { $0.id == idx }?.effectiveVolume ?? 1)
            audioChannels.append(
                AudioTrackChannel(
                    sourceTrack: sourceAudio,
                    sourceTimeRange: audioRange,
                    role: role,
                    trackVolumeMultiplier: trackVolumeMultiplier,
                    primaryTrack: primaryTrack,
                    primaryPreservesPitch: hasMixedPitchModes ? true : singleTrackPreservesPitch,
                    varispeedTrack: varispeedTrack
                )
            )
        }

        var cursor = CMTime.zero

        for slice in slices {
            let targetOutputCM = CMTime(seconds: slice.outputDuration, preferredTimescale: timescale)
            guard targetOutputCM > .zero else { continue }

            switch slice.kind {
            case .video:
                let reqStart = CMTime(seconds: slice.sourceStart, preferredTimescale: timescale)
                let reqDur = CMTime(seconds: slice.sourceDuration, preferredTimescale: timescale)
                let requestedRange = CMTimeRange(start: reqStart, duration: reqDur)

                if let sourceVideo = sourceVideoTracks.first,
                   let compVideo = compVideoTrack,
                   let videoBounds = sourceVideoTimeRange {
                    let clampedRange = requestedRange.intersection(videoBounds)
                    if !clampedRange.isEmpty, clampedRange.duration > .zero {
                        try compVideo.insertTimeRange(clampedRange, of: sourceVideo, at: cursor)
                        if abs(slice.rate - 1.0) > 0.001 {
                            let scaledDur = CMTime(
                                seconds: clampedRange.duration.seconds / slice.rate,
                                preferredTimescale: timescale
                            )
                            if scaledDur > .zero {
                                compVideo.scaleTimeRange(
                                    CMTimeRange(start: cursor, duration: clampedRange.duration),
                                    toDuration: scaledDur
                                )
                            }
                        }
                    }
                }

                let useVarispeedTrack = hasMixedPitchModes
                    && abs(slice.rate - 1.0) > 0.001
                    && !slice.preservesPitch
                let audioSubSlices = splitAudioSubSlices(
                    sourceStart: slice.sourceStart,
                    sourceEnd: slice.sourceEnd,
                    mutedSourceRanges: mutedSourceRanges
                )
                let sliceOutputEnd = cursor + targetOutputCM

                for sub in audioSubSlices {
                    let subOffsetOut = CMTime(
                        seconds: (sub.start - slice.sourceStart) / max(0.01, slice.rate),
                        preferredTimescale: timescale
                    )
                    let subCursor = cursor + subOffsetOut
                    let rawSubOut = CMTime(
                        seconds: (sub.end - sub.start) / max(0.01, slice.rate),
                        preferredTimescale: timescale
                    )
                    let remainingOut = sliceOutputEnd - subCursor
                    let subOutputCM = remainingOut > .zero ? min(rawSubOut, remainingOut) : .zero
                    guard subOutputCM > .zero else { continue }

                    let subReqStart = CMTime(seconds: sub.start, preferredTimescale: timescale)
                    let subReqDur = CMTime(seconds: sub.end - sub.start, preferredTimescale: timescale)
                    let subRequestedRange = CMTimeRange(start: subReqStart, duration: subReqDur)

                    for channel in audioChannels {
                        if sub.isMuted {
                            if CMTimeCompare(subCursor, channel.primaryTrack.timeRange.end) >= 0 {
                                channel.primaryTrack.insertEmptyTimeRange(
                                    CMTimeRange(start: subCursor, duration: subOutputCM)
                                )
                            }
                            if let varispeedTrack = channel.varispeedTrack,
                               CMTimeCompare(subCursor, varispeedTrack.timeRange.end) >= 0 {
                                varispeedTrack.insertEmptyTimeRange(
                                    CMTimeRange(start: subCursor, duration: subOutputCM)
                                )
                            }
                            continue
                        }
                        let targetCompAudio = (useVarispeedTrack ? channel.varispeedTrack : nil) ?? channel.primaryTrack
                        let inactiveCompAudio: AVMutableCompositionTrack? = hasMixedPitchModes
                            ? (useVarispeedTrack ? channel.primaryTrack : channel.varispeedTrack)
                            : nil
                        let clampedAudio = subRequestedRange.intersection(channel.sourceTimeRange)
                        if !clampedAudio.isEmpty, clampedAudio.duration > .zero {
                            let leadingOffsetSeconds = max(0, clampedAudio.start.seconds - subRequestedRange.start.seconds)
                            let insertAt = subCursor + CMTime(
                                seconds: leadingOffsetSeconds / max(0.01, slice.rate),
                                preferredTimescale: timescale
                            )
                            try targetCompAudio.insertTimeRange(clampedAudio, of: channel.sourceTrack, at: insertAt)
                            if abs(slice.rate - 1.0) > 0.001 {
                                let rawScaledDur = CMTime(
                                    seconds: clampedAudio.duration.seconds / slice.rate,
                                    preferredTimescale: timescale
                                )
                                let maxRemaining = (subCursor + subOutputCM) - insertAt
                                let scaledDur = maxRemaining > .zero ? min(rawScaledDur, maxRemaining) : rawScaledDur
                                if scaledDur > .zero {
                                    targetCompAudio.scaleTimeRange(
                                        CMTimeRange(start: insertAt, duration: clampedAudio.duration),
                                        toDuration: scaledDur
                                    )
                                }
                            }
                        }
                        if let inactiveCompAudio, CMTimeCompare(subCursor, inactiveCompAudio.timeRange.end) >= 0 {
                            inactiveCompAudio.insertEmptyTimeRange(
                                CMTimeRange(start: subCursor, duration: subOutputCM)
                            )
                        }
                    }
                }

                cursor = sliceOutputEnd

            case .freezeFrame:
                if let sourceVideo = sourceVideoTracks.first,
                   let compVideo = compVideoTrack,
                   let videoBounds = sourceVideoTimeRange {
                    let available = max(0, videoBounds.end.seconds - videoBounds.start.seconds)
                    if available > epsilon {
                        let sampleRange = singleFrameRange(
                            in: sourceVideo,
                            at: slice.sourceStart,
                            videoBounds: videoBounds,
                            frameStepSeconds: frameStepSeconds,
                            preferredTimescale: timescale
                        )
                        if !sampleRange.isEmpty, sampleRange.duration > .zero {
                            try compVideo.insertTimeRange(sampleRange, of: sourceVideo, at: cursor)
                            compVideo.scaleTimeRange(
                                CMTimeRange(start: cursor, duration: sampleRange.duration),
                                toDuration: targetOutputCM
                            )
                        }
                    }
                }

                for channel in audioChannels {
                    if CMTimeCompare(cursor, channel.primaryTrack.timeRange.end) >= 0 {
                        channel.primaryTrack.insertEmptyTimeRange(
                            CMTimeRange(start: cursor, duration: targetOutputCM)
                        )
                    }
                    if let varispeedTrack = channel.varispeedTrack,
                       CMTimeCompare(cursor, varispeedTrack.timeRange.end) >= 0 {
                        varispeedTrack.insertEmptyTimeRange(
                            CMTimeRange(start: cursor, duration: targetOutputCM)
                        )
                    }
                }

                cursor = cursor + targetOutputCM
            }
        }

        // Remove any auxiliary split track that received no audio media (e.g., if source
        // audio ended before a varispeed slice) so AVAssetReaderAudioMixOutput never sees
        // an empty zero-duration auxiliary track.
        var compAudioTracks: [AVMutableCompositionTrack] = []
        var audioDescriptors: [AudioMixTrackDescriptor] = []
        for channel in audioChannels {
            let primaryHasMedia = channel.primaryTrack.segments.contains { !$0.isEmpty }
            let varispeedHasMedia = channel.varispeedTrack?.segments.contains { !$0.isEmpty } ?? false

            if !mutedSourceRanges.isEmpty && !primaryHasMedia && !varispeedHasMedia {
                composition.removeTrack(channel.primaryTrack)
                if let varispeedTrack = channel.varispeedTrack {
                    composition.removeTrack(varispeedTrack)
                }
                continue
            }

            if let varispeedTrack = channel.varispeedTrack {
                if !varispeedHasMedia {
                    composition.removeTrack(varispeedTrack)
                }
                if primaryHasMedia || !varispeedHasMedia {
                    compAudioTracks.append(channel.primaryTrack)
                    audioDescriptors.append(
                        AudioMixTrackDescriptor(
                            track: channel.primaryTrack,
                            role: channel.role,
                            preservesPitch: channel.primaryPreservesPitch,
                            trackVolumeMultiplier: channel.trackVolumeMultiplier
                        )
                    )
                } else {
                    composition.removeTrack(channel.primaryTrack)
                }
                if varispeedHasMedia {
                    compAudioTracks.append(varispeedTrack)
                    audioDescriptors.append(
                        AudioMixTrackDescriptor(
                            track: varispeedTrack,
                            role: channel.role,
                            preservesPitch: false,
                            trackVolumeMultiplier: channel.trackVolumeMultiplier
                        )
                    )
                }
            } else {
                compAudioTracks.append(channel.primaryTrack)
                audioDescriptors.append(
                    AudioMixTrackDescriptor(
                        track: channel.primaryTrack,
                        role: channel.role,
                        preservesPitch: channel.primaryPreservesPitch,
                        trackVolumeMultiplier: channel.trackVolumeMultiplier
                    )
                )
            }
        }

        let finalDuration = max(
            slices.last?.outputEnd ?? 0,
            composition.duration.seconds.isFinite ? composition.duration.seconds : 0
        )

        let resolvedDuckingRamps: [AudioVolumeRamp]
        do {
            resolvedDuckingRamps = try await AudioMixHelper.resolveDuckingRampsThrowing(
                asset: asset,
                audioTracks: sourceAudioTracks,
                trackRoles: sourceAudioRoles,
                settings: audioMixSettings,
                providedRamps: duckingRamps
            )
        } catch is CancellationError {
            throw ExportError.cancelled
        }

        let effectiveRamps: [AudioVolumeRamp]
        if duckingRampsInSourceTime || duckingRamps.isEmpty {
            effectiveRamps = AudioMixHelper.mapRampsToOutputTime(resolvedDuckingRamps, slices: slices)
        } else {
            effectiveRamps = resolvedDuckingRamps
        }

        let resolvedLoudnessDB: Double?
        var shouldApplyNormalizationLimiter = false
        if let loudnessGainDB {
            resolvedLoudnessDB = loudnessGainDB
        } else if audioMixSettings.normalizeLoudness, !compAudioTracks.isEmpty {
            let prelim = AudioMixHelper.buildAudioMix(
                for: audioDescriptors,
                settings: audioMixSettings,
                duckingRamps: effectiveRamps,
                loudnessGainDB: nil,
                totalDuration: finalDuration
            )
            do {
                resolvedLoudnessDB = try await AudioMixHelper.measureLoudnessGainDBThrowing(
                    asset: composition,
                    audioTracks: compAudioTracks,
                    audioMix: prelim.audioMix,
                    targetDBFS: audioMixSettings.targetLoudnessDBFS,
                    preGain: prelim.postMixGain
                )
            } catch is CancellationError {
                throw ExportError.cancelled
            }
        } else if normalizeAudio, !compAudioTracks.isEmpty {
            shouldApplyNormalizationLimiter = true
            let mixInputs = audioDescriptors.enumerated().map { index, descriptor in
                let roleGain: Double
                switch descriptor.role {
                case .system:
                    roleGain = audioMixSettings.systemMuted ? 0.0 : max(0.0, audioMixSettings.systemVolume)
                case .microphone:
                    roleGain = audioMixSettings.microphoneMuted ? 0.0 : max(0.0, audioMixSettings.microphoneVolume)
                }
                return AudioTrackMix(
                    id: index,
                    label: "",
                    volume: roleGain * max(0.0, descriptor.trackVolumeMultiplier)
                )
            }
            if mixInputs.contains(where: { $0.effectiveVolume > 0 }) {
                if let precomputedNormalizationPlan {
                    resolvedLoudnessDB = precomputedNormalizationPlan.isIdentity
                        ? nil
                        : 20.0 * log10(Double(precomputedNormalizationPlan.linearGain))
                } else {
                    do {
                        let plan = try await AudioNormalizer.analyze(asset: composition, audioTracks: mixInputs)
                        resolvedLoudnessDB = plan.isIdentity ? nil : 20.0 * log10(Double(plan.linearGain))
                    } catch is CancellationError {
                        throw ExportError.cancelled
                    }
                }
            } else {
                resolvedLoudnessDB = nil
            }
        } else {
            resolvedLoudnessDB = nil
        }

        let builtAudio = AudioMixHelper.buildAudioMix(
            for: audioDescriptors,
            settings: audioMixSettings,
            duckingRamps: effectiveRamps,
            loudnessGainDB: resolvedLoudnessDB,
            totalDuration: finalDuration
        )

        return BuiltExportComposition(
            composition: composition,
            videoTrack: compVideoTrack,
            audioTracks: compAudioTracks,
            audioMix: builtAudio.audioMix,
            postMixAudioGain: builtAudio.postMixGain,
            applyNormalizationLimiter: shouldApplyNormalizationLimiter,
            appliedLoudnessGainDB: builtAudio.appliedLoudnessGainDB,
            slices: slices,
            timelineMap: timelineMap,
            outputDuration: finalDuration,
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            nominalFrameRate: nominalFPS,
            isIdentityTimeline: timelineMap.isIdentity
        )
    }

    // MARK: - Single-Frame Freeze Range

    private static func splitAudioSubSlices(
        sourceStart: TimeInterval,
        sourceEnd: TimeInterval,
        mutedSourceRanges: [ClosedRange<TimeInterval>]
    ) -> [(start: TimeInterval, end: TimeInterval, isMuted: Bool)] {
        guard sourceEnd - sourceStart > epsilon else { return [] }
        guard !mutedSourceRanges.isEmpty else {
            return [(sourceStart, sourceEnd, false)]
        }

        var boundaries: [TimeInterval] = [sourceStart, sourceEnd]
        for range in mutedSourceRanges {
            if range.lowerBound > sourceStart + epsilon && range.lowerBound < sourceEnd - epsilon {
                boundaries.append(range.lowerBound)
            }
            if range.upperBound > sourceStart + epsilon && range.upperBound < sourceEnd - epsilon {
                boundaries.append(range.upperBound)
            }
        }
        boundaries.sort()

        var unique: [TimeInterval] = []
        for t in boundaries {
            if let last = unique.last, abs(t - last) <= epsilon {
                continue
            }
            unique.append(t)
        }

        var result: [(start: TimeInterval, end: TimeInterval, isMuted: Bool)] = []
        for idx in 0..<(unique.count - 1) {
            let a = unique[idx]
            let b = unique[idx + 1]
            guard b - a > epsilon else { continue }
            let mid = (a + b) * 0.5
            let isMuted = mutedSourceRanges.contains { $0.contains(mid) }
            result.append((a, b, isMuted))
        }
        return result
    }

    private static func singleFrameRange(
        in sourceVideo: AVAssetTrack,
        at sourceTime: TimeInterval,
        videoBounds: CMTimeRange,
        frameStepSeconds: TimeInterval,
        preferredTimescale: CMTimeScale
    ) -> CMTimeRange {
        let boundsStart = videoBounds.start.seconds
        let boundsEnd = videoBounds.end.seconds
        let available = max(0, boundsEnd - boundsStart)
        let clampedTargetSec = min(max(boundsStart, sourceTime), boundsEnd)

        let targetCM = CMTime(seconds: clampedTargetSec, preferredTimescale: preferredTimescale)
        if let sampleCursor = sourceVideo.makeSampleCursor(presentationTimeStamp: targetCM) {
            let sampleStart = sampleCursor.presentationTimeStamp
            let sampleDuration = sampleCursor.currentSampleDuration
            if sampleStart.isValid, !sampleStart.isIndefinite,
               sampleDuration.isValid, !sampleDuration.isIndefinite,
               sampleDuration > .zero {
                let exactRange = CMTimeRange(start: sampleStart, duration: sampleDuration)
                    .intersection(videoBounds)
                if !exactRange.isEmpty, exactRange.duration > .zero {
                    return exactRange
                }
            }
        }

        let sampleDurSec = min(frameStepSeconds, available)
        let clampedStartSec = min(
            max(boundsStart, sourceTime),
            max(boundsStart, boundsEnd - sampleDurSec)
        )
        return CMTimeRange(
            start: CMTime(seconds: clampedStartSec, preferredTimescale: preferredTimescale),
            duration: CMTime(seconds: max(epsilon, sampleDurSec), preferredTimescale: preferredTimescale)
        )
    }
}
