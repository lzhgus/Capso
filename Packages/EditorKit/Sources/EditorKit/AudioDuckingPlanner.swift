// Packages/EditorKit/Sources/EditorKit/AudioDuckingPlanner.swift

import AVFoundation
import Foundation

/// A contiguous time interval during which speech activity was detected on the microphone track.
public struct SpeechActivityWindow: Codable, Sendable, Equatable, Hashable {
    public var startTime: TimeInterval
    public var endTime: TimeInterval

    public init(startTime: TimeInterval, endTime: TimeInterval) {
        self.startTime = startTime
        self.endTime = endTime
    }

    public var duration: TimeInterval {
        max(0, endTime - startTime)
    }
}

/// Detection parameters controlling how speech activity windows are extracted from
/// microphone RMS or peak buckets.
public struct AudioDuckingConfig: Sendable, Equatable {
    /// Amplitude threshold in dBFS above which speech activity begins (default `-34 dBFS`).
    public var speechThresholdDBFS: Double
    /// Hysteresis drop in dB below `speechThresholdDBFS` required to end speech activity (default `4 dB`).
    public var hysteresisDB: Double
    /// Minimum contiguous duration in seconds to count as speech rather than a transient click (default `80 ms`).
    public var minimumSpeechDuration: TimeInterval
    /// Adjacent speech windows separated by at most this gap are merged to avoid volume pumping (default `350 ms`).
    public var mergeGapDuration: TimeInterval

    public init(
        speechThresholdDBFS: Double = -34.0,
        hysteresisDB: Double = 4.0,
        minimumSpeechDuration: TimeInterval = 0.08,
        mergeGapDuration: TimeInterval = 0.35
    ) {
        self.speechThresholdDBFS = speechThresholdDBFS
        self.hysteresisDB = hysteresisDB
        self.minimumSpeechDuration = minimumSpeechDuration
        self.mergeGapDuration = mergeGapDuration
    }

    public static let `default` = AudioDuckingConfig()
}

/// The compiled ducking schedule for a system audio track: detected speech windows,
/// non-overlapping volume ramps, and linear base/ducked volumes.
public struct DuckingPlan: Codable, Sendable, Equatable {
    /// Detected microphone speech windows (after merging overlapping ramp zones).
    public let speechWindows: [SpeechActivityWindow]
    /// Ordered, non-overlapping linear volume ramps usable by `AVMutableAudioMix` and `ExportKit`.
    public let volumeRamps: [AudioVolumeRamp]
    /// Un-ducked system track linear volume (`0.0 ... 2.0`).
    public let baseVolume: Float
    /// Attenuated system track linear volume during speech.
    public let duckedVolume: Float

    public init(
        speechWindows: [SpeechActivityWindow],
        volumeRamps: [AudioVolumeRamp],
        baseVolume: Float,
        duckedVolume: Float
    ) {
        self.speechWindows = speechWindows
        self.volumeRamps = volumeRamps
        self.baseVolume = baseVolume
        self.duckedVolume = duckedVolume
    }

    /// Evaluates the piecewise-linear volume curve at `time`.
    public func volume(at time: TimeInterval) -> Float {
        guard !volumeRamps.isEmpty, time.isFinite else { return baseVolume }

        for ramp in volumeRamps {
            if time < ramp.startTime {
                // Gaps between completed release ramps and the next attack ramp sit at baseVolume.
                return baseVolume
            }
            if time <= ramp.endTime {
                let span = ramp.endTime - ramp.startTime
                guard span > 1e-9 else { return ramp.endVolume }
                let fraction = Float(min(max((time - ramp.startTime) / span, 0), 1))
                return ramp.startVolume + fraction * (ramp.endVolume - ramp.startVolume)
            }
        }
        return baseVolume
    }

    /// Applies this plan's base volume and volume ramps to an `AVMutableAudioMixInputParameters`.
    public func apply(to inputParameters: AVMutableAudioMixInputParameters, timescale: CMTimeScale = 600) {
        let startsAtZero = volumeRamps.first.map { $0.startTime <= 1e-6 } ?? false
        if !startsAtZero {
            inputParameters.setVolume(baseVolume, at: .zero)
        }

        for ramp in volumeRamps {
            let start = CMTime(seconds: ramp.startTime, preferredTimescale: timescale)
            let end = CMTime(seconds: ramp.endTime, preferredTimescale: timescale)
            guard end > start else { continue }
            inputParameters.setVolumeRamp(
                fromStartVolume: ramp.startVolume,
                toEndVolume: ramp.endVolume,
                timeRange: CMTimeRange(start: start, end: end)
            )
        }
    }
}

/// Pure analysis helper that detects microphone speech windows from RMS/peak buckets
/// and compiles smooth, non-overlapping ducking volume ramps for preview and export.
public enum AudioDuckingPlanner: Sendable {
    private static let minAmplitude: Float = 1e-7
    private static let floorDBFS: Double = -140.0
    private static let epsilon: TimeInterval = 1e-9

    /// Converts a decibel attenuation/gain value to a linear gain multiplier (`10^(db/20)`).
    public static func linearGain(fromDecibels db: Double) -> Float {
        guard db.isFinite else { return 1.0 }
        return Float(pow(10.0, db / 20.0))
    }

    /// Converts a linear full-scale amplitude `[0, 1]` to decibels relative to full scale (dBFS).
    public static func decibels(fromLinearAmplitude amplitude: Float) -> Double {
        let magnitude = abs(amplitude)
        guard magnitude.isFinite, magnitude > minAmplitude else { return floorDBFS }
        return 20.0 * log10(Double(magnitude))
    }

    /// Detects contiguous speech activity windows from linearly scaled microphone RMS/peak buckets.
    ///
    /// - Parameters:
    ///   - buckets: Uniformly spaced microphone RMS or peak amplitude values in `[0, 1]`.
    ///   - duration: Total audio duration covered by `buckets` in seconds.
    ///   - config: Speech threshold, hysteresis, minimum duration, and gap merging settings.
    public static func detectSpeechWindows(
        buckets: [Float],
        duration: TimeInterval,
        config: AudioDuckingConfig = .default
    ) -> [SpeechActivityWindow] {
        guard !buckets.isEmpty, duration.isFinite, duration > 0 else { return [] }

        let bucketDuration = duration / Double(buckets.count)
        let enterThreshold = config.speechThresholdDBFS
        let exitThreshold = config.speechThresholdDBFS - max(0, config.hysteresisDB)

        var rawWindows: [SpeechActivityWindow] = []
        var activeStartIndex: Int?

        for (index, amplitude) in buckets.enumerated() {
            let db = decibels(fromLinearAmplitude: amplitude)
            if activeStartIndex == nil {
                if db >= enterThreshold {
                    activeStartIndex = index
                }
            } else if db < exitThreshold {
                let start = Double(activeStartIndex!) * bucketDuration
                let end = Double(index) * bucketDuration
                rawWindows.append(SpeechActivityWindow(startTime: start, endTime: end))
                activeStartIndex = nil
            }
        }

        if let openStart = activeStartIndex {
            let start = Double(openStart) * bucketDuration
            rawWindows.append(SpeechActivityWindow(startTime: start, endTime: duration))
        }

        guard !rawWindows.isEmpty else { return [] }

        // Filter out ultra-short transient clicks unless bucket resolution itself exceeds the minimum.
        let effectiveMinDuration = max(0, config.minimumSpeechDuration)
        let filtered = rawWindows.filter { window in
            window.duration + epsilon >= effectiveMinDuration || bucketDuration >= effectiveMinDuration
        }

        guard !filtered.isEmpty else { return [] }

        return mergeWindows(filtered, maxGap: max(0, config.mergeGapDuration))
    }

    /// Plans smooth ducking ramps for the system audio track based on microphone activity
    /// buckets and `AudioMixSettings`.
    ///
    /// Default timing from `AudioMixSettings`: 120 ms attack fade-down by `duckingAttenuationDB`
    /// (default `-12 dB`) and 300 ms release recovery back to `baseVolume`.
    public static func planDucking(
        microphoneBuckets: [Float],
        duration: TimeInterval,
        settings: AudioMixSettings,
        config: AudioDuckingConfig = .default
    ) -> DuckingPlan {
        let baseVolume: Float = settings.systemMuted
            ? 0.0
            : Float(min(max(settings.systemVolume.isFinite ? settings.systemVolume : 1.0, 0.0), 2.0))

        guard settings.duckingEnabled,
              !settings.microphoneMuted,
              baseVolume > 0,
              duration.isFinite,
              duration > 0,
              !microphoneBuckets.isEmpty else {
            return DuckingPlan(
                speechWindows: [],
                volumeRamps: [],
                baseVolume: baseVolume,
                duckedVolume: baseVolume
            )
        }

        let rawAttenuation = settings.duckingAttenuationDB.isFinite ? settings.duckingAttenuationDB : -12.0
        let attenuationDB = rawAttenuation <= 0 ? rawAttenuation : -rawAttenuation
        let duckedVolume = baseVolume * linearGain(fromDecibels: attenuationDB)

        guard abs(baseVolume - duckedVolume) > 1e-5 else {
            return DuckingPlan(
                speechWindows: [],
                volumeRamps: [],
                baseVolume: baseVolume,
                duckedVolume: duckedVolume
            )
        }

        let attack = max(0, settings.duckingAttackDuration.isFinite ? settings.duckingAttackDuration : 0.12)
        let release = max(0, settings.duckingReleaseDuration.isFinite ? settings.duckingReleaseDuration : 0.30)

        let detected = detectSpeechWindows(buckets: microphoneBuckets, duration: duration, config: config)
        guard !detected.isEmpty else {
            return DuckingPlan(
                speechWindows: [],
                volumeRamps: [],
                baseVolume: baseVolume,
                duckedVolume: duckedVolume
            )
        }

        // Merge any speech windows whose release + next attack ramps would overlap or touch.
        let minSeparateGap = max(max(0, config.mergeGapDuration), attack + release)
        let mergedWindows = mergeWindows(detected, maxGap: minSeparateGap)

        var ramps: [AudioVolumeRamp] = []
        ramps.reserveCapacity(mergedWindows.count * 3)

        for window in mergedWindows {
            let winStart = max(0, min(duration, window.startTime))
            let winEnd = max(winStart, min(duration, window.endTime))
            guard winEnd > winStart + epsilon else { continue }

            // Look-ahead attack so system audio reaches duckedVolume by speech onset
            // (clamped to >= 0 when speech begins near the start of the recording).
            let attackStart: TimeInterval
            let attackEnd: TimeInterval
            if attack > epsilon {
                if winStart >= attack {
                    attackStart = winStart - attack
                    attackEnd = winStart
                } else {
                    attackStart = 0
                    attackEnd = min(winEnd, attack)
                }
            } else {
                attackStart = winStart
                attackEnd = winStart
            }

            if attackEnd > attackStart + epsilon {
                ramps.append(AudioVolumeRamp(
                    startTime: attackStart,
                    endTime: attackEnd,
                    startVolume: baseVolume,
                    endVolume: duckedVolume
                ))
            }

            // Hold attenuated volume for the remainder of the speech window.
            let holdStart = attackEnd
            let holdEnd = winEnd
            if holdEnd > holdStart + epsilon {
                ramps.append(AudioVolumeRamp(
                    startTime: holdStart,
                    endTime: holdEnd,
                    startVolume: duckedVolume,
                    endVolume: duckedVolume
                ))
            }

            // Smooth release recovery after speech ends (clamped to timeline duration).
            if release > epsilon {
                let releaseStart = holdEnd
                let releaseEnd = min(duration, releaseStart + release)
                if releaseEnd > releaseStart + epsilon {
                    let recoveryFraction = Float((releaseEnd - releaseStart) / release)
                    let endVolume = duckedVolume + recoveryFraction * (baseVolume - duckedVolume)
                    ramps.append(AudioVolumeRamp(
                        startTime: releaseStart,
                        endTime: releaseEnd,
                        startVolume: duckedVolume,
                        endVolume: endVolume
                    ))
                }
            }
        }

        return DuckingPlan(
            speechWindows: mergedWindows,
            volumeRamps: ramps,
            baseVolume: baseVolume,
            duckedVolume: duckedVolume
        )
    }

    /// Convenience overload taking an analyzed `AudioWaveformTrack` from `TimelineMediaAnalyzer`.
    /// Prefers true full-scale `rms` buckets when populated, falling back to `rawPeaks` or `peaks`.
    public static func planDucking(
        microphoneTrack: AudioWaveformTrack,
        settings: AudioMixSettings,
        config: AudioDuckingConfig = .default
    ) -> DuckingPlan {
        let buckets: [Float]
        if !microphoneTrack.rms.isEmpty {
            buckets = microphoneTrack.rms
        } else if !microphoneTrack.rawPeaks.isEmpty {
            buckets = microphoneTrack.rawPeaks
        } else {
            buckets = microphoneTrack.peaks
        }
        return planDucking(
            microphoneBuckets: buckets,
            duration: microphoneTrack.duration,
            settings: settings,
            config: config
        )
    }

    private static func mergeWindows(
        _ windows: [SpeechActivityWindow],
        maxGap: TimeInterval
    ) -> [SpeechActivityWindow] {
        guard !windows.isEmpty else { return [] }
        let sorted = windows.sorted { $0.startTime < $1.startTime }
        var merged: [SpeechActivityWindow] = [sorted[0]]
        for window in sorted.dropFirst() {
            var last = merged[merged.count - 1]
            if window.startTime <= last.endTime + maxGap + epsilon {
                last.endTime = max(last.endTime, window.endTime)
                merged[merged.count - 1] = last
            } else {
                merged.append(window)
            }
        }
        return merged
    }
}
