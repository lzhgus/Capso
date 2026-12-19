// Packages/ExportKit/Sources/ExportKit/ExportCompositionBuilder.swift
import AVFoundation
import CoreGraphics
import CoreMedia
import EditorKit
import Foundation

/// Pure-value bidirectional time mapper derived from compiled `CompositionTimelineSlice`s.
///
/// Maps output composition timestamps back to original source timestamps so visual
/// effects (cursor, zoom, blur, subtitles, HTML overlays) remain synchronized across
/// trim cuts, speed segments, and freeze frames in a single-pass export.
public struct TimelineTimeMapper: Sendable, Equatable {
    public let slices: [CompositionTimelineSlice]
    public let outputDuration: TimeInterval

    public init(slices: [CompositionTimelineSlice]) {
        self.slices = slices
        self.outputDuration = slices.last?.outputEnd ?? 0
    }

    /// Maps an output composition timestamp to the corresponding source recording timestamp.
    public func sourceTime(forOutputTime outputTime: TimeInterval) -> TimeInterval {
        guard let first = slices.first, let last = slices.last else {
            return max(0, outputTime)
        }
        if outputTime <= first.outputStart {
            return first.sourceStart
        }
        if outputTime >= last.outputEnd {
            return last.sourceEnd
        }

        for slice in slices {
            if outputTime >= slice.outputStart && outputTime <= slice.outputEnd {
                switch slice.kind {
                case .freezeFrame:
                    return slice.sourceStart
                case .video:
                    let localOffset = outputTime - slice.outputStart
                    let mapped = slice.sourceStart + localOffset * max(0, slice.rate)
                    return min(slice.sourceEnd, max(slice.sourceStart, mapped))
                }
            }
        }

        return last.sourceEnd
    }

    /// Maps a source recording timestamp to output composition time, or `nil` if trimmed out.
    public func outputTime(forSourceTime sourceTime: TimeInterval) -> TimeInterval? {
        for slice in slices where slice.kind == .video && slice.rate > 0 {
            if sourceTime >= slice.sourceStart - 1e-6 && sourceTime <= slice.sourceEnd + 1e-6 {
                let clamped = min(slice.sourceEnd, max(slice.sourceStart, sourceTime))
                return slice.outputStart + (clamped - slice.sourceStart) / slice.rate
            }
        }
        for slice in slices where slice.kind == .freezeFrame {
            if abs(sourceTime - slice.sourceStart) <= 1e-6 {
                return slice.outputStart
            }
        }
        return nil
    }
}

/// Output of `ExportCompositionBuilder.build(...)`: a single `AVMutableComposition`
/// with trims, speed segments, freeze frames, and a unified `AVAudioMix` applied.
public struct BuiltExportComposition {
    public let composition: AVMutableComposition
    public let videoTrack: AVMutableCompositionTrack?
    public let audioTracks: [AVMutableCompositionTrack]
    public let audioMix: AVMutableAudioMix?
    public let postMixAudioGain: Float
    public let appliedLoudnessGainDB: Double
    public let slices: [CompositionTimelineSlice]
    public let timeMapper: TimelineTimeMapper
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

    /// Computes ordered `CompositionTimelineSlice`s combining optional `timeRange`,
    /// `trimRegions`, `speedSegments`, and `freezeFrameSegments`.
    public static func computeSlices(
        sourceDuration: TimeInterval,
        timeRange: CMTimeRange? = nil,
        trimRegions: [TrimRegion] = [],
        speedSegments: [SpeedSegment] = [],
        freezeFrameSegments: [FreezeFrameSegment] = []
    ) -> [CompositionTimelineSlice] {
        guard sourceDuration > epsilon else { return [] }

        var keptRanges = TrimRegion.keptRanges(duration: sourceDuration, removing: trimRegions)
        if let timeRange {
            let rangeStart = max(0, timeRange.start.seconds)
            let rangeEnd = min(sourceDuration, timeRange.end.seconds)
            guard rangeEnd > rangeStart + epsilon else { return [] }
            keptRanges = keptRanges.compactMap { range in
                let start = max(range.start, rangeStart)
                let end = min(range.end, rangeEnd)
                return end > start + epsilon ? TrimRegion.TimeRange(start: start, end: end) : nil
            }
        }

        guard !keptRanges.isEmpty else { return [] }

        // Sanitize speed segments: clamp bounds & rate, resolve overlaps deterministically (earlier wins).
        let sanitizedSpeeds = sanitizeSpeedSegments(speedSegments, duration: sourceDuration)

        // Sanitize freeze frames: clamp sourceTime and keep positive durations.
        let sanitizedFreezes = freezeFrameSegments
            .filter { $0.duration > epsilon && $0.sourceTime.isFinite }
            .map {
                FreezeFrameSegment(
                    id: $0.id,
                    sourceTime: min(sourceDuration, max(0, $0.sourceTime)),
                    duration: $0.duration
                )
            }
            .sorted { $0.sourceTime < $1.sourceTime }

        var slices: [CompositionTimelineSlice] = []
        var outputCursor: TimeInterval = 0.0
        var consumedFreezeIDs: Set<UUID> = []

        for range in keptRanges {
            var splitPoints: [TimeInterval] = [range.start, range.end]

            for speed in sanitizedSpeeds {
                if speed.startTime > range.start + epsilon && speed.startTime < range.end - epsilon {
                    splitPoints.append(speed.startTime)
                }
                if speed.endTime > range.start + epsilon && speed.endTime < range.end - epsilon {
                    splitPoints.append(speed.endTime)
                }
            }

            let rangeFreezes = sanitizedFreezes.filter { freeze in
                !consumedFreezeIDs.contains(freeze.id)
                    && freeze.sourceTime >= range.start - epsilon
                    && freeze.sourceTime <= range.end + epsilon
            }
            for freeze in rangeFreezes {
                let clampedTime = min(range.end, max(range.start, freeze.sourceTime))
                if clampedTime > range.start + epsilon && clampedTime < range.end - epsilon {
                    splitPoints.append(clampedTime)
                }
            }

            let uniquePoints = deduplicateSorted(splitPoints)

            func emitFreezes(at point: TimeInterval) {
                for freeze in rangeFreezes where !consumedFreezeIDs.contains(freeze.id) {
                    let clampedTime = min(range.end, max(range.start, freeze.sourceTime))
                    if abs(clampedTime - point) <= epsilon {
                        consumedFreezeIDs.insert(freeze.id)
                        let outEnd = outputCursor + freeze.duration
                        slices.append(
                            CompositionTimelineSlice(
                                kind: .freezeFrame,
                                sourceStart: clampedTime,
                                sourceEnd: clampedTime,
                                outputStart: outputCursor,
                                outputEnd: outEnd,
                                rate: 0,
                                preservesPitch: false
                            )
                        )
                        outputCursor = outEnd
                    }
                }
            }

            for idx in 0..<(uniquePoints.count - 1) {
                let subStart = uniquePoints[idx]
                let subEnd = uniquePoints[idx + 1]

                emitFreezes(at: subStart)

                guard subEnd > subStart + epsilon else { continue }
                let mid = (subStart + subEnd) * 0.5
                let activeSpeed = sanitizedSpeeds.first { mid >= $0.startTime && mid <= $0.endTime }
                let rate = activeSpeed?.rate ?? 1.0
                let preservesPitch = activeSpeed?.preservesPitch ?? true
                let outDur = (subEnd - subStart) / rate
                guard outDur > epsilon else { continue }

                let outEnd = outputCursor + outDur
                slices.append(
                    CompositionTimelineSlice(
                        kind: .video,
                        sourceStart: subStart,
                        sourceEnd: subEnd,
                        outputStart: outputCursor,
                        outputEnd: outEnd,
                        rate: rate,
                        preservesPitch: preservesPitch
                    )
                )
                outputCursor = outEnd
            }

            if let lastPoint = uniquePoints.last {
                emitFreezes(at: lastPoint)
            }
        }

        return slices
    }

    /// Builds a single `AVMutableComposition` + `AVMutableAudioMix` applying all
    /// timeline edits (trims, speed segments, freeze frames) and audio mix settings.
    public static func build(
        asset: AVAsset,
        timeRange: CMTimeRange? = nil,
        trimRegions: [TrimRegion] = [],
        speedSegments: [SpeedSegment] = [],
        freezeFrameSegments: [FreezeFrameSegment] = [],
        precomputedSlices: [CompositionTimelineSlice]? = nil,
        audioMixSettings: AudioMixSettings = .default,
        duckingRamps: [AudioVolumeRamp] = [],
        duckingRampsInSourceTime: Bool = true,
        loudnessGainDB: Double? = nil
    ) async throws -> BuiltExportComposition {
        let sourceDuration = try await asset.load(.duration).seconds
        guard sourceDuration.isFinite, sourceDuration > epsilon else {
            throw ExportError.exportSessionFailed("Source asset has zero or invalid duration.")
        }

        let slices: [CompositionTimelineSlice]
        if let precomputedSlices, !precomputedSlices.isEmpty {
            slices = precomputedSlices
        } else {
            slices = computeSlices(
                sourceDuration: sourceDuration,
                timeRange: timeRange,
                trimRegions: trimRegions,
                speedSegments: speedSegments,
                freezeFrameSegments: freezeFrameSegments
            )
        }

        guard !slices.isEmpty else {
            throw ExportError.exportSessionFailed("No media remains after applying trim regions.")
        }

        let sourceVideoTracks = try await asset.loadTracks(withMediaType: .video)
        let sourceAudioTracks = try await asset.loadTracks(withMediaType: .audio)

        let composition = AVMutableComposition()
        let timescale: CMTimeScale = 600

        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let nominalFPS: Float
        let sourceVideoTimeRange: CMTimeRange?
        let compVideoTrack: AVMutableCompositionTrack?

        if let sourceVideo = sourceVideoTracks.first {
            naturalSize = try await sourceVideo.load(.naturalSize)
            preferredTransform = try await sourceVideo.load(.preferredTransform)
            let loadedFPS = try await sourceVideo.load(.nominalFrameRate)
            nominalFPS = loadedFPS > 0 ? loadedFPS : 30.0
            sourceVideoTimeRange = try await sourceVideo.load(.timeRange)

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
        }

        var compAudioTracks: [AVMutableCompositionTrack] = []
        var sourceAudioTimeRanges: [CMTimeRange] = []
        for sourceAudio in sourceAudioTracks {
            let audioRange = try await sourceAudio.load(.timeRange)
            if let track = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) {
                compAudioTracks.append(track)
                sourceAudioTimeRanges.append(audioRange)
            }
        }

        let frameStepSeconds = max(1.0 / Double(nominalFPS), 1.0 / 30.0)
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

                for (idx, sourceAudio) in sourceAudioTracks.enumerated() where idx < compAudioTracks.count {
                    let compAudio = compAudioTracks[idx]
                    let audioBounds = sourceAudioTimeRanges[idx]
                    let clampedAudio = requestedRange.intersection(audioBounds)
                    if !clampedAudio.isEmpty, clampedAudio.duration > .zero {
                        let leadingOffsetSeconds = max(0, clampedAudio.start.seconds - requestedRange.start.seconds)
                        let insertAt = cursor + CMTime(
                            seconds: leadingOffsetSeconds / max(0.01, slice.rate),
                            preferredTimescale: timescale
                        )
                        try compAudio.insertTimeRange(clampedAudio, of: sourceAudio, at: insertAt)
                        if abs(slice.rate - 1.0) > 0.001 {
                            let scaledDur = CMTime(
                                seconds: clampedAudio.duration.seconds / slice.rate,
                                preferredTimescale: timescale
                            )
                            if scaledDur > .zero {
                                compAudio.scaleTimeRange(
                                    CMTimeRange(start: insertAt, duration: clampedAudio.duration),
                                    toDuration: scaledDur
                                )
                            }
                        }
                    }
                }

                cursor = cursor + targetOutputCM

            case .freezeFrame:
                if let sourceVideo = sourceVideoTracks.first,
                   let compVideo = compVideoTrack,
                   let videoBounds = sourceVideoTimeRange {
                    let boundsStart = videoBounds.start.seconds
                    let boundsEnd = videoBounds.end.seconds
                    let available = max(0, boundsEnd - boundsStart)
                    if available > epsilon {
                        let sampleDurSec = min(frameStepSeconds, available)
                        let clampedStartSec = min(
                            max(boundsStart, slice.sourceStart),
                            max(boundsStart, boundsEnd - sampleDurSec)
                        )
                        let sampleRange = CMTimeRange(
                            start: CMTime(seconds: clampedStartSec, preferredTimescale: timescale),
                            duration: CMTime(seconds: max(epsilon, sampleDurSec), preferredTimescale: timescale)
                        )
                        try compVideo.insertTimeRange(sampleRange, of: sourceVideo, at: cursor)
                        compVideo.scaleTimeRange(
                            CMTimeRange(start: cursor, duration: sampleRange.duration),
                            toDuration: targetOutputCM
                        )
                    }
                }

                for compAudio in compAudioTracks {
                    compAudio.insertEmptyTimeRange(CMTimeRange(start: cursor, duration: targetOutputCM))
                }

                cursor = cursor + targetOutputCM
            }
        }

        let finalDuration = max(
            slices.last?.outputEnd ?? 0,
            composition.duration.seconds.isFinite ? composition.duration.seconds : 0
        )

        let effectiveRamps: [AudioVolumeRamp]
        if duckingRampsInSourceTime {
            effectiveRamps = AudioMixHelper.mapRampsToOutputTime(duckingRamps, slices: slices)
        } else {
            effectiveRamps = duckingRamps
        }

        let preservesPitch = slices.allSatisfy { slice in
            slice.kind == .freezeFrame || abs(slice.rate - 1.0) <= 0.001 || slice.preservesPitch
        }

        let resolvedLoudnessDB: Double?
        if let loudnessGainDB {
            resolvedLoudnessDB = loudnessGainDB
        } else if audioMixSettings.normalizeLoudness, !compAudioTracks.isEmpty {
            let prelim = AudioMixHelper.buildAudioMix(
                for: compAudioTracks,
                settings: audioMixSettings,
                duckingRamps: effectiveRamps,
                loudnessGainDB: nil,
                preservesPitch: preservesPitch,
                totalDuration: finalDuration
            )
            resolvedLoudnessDB = await AudioMixHelper.measureLoudnessGainDB(
                asset: composition,
                audioTracks: compAudioTracks,
                audioMix: prelim.audioMix,
                targetDBFS: audioMixSettings.targetLoudnessDBFS
            )
        } else {
            resolvedLoudnessDB = nil
        }

        let builtAudio = AudioMixHelper.buildAudioMix(
            for: compAudioTracks,
            settings: audioMixSettings,
            duckingRamps: effectiveRamps,
            loudnessGainDB: resolvedLoudnessDB,
            preservesPitch: preservesPitch,
            totalDuration: finalDuration
        )

        let isIdentityTimeline: Bool = {
            guard slices.count == 1, let only = slices.first else { return false }
            return only.kind == .video
                && abs(only.rate - 1.0) <= 0.001
                && abs(only.sourceStart) < 0.01
                && abs(only.sourceEnd - sourceDuration) < 0.01
        }()

        return BuiltExportComposition(
            composition: composition,
            videoTrack: compVideoTrack,
            audioTracks: compAudioTracks,
            audioMix: builtAudio.audioMix,
            postMixAudioGain: builtAudio.postMixGain,
            appliedLoudnessGainDB: builtAudio.appliedLoudnessGainDB,
            slices: slices,
            timeMapper: TimelineTimeMapper(slices: slices),
            outputDuration: finalDuration,
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            nominalFrameRate: nominalFPS,
            isIdentityTimeline: isIdentityTimeline
        )
    }

    // MARK: - Private Helpers

    private static func sanitizeSpeedSegments(
        _ segments: [SpeedSegment],
        duration: TimeInterval
    ) -> [SpeedSegment] {
        let sorted = segments
            .map { seg in
                SpeedSegment(
                    id: seg.id,
                    startTime: max(0, min(duration, seg.startTime)),
                    endTime: max(0, min(duration, seg.endTime)),
                    rate: min(SpeedSegment.maxRate, max(SpeedSegment.minRate, seg.rate)),
                    preservesPitch: seg.preservesPitch
                )
            }
            .filter { $0.endTime > $0.startTime + epsilon }
            .sorted { lhs, rhs in
                if lhs.startTime == rhs.startTime {
                    return lhs.endTime < rhs.endTime
                }
                return lhs.startTime < rhs.startTime
            }

        var nonOverlapping: [SpeedSegment] = []
        var cursor: TimeInterval = 0
        for seg in sorted {
            let start = max(cursor, seg.startTime)
            guard seg.endTime > start + epsilon else { continue }
            var trimmed = seg
            trimmed.startTime = start
            nonOverlapping.append(trimmed)
            cursor = seg.endTime
        }
        return nonOverlapping
    }

    private static func deduplicateSorted(_ points: [TimeInterval]) -> [TimeInterval] {
        let sorted = points.sorted()
        var unique: [TimeInterval] = []
        for point in sorted {
            if let last = unique.last, abs(point - last) <= epsilon {
                continue
            }
            unique.append(point)
        }
        return unique
    }
}
