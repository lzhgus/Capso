// Packages/ExportKit/Sources/ExportKit/AudioAnalysisStore.swift
import AVFoundation
import CoreMedia
import EditorKit
import Foundation
import SharedKit

/// Session-scoped hierarchical cache and single-flight coordinator for live audio mix analysis.
///
/// Caches each stage strictly by its true input dependencies:
/// 1. **Track metadata & roles** — keyed by asset identity.
/// 2. **Microphone RMS envelope** — keyed by `(asset, micTrackID, bucketCount)`.
/// 3. **Relative ducking ramps** — keyed by `(micEnvelopeKey, attenuation, attack, release)`.
/// 4. **Pre-mix integrated RMS & peak** — keyed by `(asset, volumes, mutes, duckingEnabled, ramps)`
///    (intentionally excluding `targetLoudnessDBFS` so adjusting the target loudness slider
///    recomputes the final gain purely in memory with zero `AVAssetReader` restarts).
///
/// Guarantees:
/// - Explicit cancellation propagation into detached `AVAssetReader` PCM loops.
/// - Per-waiter single-flight registration (`activeWaiterIDs`) where the last departing waiter
///   removes the in-flight entry before cancelling the underlying task so same-key rebuilds
///   never join a cancelled entry.
/// - Bounded concurrent `AVAssetReader` execution and safe handling of non-contiguous `CMBlockBuffer`s
///   via shared `AudioMixHelper` primitives.
public actor AudioAnalysisStore {
    public struct Stats: Sendable, Equatable {
        public let metadataLoadCount: Int
        public let micEnvelopeExtractionCount: Int
        public let duckingPlanCount: Int
        public let loudnessMeasurementCount: Int
        public let peakConcurrentReaders: Int
        public let normalizationPlanCount: Int

        public init(
            metadataLoadCount: Int,
            micEnvelopeExtractionCount: Int,
            duckingPlanCount: Int,
            loudnessMeasurementCount: Int,
            peakConcurrentReaders: Int,
            normalizationPlanCount: Int = 0
        ) {
            self.metadataLoadCount = metadataLoadCount
            self.micEnvelopeExtractionCount = micEnvelopeExtractionCount
            self.duckingPlanCount = duckingPlanCount
            self.loudnessMeasurementCount = loudnessMeasurementCount
            self.peakConcurrentReaders = peakConcurrentReaders
            self.normalizationPlanCount = normalizationPlanCount
        }
    }

    public struct SendableAudioMixResult: @unchecked Sendable {
        public let audioMix: AVAudioMix?

        public init(audioMix: AVAudioMix?) {
            self.audioMix = audioMix
        }
    }

    private enum AssetIdentity: Hashable, Sendable {
        case file(path: String, modificationDate: TimeInterval?, fileSize: Int64?)
        case object(ObjectIdentifier)
    }

    private struct AssetKey: Hashable, Sendable {
        let identity: AssetIdentity

        init(asset: AVAsset) {
            if let urlAsset = asset as? AVURLAsset {
                let standardized = urlAsset.url.standardizedFileURL
                let values = try? standardized.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let modTime = values?.contentModificationDate?.timeIntervalSinceReferenceDate
                let finiteModTime = (modTime?.isFinite == true) ? modTime : nil
                let fileSize = values?.fileSize.map(Int64.init)
                self.identity = .file(
                    path: standardized.path,
                    modificationDate: finiteModTime,
                    fileSize: fileSize
                )
            } else {
                self.identity = .object(ObjectIdentifier(asset))
            }
        }
    }

    private struct TrackMetadata: @unchecked Sendable {
        let tracks: [AVAssetTrack]
        let roles: [AudioTrackRole]
        let totalDuration: TimeInterval?
    }

    private struct MicEnvelopeKey: Hashable, Sendable {
        let assetKey: AssetKey
        let trackID: CMPersistentTrackID
        let bucketCount: Int
    }

    private struct MicEnvelope: Sendable {
        let buckets: [Float]
        let duration: TimeInterval
    }

    private struct DuckingRampsKey: Hashable, Sendable {
        let micKey: MicEnvelopeKey
        let attenuationTenths: Int
        let attackMillis: Int
        let releaseMillis: Int
    }

    private struct QuantizedRampKey: Hashable, Sendable {
        let startMillis: Int
        let endMillis: Int
        let startVolThousandths: Int
        let endVolThousandths: Int

        init(_ ramp: AudioVolumeRamp) {
            self.startMillis = AudioAnalysisStore.quantizedMilli(ramp.startTime, fallback: 0)
            self.endMillis = AudioAnalysisStore.quantizedMilli(ramp.endTime, fallback: 0)
            self.startVolThousandths = AudioAnalysisStore.quantizedMilli(Double(ramp.startVolume), fallback: 1.0)
            self.endVolThousandths = AudioAnalysisStore.quantizedMilli(Double(ramp.endVolume), fallback: 1.0)
        }
    }

    private struct LoudnessMeasurementKey: Hashable, Sendable {
        let assetKey: AssetKey
        let systemVolumeThousandths: Int
        let systemMuted: Bool
        let microphoneVolumeThousandths: Int
        let microphoneMuted: Bool
        let duckingEnabled: Bool
        let ramps: [QuantizedRampKey]
    }

    private struct QuantizedTrackMixKey: Hashable, Sendable {
        let id: Int
        let volumeThousandths: Int
        let isMuted: Bool

        init(_ track: AudioTrackMix) {
            self.id = track.id
            self.volumeThousandths = AudioAnalysisStore.quantizedMilli(track.volume, fallback: 1.0)
            self.isMuted = track.isMuted
        }
    }

    private struct QuantizedTimeRangeKey: Hashable, Sendable {
        let startMillis: Int
        let endMillis: Int

        init(start: TimeInterval, end: TimeInterval) {
            self.startMillis = AudioAnalysisStore.quantizedMilli(start, fallback: 0)
            self.endMillis = AudioAnalysisStore.quantizedMilli(end, fallback: 0)
        }
    }

    private struct NormalizationPlanKey: Hashable, Sendable {
        let assetKey: AssetKey
        let trackMixes: [QuantizedTrackMixKey]
        let keptRanges: [QuantizedTimeRangeKey]?
        let timeRange: QuantizedTimeRangeKey?
    }

    private struct SendableAssetBox: @unchecked Sendable {
        let asset: AVAsset
    }

    private struct SendableTrackBox: @unchecked Sendable {
        let track: AVAssetTrack
    }

    private struct SendableMixContext: @unchecked Sendable {
        let asset: AVAsset
        let tracks: [AVAssetTrack]
        let audioMix: AVAudioMix?
        let preGain: Float
    }

    private final class SingleFlightEntry<Value: Sendable> {
        let id: UUID
        let task: Task<Value, Error>
        private(set) var activeWaiterIDs: Set<UUID> = []
        private var waiterContinuations: [UUID: CheckedContinuation<Value, Error>] = [:]

        init(id: UUID, task: Task<Value, Error>) {
            self.id = id
            self.task = task
        }

        func addWaiter(_ id: UUID, continuation: CheckedContinuation<Value, Error>) {
            activeWaiterIDs.insert(id)
            waiterContinuations[id] = continuation
        }

        func removeWaiter(_ id: UUID) -> CheckedContinuation<Value, Error>? {
            guard activeWaiterIDs.remove(id) != nil else { return nil }
            return waiterContinuations.removeValue(forKey: id)
        }

        func takeAllWaiters() -> [CheckedContinuation<Value, Error>] {
            activeWaiterIDs.removeAll()
            let all = Array(waiterContinuations.values)
            waiterContinuations.removeAll()
            return all
        }
    }

    private struct SingleFlightTable<Key: Hashable, Value: Sendable> {
        var entries: [Key: SingleFlightEntry<Value>] = [:]

        mutating func cancelAll() {
            let all = Array(entries.values)
            entries.removeAll()
            for entry in all {
                let waiters = entry.takeAllWaiters()
                entry.task.cancel()
                for cont in waiters {
                    cont.resume(throwing: CancellationError())
                }
            }
        }

        mutating func unregisterWaiter(key: Key, waiterID: UUID) {
            guard let entry = entries[key] else { return }
            guard let continuation = entry.removeWaiter(waiterID) else { return }
            if entry.activeWaiterIDs.isEmpty {
                // Remove entry before cancelling so a subsequent same-key request
                // starts a fresh task instead of joining a cancelled entry.
                entries.removeValue(forKey: key)
                entry.task.cancel()
            }
            continuation.resume(throwing: CancellationError())
        }

        mutating func complete(
            key: Key,
            entryID: UUID,
            result: Result<Value, Error>
        ) -> Bool {
            guard let entry = entries[key], entry.id == entryID else {
                return false
            }
            entries.removeValue(forKey: key)
            let waiters = entry.takeAllWaiters()
            for cont in waiters {
                cont.resume(with: result)
            }
            return true
        }
    }

    private struct ReaderWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let mediaAnalyzer: TimelineMediaAnalyzer
    private let maxConcurrentReaders: Int
    private let onMicSampleBufferRead: (@Sendable () -> Void)?
    private let onLoudnessSampleBufferRead: (@Sendable () -> Void)?

    // Cache generation invalidates stale in-flight completions after `clear()`.
    private var cacheGeneration: UInt64 = 0

    // Hierarchical caches
    private var metadataCache: [AssetKey: TrackMetadata] = [:]
    private var micEnvelopeCache: [MicEnvelopeKey: MicEnvelope] = [:]
    private var duckingRampsCache: [DuckingRampsKey: [AudioVolumeRamp]] = [:]
    private var loudnessCache: [LoudnessMeasurementKey: AudioMixHelper.PreMixLoudnessMeasurement] = [:]
    private var normalizationPlanCache: [NormalizationPlanKey: AudioNormalizationPlan] = [:]

    // Single-flight registries
    private var inFlightMetadata = SingleFlightTable<AssetKey, TrackMetadata?>()
    private var inFlightMicEnvelope = SingleFlightTable<MicEnvelopeKey, MicEnvelope?>()
    private var inFlightLoudness = SingleFlightTable<LoudnessMeasurementKey, AudioMixHelper.PreMixLoudnessMeasurement>()
    private var inFlightNormalizationPlan = SingleFlightTable<NormalizationPlanKey, AudioNormalizationPlan>()

    // Bounded reader concurrency semaphore
    private var activeReaders: Int = 0
    private var readerWaiters: [ReaderWaiter] = []

    // Diagnostics
    private var metadataLoadCount: Int = 0
    private var micEnvelopeExtractionCount: Int = 0
    private var duckingPlanCount: Int = 0
    private var loudnessMeasurementCount: Int = 0
    private var peakConcurrentReaders: Int = 0
    private var normalizationPlanCount: Int = 0

    public init(
        mediaAnalyzer: TimelineMediaAnalyzer = TimelineMediaAnalyzer(),
        maxConcurrentReaders: Int = 2
    ) {
        self.mediaAnalyzer = mediaAnalyzer
        self.maxConcurrentReaders = max(1, maxConcurrentReaders)
        self.onMicSampleBufferRead = nil
        self.onLoudnessSampleBufferRead = nil
    }

    init(
        mediaAnalyzer: TimelineMediaAnalyzer = TimelineMediaAnalyzer(),
        maxConcurrentReaders: Int = 2,
        onMicSampleBufferRead: (@Sendable () -> Void)? = nil,
        onLoudnessSampleBufferRead: (@Sendable () -> Void)? = nil
    ) {
        self.mediaAnalyzer = mediaAnalyzer
        self.maxConcurrentReaders = max(1, maxConcurrentReaders)
        self.onMicSampleBufferRead = onMicSampleBufferRead
        self.onLoudnessSampleBufferRead = onLoudnessSampleBufferRead
    }

    public func stats() -> Stats {
        Stats(
            metadataLoadCount: metadataLoadCount,
            micEnvelopeExtractionCount: micEnvelopeExtractionCount,
            duckingPlanCount: duckingPlanCount,
            loudnessMeasurementCount: loudnessMeasurementCount,
            peakConcurrentReaders: peakConcurrentReaders,
            normalizationPlanCount: normalizationPlanCount
        )
    }

    func activeReaderCount() -> Int {
        activeReaders
    }

    public func clear() {
        cacheGeneration &+= 1
        inFlightMetadata.cancelAll()
        inFlightMicEnvelope.cancelAll()
        inFlightLoudness.cancelAll()
        inFlightNormalizationPlan.cancelAll()

        let waiters = readerWaiters
        readerWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: CancellationError())
        }

        metadataCache.removeAll()
        micEnvelopeCache.removeAll()
        duckingRampsCache.removeAll()
        loudnessCache.removeAll()
        normalizationPlanCache.removeAll()
        mediaAnalyzer.clearCache()
    }

    /// Computes a safe loudness normalization gain in dB from measured pre-mix linear RMS and peak
    /// values without clipping above `-1.0 dBFS`, clamped to `[-24, +18] dB`.
    public nonisolated static func computeLoudnessGainDB(
        rms: Double,
        peak: Double,
        targetDBFS: Double
    ) -> Double {
        AudioMixHelper.computeLoudnessGainDB(rms: rms, peak: peak, targetDBFS: targetDBFS)
    }

    public nonisolated func buildLiveAudioMix(
        asset: AVAsset,
        settings: AudioMixSettings
    ) async -> AVAudioMix? {
        do {
            return try await buildLiveAudioMixBoxedThrowing(
                assetBox: SendableAssetBox(asset: asset),
                settings: settings
            ).audioMix
        } catch {
            return nil
        }
    }

    /// Throwing variant that surfaces `CancellationError` distinctly from a legitimate `nil` mix
    /// (for example when an asset has no audio tracks).
    public nonisolated func buildLiveAudioMixThrowing(
        asset: AVAsset,
        settings: AudioMixSettings
    ) async throws -> AVAudioMix? {
        try await buildLiveAudioMixBoxedThrowing(
            assetBox: SendableAssetBox(asset: asset),
            settings: settings
        ).audioMix
    }

    private func buildLiveAudioMixBoxedThrowing(
        assetBox: SendableAssetBox,
        settings: AudioMixSettings
    ) async throws -> SendableAudioMixResult {
        let asset = assetBox.asset
        try Task.checkCancellation()
        let assetKey = AssetKey(asset: asset)

        guard let metadata = try await loadMetadata(asset: asset, assetKey: assetKey),
              !metadata.tracks.isEmpty else {
            return SendableAudioMixResult(audioMix: nil)
        }
        try Task.checkCancellation()

        let duckingRamps = try await resolveDuckingRamps(
            asset: asset,
            assetKey: assetKey,
            metadata: metadata,
            settings: settings
        )
        try Task.checkCancellation()

        let loudnessGainDB: Double?
        if settings.normalizeLoudness {
            let measurement = try await resolvePreMixLoudness(
                asset: asset,
                assetKey: assetKey,
                metadata: metadata,
                settings: settings,
                duckingRamps: duckingRamps
            )
            try Task.checkCancellation()
            loudnessGainDB = Self.computeLoudnessGainDB(
                rms: measurement.rms,
                peak: measurement.peak,
                targetDBFS: settings.targetLoudnessDBFS
            )
        } else {
            loudnessGainDB = nil
        }

        let mix = AudioMixHelper.buildLivePreviewAudioMix(
            for: metadata.tracks,
            trackRoles: metadata.roles,
            settings: settings,
            duckingRamps: duckingRamps,
            loudnessGainDB: loudnessGainDB,
            totalDuration: metadata.totalDuration
        )
        return SendableAudioMixResult(audioMix: mix)
    }

    // MARK: - Level 1: Track Roles & Duration

    private func loadMetadata(asset: AVAsset, assetKey: AssetKey) async throws -> TrackMetadata? {
        if let cached = metadataCache[assetKey] {
            return cached
        }
        try Task.checkCancellation()

        let waiterID = UUID()
        let assetBox = SendableAssetBox(asset: asset)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TrackMetadata?, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let cached = metadataCache[assetKey] {
                    continuation.resume(returning: cached)
                    return
                }
                let entry: SingleFlightEntry<TrackMetadata?>
                if let existing = inFlightMetadata.entries[assetKey] {
                    entry = existing
                } else {
                    metadataLoadCount += 1
                    let entryID = UUID()
                    let generation = cacheGeneration
                    let task = Task<TrackMetadata?, Error> { [weak self] in
                        let result: Result<TrackMetadata?, Error>
                        do {
                            try Task.checkCancellation()
                            let tracks = try await assetBox.asset.loadTracks(withMediaType: .audio)
                            try Task.checkCancellation()
                            if tracks.isEmpty {
                                result = .success(nil)
                            } else {
                                let durationSeconds = (try? await assetBox.asset.load(.duration).seconds) ?? 0
                                let totalDuration = (durationSeconds.isFinite && durationSeconds > 0) ? durationSeconds : nil
                                let roles = await AudioMixHelper.resolveTrackRoles(for: tracks)
                                try Task.checkCancellation()
                                result = .success(TrackMetadata(tracks: tracks, roles: roles, totalDuration: totalDuration))
                            }
                        } catch {
                            result = .failure(error)
                        }
                        await self?.completeMetadata(
                            key: assetKey,
                            entryID: entryID,
                            generation: generation,
                            result: result
                        )
                        return try result.get()
                    }
                    let created = SingleFlightEntry(id: entryID, task: task)
                    inFlightMetadata.entries[assetKey] = created
                    entry = created
                }
                entry.addWaiter(waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelMetadataWaiter(key: assetKey, waiterID: waiterID) }
        }
    }

    private func cancelMetadataWaiter(key: AssetKey, waiterID: UUID) {
        inFlightMetadata.unregisterWaiter(key: key, waiterID: waiterID)
    }

    private func completeMetadata(
        key: AssetKey,
        entryID: UUID,
        generation: UInt64,
        result: Result<TrackMetadata?, Error>
    ) {
        let completed = inFlightMetadata.complete(key: key, entryID: entryID, result: result)
        if completed, generation == cacheGeneration, case .success(let metadata) = result, let metadata {
            metadataCache[key] = metadata
        }
    }

    // MARK: - Level 2 & 3: Microphone Envelope & Ducking Ramps

    private func resolveDuckingRamps(
        asset: AVAsset,
        assetKey: AssetKey,
        metadata: TrackMetadata,
        settings: AudioMixSettings
    ) async throws -> [AudioVolumeRamp] {
        guard settings.duckingEnabled,
              !settings.systemMuted,
              !settings.microphoneMuted,
              settings.systemVolume.isFinite,
              settings.systemVolume > 1e-6,
              metadata.tracks.count >= 2,
              metadata.roles.contains(.system),
              let micIndex = metadata.roles.firstIndex(of: .microphone) else {
            return []
        }

        let micTrack = metadata.tracks[micIndex]
        let bucketCount = TimelineMediaAnalysisOptions.maxWaveformBucketCount
        let micKey = MicEnvelopeKey(assetKey: assetKey, trackID: micTrack.trackID, bucketCount: bucketCount)

        let rawAttenuation = settings.duckingAttenuationDB.isFinite ? settings.duckingAttenuationDB : -12.0
        let normalizedAttenuation = rawAttenuation <= 0 ? rawAttenuation : -rawAttenuation
        let attack = max(0, settings.duckingAttackDuration.isFinite ? settings.duckingAttackDuration : 0.12)
        let release = max(0, settings.duckingReleaseDuration.isFinite ? settings.duckingReleaseDuration : 0.30)

        let rampsKey = DuckingRampsKey(
            micKey: micKey,
            attenuationTenths: Self.quantizedScaled(normalizedAttenuation, scale: 10.0, fallback: -12.0),
            attackMillis: Self.quantizedMilli(attack, fallback: 0.12),
            releaseMillis: Self.quantizedMilli(release, fallback: 0.30)
        )

        if let cachedRamps = duckingRampsCache[rampsKey] {
            return cachedRamps
        }

        guard let envelope = try await loadMicEnvelope(
            asset: asset,
            micTrack: micTrack,
            micIndex: micIndex,
            totalDuration: metadata.totalDuration,
            key: micKey
        ), !envelope.buckets.isEmpty, envelope.duration > 0 else {
            return []
        }

        try Task.checkCancellation()

        // Plan relative ducking ramps at unity systemVolume so system volume adjustments
        // reuse the exact same relative ramp schedule.
        var relativeSettings = settings
        relativeSettings.systemVolume = 1.0
        let plan = AudioDuckingPlanner.planDucking(
            microphoneBuckets: envelope.buckets,
            duration: envelope.duration,
            settings: relativeSettings
        )
        let relativeRamps = AudioMixHelper.normalizedRelativeRamps(from: plan)
        duckingPlanCount += 1
        duckingRampsCache[rampsKey] = relativeRamps
        return relativeRamps
    }

    private func loadMicEnvelope(
        asset: AVAsset,
        micTrack: AVAssetTrack,
        micIndex: Int,
        totalDuration: TimeInterval?,
        key: MicEnvelopeKey
    ) async throws -> MicEnvelope? {
        if let cached = micEnvelopeCache[key] {
            return cached
        }
        try Task.checkCancellation()

        let waiterID = UUID()
        let assetBox = SendableAssetBox(asset: asset)
        let trackBox = SendableTrackBox(track: micTrack)
        let analyzer = self.mediaAnalyzer
        let onMicSampleBufferRead = self.onMicSampleBufferRead

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MicEnvelope?, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let cached = micEnvelopeCache[key] {
                    continuation.resume(returning: cached)
                    return
                }
                let entry: SingleFlightEntry<MicEnvelope?>
                if let existing = inFlightMicEnvelope.entries[key] {
                    entry = existing
                } else {
                    micEnvelopeExtractionCount += 1
                    let entryID = UUID()
                    let generation = cacheGeneration
                    let bucketCount = key.bucketCount
                    let task = Task<MicEnvelope?, Error> { [weak self] in
                        guard let self else { throw CancellationError() }
                        let result: Result<MicEnvelope?, Error>
                        do {
                            try await self.acquireReaderPermit()
                            do {
                                try Task.checkCancellation()
                                let envelope = try await Self.computeMicEnvelope(
                                    assetBox: assetBox,
                                    trackBox: trackBox,
                                    micIndex: micIndex,
                                    totalDuration: totalDuration,
                                    bucketCount: bucketCount,
                                    analyzer: analyzer,
                                    onSampleBufferRead: onMicSampleBufferRead
                                )
                                await self.releaseReaderPermit()
                                result = .success(envelope)
                            } catch {
                                await self.releaseReaderPermit()
                                throw error
                            }
                        } catch {
                            result = .failure(error)
                        }
                        await self.completeMicEnvelope(
                            key: key,
                            entryID: entryID,
                            generation: generation,
                            result: result
                        )
                        return try result.get()
                    }
                    let created = SingleFlightEntry(id: entryID, task: task)
                    inFlightMicEnvelope.entries[key] = created
                    entry = created
                }
                entry.addWaiter(waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelMicEnvelopeWaiter(key: key, waiterID: waiterID) }
        }
    }

    private nonisolated static func computeMicEnvelope(
        assetBox: SendableAssetBox,
        trackBox: SendableTrackBox,
        micIndex: Int,
        totalDuration: TimeInterval?,
        bucketCount: Int,
        analyzer: TimelineMediaAnalyzer,
        onSampleBufferRead: (@Sendable () -> Void)?
    ) async throws -> MicEnvelope? {
        if let urlAsset = assetBox.asset as? AVURLAsset, onSampleBufferRead == nil {
            do {
                let waveforms = try await analyzer.extractWaveforms(
                    url: urlAsset.url,
                    bucketCount: bucketCount
                )
                try Task.checkCancellation()
                if let micWaveform = waveforms.first(where: { $0.trackID == trackBox.track.trackID })
                    ?? (micIndex < waveforms.count ? waveforms[micIndex] : nil) {
                    let buckets: [Float]
                    if !micWaveform.rms.isEmpty {
                        buckets = micWaveform.rms
                    } else if !micWaveform.rawPeaks.isEmpty {
                        buckets = micWaveform.rawPeaks
                    } else {
                        buckets = micWaveform.peaks
                    }
                    return MicEnvelope(buckets: buckets, duration: micWaveform.duration)
                }
            } catch is CancellationError {
                // Never fall back to PCM reading on cancellation.
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
        }

        let resolvedDuration: TimeInterval
        if let totalDuration, totalDuration.isFinite, totalDuration > 0 {
            resolvedDuration = totalDuration
        } else {
            let loaded = (try? await assetBox.asset.load(.duration).seconds) ?? 0
            resolvedDuration = loaded.isFinite ? loaded : 0
        }
        guard resolvedDuration > 0 else { return nil }
        try Task.checkCancellation()

        let buckets = try await runDetachedCancellable { flag in
            try AudioMixHelper.extractMicrophoneRMSBuckets(
                asset: assetBox.asset,
                track: trackBox.track,
                duration: resolvedDuration,
                bucketCount: bucketCount,
                cancellationFlag: flag,
                onSampleBufferRead: onSampleBufferRead
            )
        }
        try Task.checkCancellation()
        return MicEnvelope(buckets: buckets, duration: resolvedDuration)
    }

    private func cancelMicEnvelopeWaiter(key: MicEnvelopeKey, waiterID: UUID) {
        inFlightMicEnvelope.unregisterWaiter(key: key, waiterID: waiterID)
    }

    private func completeMicEnvelope(
        key: MicEnvelopeKey,
        entryID: UUID,
        generation: UInt64,
        result: Result<MicEnvelope?, Error>
    ) {
        let completed = inFlightMicEnvelope.complete(key: key, entryID: entryID, result: result)
        if completed, generation == cacheGeneration, case .success(let envelope) = result, let envelope {
            micEnvelopeCache[key] = envelope
        }
    }

    // MARK: - Level 4: Pre-Mix Loudness (RMS & Peak)

    private func resolvePreMixLoudness(
        asset: AVAsset,
        assetKey: AssetKey,
        metadata: TrackMetadata,
        settings: AudioMixSettings,
        duckingRamps: [AudioVolumeRamp]
    ) async throws -> AudioMixHelper.PreMixLoudnessMeasurement {
        let loudnessKey = LoudnessMeasurementKey(
            assetKey: assetKey,
            systemVolumeThousandths: Self.quantizedMilli(settings.systemVolume, fallback: 1.0),
            systemMuted: settings.systemMuted,
            microphoneVolumeThousandths: Self.quantizedMilli(settings.microphoneVolume, fallback: 1.0),
            microphoneMuted: settings.microphoneMuted,
            duckingEnabled: settings.duckingEnabled,
            ramps: duckingRamps.map(QuantizedRampKey.init)
        )

        if let cached = loudnessCache[loudnessKey] {
            return cached
        }
        try Task.checkCancellation()

        let waiterID = UUID()
        let onLoudnessSampleBufferRead = self.onLoudnessSampleBufferRead
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<AudioMixHelper.PreMixLoudnessMeasurement, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let cached = loudnessCache[loudnessKey] {
                    continuation.resume(returning: cached)
                    return
                }
                let entry: SingleFlightEntry<AudioMixHelper.PreMixLoudnessMeasurement>
                if let existing = inFlightLoudness.entries[loudnessKey] {
                    entry = existing
                } else {
                    loudnessMeasurementCount += 1
                    let entryID = UUID()
                    let generation = cacheGeneration
                    let prelim = AudioMixHelper.buildAudioMix(
                        for: metadata.tracks,
                        trackRoles: metadata.roles,
                        settings: settings,
                        duckingRamps: duckingRamps,
                        loudnessGainDB: nil,
                        totalDuration: metadata.totalDuration,
                        applyPostMixGainTap: false
                    )
                    let context = SendableMixContext(
                        asset: asset,
                        tracks: metadata.tracks,
                        audioMix: prelim.audioMix,
                        preGain: prelim.postMixGain
                    )
                    let task = Task<AudioMixHelper.PreMixLoudnessMeasurement, Error> { [weak self] in
                        guard let self else { throw CancellationError() }
                        let result: Result<AudioMixHelper.PreMixLoudnessMeasurement, Error>
                        do {
                            try await self.acquireReaderPermit()
                            do {
                                try Task.checkCancellation()
                                let measured = try await Self.runDetachedCancellable { flag in
                                    try AudioMixHelper.measurePreMixLoudness(
                                        asset: context.asset,
                                        audioTracks: context.tracks,
                                        audioMix: context.audioMix,
                                        preGain: context.preGain,
                                        cancellationFlag: flag,
                                        onSampleBufferRead: onLoudnessSampleBufferRead
                                    )
                                }
                                await self.releaseReaderPermit()
                                result = .success(measured)
                            } catch {
                                await self.releaseReaderPermit()
                                throw error
                            }
                        } catch {
                            result = .failure(error)
                        }
                        await self.completeLoudness(
                            key: loudnessKey,
                            entryID: entryID,
                            generation: generation,
                            result: result
                        )
                        return try result.get()
                    }
                    let created = SingleFlightEntry(id: entryID, task: task)
                    inFlightLoudness.entries[loudnessKey] = created
                    entry = created
                }
                entry.addWaiter(waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelLoudnessWaiter(key: loudnessKey, waiterID: waiterID) }
        }
    }

    private func cancelLoudnessWaiter(key: LoudnessMeasurementKey, waiterID: UUID) {
        inFlightLoudness.unregisterWaiter(key: key, waiterID: waiterID)
    }

    private func completeLoudness(
        key: LoudnessMeasurementKey,
        entryID: UUID,
        generation: UInt64,
        result: Result<AudioMixHelper.PreMixLoudnessMeasurement, Error>
    ) {
        let completed = inFlightLoudness.complete(key: key, entryID: entryID, result: result)
        if completed, generation == cacheGeneration, case .success(let measurement) = result {
            loudnessCache[key] = measurement
        }
    }

    // MARK: - Level 5: Cached Single-Flight AudioNormalizationPlan (Export Handoff)

    /// Computes or returns the cached `AudioNormalizationPlan` for an asset and audio mix
    /// configuration so subsequent exports can pass `precomputedNormalizationPlan` and skip
    /// the redundant full-file `AudioNormalizer.analyze` pass.
    public nonisolated func normalizationPlan(
        for asset: AVAsset,
        audioTracks: [AudioTrackMix] = [],
        keptRanges: [TrimRegion.TimeRange]? = nil,
        timeRange: CMTimeRange? = nil
    ) async throws -> AudioNormalizationPlan {
        try await resolveNormalizationPlan(
            assetBox: SendableAssetBox(asset: asset),
            audioTracks: audioTracks,
            keptRanges: keptRanges,
            timeRange: timeRange
        )
    }

    /// Convenience URL overload for `normalizationPlan(for:audioTracks:keptRanges:timeRange:)`.
    public nonisolated func normalizationPlan(
        for url: URL,
        audioTracks: [AudioTrackMix] = [],
        keptRanges: [TrimRegion.TimeRange]? = nil,
        timeRange: CMTimeRange? = nil
    ) async throws -> AudioNormalizationPlan {
        try await normalizationPlan(
            for: AVURLAsset(url: url),
            audioTracks: audioTracks,
            keptRanges: keptRanges,
            timeRange: timeRange
        )
    }

    /// Returns a previously computed `AudioNormalizationPlan` if already cached, without
    /// triggering any disk or `AVAssetReader` I/O.
    public func cachedNormalizationPlan(
        for asset: AVAsset,
        audioTracks: [AudioTrackMix] = [],
        keptRanges: [TrimRegion.TimeRange]? = nil,
        timeRange: CMTimeRange? = nil
    ) -> AudioNormalizationPlan? {
        let key = makeNormalizationPlanKey(
            asset: asset,
            audioTracks: audioTracks,
            keptRanges: keptRanges,
            timeRange: timeRange
        )
        return normalizationPlanCache[key]
    }

    /// Convenience URL overload for `cachedNormalizationPlan(for:audioTracks:keptRanges:timeRange:)`.
    public func cachedNormalizationPlan(
        for url: URL,
        audioTracks: [AudioTrackMix] = [],
        keptRanges: [TrimRegion.TimeRange]? = nil,
        timeRange: CMTimeRange? = nil
    ) -> AudioNormalizationPlan? {
        cachedNormalizationPlan(
            for: AVURLAsset(url: url),
            audioTracks: audioTracks,
            keptRanges: keptRanges,
            timeRange: timeRange
        )
    }

    /// Stores a precomputed `AudioNormalizationPlan` (for example produced by
    /// `EditorKit.UnifiedAudioAnalyzer`) into the cache so subsequent editor queries and
    /// export handoffs skip re-reading the asset.
    public func cacheNormalizationPlan(
        _ plan: AudioNormalizationPlan,
        for asset: AVAsset,
        audioTracks: [AudioTrackMix] = [],
        keptRanges: [TrimRegion.TimeRange]? = nil,
        timeRange: CMTimeRange? = nil
    ) {
        let key = makeNormalizationPlanKey(
            asset: asset,
            audioTracks: audioTracks,
            keptRanges: keptRanges,
            timeRange: timeRange
        )
        normalizationPlanCache[key] = plan
    }

    /// Convenience URL overload for `cacheNormalizationPlan(_:for:audioTracks:keptRanges:timeRange:)`.
    public func cacheNormalizationPlan(
        _ plan: AudioNormalizationPlan,
        for url: URL,
        audioTracks: [AudioTrackMix] = [],
        keptRanges: [TrimRegion.TimeRange]? = nil,
        timeRange: CMTimeRange? = nil
    ) {
        cacheNormalizationPlan(
            plan,
            for: AVURLAsset(url: url),
            audioTracks: audioTracks,
            keptRanges: keptRanges,
            timeRange: timeRange
        )
    }

    private func makeNormalizationPlanKey(
        asset: AVAsset,
        audioTracks: [AudioTrackMix],
        keptRanges: [TrimRegion.TimeRange]?,
        timeRange: CMTimeRange?
    ) -> NormalizationPlanKey {
        let sortedMix = audioTracks
            .sorted { $0.id < $1.id }
            .map(QuantizedTrackMixKey.init)
        let mappedKept = keptRanges?.map { QuantizedTimeRangeKey(start: $0.start, end: $0.end) }
        let mappedRange = timeRange.map {
            QuantizedTimeRangeKey(start: $0.start.seconds, end: $0.end.seconds)
        }
        return NormalizationPlanKey(
            assetKey: AssetKey(asset: asset),
            trackMixes: sortedMix,
            keptRanges: mappedKept,
            timeRange: mappedRange
        )
    }

    private func resolveNormalizationPlan(
        assetBox: SendableAssetBox,
        audioTracks: [AudioTrackMix],
        keptRanges: [TrimRegion.TimeRange]?,
        timeRange: CMTimeRange?
    ) async throws -> AudioNormalizationPlan {
        try Task.checkCancellation()
        let key = makeNormalizationPlanKey(
            asset: assetBox.asset,
            audioTracks: audioTracks,
            keptRanges: keptRanges,
            timeRange: timeRange
        )
        if let cached = normalizationPlanCache[key] {
            return cached
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AudioNormalizationPlan, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let cached = normalizationPlanCache[key] {
                    continuation.resume(returning: cached)
                    return
                }
                let entry: SingleFlightEntry<AudioNormalizationPlan>
                if let existing = inFlightNormalizationPlan.entries[key] {
                    entry = existing
                } else {
                    normalizationPlanCount += 1
                    let entryID = UUID()
                    let generation = cacheGeneration
                    let task = Task<AudioNormalizationPlan, Error> { [weak self] in
                        guard let self else { throw CancellationError() }
                        let result: Result<AudioNormalizationPlan, Error>
                        do {
                            try await self.acquireReaderPermit()
                            do {
                                try Task.checkCancellation()
                                let plan = try await AudioNormalizer.analyze(
                                    asset: assetBox.asset,
                                    audioTracks: audioTracks,
                                    keptRanges: keptRanges,
                                    timeRange: timeRange
                                )
                                await self.releaseReaderPermit()
                                result = .success(plan)
                            } catch {
                                await self.releaseReaderPermit()
                                throw error
                            }
                        } catch {
                            result = .failure(error)
                        }
                        await self.completeNormalizationPlan(
                            key: key,
                            entryID: entryID,
                            generation: generation,
                            result: result
                        )
                        return try result.get()
                    }
                    let created = SingleFlightEntry(id: entryID, task: task)
                    inFlightNormalizationPlan.entries[key] = created
                    entry = created
                }
                entry.addWaiter(waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelNormalizationPlanWaiter(key: key, waiterID: waiterID) }
        }
    }

    private func cancelNormalizationPlanWaiter(key: NormalizationPlanKey, waiterID: UUID) {
        inFlightNormalizationPlan.unregisterWaiter(key: key, waiterID: waiterID)
    }

    private func completeNormalizationPlan(
        key: NormalizationPlanKey,
        entryID: UUID,
        generation: UInt64,
        result: Result<AudioNormalizationPlan, Error>
    ) {
        let completed = inFlightNormalizationPlan.complete(key: key, entryID: entryID, result: result)
        if completed, generation == cacheGeneration, case .success(let plan) = result {
            normalizationPlanCache[key] = plan
        }
    }

    // MARK: - Reader Concurrency Limiter

    private func acquireReaderPermit() async throws {
        try Task.checkCancellation()
        if activeReaders < maxConcurrentReaders {
            activeReaders += 1
            if activeReaders > peakConcurrentReaders {
                peakConcurrentReaders = activeReaders
            }
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activeReaders < maxConcurrentReaders {
                    activeReaders += 1
                    if activeReaders > peakConcurrentReaders {
                        peakConcurrentReaders = activeReaders
                    }
                    continuation.resume()
                    return
                }
                readerWaiters.append(ReaderWaiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelReaderWaiter(id: waiterID) }
        }
    }

    private func cancelReaderWaiter(id: UUID) {
        guard let index = readerWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = readerWaiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseReaderPermit() {
        while !readerWaiters.isEmpty {
            let next = readerWaiters.removeFirst()
            next.continuation.resume()
            return
        }
        activeReaders = max(0, activeReaders - 1)
    }

    // MARK: - Helpers

    /// Runs a synchronous blocking PCM operation on the bounded dedicated GCD audio executor
    /// (avoiding Swift cooperative thread-pool starvation) with full task cancellation propagation.
    private nonisolated static func runDetachedCancellable<T: Sendable>(
        _ operation: @escaping @Sendable (ExportCancellationFlag) throws -> T
    ) async throws -> T {
        try await ExportBlockingExecutor.audio.run(operation)
    }

    private nonisolated static func quantizedMilli(_ value: Double, fallback: Double) -> Int {
        quantizedScaled(value, scale: 1000.0, fallback: fallback)
    }

    private nonisolated static func quantizedScaled(_ value: Double, scale: Double, fallback: Double) -> Int {
        let safe = value.isFinite ? value : fallback
        let clamped = min(1_000_000.0, max(-1_000_000.0, safe))
        return Int((clamped * scale).rounded())
    }
}
