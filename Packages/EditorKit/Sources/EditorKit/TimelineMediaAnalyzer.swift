// Packages/EditorKit/Sources/EditorKit/TimelineMediaAnalyzer.swift

import Accelerate
import AVFoundation
import CoreGraphics
import Foundation
import os

/// A single extracted preview frame thumbnail paired with its presentation timestamp.
public struct TimelineThumbnail: Sendable {
    public let time: TimeInterval
    public let image: CGImage

    public init(time: TimeInterval, image: CGImage) {
        self.time = time
        self.image = image
    }
}

/// Per-track audio waveform summary extracted via `AVAssetReader` + Accelerate `vDSP_maxmgv`.
public struct AudioWaveformTrack: Sendable, Equatable {
    /// Persistent AVFoundation track identifier.
    public let trackID: CMPersistentTrackID
    /// Zero-based index among the asset's audio tracks.
    public let trackIndex: Int
    /// Total timeline duration covered by the buckets in seconds.
    public let duration: TimeInterval
    /// Normalized peak magnitudes in `[0.0, 1.0]` for timeline UI rendering.
    /// Remains all zeros for silent tracks below the noise floor.
    public let peaks: [Float]
    /// Un-rescaled full-scale peak magnitudes in `[0.0, 1.0]` (linear amplitude relative to 0 dBFS).
    public let rawPeaks: [Float]
    /// Un-rescaled full-scale RMS magnitudes in `[0.0, 1.0]` per bucket (for dBFS / ducking analysis).
    public let rms: [Float]

    public init(
        trackID: CMPersistentTrackID,
        trackIndex: Int,
        duration: TimeInterval,
        peaks: [Float],
        rawPeaks: [Float] = [],
        rms: [Float] = []
    ) {
        self.trackID = trackID
        self.trackIndex = trackIndex
        self.duration = duration
        self.peaks = peaks
        self.rawPeaks = rawPeaks.isEmpty ? peaks : rawPeaks
        self.rms = rms
    }
}

/// Combined media analysis output for a timeline asset.
public struct TimelineMediaAnalysis: Sendable {
    public let duration: TimeInterval
    public let thumbnails: [TimelineThumbnail]
    public let waveforms: [AudioWaveformTrack]

    public init(
        duration: TimeInterval,
        thumbnails: [TimelineThumbnail],
        waveforms: [AudioWaveformTrack]
    ) {
        self.duration = duration
        self.thumbnails = thumbnails
        self.waveforms = waveforms
    }
}

/// Configuration for `TimelineMediaAnalyzer`.
public struct TimelineMediaAnalysisOptions: Sendable, Equatable, Hashable {
    public static let minThumbnailCount = 12
    public static let maxThumbnailCount = 30
    public static let defaultThumbnailCount = 20

    public static let minWaveformBucketCount = 200
    public static let maxWaveformBucketCount = 400
    public static let defaultWaveformBucketCount = 300

    /// Desired thumbnail count (clamped to `12...30` during extraction).
    public var thumbnailCount: Int
    /// Maximum pixel dimensions for generated thumbnails.
    public var thumbnailMaxSize: CGSize
    /// Desired waveform bucket count per audio track (clamped to `200...400` during extraction).
    public var waveformBucketCount: Int
    /// Whether to extract video thumbnails.
    public var extractThumbnails: Bool
    /// Whether to extract per-track audio waveforms.
    public var extractWaveforms: Bool

    public init(
        thumbnailCount: Int = TimelineMediaAnalysisOptions.defaultThumbnailCount,
        thumbnailMaxSize: CGSize = CGSize(width: 240, height: 135),
        waveformBucketCount: Int = TimelineMediaAnalysisOptions.defaultWaveformBucketCount,
        extractThumbnails: Bool = true,
        extractWaveforms: Bool = true
    ) {
        self.thumbnailCount = thumbnailCount
        self.thumbnailMaxSize = thumbnailMaxSize
        self.waveformBucketCount = waveformBucketCount
        self.extractThumbnails = extractThumbnails
        self.extractWaveforms = extractWaveforms
    }

    public var clampedThumbnailCount: Int {
        min(max(thumbnailCount, Self.minThumbnailCount), Self.maxThumbnailCount)
    }

    public var clampedWaveformBucketCount: Int {
        min(max(waveformBucketCount, Self.minWaveformBucketCount), Self.maxWaveformBucketCount)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(clampedThumbnailCount)
        hasher.combine(Double(thumbnailMaxSize.width))
        hasher.combine(Double(thumbnailMaxSize.height))
        hasher.combine(clampedWaveformBucketCount)
        hasher.combine(extractThumbnails)
        hasher.combine(extractWaveforms)
    }
}

/// Cancellation-safe asynchronous media analyzer that extracts timeline preview thumbnails
/// (`AVAssetImageGenerator`) and per-track normalized audio waveform peaks
/// (`AVAssetReader` + Accelerate `vDSP_maxmgv`), with bounded in-memory caching.
public final class TimelineMediaAnalyzer: Sendable {
    private static let silenceNormalizationFloor: Float = 1e-4

    private struct CacheKey: Hashable, Sendable {
        let standardizedPath: String
        let modificationDate: TimeInterval?
        let fileSize: Int64?
        let options: TimelineMediaAnalysisOptions
    }

    private struct CacheState: Sendable {
        var entries: [CacheKey: TimelineMediaAnalysis] = [:]
        var insertionOrder: [CacheKey] = []
    }

    private let maxCacheEntries: Int
    private let cache: OSAllocatedUnfairLock<CacheState>
    private let canAddOutput: @Sendable (AVAssetReader, AVAssetReaderTrackOutput) -> Bool

    public convenience init(maxCacheEntries: Int = 16) {
        self.init(maxCacheEntries: maxCacheEntries, canAddOutput: { $0.canAdd($1) })
    }

    internal init(
        maxCacheEntries: Int = 16,
        canAddOutput: @escaping @Sendable (AVAssetReader, AVAssetReaderTrackOutput) -> Bool
    ) {
        self.maxCacheEntries = max(1, maxCacheEntries)
        self.cache = OSAllocatedUnfairLock(initialState: CacheState())
        self.canAddOutput = canAddOutput
    }

    /// Recommends a thumbnail count within `12...30` scaled to clip duration.
    public static func recommendedThumbnailCount(forDuration duration: TimeInterval) -> Int {
        guard duration.isFinite, duration > 0 else {
            return TimelineMediaAnalysisOptions.minThumbnailCount
        }
        let scaled = Int((duration / 3.0).rounded())
        return min(
            max(scaled, TimelineMediaAnalysisOptions.minThumbnailCount),
            TimelineMediaAnalysisOptions.maxThumbnailCount
        )
    }

    /// Recommends a waveform bucket count within `200...400` scaled to clip duration.
    public static func recommendedWaveformBucketCount(forDuration duration: TimeInterval) -> Int {
        guard duration.isFinite, duration > 0 else {
            return TimelineMediaAnalysisOptions.minWaveformBucketCount
        }
        let scaled = Int((duration * 10.0).rounded())
        return min(
            max(scaled, TimelineMediaAnalysisOptions.minWaveformBucketCount),
            TimelineMediaAnalysisOptions.maxWaveformBucketCount
        )
    }

    /// Merges per-track normalized waveform peaks into a single envelope by taking the
    /// element-wise maximum across all tracks.
    public static func combineWaveformPeaks(from tracks: [AudioWaveformTrack]) -> [Float] {
        guard !tracks.isEmpty else { return [] }
        if tracks.count == 1 {
            return tracks[0].peaks
        }
        let count = tracks.map(\.peaks.count).max() ?? 0
        guard count > 0 else { return [] }
        var combined = [Float](repeating: 0, count: count)
        for track in tracks {
            for idx in 0..<min(count, track.peaks.count) {
                combined[idx] = max(combined[idx], track.peaks[idx])
            }
        }
        return combined
    }

    /// Clears all cached analysis results.
    public func clearCache() {
        cache.withLock { state in
            state.entries.removeAll()
            state.insertionOrder.removeAll()
        }
    }

    /// Extracts thumbnails and per-track audio waveforms concurrently for `url`.
    public func analyze(
        url: URL,
        options: TimelineMediaAnalysisOptions = .init()
    ) async throws -> TimelineMediaAnalysis {
        try Task.checkCancellation()

        let resolvedURL = Self.resolvedFileURL(url)
        let key = makeCacheKey(resolvedURL: resolvedURL, options: options)
        if let cached = cachedAnalysis(for: key) {
            return cached
        }

        let asset = AVURLAsset(url: resolvedURL)
        let loadedDuration = try await asset.load(.duration)
        try Task.checkCancellation()

        let durationSeconds = loadedDuration.seconds
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            return TimelineMediaAnalysis(duration: 0, thumbnails: [], waveforms: [])
        }

        async let thumbnailsTask: [TimelineThumbnail] = options.extractThumbnails
            ? extractThumbnails(
                from: asset,
                duration: durationSeconds,
                count: options.clampedThumbnailCount,
                maxSize: options.thumbnailMaxSize
            )
            : []

        async let waveformsTask: [AudioWaveformTrack] = options.extractWaveforms
            ? extractWaveforms(
                from: asset,
                duration: durationSeconds,
                bucketCount: options.clampedWaveformBucketCount
            )
            : []

        let thumbnails = try await thumbnailsTask
        let waveforms = try await waveformsTask
        try Task.checkCancellation()

        let result = TimelineMediaAnalysis(
            duration: durationSeconds,
            thumbnails: thumbnails,
            waveforms: waveforms
        )
        storeAnalysis(result, for: key)
        return result
    }

    /// Extracts `200...400` normalized peak & RMS waveform buckets per audio track for `url`.
    public func extractWaveforms(
        url: URL,
        bucketCount: Int = TimelineMediaAnalysisOptions.defaultWaveformBucketCount
    ) async throws -> [AudioWaveformTrack] {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: Self.resolvedFileURL(url))
        let loadedDuration = try await asset.load(.duration)
        try Task.checkCancellation()
        let durationSeconds = loadedDuration.seconds
        guard durationSeconds.isFinite, durationSeconds > 0 else { return [] }
        let clampedBuckets = min(
            max(bucketCount, TimelineMediaAnalysisOptions.minWaveformBucketCount),
            TimelineMediaAnalysisOptions.maxWaveformBucketCount
        )
        return try await extractWaveforms(
            from: asset,
            duration: durationSeconds,
            bucketCount: clampedBuckets
        )
    }

    // MARK: - Thumbnail extraction

    private func extractThumbnails(
        from asset: AVAsset,
        duration: TimeInterval,
        count: Int,
        maxSize: CGSize
    ) async throws -> [TimelineThumbnail] {
        try Task.checkCancellation()

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else { return [] }
        try Task.checkCancellation()

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(
            width: max(1, maxSize.width),
            height: max(1, maxSize.height)
        )

        let step = duration / Double(count)
        let toleranceSeconds = min(0.25, step * 0.45)
        let tolerance = CMTime(seconds: max(0.01, toleranceSeconds), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let requestedTimes: [CMTime] = (0..<count).map { index in
            let seconds = min(max(0, (Double(index) + 0.5) * step), max(0, duration - 1e-3))
            return CMTime(seconds: seconds, preferredTimescale: 600)
        }

        var thumbnails: [TimelineThumbnail] = []
        thumbnails.reserveCapacity(count)

        for await result in generator.images(for: requestedTimes) {
            try Task.checkCancellation()
            switch result {
            case let .success(requestedTime, image, actualTime):
                let timestamp = actualTime.seconds.isFinite ? actualTime.seconds : requestedTime.seconds
                thumbnails.append(TimelineThumbnail(time: timestamp, image: image))
            case .failure:
                // Skip individual unreadable frames unless the enclosing task was cancelled.
                try Task.checkCancellation()
            }
        }

        try Task.checkCancellation()
        thumbnails.sort { $0.time < $1.time }
        return thumbnails
    }

    // MARK: - Waveform extraction

    private struct SendableWaveformContext: @unchecked Sendable {
        let asset: AVAsset
        let tracks: [AVAssetTrack]
    }

    private func extractWaveforms(
        from asset: AVAsset,
        duration: TimeInterval,
        bucketCount: Int
    ) async throws -> [AudioWaveformTrack] {
        try Task.checkCancellation()

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else { return [] }

        let context = SendableWaveformContext(asset: asset, tracks: audioTracks)
        let canAddOutput = self.canAddOutput
        return try await PCMReader.runOnQueue { checkCancelled in
            try Self.extractMultiTrackWaveformsSinglePass(
                context: context,
                duration: duration,
                bucketCount: bucketCount,
                canAddOutput: canAddOutput,
                checkCancelled: checkCancelled
            )
        }
    }

    internal static func extractMultiTrackWaveformsForTesting(
        asset: AVAsset,
        tracks: [AVAssetTrack],
        duration: TimeInterval,
        bucketCount: Int
    ) throws -> [AudioWaveformTrack] {
        try extractMultiTrackWaveformsSinglePass(
            context: SendableWaveformContext(asset: asset, tracks: tracks),
            duration: duration,
            bucketCount: bucketCount,
            canAddOutput: { $0.canAdd($1) },
            checkCancelled: {}
        )
    }

    private static func extractMultiTrackWaveformsSinglePass(
        context: SendableWaveformContext,
        duration: TimeInterval,
        bucketCount: Int,
        canAddOutput: (AVAssetReader, AVAssetReaderTrackOutput) -> Bool,
        checkCancelled: () throws -> Void
    ) throws -> [AudioWaveformTrack] {
        try checkCancelled()
        let reader = try AVAssetReader(asset: context.asset)
        let tracks = context.tracks
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        struct TrackAccumulator {
            let trackID: CMPersistentTrackID
            let trackIndex: Int
            let output: AVAssetReaderTrackOutput
            var bucketPeaks: [Float]
            var bucketSumSquares: [Double]
            var bucketSampleCounts: [Int]
            var fallbackCursorSeconds: TimeInterval = 0
            var isFinished: Bool
        }

        var accumulators: [TrackAccumulator] = []
        accumulators.reserveCapacity(tracks.count)

        for (trackIndex, track) in tracks.enumerated() {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
            output.alwaysCopiesSampleData = false
            guard canAddOutput(reader, output) else {
                throw reader.error ?? CocoaError(.fileReadUnsupportedScheme)
            }
            reader.add(output)
            accumulators.append(
                TrackAccumulator(
                    trackID: track.trackID,
                    trackIndex: trackIndex,
                    output: output,
                    bucketPeaks: [Float](repeating: 0, count: bucketCount),
                    bucketSumSquares: [Double](repeating: 0, count: bucketCount),
                    bucketSampleCounts: [Int](repeating: 0, count: bucketCount),
                    isFinished: false
                )
            )
        }

        try checkCancelled()
        guard reader.startReading() else {
            throw reader.error ?? CocoaError(.fileReadUnknown)
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        var scratchFloats: [Float] = []
        let bucketDuration = duration / Double(bucketCount)

        while reader.status == .reading {
            try checkCancelled()

            var anyActive = false
            for idx in accumulators.indices where !accumulators[idx].isFinished {
                let output = accumulators[idx].output

                let hasMore: Bool = try autoreleasepool {
                    guard let sampleBuffer = output.copyNextSampleBuffer() else {
                        return false
                    }

                    let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
                    guard numFrames > 0, let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                        return true
                    }

                    let byteLength = CMBlockBufferGetDataLength(blockBuffer)
                    let floatCount = byteLength / MemoryLayout<Float>.size
                    guard floatCount > 0 else { return true }

                    var sampleRate = 48_000.0
                    var channelCount = max(1, floatCount / numFrames)
                    if let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
                       let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee {
                        if asbd.mSampleRate > 0 {
                            sampleRate = asbd.mSampleRate
                        }
                        if asbd.mChannelsPerFrame > 0 {
                            channelCount = Int(asbd.mChannelsPerFrame)
                        }
                    }

                    let usableFrameCount = min(numFrames, floatCount / max(1, channelCount))
                    guard usableFrameCount > 0 else { return true }

                    let usableFloatCount = usableFrameCount * channelCount

                    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    let bufferStart: TimeInterval
                    if pts.isValid, pts.seconds.isFinite {
                        bufferStart = pts.seconds
                    } else {
                        bufferStart = accumulators[idx].fallbackCursorSeconds
                    }
                    let bufferDuration = Double(usableFrameCount) / sampleRate
                    let bufferEnd = bufferStart + bufferDuration
                    accumulators[idx].fallbackCursorSeconds = max(accumulators[idx].fallbackCursorSeconds, bufferEnd)

                    // Skip sample buffers completely outside [0, duration].
                    guard bufferEnd > 0, bufferStart < duration else { return true }

                    let firstBucket = max(0, min(bucketCount - 1, Int((max(0, bufferStart) / bucketDuration).rounded(.down))))
                    let lastBucket = max(0, min(bucketCount - 1, Int((min(duration, bufferEnd) / bucketDuration).rounded(.down))))

                    _ = try PCMReader.withFloatSamples(
                        from: blockBuffer,
                        maxFloatCount: usableFloatCount,
                        scratch: &scratchFloats
                    ) { bufferPointer in
                        guard let base = bufferPointer.baseAddress else { return }

                        for bucket in firstBucket...lastBucket {
                            let bStart = Double(bucket) * bucketDuration
                            let bEnd = Double(bucket + 1) * bucketDuration

                            let overlapStart = max(bufferStart, bStart)
                            let overlapEnd = min(bufferEnd, bEnd)
                            guard overlapEnd > overlapStart else { continue }

                            let startFrame = max(0, min(usableFrameCount, Int(((overlapStart - bufferStart) * sampleRate).rounded(.down))))
                            let endFrame = max(startFrame + 1, min(usableFrameCount, Int(((overlapEnd - bufferStart) * sampleRate).rounded(.up))))
                            let frameSpan = endFrame - startFrame
                            guard frameSpan > 0 else { continue }

                            let startOffset = startFrame * channelCount
                            let countFloats = min(usableFloatCount - startOffset, frameSpan * channelCount)
                            guard countFloats > 0 else { continue }

                            var peak: Float = 0
                            vDSP_maxmgv(base.advanced(by: startOffset), 1, &peak, vDSP_Length(countFloats))
                            if peak.isFinite && peak > accumulators[idx].bucketPeaks[bucket] {
                                accumulators[idx].bucketPeaks[bucket] = peak
                            }

                            var sumSq: Float = 0
                            vDSP_svesq(base.advanced(by: startOffset), 1, &sumSq, vDSP_Length(countFloats))
                            if sumSq.isFinite && sumSq >= 0 {
                                accumulators[idx].bucketSumSquares[bucket] += Double(sumSq)
                                accumulators[idx].bucketSampleCounts[bucket] += countFloats
                            }
                        }
                    }
                    return true
                }

                if hasMore {
                    anyActive = true
                } else {
                    accumulators[idx].isFinished = true
                }
            }

            if !anyActive { break }
        }

        try checkCancelled()
        if reader.status == .failed {
            throw reader.error ?? CocoaError(.fileReadUnknown)
        }

        var results: [AudioWaveformTrack] = []
        results.reserveCapacity(accumulators.count)

        for acc in accumulators {
            var rawPeaks = [Float](repeating: 0, count: bucketCount)
            var rms = [Float](repeating: 0, count: bucketCount)
            var maxRawPeak: Float = 0

            for i in 0..<bucketCount {
                let clampedPeak = min(1.0, max(0.0, acc.bucketPeaks[i]))
                rawPeaks[i] = clampedPeak
                if clampedPeak > maxRawPeak {
                    maxRawPeak = clampedPeak
                }

                let count = acc.bucketSampleCounts[i]
                if count > 0 {
                    let value = Float(sqrt(acc.bucketSumSquares[i] / Double(count)))
                    rms[i] = min(1.0, max(0.0, value.isFinite ? value : 0))
                }
            }

            var normalizedPeaks = [Float](repeating: 0, count: bucketCount)
            if maxRawPeak > Self.silenceNormalizationFloor {
                var scale = 1.0 / maxRawPeak
                vDSP_vsmul(rawPeaks, 1, &scale, &normalizedPeaks, 1, vDSP_Length(bucketCount))
                for i in 0..<bucketCount {
                    normalizedPeaks[i] = min(1.0, max(0.0, normalizedPeaks[i]))
                }
            }

            results.append(
                AudioWaveformTrack(
                    trackID: acc.trackID,
                    trackIndex: acc.trackIndex,
                    duration: duration,
                    peaks: normalizedPeaks,
                    rawPeaks: rawPeaks,
                    rms: rms
                )
            )
        }

        return results
    }

    // MARK: - Cache helpers

    private static func resolvedFileURL(_ url: URL) -> URL {
        var resolved = url.resolvingSymlinksInPath().standardizedFileURL
        resolved.removeAllCachedResourceValues()
        return resolved
    }

    private func makeCacheKey(resolvedURL: URL, options: TimelineMediaAnalysisOptions) -> CacheKey {
        var resolved = resolvedURL
        resolved.removeAllCachedResourceValues()
        let values = try? resolved.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modTime = values?.contentModificationDate?.timeIntervalSinceReferenceDate
        return CacheKey(
            standardizedPath: resolved.path,
            modificationDate: (modTime?.isFinite == true) ? modTime : nil,
            fileSize: values?.fileSize.map(Int64.init),
            options: options
        )
    }

    private func cachedAnalysis(for key: CacheKey) -> TimelineMediaAnalysis? {
        cache.withLock { state in
            state.entries[key]
        }
    }

    private func storeAnalysis(_ analysis: TimelineMediaAnalysis, for key: CacheKey) {
        cache.withLock { state in
            if state.entries[key] == nil {
                state.insertionOrder.append(key)
            }
            state.entries[key] = analysis

            while state.insertionOrder.count > maxCacheEntries {
                let oldest = state.insertionOrder.removeFirst()
                state.entries.removeValue(forKey: oldest)
            }
        }
    }
}
