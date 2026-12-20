import Accelerate
@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import EditorKit
import ExportKit
import Foundation
import MotionKit
import SharedKit
import SpeechKit
import TranslationKit

// MARK: - Timeline Media Data (W4 TimelineMediaAnalyzer)

struct TimelineThumbnailItem: Identifiable, Sendable {
    let id: UUID
    let time: TimeInterval
    let image: CGImage

    init(id: UUID = UUID(), time: TimeInterval, image: CGImage) {
        self.id = id
        self.time = time
        self.image = image
    }
}

struct TimelineMediaData: Sendable {
    let thumbnails: [TimelineThumbnailItem]
    let waveformPeaks: [Float]
    let audioTrackCount: Int

    static let empty = TimelineMediaData(thumbnails: [], waveformPeaks: [], audioTrackCount: 0)
}

typealias TimelineMediaLoaderHandler = @Sendable (URL, TimeInterval) async -> TimelineMediaData

// MARK: - Speech Transcription & Acoustic Smart Cut Adapters (W6 SpeechKit)

enum SpeechTranscriptionSource: String, CaseIterable, Identifiable, Sendable {
    case auto
    case microphone
    case system
    case mixed

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: "Auto (Prefer Mic)"
        case .microphone: "Microphone"
        case .system: "System Audio"
        case .mixed: "Mixed Audio"
        }
    }

    var speechTrackSelection: AudioTrackSelection {
        switch self {
        case .auto, .microphone: .microphone
        case .system: .system
        case .mixed: .mixed
        }
    }
}

extension AcousticCutKind {
    var displayName: String {
        switch self {
        case .silencePause: "Silence Pause"
        case .fillerWord: "Filler Word"
        case .repeatedTake: "Repeated Take"
        }
    }

    var systemImage: String {
        switch self {
        case .silencePause: "waveform.path.ecg"
        case .fillerWord: "text.bubble"
        case .repeatedTake: "arrow.uturn.backward"
        }
    }
}

struct AcousticAnalysisOptions: Equatable, Sendable {
    var minPauseDuration: TimeInterval = 0.45
    var breathingBuffer: TimeInterval = 0.08
    var includeSilencePauses: Bool = true
    var includeFillerWords: Bool = true
    var includeRepeatedTakes: Bool = true

    func makeConfig(trackSelection: AudioTrackSelection = .microphone) -> AcousticAnalysisConfig {
        AcousticAnalysisConfig(
            minSilenceDuration: minPauseDuration,
            speechPadding: breathingBuffer,
            trackSelection: trackSelection
        )
    }
}

enum EditorServiceError: LocalizedError, Sendable {
    case serviceUnavailable(String)
    case invalidInput(String)
    case recordingExportChanged
    case speechPermissionDenied

    var errorDescription: String? {
        switch self {
        case .serviceUnavailable(let detail):
            return detail
        case .invalidInput(let detail):
            return detail
        case .recordingExportChanged:
            return String(localized: "The exported file changed or is no longer available. Save the recording again with a different name.")
        case .speechPermissionDenied:
            return String(
                localized: "Speech Recognition permission is required for on-device transcription. Enable it in System Settings → Privacy & Security → Speech Recognition."
            )
        }
    }
}

typealias SpeechPermissionRequesterHandler = @Sendable () async -> Bool
typealias SpeechTranscriberHandler = @Sendable (URL, Locale, SpeechTranscriptionSource) async throws -> SpeechTranscriptionResult
typealias AcousticAnalyzerHandler = @Sendable (URL, [TranscriptWord], AcousticAnalysisOptions) async throws -> [AcousticCutCandidate]
typealias BilingualTranslatorHandler = @Sendable ([SubtitleCue], String, String?) async throws -> [SubtitleCue]
typealias LiveAudioMixBuilderHandler = @Sendable (AVAsset, AudioMixSettings) async -> AVAudioMix?

// MARK: - MotionKit Built-In Template Presentation Metadata

extension BuiltInMotionTemplate {
    var iconName: String {
        switch id {
        case BuiltInMotionTemplates.titleCardID:
            return "text.justify.left"
        case BuiltInMotionTemplates.lowerThirdID:
            return "rectangle.bottomthird.inset.filled"
        case BuiltInMotionTemplates.calloutBadgeID:
            return "sparkles.rectangle.stack"
        case BuiltInMotionTemplates.stepIndicatorID:
            return "list.number"
        case BuiltInMotionTemplates.commandBannerID:
            return "command.square"
        case BuiltInMotionTemplates.endCardID:
            return "flag.checkered"
        default:
            return "sparkles"
        }
    }

    var accentHex: String {
        switch id {
        case BuiltInMotionTemplates.titleCardID:
            return "#38BDF8"
        case BuiltInMotionTemplates.lowerThirdID:
            return "#F59E0B"
        case BuiltInMotionTemplates.calloutBadgeID:
            return "#10B981"
        case BuiltInMotionTemplates.stepIndicatorID:
            return "#8B5CF6"
        case BuiltInMotionTemplates.commandBannerID:
            return "#EC4899"
        case BuiltInMotionTemplates.endCardID:
            return "#06B6D4"
        default:
            return "#38BDF8"
        }
    }
}

// MARK: - Session-Scoped Hierarchical Audio Analysis Store (P0-2)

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
/// Supports prompt `CancellationError` propagation (never falling back to un-cancellable PCM reads),
/// same-key single-flight deduplication, and bounded concurrent `AVAssetReader` execution.
actor AudioAnalysisStore {
    struct Stats: Sendable, Equatable {
        let metadataLoadCount: Int
        let micEnvelopeExtractionCount: Int
        let duckingPlanCount: Int
        let loudnessMeasurementCount: Int
        let peakConcurrentReaders: Int
    }

    private struct AssetKey: Hashable, Sendable {
        let identifier: String
        let modificationDate: TimeInterval?
        let fileSize: Int64?

        init(asset: AVAsset) {
            if let urlAsset = asset as? AVURLAsset {
                let standardized = urlAsset.url.standardizedFileURL
                let values = try? standardized.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                self.identifier = "url:\(standardized.path)"
                self.modificationDate = values?.contentModificationDate?.timeIntervalSinceReferenceDate
                self.fileSize = values?.fileSize.map(Int64.init)
            } else {
                self.identifier = "mem:\(ObjectIdentifier(asset).hashValue)"
                self.modificationDate = nil
                self.fileSize = nil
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
            self.startMillis = Int((ramp.startTime * 1000).rounded())
            self.endMillis = Int((ramp.endTime * 1000).rounded())
            self.startVolThousandths = Int((ramp.startVolume * 1000).rounded())
            self.endVolThousandths = Int((ramp.endVolume * 1000).rounded())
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

    private struct LoudnessMeasurement: Sendable {
        let rms: Double
        let peak: Double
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
        let id = UUID()
        let task: Task<Value, Error>
        var waiterCount: Int = 0

        init(task: Task<Value, Error>) {
            self.task = task
        }
    }

    private struct ReaderWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let mediaAnalyzer: TimelineMediaAnalyzer
    private let maxConcurrentReaders: Int

    // Hierarchical caches
    private var metadataCache: [AssetKey: TrackMetadata] = [:]
    private var micEnvelopeCache: [MicEnvelopeKey: MicEnvelope] = [:]
    private var duckingRampsCache: [DuckingRampsKey: [AudioVolumeRamp]] = [:]
    private var loudnessCache: [LoudnessMeasurementKey: LoudnessMeasurement] = [:]

    // Single-flight registries
    private var inFlightMetadata: [AssetKey: SingleFlightEntry<TrackMetadata?>] = [:]
    private var inFlightMicEnvelope: [MicEnvelopeKey: SingleFlightEntry<MicEnvelope?>] = [:]
    private var inFlightLoudness: [LoudnessMeasurementKey: SingleFlightEntry<LoudnessMeasurement>] = [:]

    // Bounded reader concurrency semaphore
    private var activeReaders: Int = 0
    private var readerWaiters: [ReaderWaiter] = []

    // Diagnostics
    private var metadataLoadCount: Int = 0
    private var micEnvelopeExtractionCount: Int = 0
    private var duckingPlanCount: Int = 0
    private var loudnessMeasurementCount: Int = 0
    private var peakConcurrentReaders: Int = 0

    init(
        mediaAnalyzer: TimelineMediaAnalyzer = TimelineMediaAnalyzer(),
        maxConcurrentReaders: Int = 2
    ) {
        self.mediaAnalyzer = mediaAnalyzer
        self.maxConcurrentReaders = max(1, maxConcurrentReaders)
    }

    func stats() -> Stats {
        Stats(
            metadataLoadCount: metadataLoadCount,
            micEnvelopeExtractionCount: micEnvelopeExtractionCount,
            duckingPlanCount: duckingPlanCount,
            loudnessMeasurementCount: loudnessMeasurementCount,
            peakConcurrentReaders: peakConcurrentReaders
        )
    }

    func clear() {
        for entry in inFlightMetadata.values { entry.task.cancel() }
        for entry in inFlightMicEnvelope.values { entry.task.cancel() }
        for entry in inFlightLoudness.values { entry.task.cancel() }
        inFlightMetadata.removeAll()
        inFlightMicEnvelope.removeAll()
        inFlightLoudness.removeAll()

        let waiters = readerWaiters
        readerWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: CancellationError())
        }

        metadataCache.removeAll()
        micEnvelopeCache.removeAll()
        duckingRampsCache.removeAll()
        loudnessCache.removeAll()
        mediaAnalyzer.clearCache()
    }

    /// Computes a safe loudness normalization gain in dB from measured pre-mix linear RMS and peak
    /// values without clipping above `-1.0 dBFS`, clamped to `[-24, +18] dB`.
    nonisolated static func computeLoudnessGainDB(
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

    struct SendableAudioMixResult: @unchecked Sendable {
        let audioMix: AVAudioMix?
    }

    nonisolated func buildLiveAudioMix(asset: AVAsset, settings: AudioMixSettings) async -> AVAudioMix? {
        await buildLiveAudioMixBoxed(assetBox: SendableAssetBox(asset: asset), settings: settings).audioMix
    }

    private func buildLiveAudioMixBoxed(
        assetBox: SendableAssetBox,
        settings: AudioMixSettings
    ) async -> SendableAudioMixResult {
        let asset = assetBox.asset
        do {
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
        } catch is CancellationError {
            return SendableAudioMixResult(audioMix: nil)
        } catch {
            return SendableAudioMixResult(audioMix: nil)
        }
    }

    // MARK: - Level 1: Track Roles & Duration

    private func loadMetadata(asset: AVAsset, assetKey: AssetKey) async throws -> TrackMetadata? {
        if let cached = metadataCache[assetKey] {
            return cached
        }

        let entry: SingleFlightEntry<TrackMetadata?>
        if let existing = inFlightMetadata[assetKey] {
            entry = existing
        } else {
            metadataLoadCount += 1
            let assetBox = SendableAssetBox(asset: asset)
            let task = Task<TrackMetadata?, Error> {
                try Task.checkCancellation()
                let tracks = try await assetBox.asset.loadTracks(withMediaType: .audio)
                try Task.checkCancellation()
                guard !tracks.isEmpty else { return nil }
                let durationSeconds = (try? await assetBox.asset.load(.duration).seconds) ?? 0
                let totalDuration = (durationSeconds.isFinite && durationSeconds > 0) ? durationSeconds : nil
                let roles = await AudioMixHelper.resolveTrackRoles(for: tracks)
                try Task.checkCancellation()
                return TrackMetadata(tracks: tracks, roles: roles, totalDuration: totalDuration)
            }
            let created = SingleFlightEntry(task: task)
            inFlightMetadata[assetKey] = created
            entry = created
        }

        entry.waiterCount += 1
        let entryID = entry.id
        let result = await withTaskCancellationHandler {
            await entry.task.result
        } onCancel: {
            Task { await self.releaseMetadataWaiter(key: assetKey, entryID: entryID) }
        }

        finishMetadataWaiter(key: assetKey, entry: entry, result: result)
        return try result.get()
    }

    private func releaseMetadataWaiter(key: AssetKey, entryID: UUID) {
        guard let entry = inFlightMetadata[key], entry.id == entryID else { return }
        if entry.waiterCount <= 1 {
            entry.task.cancel()
        }
    }

    private func finishMetadataWaiter(
        key: AssetKey,
        entry: SingleFlightEntry<TrackMetadata?>,
        result: Result<TrackMetadata?, Error>
    ) {
        entry.waiterCount = max(0, entry.waiterCount - 1)
        if case .success(let metadata) = result, let metadata, !Task.isCancelled {
            metadataCache[key] = metadata
        }
        if entry.waiterCount == 0, inFlightMetadata[key] === entry {
            inFlightMetadata.removeValue(forKey: key)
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
            attenuationTenths: Int((normalizedAttenuation * 10).rounded()),
            attackMillis: Int((attack * 1000).rounded()),
            releaseMillis: Int((release * 1000).rounded())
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

        let entry: SingleFlightEntry<MicEnvelope?>
        if let existing = inFlightMicEnvelope[key] {
            entry = existing
        } else {
            micEnvelopeExtractionCount += 1
            let assetBox = SendableAssetBox(asset: asset)
            let trackBox = SendableTrackBox(track: micTrack)
            let analyzer = self.mediaAnalyzer
            let bucketCount = key.bucketCount
            let task = Task<MicEnvelope?, Error> { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.acquireReaderPermit()
                defer {
                    Task { await self.releaseReaderPermit() }
                }
                try Task.checkCancellation()

                if let urlAsset = assetBox.asset as? AVURLAsset {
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

                let buckets = try await Task.detached(priority: .userInitiated) {
                    try Self.extractMicrophoneRMSBucketsCancellable(
                        asset: assetBox.asset,
                        track: trackBox.track,
                        duration: resolvedDuration,
                        bucketCount: bucketCount
                    )
                }.value
                try Task.checkCancellation()
                return MicEnvelope(buckets: buckets, duration: resolvedDuration)
            }
            let created = SingleFlightEntry(task: task)
            inFlightMicEnvelope[key] = created
            entry = created
        }

        entry.waiterCount += 1
        let entryID = entry.id
        let result = await withTaskCancellationHandler {
            await entry.task.result
        } onCancel: {
            Task { await self.releaseMicEnvelopeWaiter(key: key, entryID: entryID) }
        }

        finishMicEnvelopeWaiter(key: key, entry: entry, result: result)
        return try result.get()
    }

    private func releaseMicEnvelopeWaiter(key: MicEnvelopeKey, entryID: UUID) {
        guard let entry = inFlightMicEnvelope[key], entry.id == entryID else { return }
        if entry.waiterCount <= 1 {
            entry.task.cancel()
        }
    }

    private func finishMicEnvelopeWaiter(
        key: MicEnvelopeKey,
        entry: SingleFlightEntry<MicEnvelope?>,
        result: Result<MicEnvelope?, Error>
    ) {
        entry.waiterCount = max(0, entry.waiterCount - 1)
        if case .success(let envelope) = result, let envelope, !Task.isCancelled {
            micEnvelopeCache[key] = envelope
        }
        if entry.waiterCount == 0, inFlightMicEnvelope[key] === entry {
            inFlightMicEnvelope.removeValue(forKey: key)
        }
    }

    // MARK: - Level 4: Pre-Mix Loudness (RMS & Peak)

    private func resolvePreMixLoudness(
        asset: AVAsset,
        assetKey: AssetKey,
        metadata: TrackMetadata,
        settings: AudioMixSettings,
        duckingRamps: [AudioVolumeRamp]
    ) async throws -> LoudnessMeasurement {
        let loudnessKey = LoudnessMeasurementKey(
            assetKey: assetKey,
            systemVolumeThousandths: Int((settings.systemVolume * 1000).rounded()),
            systemMuted: settings.systemMuted,
            microphoneVolumeThousandths: Int((settings.microphoneVolume * 1000).rounded()),
            microphoneMuted: settings.microphoneMuted,
            duckingEnabled: settings.duckingEnabled,
            ramps: duckingRamps.map(QuantizedRampKey.init)
        )

        if let cached = loudnessCache[loudnessKey] {
            return cached
        }

        let entry: SingleFlightEntry<LoudnessMeasurement>
        if let existing = inFlightLoudness[loudnessKey] {
            entry = existing
        } else {
            loudnessMeasurementCount += 1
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
            let task = Task<LoudnessMeasurement, Error> { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.acquireReaderPermit()
                defer {
                    Task { await self.releaseReaderPermit() }
                }
                try Task.checkCancellation()
                return try await Task.detached(priority: .userInitiated) {
                    try Self.measurePreMixLoudnessCancellable(context: context)
                }.value
            }
            let created = SingleFlightEntry(task: task)
            inFlightLoudness[loudnessKey] = created
            entry = created
        }

        entry.waiterCount += 1
        let entryID = entry.id
        let result = await withTaskCancellationHandler {
            await entry.task.result
        } onCancel: {
            Task { await self.releaseLoudnessWaiter(key: loudnessKey, entryID: entryID) }
        }

        finishLoudnessWaiter(key: loudnessKey, entry: entry, result: result)
        return try result.get()
    }

    private func releaseLoudnessWaiter(key: LoudnessMeasurementKey, entryID: UUID) {
        guard let entry = inFlightLoudness[key], entry.id == entryID else { return }
        if entry.waiterCount <= 1 {
            entry.task.cancel()
        }
    }

    private func finishLoudnessWaiter(
        key: LoudnessMeasurementKey,
        entry: SingleFlightEntry<LoudnessMeasurement>,
        result: Result<LoudnessMeasurement, Error>
    ) {
        entry.waiterCount = max(0, entry.waiterCount - 1)
        if case .success(let measurement) = result, !Task.isCancelled {
            loudnessCache[key] = measurement
        }
        if entry.waiterCount == 0, inFlightLoudness[key] === entry {
            inFlightLoudness.removeValue(forKey: key)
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

    // MARK: - Cancellable PCM Readers

    private nonisolated static func extractMicrophoneRMSBucketsCancellable(
        asset: AVAsset,
        track: AVAssetTrack,
        duration: TimeInterval,
        bucketCount: Int
    ) throws -> [Float] {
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
        let bucketDuration = duration / Double(bucketCount)
        guard bucketDuration > 0 else { return [] }

        while reader.status == .reading {
            try Task.checkCancellation()
            let keepGoing: Bool = autoreleasepool {
                guard let sampleBuffer = output.copyNextSampleBuffer() else { return false }
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
                guard pts.isFinite, let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                    return true
                }
                var length = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                guard CMBlockBufferGetDataPointer(
                    blockBuffer,
                    atOffset: 0,
                    lengthAtOffsetOut: nil,
                    totalLengthOut: &length,
                    dataPointerOut: &dataPointer
                ) == kCMBlockBufferNoErr, let ptr = dataPointer, length >= MemoryLayout<Float>.size else {
                    return true
                }
                let floatCount = length / MemoryLayout<Float>.size
                ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { floats in
                    for i in 0..<floatCount {
                        let t = pts + Double(i) / 16_000.0
                        let idx = min(bucketCount - 1, max(0, Int(t / bucketDuration)))
                        let v = Double(floats[i])
                        sumSquares[idx] += v * v
                        counts[idx] += 1
                    }
                }
                return true
            }
            if !keepGoing { break }
        }

        try Task.checkCancellation()
        return (0..<bucketCount).map { idx in
            guard counts[idx] > 0 else { return 0 }
            return Float(sqrt(sumSquares[idx] / Double(counts[idx])))
        }
    }

    private nonisolated static func measurePreMixLoudnessCancellable(
        context: SendableMixContext
    ) throws -> LoudnessMeasurement {
        try Task.checkCancellation()
        guard !context.tracks.isEmpty else {
            return LoudnessMeasurement(rms: 0, peak: 0)
        }
        let effectivePreGain = context.preGain.isFinite ? max(0.0, Double(context.preGain)) : 1.0
        guard effectivePreGain > 1e-6 else {
            return LoudnessMeasurement(rms: 0, peak: 0)
        }
        guard let reader = try? AVAssetReader(asset: context.asset) else {
            return LoudnessMeasurement(rms: 0, peak: 0)
        }

        let output = AVAssetReaderAudioMixOutput(
            audioTracks: context.tracks,
            audioSettings: AudioMixHelper.pcmMixSettings
        )
        output.audioMix = context.audioMix
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            return LoudnessMeasurement(rms: 0, peak: 0)
        }
        reader.add(output)
        guard reader.startReading() else {
            return LoudnessMeasurement(rms: 0, peak: 0)
        }

        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        var sumSquares: Double = 0.0
        var totalSamples: Int = 0
        var peak: Float = 0.0

        while reader.status == .reading {
            try Task.checkCancellation()
            let hasMore: Bool = autoreleasepool {
                guard let buffer = output.copyNextSampleBuffer() else { return false }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(buffer) else { return true }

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
                guard status == kCMBlockBufferNoErr,
                      let rawPtr = dataPointer,
                      totalLength >= MemoryLayout<Float>.size else {
                    return true
                }

                let floatCount = totalLength / MemoryLayout<Float>.size
                rawPtr.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
                    var chunkSumSq: Float = 0
                    vDSP_svesq(floatPtr, 1, &chunkSumSq, vDSP_Length(floatCount))
                    sumSquares += Double(chunkSumSq)
                    totalSamples += floatCount

                    var chunkPeak: Float = 0
                    vDSP_maxmgv(floatPtr, 1, &chunkPeak, vDSP_Length(floatCount))
                    if chunkPeak > peak {
                        peak = chunkPeak
                    }
                }
                return true
            }
            if !hasMore { break }
        }

        try Task.checkCancellation()
        guard totalSamples > 0 else {
            return LoudnessMeasurement(rms: 0, peak: 0)
        }
        let rms = sqrt(sumSquares / Double(totalSamples)) * effectivePreGain
        let scaledPeak = Double(peak) * effectivePreGain
        return LoudnessMeasurement(rms: rms, peak: scaledPeak)
    }
}

// MARK: - Live Service Implementations (W3 + W4 + W6 + W7 + TranslationKit)

enum DefaultEditorServices {
    private static let mediaAnalyzer = TimelineMediaAnalyzer()

    /// Clears the shared timeline media analyzer cache (called when the last editor session closes).
    static func clearMediaAnalyzerCache() {
        mediaAnalyzer.clearCache()
    }

    /// Extracts filmstrip thumbnails and normalized audio waveform peaks via W4 `TimelineMediaAnalyzer`.
    static func loadTimelineMedia(url: URL, duration: TimeInterval) async -> TimelineMediaData {
        let options = TimelineMediaAnalysisOptions(
            thumbnailCount: TimelineMediaAnalyzer.recommendedThumbnailCount(forDuration: duration),
            thumbnailMaxSize: CGSize(width: 240, height: 135),
            waveformBucketCount: TimelineMediaAnalyzer.recommendedWaveformBucketCount(forDuration: duration)
        )
        guard let analysis = try? await mediaAnalyzer.analyze(url: url, options: options) else {
            return .empty
        }

        let thumbnails = analysis.thumbnails.map {
            TimelineThumbnailItem(time: $0.time, image: $0.image)
        }
        let mergedPeaks = TimelineMediaAnalyzer.combineWaveformPeaks(from: analysis.waveforms)
        return TimelineMediaData(
            thumbnails: thumbnails,
            waveformPeaks: mergedPeaks,
            audioTrackCount: analysis.waveforms.count
        )
    }

    /// Requests macOS Speech Recognition permission via `SharedKit.PermissionManager`.
    @MainActor
    static func requestSpeechRecognitionPermission() async -> Bool {
        let permissionManager = PermissionManager()
        return await permissionManager.requestSpeechRecognitionPermission()
    }

    /// Builds a live `AVAudioMix` applying per-track gain, mute, W4 `AudioDuckingPlanner`
    /// ramps, and optional loudness normalization via W3 `AudioMixHelper`, using
    /// metadata-resolved track roles so single-track microphone / camera-only recordings
    /// match export behavior.
    static func buildLiveAudioMix(
        asset: AVAsset,
        settings: AudioMixSettings,
        store: AudioAnalysisStore? = nil
    ) async -> AVAudioMix? {
        let activeStore = store ?? AudioAnalysisStore()
        return await activeStore.buildLiveAudioMix(asset: asset, settings: settings)
    }

    /// Transcribes recording audio on-device via W6 `SpeechKit.LocalSpeechTranscriber`.
    static func transcribeSpeech(
        url: URL,
        locale: Locale,
        source: SpeechTranscriptionSource
    ) async throws -> SpeechTranscriptionResult {
        let transcriber = LocalSpeechTranscriber()
        let options = SpeechTranscriptionOptions(
            localeIdentifier: locale.identifier,
            trackSelection: source.speechTrackSelection,
            requireOnDevice: true,
            addsPunctuation: true
        )
        return try await transcriber.transcribe(mediaURL: url, options: options)
    }

    /// Analyzes recording audio + optional transcript words via W6 `SpeechKit.AcousticEditAnalyzer`.
    static func analyzeAcousticCuts(
        url: URL,
        words: [TranscriptWord],
        options: AcousticAnalysisOptions
    ) async throws -> [AcousticCutCandidate] {
        let analyzer = AcousticEditAnalyzer()
        let result = try await analyzer.analyze(
            mediaURL: url,
            words: words,
            config: options.makeConfig()
        )
        return result.candidates.filter { candidate in
            switch candidate.kind {
            case .silencePause: return options.includeSilencePauses
            case .fillerWord: return options.includeFillerWords
            case .repeatedTake: return options.includeRepeatedTakes
            }
        }
    }

    /// Batch-translates subtitles offline via W6 `SpeechKit.SubtitleTranslator` backed by
    /// Capso's native macOS `AppleTranslationSession` (`TranslationKit.TranslationSessioning`).
    static func translateSubtitles(
        cues: [SubtitleCue],
        targetLanguage: String,
        sourceLanguage: String?,
        bridge: AppleTranslationSessionBridge
    ) async throws -> [SubtitleCue] {
        let session = AppleTranslationSession(bridge: bridge)
        let translator = SubtitleTranslator(session: session)
        let result = try await translator.translate(
            cues: cues,
            from: sourceLanguage,
            to: targetLanguage
        )
        return result.cues
    }
}

// MARK: - Service Container

/// Live dependency container wiring Editor UI to real `EditorKit`, `ExportKit`, `SpeechKit`,
/// `MotionKit`, and native `TranslationKit` implementations (while remaining injectable for tests).
struct EditorServiceContainer: Sendable {
    var mediaLoader: TimelineMediaLoaderHandler
    var speechPermissionRequester: SpeechPermissionRequesterHandler
    var speechTranscriber: SpeechTranscriberHandler
    var acousticAnalyzer: AcousticAnalyzerHandler
    var bilingualTranslator: BilingualTranslatorHandler
    var liveAudioMixBuilder: LiveAudioMixBuilderHandler
    var audioAnalysisStore: AudioAnalysisStore?
    var htmlFrameRasterizer: (any HTMLFrameRasterizing)?

    init(
        mediaLoader: @escaping TimelineMediaLoaderHandler = { url, duration in
            await DefaultEditorServices.loadTimelineMedia(url: url, duration: duration)
        },
        speechPermissionRequester: @escaping SpeechPermissionRequesterHandler = {
            await DefaultEditorServices.requestSpeechRecognitionPermission()
        },
        speechTranscriber: @escaping SpeechTranscriberHandler = { url, locale, source in
            try await DefaultEditorServices.transcribeSpeech(url: url, locale: locale, source: source)
        },
        acousticAnalyzer: @escaping AcousticAnalyzerHandler = { url, words, options in
            try await DefaultEditorServices.analyzeAcousticCuts(url: url, words: words, options: options)
        },
        bilingualTranslator: @escaping BilingualTranslatorHandler = { cues, target, source in
            let bridge = await MainActor.run { AppleTranslationSessionBridge() }
            return try await DefaultEditorServices.translateSubtitles(
                cues: cues,
                targetLanguage: target,
                sourceLanguage: source,
                bridge: bridge
            )
        },
        liveAudioMixBuilder: LiveAudioMixBuilderHandler? = nil,
        audioAnalysisStore: AudioAnalysisStore? = nil,
        htmlFrameRasterizer: (any HTMLFrameRasterizing)? = HTMLMotionRasterizer()
    ) {
        self.mediaLoader = mediaLoader
        self.speechPermissionRequester = speechPermissionRequester
        self.speechTranscriber = speechTranscriber
        self.acousticAnalyzer = acousticAnalyzer
        self.bilingualTranslator = bilingualTranslator
        if let liveAudioMixBuilder {
            self.audioAnalysisStore = audioAnalysisStore
            self.liveAudioMixBuilder = liveAudioMixBuilder
        } else {
            let store = audioAnalysisStore ?? AudioAnalysisStore()
            self.audioAnalysisStore = store
            self.liveAudioMixBuilder = { asset, settings in
                await store.buildLiveAudioMix(asset: asset, settings: settings)
            }
        }
        self.htmlFrameRasterizer = htmlFrameRasterizer
    }

    @MainActor
    static func live(translationBridge: AppleTranslationSessionBridge) -> EditorServiceContainer {
        let store = AudioAnalysisStore()
        return EditorServiceContainer(
            bilingualTranslator: { cues, target, source in
                try await DefaultEditorServices.translateSubtitles(
                    cues: cues,
                    targetLanguage: target,
                    sourceLanguage: source,
                    bridge: translationBridge
                )
            },
            audioAnalysisStore: store,
            htmlFrameRasterizer: HTMLMotionRasterizer()
        )
    }
}
