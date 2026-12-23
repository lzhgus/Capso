// Packages/EditorKit/Sources/EditorKit/TimelineMap.swift

import Foundation

/// Pure-value bidirectional time-remapping engine unifying trim cuts, speed changes,
/// and freeze-frame holds into a single contiguous list of `CompositionTimelineSlice`s.
///
/// Source time refers to timestamps in the original recorded media (`0 ... sourceDuration`).
/// Output time refers to timestamps in the rendered/exported timeline (`0 ... outputDuration`).
public struct TimelineMap: Sendable, Equatable {
    private static let epsilon: TimeInterval = 1e-9

    /// Total duration of the original source media in seconds.
    public let sourceDuration: TimeInterval

    /// Total playback/export duration after applying cuts, speed segments, and freeze frames.
    public let outputDuration: TimeInterval

    /// Kept source ranges after clamping and merging `trimRegions`.
    public let keptSourceRanges: [TrimRegion.TimeRange]

    /// Ordered, contiguous composition slices covering `0 ... outputDuration`.
    public let slices: [CompositionTimelineSlice]

    /// Interior cut seams expressed in output time — each value marks a point where
    /// playback transitions across a removed `TrimRegion` from one kept range to the next.
    public let cutBoundariesInOutputTime: [TimeInterval]

    /// Playback rate and pitch preservation resolved together at a source timestamp.
    public struct SourcePlaybackParameters: Sendable, Equatable {
        public let rate: Double
        public let preservesPitch: Bool

        public init(rate: Double, preservesPitch: Bool) {
            self.rate = rate
            self.preservesPitch = preservesPitch
        }

        public static let normal = SourcePlaybackParameters(rate: 1.0, preservesPitch: true)
    }

    /// Sorted video-only slices indexed by ascending source time for `O(log S)` queries.
    private let videoSlicesBySourceTime: [CompositionTimelineSlice]

    /// Sorted non-trimmed source freeze-frame segments retained for `O(log F)` live playback queries.
    private let activeFreezeFrameSegments: [FreezeFrameSegment]

    public static func == (lhs: TimelineMap, rhs: TimelineMap) -> Bool {
        lhs.sourceDuration == rhs.sourceDuration
            && lhs.outputDuration == rhs.outputDuration
            && lhs.keptSourceRanges == rhs.keptSourceRanges
            && lhs.slices == rhs.slices
            && lhs.cutBoundariesInOutputTime == rhs.cutBoundariesInOutputTime
    }

    /// Creates a `TimelineMap` from raw timeline primitives.
    ///
    /// Overlaps and out-of-bounds inputs are resolved deterministically:
    /// - `trimRegions` are clamped to `[0, sourceDuration]` and merged via `TrimRegion.keptRanges`.
    /// - `speedSegments` are clamped to `[0, sourceDuration]`; rates are clamped to
    ///   `[SpeedSegment.minRate, SpeedSegment.maxRate]`. Where speed segments overlap,
    ///   the segment with the later `startTime` (breaking ties by later array index) wins.
    /// - `freezeFrames` are clamped to `[0, sourceDuration]` and included only if their
    ///   clamped `sourceTime` lies within a kept source range. Multiple freeze frames at
    ///   the same timestamp are emitted sequentially in input order.
    public init(
        sourceDuration: TimeInterval,
        trimRegions: [TrimRegion] = [],
        speedSegments: [SpeedSegment] = [],
        freezeFrames: [FreezeFrameSegment] = []
    ) {
        guard sourceDuration.isFinite, sourceDuration > 0 else {
            self.sourceDuration = max(0, sourceDuration.isFinite ? sourceDuration : 0)
            self.outputDuration = 0
            self.keptSourceRanges = []
            self.slices = []
            self.cutBoundariesInOutputTime = []
            self.videoSlicesBySourceTime = []
            self.activeFreezeFrameSegments = []
            return
        }

        self.sourceDuration = sourceDuration
        let keptRanges = TrimRegion.keptRanges(duration: sourceDuration, removing: trimRegions)
        self.keptSourceRanges = keptRanges

        guard !keptRanges.isEmpty else {
            self.outputDuration = 0
            self.slices = []
            self.cutBoundariesInOutputTime = []
            self.videoSlicesBySourceTime = []
            self.activeFreezeFrameSegments = []
            return
        }

        // Normalize speed segments deterministically.
        struct NormalizedSpeed {
            let index: Int
            let start: TimeInterval
            let end: TimeInterval
            let rate: Double
            let preservesPitch: Bool
        }

        var normalizedSpeeds: [NormalizedSpeed] = speedSegments.enumerated().compactMap { index, seg in
            guard seg.startTime.isFinite, seg.endTime.isFinite, seg.rate.isFinite, seg.rate > 0 else {
                return nil
            }
            let start = max(0, min(sourceDuration, seg.startTime))
            let end = max(0, min(sourceDuration, seg.endTime))
            guard end - start > Self.epsilon else { return nil }
            let clampedRate = min(max(seg.rate, SpeedSegment.minRate), SpeedSegment.maxRate)
            return NormalizedSpeed(
                index: index,
                start: start,
                end: end,
                rate: clampedRate,
                preservesPitch: seg.preservesPitch
            )
        }
        normalizedSpeeds.sort { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.index < rhs.index
        }

        // Normalize freeze frames deterministically (preserve order for identical timestamps).
        struct NormalizedFreeze {
            let index: Int
            let sourceTime: TimeInterval
            let duration: TimeInterval
        }

        let normalizedFreezes: [NormalizedFreeze] = freezeFrames.enumerated().compactMap { index, freeze in
            guard freeze.sourceTime.isFinite, freeze.duration.isFinite, freeze.duration > Self.epsilon else {
                return nil
            }
            let clampedTime = max(0, min(sourceDuration, freeze.sourceTime))
            return NormalizedFreeze(index: index, sourceTime: clampedTime, duration: freeze.duration)
        }.sorted { lhs, rhs in
            if abs(lhs.sourceTime - rhs.sourceTime) > Self.epsilon {
                return lhs.sourceTime < rhs.sourceTime
            }
            return lhs.index < rhs.index
        }

        func resolveActiveSpeed(from active: [NormalizedSpeed]) -> (rate: Double, preservesPitch: Bool) {
            guard !active.isEmpty else { return (1.0, true) }
            var winner = active[0]
            if active.count > 1 {
                for i in 1..<active.count {
                    let seg = active[i]
                    if seg.start > winner.start + Self.epsilon
                        || (abs(seg.start - winner.start) <= Self.epsilon && seg.index > winner.index) {
                        winner = seg
                    }
                }
            }
            return (winner.rate, winner.preservesPitch)
        }

        var compiledSlices: [CompositionTimelineSlice] = []
        compiledSlices.reserveCapacity(keptRanges.count + normalizedSpeeds.count * 2 + normalizedFreezes.count)
        var cutBoundaries: [TimeInterval] = []
        cutBoundaries.reserveCapacity(max(0, keptRanges.count - 1))
        var outputCursor: TimeInterval = 0

        // Sweep pointers across sorted disjoint `keptRanges`.
        var nextSpeedIndex = 0
        var activeRangeSpeeds: [NormalizedSpeed] = []
        var freezeScanStart = 0
        var splitPoints: [TimeInterval] = []
        var uniqueSplits: [TimeInterval] = []
        var activeSplitSpeeds: [NormalizedSpeed] = []

        for (rangeIndex, range) in keptRanges.enumerated() {
            if rangeIndex > 0 {
                // Record the interior cut seam in output time where the previous kept
                // range ended and this kept range begins.
                cutBoundaries.append(outputCursor)
            }

            // Advance freeze sweep window for this kept range in O(1) amortized.
            while freezeScanStart < normalizedFreezes.count
                    && normalizedFreezes[freezeScanStart].sourceTime < range.start - Self.epsilon {
                freezeScanStart += 1
            }
            var freezeScanEnd = freezeScanStart
            while freezeScanEnd < normalizedFreezes.count
                    && normalizedFreezes[freezeScanEnd].sourceTime <= range.end + Self.epsilon {
                freezeScanEnd += 1
            }
            let rangeFreezes = normalizedFreezes[freezeScanStart..<freezeScanEnd]

            // Advance speed sweep window for this kept range in O(1) amortized.
            var writeSpeed = 0
            for readSpeed in 0..<activeRangeSpeeds.count {
                let seg = activeRangeSpeeds[readSpeed]
                if seg.end >= range.start - Self.epsilon {
                    activeRangeSpeeds[writeSpeed] = seg
                    writeSpeed += 1
                }
            }
            if writeSpeed < activeRangeSpeeds.count {
                activeRangeSpeeds.removeSubrange(writeSpeed..<activeRangeSpeeds.count)
            }
            while nextSpeedIndex < normalizedSpeeds.count
                    && normalizedSpeeds[nextSpeedIndex].start <= range.end + Self.epsilon {
                let seg = normalizedSpeeds[nextSpeedIndex]
                if seg.end >= range.start - Self.epsilon {
                    activeRangeSpeeds.append(seg)
                }
                nextSpeedIndex += 1
            }

            // Build sorted unique split points inside [range.start, range.end].
            splitPoints.removeAll(keepingCapacity: true)
            splitPoints.append(range.start)
            splitPoints.append(range.end)
            for seg in activeRangeSpeeds {
                if seg.start > range.start + Self.epsilon && seg.start < range.end - Self.epsilon {
                    splitPoints.append(seg.start)
                }
                if seg.end > range.start + Self.epsilon && seg.end < range.end - Self.epsilon {
                    splitPoints.append(seg.end)
                }
            }
            for freeze in rangeFreezes {
                let t = max(range.start, min(range.end, freeze.sourceTime))
                splitPoints.append(t)
            }
            splitPoints.sort()

            uniqueSplits.removeAll(keepingCapacity: true)
            for point in splitPoints {
                if let last = uniqueSplits.last, abs(point - last) <= Self.epsilon {
                    continue
                }
                uniqueSplits.append(point)
            }

            // Helper to append video slice, merging adjacent video slices inside the same
            // uninterrupted kept run when rate and pitch preservation match.
            var lastEmittedWasFreeze = false
            var emittedInThisRange = false

            func appendVideoSlice(sourceStart: TimeInterval, sourceEnd: TimeInterval, rate: Double, preservesPitch: Bool) {
                let srcDur = sourceEnd - sourceStart
                guard srcDur > Self.epsilon else { return }
                let outDur = srcDur / rate
                guard outDur > Self.epsilon else { return }

                if emittedInThisRange,
                   !lastEmittedWasFreeze,
                   var prev = compiledSlices.last,
                   prev.kind == .video,
                   abs(prev.sourceEnd - sourceStart) <= Self.epsilon,
                   abs(prev.rate - rate) <= Self.epsilon,
                   prev.preservesPitch == preservesPitch {
                    prev.sourceEnd = sourceEnd
                    prev.outputEnd = outputCursor + outDur
                    compiledSlices[compiledSlices.count - 1] = prev
                    outputCursor = prev.outputEnd
                    return
                }

                let slice = CompositionTimelineSlice(
                    kind: .video,
                    sourceStart: sourceStart,
                    sourceEnd: sourceEnd,
                    outputStart: outputCursor,
                    outputEnd: outputCursor + outDur,
                    rate: rate,
                    preservesPitch: preservesPitch
                )
                compiledSlices.append(slice)
                outputCursor = slice.outputEnd
                lastEmittedWasFreeze = false
                emittedInThisRange = true
            }

            func emitFreezes(at sourcePoint: TimeInterval, consumed: inout Int) {
                while consumed < rangeFreezes.endIndex {
                    let freeze = rangeFreezes[consumed]
                    let clampedFreezeTime = max(range.start, min(range.end, freeze.sourceTime))
                    if clampedFreezeTime > sourcePoint + Self.epsilon {
                        break
                    }
                    let slice = CompositionTimelineSlice(
                        kind: .freezeFrame,
                        sourceStart: clampedFreezeTime,
                        sourceEnd: clampedFreezeTime,
                        outputStart: outputCursor,
                        outputEnd: outputCursor + freeze.duration,
                        rate: 0.0,
                        preservesPitch: true
                    )
                    compiledSlices.append(slice)
                    outputCursor = slice.outputEnd
                    lastEmittedWasFreeze = true
                    emittedInThisRange = true
                    consumed += 1
                }
            }

            var freezeCursor = rangeFreezes.startIndex

            // Emit any freeze frames pinned at the very start of this kept range.
            if let firstPoint = uniqueSplits.first {
                emitFreezes(at: firstPoint, consumed: &freezeCursor)
            }

            if uniqueSplits.count >= 2 {
                activeSplitSpeeds.removeAll(keepingCapacity: true)
                var splitSpeedCursor = 0
                for i in 0..<(uniqueSplits.count - 1) {
                    let segStart = uniqueSplits[i]
                    let segEnd = uniqueSplits[i + 1]
                    if segEnd - segStart > Self.epsilon {
                        let midpoint = (segStart + segEnd) * 0.5
                        var w = 0
                        for r in 0..<activeSplitSpeeds.count {
                            if activeSplitSpeeds[r].end >= midpoint - Self.epsilon {
                                activeSplitSpeeds[w] = activeSplitSpeeds[r]
                                w += 1
                            }
                        }
                        if w < activeSplitSpeeds.count {
                            activeSplitSpeeds.removeSubrange(w..<activeSplitSpeeds.count)
                        }
                        while splitSpeedCursor < activeRangeSpeeds.count
                                && activeRangeSpeeds[splitSpeedCursor].start <= midpoint + Self.epsilon {
                            let seg = activeRangeSpeeds[splitSpeedCursor]
                            if seg.end >= midpoint - Self.epsilon {
                                activeSplitSpeeds.append(seg)
                            }
                            splitSpeedCursor += 1
                        }
                        let (rate, preservesPitch) = resolveActiveSpeed(from: activeSplitSpeeds)
                        appendVideoSlice(
                            sourceStart: segStart,
                            sourceEnd: segEnd,
                            rate: rate,
                            preservesPitch: preservesPitch
                        )
                    }
                    emitFreezes(at: segEnd, consumed: &freezeCursor)
                }
            } else if let onlyPoint = uniqueSplits.first {
                emitFreezes(at: onlyPoint, consumed: &freezeCursor)
            }
        }

        self.slices = compiledSlices
        self.outputDuration = outputCursor
        self.cutBoundariesInOutputTime = cutBoundaries
        self.videoSlicesBySourceTime = compiledSlices.filter { $0.kind == .video }
        let sortedFreezes = freezeFrames.enumerated().compactMap { index, seg -> (Int, FreezeFrameSegment)? in
            guard seg.sourceTime.isFinite, seg.duration.isFinite, seg.duration > Self.epsilon else {
                return nil
            }
            return (index, seg)
        }.sorted { lhs, rhs in
            if lhs.1.sourceTime != rhs.1.sourceTime {
                return lhs.1.sourceTime < rhs.1.sourceTime
            }
            return lhs.0 < rhs.0
        }.map(\.1)

        // Pre-filter to freeze frames residing in kept ranges in a single O(F + S) sweep.
        var activeFreezes: [FreezeFrameSegment] = []
        activeFreezes.reserveCapacity(sortedFreezes.count)
        var sliceIdx = 0
        for seg in sortedFreezes {
            guard seg.sourceTime >= -Self.epsilon && seg.sourceTime <= sourceDuration + Self.epsilon else {
                continue
            }
            while sliceIdx < compiledSlices.count && compiledSlices[sliceIdx].sourceEnd < seg.sourceTime - Self.epsilon {
                sliceIdx += 1
            }
            if sliceIdx < compiledSlices.count {
                let s = compiledSlices[sliceIdx]
                if seg.sourceTime >= s.sourceStart - Self.epsilon && seg.sourceTime <= s.sourceEnd + Self.epsilon {
                    activeFreezes.append(seg)
                }
            }
        }
        self.activeFreezeFrameSegments = activeFreezes
    }

    private static func sourceSliceIndex(
        containing sourceTime: TimeInterval,
        in slices: [CompositionTimelineSlice]
    ) -> Int? {
        guard !slices.isEmpty else { return nil }
        var lo = 0
        var hi = slices.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if slices[mid].sourceEnd >= sourceTime - Self.epsilon {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        guard lo < slices.count else { return nil }
        let slice = slices[lo]
        guard sourceTime >= slice.sourceStart - Self.epsilon && sourceTime <= slice.sourceEnd + Self.epsilon else {
            return nil
        }
        return lo
    }

    /// Convenience initializer extracting timeline inputs from a `RecordingProject`.
    /// Resolves legacy `SpeedSegment`s together with effect-based speed segments, giving legacy
    /// segments precedence on any overlap while preserving non-overlapping portions of speed effects.
    public static func mergedSpeedSegments(for project: RecordingProject) -> [SpeedSegment] {
        let legacy = project.speedSegments.sorted { $0.startTime < $1.startTime }
        let effectSpeeds: [SpeedSegment] = project.effectSegments.speedSegments.compactMap { segment in
            guard case .speed(let payload) = segment.payload else { return nil }
            return SpeedSegment(
                id: segment.id,
                startTime: segment.startTime,
                endTime: segment.endTime,
                rate: payload.rate,
                preservesPitch: true
            )
        }
        guard !legacy.isEmpty else { return effectSpeeds }
        guard !effectSpeeds.isEmpty else { return legacy }

        // Precompute prefix max of legacy endTime so each effect binary-searches
        // directly to the first possibly-overlapping legacy segment in O(log L).
        var prefixMaxEnd = [TimeInterval](repeating: -.infinity, count: legacy.count)
        var runningMax = -TimeInterval.infinity
        for i in legacy.indices {
            if legacy[i].endTime > runningMax { runningMax = legacy[i].endTime }
            prefixMaxEnd[i] = runningMax
        }

        var merged = legacy
        merged.reserveCapacity(legacy.count + effectSpeeds.count)
        var remaining: [(start: TimeInterval, end: TimeInterval)] = []
        var nextRemaining: [(start: TimeInterval, end: TimeInterval)] = []

        for effect in effectSpeeds {
            // Binary search for smallest index `lo` with `prefixMaxEnd[lo] > effect.startTime`.
            var lo = 0
            var hi = legacy.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if prefixMaxEnd[mid] <= effect.startTime {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }

            if lo >= legacy.count || legacy[lo].startTime >= effect.endTime {
                if effect.endTime - effect.startTime > 1e-4 {
                    merged.append(
                        SpeedSegment(
                            startTime: effect.startTime,
                            endTime: effect.endTime,
                            rate: effect.rate,
                            preservesPitch: effect.preservesPitch
                        )
                    )
                }
                continue
            }

            remaining.removeAll(keepingCapacity: true)
            remaining.append((effect.startTime, effect.endTime))

            var idx = lo
            while idx < legacy.count && !remaining.isEmpty {
                let leg = legacy[idx]
                if leg.startTime >= effect.endTime { break }
                if leg.endTime > effect.startTime {
                    nextRemaining.removeAll(keepingCapacity: true)
                    for interval in remaining {
                        if leg.endTime <= interval.start || leg.startTime >= interval.end {
                            nextRemaining.append(interval)
                        } else {
                            if leg.startTime > interval.start {
                                nextRemaining.append((interval.start, leg.startTime))
                            }
                            if leg.endTime < interval.end {
                                nextRemaining.append((leg.endTime, interval.end))
                            }
                        }
                    }
                    swap(&remaining, &nextRemaining)
                }
                idx += 1
            }
            for piece in remaining where piece.end - piece.start > 1e-4 {
                merged.append(
                    SpeedSegment(
                        startTime: piece.start,
                        endTime: piece.end,
                        rate: effect.rate,
                        preservesPitch: effect.preservesPitch
                    )
                )
            }
        }
        return merged.sorted { $0.startTime < $1.startTime }
    }

    public init(project: RecordingProject) {
        self.init(
            sourceDuration: project.videoDuration,
            trimRegions: project.trimRegions,
            speedSegments: Self.mergedSpeedSegments(for: project),
            freezeFrames: project.freezeFrameSegments
        )
    }

    /// Returns `true` when the timeline represents an unmodified 1:1 mapping of `[0, sourceDuration]`.
    public var isIdentity: Bool {
        guard slices.count == 1, let only = slices.first else { return false }
        return only.kind == .video
            && abs(only.sourceStart) <= Self.epsilon
            && abs(only.sourceEnd - sourceDuration) <= Self.epsilon
            && abs(only.rate - 1.0) <= Self.epsilon
    }

    /// Returns the composition slice covering `outputTime` (clamped to `[0, outputDuration]`),
    /// or `nil` when the timeline has no slices.
    public func slice(atOutputTime outputTime: TimeInterval) -> CompositionTimelineSlice? {
        guard !slices.isEmpty, outputTime.isFinite else { return nil }
        let clamped = min(max(outputTime, 0), outputDuration)

        if clamped >= outputDuration {
            return slices[slices.count - 1]
        }

        // Binary search for the largest index with outputStart <= clamped.
        var lo = 0
        var hi = slices.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if slices[mid].outputStart <= clamped {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return slices[lo]
    }

    /// Maps an output timestamp to the corresponding source timestamp, freeze state, and playback rate.
    ///
    /// Out-of-bounds finite timestamps are clamped to `[0, outputDuration]`.
    /// Returns `nil` when the timeline is empty or `outputTime` is non-finite.
    public func sourceTime(
        forOutputTime outputTime: TimeInterval
    ) -> (sourceTime: TimeInterval, isFrozen: Bool, rate: Double)? {
        guard let slice = slice(atOutputTime: outputTime) else { return nil }
        let clamped = min(max(outputTime, 0), outputDuration)

        switch slice.kind {
        case .freezeFrame:
            return (sourceTime: slice.sourceStart, isFrozen: true, rate: 0.0)
        case .video:
            if clamped >= outputDuration {
                return (sourceTime: slice.sourceEnd, isFrozen: false, rate: slice.rate)
            }
            let localOutput = max(0, clamped - slice.outputStart)
            let mapped = min(slice.sourceEnd, slice.sourceStart + localOutput * slice.rate)
            return (sourceTime: mapped, isFrozen: false, rate: slice.rate)
        }
    }

    private func activeVideoSlice(at sourceTime: TimeInterval) -> CompositionTimelineSlice? {
        guard !videoSlicesBySourceTime.isEmpty, sourceTime.isFinite else { return nil }
        // Video slices are sorted and non-overlapping in source time.
        // Find the smallest index `lo` with `sourceEnd > sourceTime`.
        var lo = 0
        var hi = videoSlicesBySourceTime.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if videoSlicesBySourceTime[mid].sourceEnd > sourceTime {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        guard lo < videoSlicesBySourceTime.count else { return nil }
        let candidate = videoSlicesBySourceTime[lo]
        guard sourceTime >= candidate.sourceStart - 1e-6 else { return nil }
        return candidate
    }

    /// Resolves both playback rate and pitch preservation at `sourceTime` in a single `O(log S)` lookup.
    public func playbackParameters(at sourceTime: TimeInterval) -> SourcePlaybackParameters {
        guard let slice = activeVideoSlice(at: sourceTime) else {
            return .normal
        }
        return SourcePlaybackParameters(rate: slice.rate, preservesPitch: slice.preservesPitch)
    }

    /// Whether pitch preservation is enabled at a given source timestamp, resolved by `slices`.
    /// Defaults to `true` outside any speed segment or when no video slice covers `sourceTime`.
    public func preservesPitch(at sourceTime: TimeInterval) -> Bool {
        playbackParameters(at: sourceTime).preservesPitch
    }

    /// Returns the first non-trimmed freeze frame segment whose `sourceTime` matches `sourceTime`
    /// within `tolerance`, skipping any segment whose `id` is in `excludedIDs`.
    public func freezeSegment(
        at sourceTime: TimeInterval,
        tolerance: TimeInterval = 1e-4,
        excluding excludedIDs: Set<UUID> = []
    ) -> FreezeFrameSegment? {
        guard !activeFreezeFrameSegments.isEmpty,
              sourceTime.isFinite,
              tolerance.isFinite,
              tolerance >= 0 else {
            return nil
        }

        let lowerBound = sourceTime - tolerance
        let upperBound = sourceTime + tolerance

        var lo = 0
        var hi = activeFreezeFrameSegments.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if activeFreezeFrameSegments[mid].sourceTime < lowerBound {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        var idx = lo
        while idx < activeFreezeFrameSegments.count {
            let seg = activeFreezeFrameSegments[idx]
            if seg.sourceTime > upperBound { break }
            if !excludedIDs.contains(seg.id), seg.duration > 0 {
                return seg
            }
            idx += 1
        }
        return nil
    }

    /// Returns the first non-trimmed freeze frame segment whose `sourceTime` falls in `(previousTime, currentTime]`,
    /// skipping any segment whose `id` is in `excludedIDs`.
    public func crossedFreezeSegment(
        from previousTime: TimeInterval,
        to currentTime: TimeInterval,
        excluding excludedIDs: Set<UUID> = []
    ) -> FreezeFrameSegment? {
        guard !activeFreezeFrameSegments.isEmpty,
              previousTime.isFinite,
              currentTime.isFinite,
              currentTime >= previousTime else {
            return nil
        }

        var lo = 0
        var hi = activeFreezeFrameSegments.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if activeFreezeFrameSegments[mid].sourceTime <= previousTime {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        var idx = lo
        while idx < activeFreezeFrameSegments.count {
            let seg = activeFreezeFrameSegments[idx]
            if seg.sourceTime > currentTime { break }
            if !excludedIDs.contains(seg.id), seg.duration > 0 {
                return seg
            }
            idx += 1
        }
        return nil
    }

    /// Remaps source-time `SubtitleCue`s through this timeline's cuts, speed segments,
    /// and freeze frames into output-timeline timestamps.
    ///
    /// - Cues completely inside trimmed/cut regions (or outside `[0, sourceDuration]`) are dropped.
    /// - Cues partially overlapping a cut are clipped to their kept portion(s).
    /// - Cues inside or spanning speed segments are scaled proportionally.
    /// - Cues spanning a freeze frame are extended by the freeze-frame hold duration.
    public func remapSubtitleCues(_ cues: [SubtitleCue]) -> [SubtitleCue] {
        guard !slices.isEmpty, !cues.isEmpty else { return [] }

        var remapped: [SubtitleCue] = []
        remapped.reserveCapacity(cues.count)
        var cueSliceCursor = 0

        for cue in cues {
            guard let mappedInterval = remapSourceInterval(
                start: cue.startTime,
                end: cue.endTime,
                sliceCursor: &cueSliceCursor
            ) else {
                continue
            }

            var wordSliceCursor = cueSliceCursor
            let remappedWords: [TranscriptWord] = cue.words.compactMap { word in
                guard let wordRange = remapSourceInterval(
                    start: word.startTime,
                    end: word.endTime,
                    sliceCursor: &wordSliceCursor
                ) else {
                    return nil
                }
                return TranscriptWord(
                    id: word.id,
                    text: word.text,
                    startTime: wordRange.start,
                    endTime: wordRange.end,
                    confidence: word.confidence
                )
            }

            remapped.append(
                SubtitleCue(
                    id: cue.id,
                    startTime: mappedInterval.start,
                    endTime: mappedInterval.end,
                    primaryText: cue.primaryText,
                    secondaryText: cue.secondaryText,
                    words: remappedWords
                )
            )
        }

        return remapped
    }

    /// Remaps caption cues from source video time into exported timeline time, honoring
    /// trims, speed segments, and freeze-frame holds identically to video export.
    public func remapCaptionCues(_ cues: [CaptionCue]) -> [CaptionCue] {
        guard !slices.isEmpty, !cues.isEmpty else { return [] }

        var remapped: [CaptionCue] = []
        remapped.reserveCapacity(cues.count)
        var sliceCursor = 0

        for cue in cues {
            guard cue.isShowable,
                  let mapped = remapSourceInterval(
                      start: cue.startTime,
                      end: cue.endTime,
                      sliceCursor: &sliceCursor
                  ),
                  mapped.end - mapped.start >= 0.001 else {
                continue
            }
            var copy = cue
            copy.startTime = mapped.start
            copy.endTime = mapped.end
            remapped.append(copy)
        }

        return remapped.sorted { $0.startTime < $1.startTime }
    }

    private func firstCandidateSliceIndex(forSourceStart start: TimeInterval) -> Int {
        // Binary search for the first slice whose sourceEnd >= start - epsilon.
        // `slices` are ordered monotonically by sourceStart and sourceEnd.
        var lo = 0
        var hi = slices.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            let slice = slices[mid]
            let sliceUpper = slice.kind == .freezeFrame ? slice.sourceStart : slice.sourceEnd
            if sliceUpper < start - Self.epsilon {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func remapSourceInterval(
        start: TimeInterval,
        end: TimeInterval,
        sliceCursor: inout Int
    ) -> (start: TimeInterval, end: TimeInterval)? {
        guard start.isFinite, end.isFinite, end > start + Self.epsilon else { return nil }

        // Advance cursor monotonically for sorted cues/words; binary-search back if out of order.
        if sliceCursor > 0 {
            let prevSlice = slices[min(sliceCursor - 1, slices.count - 1)]
            let prevUpper = prevSlice.kind == .freezeFrame ? prevSlice.sourceStart : prevSlice.sourceEnd
            if prevUpper >= start - Self.epsilon {
                sliceCursor = firstCandidateSliceIndex(forSourceStart: start)
            }
        }
        while sliceCursor < slices.count {
            let slice = slices[sliceCursor]
            let sliceUpper = slice.kind == .freezeFrame ? slice.sourceStart : slice.sourceEnd
            if sliceUpper < start - Self.epsilon {
                sliceCursor += 1
            } else {
                break
            }
        }

        var minOut: TimeInterval?
        var maxOut: TimeInterval?
        var hasVideoOverlap = false

        var idx = sliceCursor
        while idx < slices.count {
            let slice = slices[idx]
            if slice.sourceStart > end + Self.epsilon {
                break
            }
            switch slice.kind {
            case .video:
                guard slice.rate > Self.epsilon else {
                    idx += 1
                    continue
                }
                let overlapStart = max(start, slice.sourceStart)
                let overlapEnd = min(end, slice.sourceEnd)
                guard overlapEnd > overlapStart + Self.epsilon else {
                    idx += 1
                    continue
                }

                let outStart = slice.outputStart + (overlapStart - slice.sourceStart) / slice.rate
                let outEnd = slice.outputStart + (overlapEnd - slice.sourceStart) / slice.rate
                guard outEnd > outStart + Self.epsilon else {
                    idx += 1
                    continue
                }

                hasVideoOverlap = true
                minOut = minOut.map { min($0, outStart) } ?? outStart
                maxOut = maxOut.map { max($0, outEnd) } ?? outEnd

            case .freezeFrame:
                let freezeTime = slice.sourceStart
                let containsFreeze =
                    (start <= freezeTime + Self.epsilon && freezeTime < end - Self.epsilon)
                    || (abs(freezeTime - end) <= Self.epsilon && freezeTime >= sourceDuration - Self.epsilon)
                guard containsFreeze else {
                    idx += 1
                    continue
                }

                minOut = minOut.map { min($0, slice.outputStart) } ?? slice.outputStart
                maxOut = maxOut.map { max($0, slice.outputEnd) } ?? slice.outputEnd
            }
            idx += 1
        }

        guard hasVideoOverlap,
              let outStart = minOut,
              let outEnd = maxOut,
              outEnd > outStart + Self.epsilon else {
            return nil
        }
        return (start: outStart, end: outEnd)
    }
}
