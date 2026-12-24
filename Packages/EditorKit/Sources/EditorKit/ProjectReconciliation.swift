// Packages/EditorKit/Sources/EditorKit/ProjectReconciliation.swift

import Foundation

/// Semantic role of a primary audio mix channel in the editor inspector.
public enum AudioMixChannelRole: String, Codable, Sendable, Equatable, Hashable {
    case system
    case microphone

    /// Infers a semantic channel role from a track title (e.g. `"System Audio"` or `"Microphone"`),
    /// or `nil` when unrecognized.
    public static func fromTrackTitle(_ title: String) -> AudioMixChannelRole? {
        let lowered = title.lowercased()
        if lowered.contains("mic") {
            return .microphone
        }
        if lowered.contains("system") {
            return .system
        }
        return nil
    }
}

/// Classification of a resolved channel row in the multi-track audio mixer.
public enum AudioMixChannelKind: Sendable, Equatable {
    case role(AudioMixChannelRole, trackID: Int?, label: String?)
    case extraTrack(AudioTrackMix)
}

/// A single resolved channel row for UI binding, mapping source audio tracks onto
/// primary system/microphone roles plus any additional tracks.
public struct ResolvedAudioMixChannel: Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: AudioMixChannelKind

    public init(id: String, kind: AudioMixChannelKind) {
        self.id = id
        self.kind = kind
    }
}

// MARK: - Legacy .capso Project Reconciliation & Migration

extension RecordingProject {
    /// Supported linear gain range for role-bound audio mix channels (`0%...200%`).
    public static let audioChannelVolumeRange: ClosedRange<Double> = 0.0...2.0

    // MARK: Legacy Captions -> Subtitle Cues Migration

    /// Migrates any non-empty legacy `captions` (`.capso` projects saved with the older closed-caption
    /// array) into `subtitleCues`, maps `captionStyle` onto `subtitleStyle` when `subtitleCues` was
    /// empty and `subtitleStyle` is still at its default, and clears `captions` so legacy cues become
    /// editable/deletable in the unified subtitle pipeline and never ghost-burn into preview or export.
    ///
    /// - Returns: `true` if legacy `captions` were present and cleared.
    @discardableResult
    public mutating func migrateLegacyCaptionsToSubtitles() -> Bool {
        guard !captions.isEmpty else { return false }

        let hadSubtitleCues = !subtitleCues.isEmpty
        let migratedCandidates = captions.compactMap { cue -> SubtitleCue? in
            guard cue.isShowable else { return nil }
            return SubtitleCue(
                id: cue.id,
                startTime: cue.startTime,
                endTime: cue.endTime,
                primaryText: cue.text
            )
        }

        if !migratedCandidates.isEmpty {
            if !hadSubtitleCues {
                subtitleCues = migratedCandidates.sorted {
                    if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
                    return $0.endTime < $1.endTime
                }
                if subtitleStyle == .default {
                    subtitleStyle = Self.subtitleStyle(migratingFrom: captionStyle)
                }
            } else {
                var merged = subtitleCues
                for candidate in migratedCandidates {
                    let isDuplicate = merged.contains { existing in
                        if existing.id == candidate.id { return true }
                        let existingText = existing.primaryText.trimmingCharacters(in: .whitespacesAndNewlines)
                        let candidateText = candidate.primaryText.trimmingCharacters(in: .whitespacesAndNewlines)
                        return existingText == candidateText
                            && abs(existing.startTime - candidate.startTime) < 0.05
                            && abs(existing.endTime - candidate.endTime) < 0.05
                    }
                    if !isDuplicate {
                        merged.append(candidate)
                    }
                }
                subtitleCues = merged.sorted {
                    if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
                    return $0.endTime < $1.endTime
                }
            }
        }

        captions = []
        captionStyle = .default
        return true
    }

    /// Non-mutating convenience returning a copy with legacy `captions` migrated into `subtitleCues`.
    public func migratingLegacyCaptionsToSubtitles() -> RecordingProject {
        var copy = self
        copy.migrateLegacyCaptionsToSubtitles()
        return copy
    }

    /// Maps a legacy `CaptionStyle` onto a `SubtitleStyle`.
    /// `CaptionStyle.default` maps cleanly to `SubtitleStyle.default`.
    public static func subtitleStyle(migratingFrom captionStyle: CaptionStyle) -> SubtitleStyle {
        var style = SubtitleStyle.default
        style.enabled = captionStyle.enabled
        style.position = switch captionStyle.position {
        case .top: .top
        case .bottom: .bottom
        }
        style.fontSize = switch captionStyle.size {
        case .small: 28.0
        case .medium: 36.0
        case .large: 48.0
        }
        switch captionStyle.appearance {
        case .pill:
            break
        case .outline:
            style.backgroundEnabled = false
            style.strokeWidth = max(style.strokeWidth, 3.0)
            style.textColor = .white
        case .light:
            style.backgroundEnabled = true
            style.backgroundColor = CodableColor(
                red: 248.0 / 255.0,
                green: 248.0 / 255.0,
                blue: 250.0 / 255.0,
                alpha: 0.90
            )
            style.textColor = CodableColor(
                red: 28.0 / 255.0,
                green: 28.0 / 255.0,
                blue: 32.0 / 255.0,
                alpha: 1.0
            )
            style.strokeWidth = 0.0
        }
        return style
    }

    // MARK: Unified Aspect Ratio

    /// Reconciles canonical `aspectRatio` with legacy `backgroundStyle.aspectRatio`.
    public static func unifiedAspectRatio(
        aspectRatio: CanvasAspectRatio,
        legacyBackgroundAspectRatio: VideoAspectRatio
    ) -> CanvasAspectRatio {
        aspectRatio != .auto ? aspectRatio : legacyBackgroundAspectRatio.asCanvasAspectRatio
    }

    /// Single canonical aspect ratio reconciling `aspectRatio` (`CanvasAspectRatio`)
    /// with legacy `backgroundStyle.aspectRatio` (`VideoAspectRatio`).
    public var unifiedAspectRatio: CanvasAspectRatio {
        Self.unifiedAspectRatio(
            aspectRatio: aspectRatio,
            legacyBackgroundAspectRatio: backgroundStyle.aspectRatio
        )
    }

    /// Sets the canonical canvas aspect ratio and clears any legacy `backgroundStyle.aspectRatio`.
    /// - Returns: `true` if the project changed.
    @discardableResult
    public mutating func setUnifiedAspectRatio(_ ratio: CanvasAspectRatio) -> Bool {
        guard unifiedAspectRatio != ratio || backgroundStyle.aspectRatio != .auto else { return false }
        aspectRatio = ratio
        backgroundStyle.aspectRatio = .auto
        return true
    }

    // MARK: Unified Cursor Scale

    /// Clamps a cursor scale multiplier to `cursorScaleRange`.
    public static func clampCursorScale(_ scale: Double) -> Double {
        min(max(cursorScaleRange.lowerBound, scale), cursorScaleRange.upperBound)
    }

    /// Reconciles `cursorScale` and legacy `cursorStyle.scale` into one clamped multiplier.
    public static func unifiedCursorScale(cursorScale: Double, styleScale: Double) -> Double {
        clampCursorScale(clampCursorScale(cursorScale) * styleScale)
    }

    /// Single canonical cursor size multiplier reconciling `cursorScale` and legacy `cursorStyle.scale`.
    public var unifiedCursorScale: Double {
        Self.unifiedCursorScale(cursorScale: cursorScale, styleScale: cursorStyle.scale)
    }

    /// Sets the canonical cursor scale and resets legacy `cursorStyle.scale` to `1.0`.
    /// - Returns: `true` if the project changed.
    @discardableResult
    public mutating func setUnifiedCursorScale(_ scale: Double) -> Bool {
        let clamped = Self.clampCursorScale(scale)
        guard cursorScale != clamped || cursorStyle.scale != 1.0 else { return false }
        cursorScale = clamped
        cursorStyle.scale = 1.0
        return true
    }

    // MARK: Multi-Track Role Assignment & Unified Audio Mix

    /// Resolves the playback/export pipeline role for each track, matching
    /// `AudioMixHelper.resolveTrackRoles` (`title metadata`, else `index == 0 ? .system : .microphone`).
    public static func pipelineAudioRole(forTrackAt index: Int, label: String) -> AudioMixChannelRole {
        AudioMixChannelRole.fromTrackTitle(label) ?? (index == 0 ? .system : .microphone)
    }

    /// Resolves source audio tracks onto primary system/microphone mix roles plus any extra tracks.
    ///
    /// A track binds to a shared `AudioMixSettings` role (`.system` / `.microphone`) only when it is
    /// the sole track mapped to that role in the playback/export pipeline. Whenever two or more tracks
    /// share the same pipeline role (for example, an imported video with 3+ untagged tracks where tracks
    /// 1 and 2 both fall back to `.microphone`), every track in that shared role is returned as an
    /// isolated `.extraTrack` so muting or scaling one row never leaks onto sibling tracks.
    public static func resolveAudioChannels(
        audioTracks: [AudioTrackMix],
        hasAudio: Bool = true
    ) -> [ResolvedAudioMixChannel] {
        if audioTracks.isEmpty {
            guard hasAudio else { return [] }
            return [
                ResolvedAudioMixChannel(id: "role-system", kind: .role(.system, trackID: nil, label: nil)),
                ResolvedAudioMixChannel(id: "role-mic", kind: .role(.microphone, trackID: nil, label: nil)),
            ]
        }

        let pipelineRoles = audioTracks.enumerated().map { index, track in
            pipelineAudioRole(forTrackAt: index, label: track.label)
        }
        var roleCounts: [AudioMixChannelRole: Int] = [:]
        for role in pipelineRoles {
            roleCounts[role, default: 0] += 1
        }

        return zip(audioTracks, pipelineRoles).map { track, role in
            if roleCounts[role] == 1 {
                let suffix = role == .system ? "system" : "mic"
                return ResolvedAudioMixChannel(
                    id: "track-\(track.id)-\(suffix)",
                    kind: .role(role, trackID: track.id, label: track.label)
                )
            }
            return ResolvedAudioMixChannel(
                id: "track-\(track.id)-extra",
                kind: .extraTrack(track)
            )
        }
    }

    /// Resolves this project's `audioTracks` into inspector channels.
    public func resolvedAudioChannels(hasAudio: Bool = true) -> [ResolvedAudioMixChannel] {
        Self.resolveAudioChannels(audioTracks: audioTracks, hasAudio: hasAudio)
    }

    /// Effective volume (`0...2.0`) for a role-bound audio channel, incorporating any legacy
    /// per-track volume override from an older `.capso` project.
    public static func effectiveAudioChannelVolume(
        role: AudioMixChannelRole,
        trackID: Int?,
        audioMix: AudioMixSettings,
        audioTracks: [AudioTrackMix]
    ) -> Double {
        let baseVolume = role == .system ? audioMix.systemVolume : audioMix.microphoneVolume
        let legacyTrackMultiplier = trackID.flatMap { id in
            audioTracks.first { $0.id == id }?.volume
        } ?? 1.0
        return min(
            audioChannelVolumeRange.upperBound,
            max(audioChannelVolumeRange.lowerBound, baseVolume * legacyTrackMultiplier)
        )
    }

    public func effectiveAudioChannelVolume(role: AudioMixChannelRole, trackID: Int?) -> Double {
        Self.effectiveAudioChannelVolume(
            role: role,
            trackID: trackID,
            audioMix: audioMix,
            audioTracks: audioTracks
        )
    }

    /// Effective mute state for a role-bound audio channel, incorporating any legacy per-track mute.
    public static func effectiveAudioChannelMuted(
        role: AudioMixChannelRole,
        trackID: Int?,
        audioMix: AudioMixSettings,
        audioTracks: [AudioTrackMix]
    ) -> Bool {
        let roleMuted = role == .system ? audioMix.systemMuted : audioMix.microphoneMuted
        let legacyTrackMuted = trackID.flatMap { id in
            audioTracks.first { $0.id == id }?.isMuted
        } ?? false
        return roleMuted || legacyTrackMuted
    }

    public func effectiveAudioChannelMuted(role: AudioMixChannelRole, trackID: Int?) -> Bool {
        Self.effectiveAudioChannelMuted(
            role: role,
            trackID: trackID,
            audioMix: audioMix,
            audioTracks: audioTracks
        )
    }

    /// Sets the canonical volume for a role-bound channel and resets any legacy per-track volume override.
    /// - Returns: `true` if the project changed.
    @discardableResult
    public mutating func setUnifiedAudioChannelVolume(
        role: AudioMixChannelRole,
        trackID: Int?,
        volume: Double
    ) -> Bool {
        let clamped = min(
            Self.audioChannelVolumeRange.upperBound,
            max(Self.audioChannelVolumeRange.lowerBound, volume)
        )
        let trackIndex = trackID.flatMap { id in audioTracks.firstIndex { $0.id == id } }
        let needsLegacyReset = trackIndex.map { audioTracks[$0].volume != 1.0 } ?? false
        let currentRoleVolume = role == .system ? audioMix.systemVolume : audioMix.microphoneVolume
        guard currentRoleVolume != clamped || needsLegacyReset else { return false }

        switch role {
        case .system: audioMix.systemVolume = clamped
        case .microphone: audioMix.microphoneVolume = clamped
        }
        if let trackIndex, audioTracks[trackIndex].volume != 1.0 {
            audioTracks[trackIndex].volume = 1.0
        }
        return true
    }

    /// Sets the canonical mute state for a role-bound channel and clears any legacy per-track mute override.
    /// - Returns: `true` if the project changed.
    @discardableResult
    public mutating func setUnifiedAudioChannelMuted(
        role: AudioMixChannelRole,
        trackID: Int?,
        isMuted: Bool
    ) -> Bool {
        let trackIndex = trackID.flatMap { id in audioTracks.firstIndex { $0.id == id } }
        let needsLegacyReset = trackIndex.map { audioTracks[$0].isMuted } ?? false
        let currentRoleMuted = role == .system ? audioMix.systemMuted : audioMix.microphoneMuted
        guard currentRoleMuted != isMuted || needsLegacyReset else { return false }

        switch role {
        case .system: audioMix.systemMuted = isMuted
        case .microphone: audioMix.microphoneMuted = isMuted
        }
        if let trackIndex, audioTracks[trackIndex].isMuted {
            audioTracks[trackIndex].isMuted = false
        }
        return true
    }

    /// Toggles the effective mute state for a role-bound channel and clears any legacy per-track mute override.
    /// - Returns: `true` if the project changed.
    @discardableResult
    public mutating func toggleUnifiedAudioChannelMute(role: AudioMixChannelRole, trackID: Int?) -> Bool {
        let nextMuted = !effectiveAudioChannelMuted(role: role, trackID: trackID)
        return setUnifiedAudioChannelMuted(role: role, trackID: trackID, isMuted: nextMuted)
    }

    /// Effective volume (`0...2.0`) for an isolated per-track channel, incorporating any shared-role
    /// volume still stored in `audioMix`.
    public static func effectiveIsolatedAudioTrackVolume(
        id: Int,
        audioMix: AudioMixSettings,
        audioTracks: [AudioTrackMix]
    ) -> Double {
        guard let index = audioTracks.firstIndex(where: { $0.id == id }) else { return 1.0 }
        let role = pipelineAudioRole(forTrackAt: index, label: audioTracks[index].label)
        let roleVolume = role == .system ? audioMix.systemVolume : audioMix.microphoneVolume
        return min(
            audioChannelVolumeRange.upperBound,
            max(audioChannelVolumeRange.lowerBound, roleVolume * audioTracks[index].volume)
        )
    }

    public func effectiveIsolatedAudioTrackVolume(id: Int) -> Double {
        Self.effectiveIsolatedAudioTrackVolume(id: id, audioMix: audioMix, audioTracks: audioTracks)
    }

    /// Effective mute state for an isolated per-track channel, incorporating any shared-role
    /// mute still stored in `audioMix`.
    public static func effectiveIsolatedAudioTrackMuted(
        id: Int,
        audioMix: AudioMixSettings,
        audioTracks: [AudioTrackMix]
    ) -> Bool {
        guard let index = audioTracks.firstIndex(where: { $0.id == id }) else { return false }
        let role = pipelineAudioRole(forTrackAt: index, label: audioTracks[index].label)
        let roleMuted = role == .system ? audioMix.systemMuted : audioMix.microphoneMuted
        return roleMuted || audioTracks[index].isMuted
    }

    public func effectiveIsolatedAudioTrackMuted(id: Int) -> Bool {
        Self.effectiveIsolatedAudioTrackMuted(id: id, audioMix: audioMix, audioTracks: audioTracks)
    }

    /// Pushes a shared-role `audioMix` mute flag down onto every track in `role` without altering
    /// `roleVolume`, preserving boosted (`> 1.0`) sibling gains.
    private mutating func materializeSharedRoleMuteIntoTracks(for role: AudioMixChannelRole) {
        let roleMuted = role == .system ? audioMix.systemMuted : audioMix.microphoneMuted
        guard roleMuted else { return }

        for index in audioTracks.indices
        where Self.pipelineAudioRole(forTrackAt: index, label: audioTracks[index].label) == role {
            audioTracks[index].isMuted = true
        }
        switch role {
        case .system: audioMix.systemMuted = false
        case .microphone: audioMix.microphoneMuted = false
        }
    }

    /// Sets effective volume (`0...2.0`) for an isolated per-track channel while preserving every
    /// sibling track's exact effective gain (including boosted gains above `1.0`).
    ///
    /// Factorizes all desired effective gains in the shared role as `newRoleVolume * track.volume`
    /// with `newRoleVolume = max(1.0, maxDesiredGain)` so every per-track multiplier stays in `0...1`.
    @discardableResult
    public mutating func setIsolatedAudioTrackVolume(id: Int, volume: Double) -> Bool {
        guard let targetIndex = audioTracks.firstIndex(where: { $0.id == id }) else { return false }
        let clamped = min(
            Self.audioChannelVolumeRange.upperBound,
            max(Self.audioChannelVolumeRange.lowerBound, volume)
        )
        let role = Self.pipelineAudioRole(forTrackAt: targetIndex, label: audioTracks[targetIndex].label)
        let currentRoleVolume = role == .system ? audioMix.systemVolume : audioMix.microphoneVolume
        let currentEffective = min(
            Self.audioChannelVolumeRange.upperBound,
            max(Self.audioChannelVolumeRange.lowerBound, currentRoleVolume * audioTracks[targetIndex].volume)
        )
        guard abs(currentEffective - clamped) > 1e-6 else { return false }

        let roleIndices = audioTracks.indices.filter {
            Self.pipelineAudioRole(forTrackAt: $0, label: audioTracks[$0].label) == role
        }
        var desiredEffective: [Int: Double] = [:]
        desiredEffective.reserveCapacity(roleIndices.count)
        var maxDesired = 1.0
        for index in roleIndices {
            let desired: Double
            if index == targetIndex {
                desired = clamped
            } else {
                desired = min(
                    Self.audioChannelVolumeRange.upperBound,
                    max(Self.audioChannelVolumeRange.lowerBound, currentRoleVolume * audioTracks[index].volume)
                )
            }
            desiredEffective[index] = desired
            if desired > maxDesired {
                maxDesired = desired
            }
        }

        let newRoleVolume = min(Self.audioChannelVolumeRange.upperBound, max(1.0, maxDesired))
        switch role {
        case .system: audioMix.systemVolume = newRoleVolume
        case .microphone: audioMix.microphoneVolume = newRoleVolume
        }
        for index in roleIndices {
            let desired = desiredEffective[index] ?? 1.0
            audioTracks[index].volume = min(1.0, max(0.0, desired / newRoleVolume))
        }
        return true
    }

    /// Sets mute state for an isolated per-track channel without affecting sibling tracks sharing
    /// its role or reducing any shared boosted role gain (`> 1.0`).
    @discardableResult
    public mutating func setIsolatedAudioTrackMuted(id: Int, isMuted: Bool) -> Bool {
        guard let index = audioTracks.firstIndex(where: { $0.id == id }) else { return false }
        let role = Self.pipelineAudioRole(forTrackAt: index, label: audioTracks[index].label)
        let roleMuted = role == .system ? audioMix.systemMuted : audioMix.microphoneMuted
        guard audioTracks[index].isMuted != isMuted || roleMuted else { return false }
        materializeSharedRoleMuteIntoTracks(for: role)
        audioTracks[index].isMuted = isMuted
        return true
    }

    // MARK: Unified Loudness Normalization

    /// Single canonical loudness normalization toggle reconciling `audioMix.normalizeLoudness`
    /// with legacy `normalizeAudio`.
    public static func unifiedNormalizeLoudness(
        audioMix: AudioMixSettings,
        legacyNormalizeAudio: Bool
    ) -> Bool {
        audioMix.normalizeLoudness || legacyNormalizeAudio
    }

    public var unifiedNormalizeLoudness: Bool {
        Self.unifiedNormalizeLoudness(audioMix: audioMix, legacyNormalizeAudio: normalizeAudio)
    }

    /// Sets canonical loudness normalization and clears legacy `normalizeAudio`.
    /// - Returns: `true` if the project changed.
    @discardableResult
    public mutating func setUnifiedNormalizeLoudness(_ enabled: Bool) -> Bool {
        guard audioMix.normalizeLoudness != enabled || normalizeAudio else { return false }
        audioMix.normalizeLoudness = enabled
        normalizeAudio = false
        return true
    }
}
