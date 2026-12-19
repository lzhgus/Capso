// Packages/EditorKit/Sources/EditorKit/Models/AudioMixSettings.swift

import Foundation

/// A time-bounded linear volume ramp applied to an audio track (e.g. for voice ducking).
public struct AudioVolumeRamp: Codable, Sendable, Equatable, Hashable {
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var startVolume: Float
    public var endVolume: Float

    public init(
        startTime: TimeInterval,
        endTime: TimeInterval,
        startVolume: Float,
        endVolume: Float
    ) {
        self.startTime = startTime
        self.endTime = endTime
        self.startVolume = startVolume
        self.endVolume = endVolume
    }
}

/// Per-track gain, mute, voice ducking, and loudness normalization settings for preview & export.
public struct AudioMixSettings: Codable, Sendable, Equatable {
    /// Linear gain multiplier for system audio track (0.0–2.0).
    public var systemVolume: Double
    public var systemMuted: Bool
    /// Linear gain multiplier for microphone audio track (0.0–2.0).
    public var microphoneVolume: Double
    public var microphoneMuted: Bool
    /// When `true`, attenuate system audio while voice activity is present on the microphone track.
    public var duckingEnabled: Bool
    /// Target attenuation in dB during voice activity (default -12 dB).
    public var duckingAttenuationDB: Double
    /// Fade-down duration in seconds when voice starts (default 120 ms).
    public var duckingAttackDuration: TimeInterval
    /// Fade-up recovery duration in seconds after voice ends (default 300 ms).
    public var duckingReleaseDuration: TimeInterval
    /// When `true`, apply loudness normalization gain to the mixed audio.
    public var normalizeLoudness: Bool
    /// Target integrated loudness in dBFS / LUFS (default -16 dBFS).
    public var targetLoudnessDBFS: Double

    public init(
        systemVolume: Double = 1.0,
        systemMuted: Bool = false,
        microphoneVolume: Double = 1.0,
        microphoneMuted: Bool = false,
        duckingEnabled: Bool = false,
        duckingAttenuationDB: Double = -12.0,
        duckingAttackDuration: TimeInterval = 0.12,
        duckingReleaseDuration: TimeInterval = 0.30,
        normalizeLoudness: Bool = false,
        targetLoudnessDBFS: Double = -16.0
    ) {
        self.systemVolume = systemVolume
        self.systemMuted = systemMuted
        self.microphoneVolume = microphoneVolume
        self.microphoneMuted = microphoneMuted
        self.duckingEnabled = duckingEnabled
        self.duckingAttenuationDB = duckingAttenuationDB
        self.duckingAttackDuration = duckingAttackDuration
        self.duckingReleaseDuration = duckingReleaseDuration
        self.normalizeLoudness = normalizeLoudness
        self.targetLoudnessDBFS = targetLoudnessDBFS
    }

    public static let `default` = AudioMixSettings()
}
