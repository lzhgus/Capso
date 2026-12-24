import EditorKit
import ExportKit
import SwiftUI

struct AudioSettingsSectionView: EditorInspectorStyling {
    @Bindable var coordinator: EditorCoordinator

    private enum ChannelKind {
        case role(AudioTrackRole, trackID: Int?, label: String?)
        case extraTrack(AudioTrackMix)
    }

    private struct ResolvedChannel: Identifiable {
        let id: String
        let kind: ChannelKind
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            trackLevelsSection
            duckingSection
            loudnessSection
        }
        .disabled(coordinator.isExporting)
    }

    // MARK: - Track Levels

    private var trackLevelsSection: some View {
        let audio = coordinator.audioSlice
        let detectedCount = max(audio.audioTrackCount, audio.audioTracks.count)
        let channels = resolvedChannels(for: audio)
        return inspectorCardSection("Track Mix") {
            HStack {
                Label(coordinator.recordingText("Detected Tracks"), systemImage: "waveform")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(detectedCount == 0 ? "None" : "\(detectedCount)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            ForEach(channels) { channel in
                cardDivider
                channelRow(for: channel)
            }
        }
    }

    private func resolvedChannels(for audio: EditorAudioSlice) -> [ResolvedChannel] {
        if audio.audioTracks.isEmpty {
            guard audio.hasAudio else { return [] }
            return [
                ResolvedChannel(id: "role-system", kind: .role(.system, trackID: nil, label: nil)),
                ResolvedChannel(id: "role-mic", kind: .role(.microphone, trackID: nil, label: nil)),
            ]
        }

        let explicitRoles: [Int: AudioTrackRole] = Dictionary(
            uniqueKeysWithValues: audio.audioTracks.compactMap { track in
                AudioMixHelper.role(fromTrackTitle: track.label).map { (track.id, $0) }
            }
        )

        var systemTrackID = audio.audioTracks.first { explicitRoles[$0.id] == .system }?.id
        var micTrackID = audio.audioTracks.first { explicitRoles[$0.id] == .microphone }?.id

        if systemTrackID == nil,
           let first = audio.audioTracks.first,
           explicitRoles[first.id] != .microphone {
            systemTrackID = first.id
        }
        if micTrackID == nil,
           audio.audioTracks.count >= 2,
           let second = audio.audioTracks.first(where: { $0.id != systemTrackID && explicitRoles[$0.id] == nil }) {
            micTrackID = second.id
        }

        return audio.audioTracks.map { track in
            if track.id == systemTrackID {
                return ResolvedChannel(
                    id: "track-\(track.id)-system",
                    kind: .role(.system, trackID: track.id, label: track.label)
                )
            }
            if track.id == micTrackID {
                return ResolvedChannel(
                    id: "track-\(track.id)-mic",
                    kind: .role(.microphone, trackID: track.id, label: track.label)
                )
            }
            return ResolvedChannel(
                id: "track-\(track.id)-extra",
                kind: .extraTrack(track)
            )
        }
    }

    @ViewBuilder
    private func channelRow(for channel: ResolvedChannel) -> some View {
        switch channel.kind {
        case .role(let role, let trackID, let label):
            let isMic = role == .microphone
            let volume = coordinator.effectiveAudioChannelVolume(role: role, trackID: trackID)
            let isMuted = coordinator.effectiveAudioChannelMuted(role: role, trackID: trackID)
            audioMixChannelRow(
                labelText: channelLabelText(for: label, fallbackRole: role),
                volume: volume,
                range: 0...2.0,
                isMuted: isMuted,
                activeIcon: isMic ? "mic.fill" : "speaker.wave.2.fill",
                mutedIcon: isMic ? "mic.slash.fill" : "speaker.slash.fill",
                activeButtonIcon: isMic ? "mic" : "speaker.wave.1",
                mutedButtonIcon: isMic ? "mic.slash" : "speaker.slash",
                muteHelp: isMic ? "Mute Microphone" : "Mute System Audio",
                unmuteHelp: isMic ? "Unmute Microphone" : "Unmute System Audio",
                volumeBinding: Binding(
                    get: { coordinator.effectiveAudioChannelVolume(role: role, trackID: trackID) },
                    set: { coordinator.setUnifiedAudioChannelVolume(role: role, trackID: trackID, volume: $0) }
                ),
                onEditingChanged: coordinator.handleAudioSliderEditingChanged,
                toggleMute: {
                    coordinator.toggleUnifiedAudioChannelMute(role: role, trackID: trackID)
                }
            )

        case .extraTrack(let track):
            audioMixChannelRow(
                labelText: extraTrackLabelText(track.label),
                volume: track.volume,
                range: 0...1.0,
                isMuted: track.isMuted,
                activeIcon: "waveform",
                mutedIcon: "waveform.slash",
                activeButtonIcon: "speaker.wave.1",
                mutedButtonIcon: "speaker.slash",
                muteHelp: "Mute",
                unmuteHelp: "Unmute",
                volumeBinding: Binding(
                    get: { coordinator.audioSlice.audioTracks.first { $0.id == track.id }?.volume ?? 1.0 },
                    set: { coordinator.setAudioTrackVolume(id: track.id, volume: $0) }
                ),
                onEditingChanged: { editing in
                    if editing {
                        coordinator.beginEditTransaction()
                    } else {
                        coordinator.endEditTransaction()
                    }
                },
                toggleMute: {
                    coordinator.setAudioTrackMuted(id: track.id, isMuted: !track.isMuted)
                }
            )
        }
    }

    private func channelLabelText(for rawLabel: String?, fallbackRole: AudioTrackRole) -> Text {
        switch rawLabel {
        case "System Audio": Text("System Audio")
        case "Microphone": Text("Microphone")
        case "Audio": Text("Audio")
        case let custom? where !custom.isEmpty: Text(verbatim: custom)
        default: Text(fallbackRole == .microphone ? "Microphone" : "System Audio")
        }
    }

    private func extraTrackLabelText(_ rawLabel: String) -> Text {
        switch rawLabel {
        case "System Audio": Text("System Audio")
        case "Microphone": Text("Microphone")
        case "Audio": Text("Audio")
        default: Text(verbatim: rawLabel)
        }
    }

    private func audioMixChannelRow(
        labelText: Text,
        volume: Double,
        range: ClosedRange<Double>,
        isMuted: Bool,
        activeIcon: String,
        mutedIcon: String,
        activeButtonIcon: String,
        mutedButtonIcon: String,
        muteHelp: String,
        unmuteHelp: String,
        volumeBinding: Binding<Double>,
        onEditingChanged: @escaping (Bool) -> Void,
        toggleMute: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label {
                    labelText
                } icon: {
                    Image(systemName: isMuted ? mutedIcon : activeIcon)
                }
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                Spacer()
                Text("\(Int(((isMuted ? 0 : volume) * 100).rounded()))%")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Button(action: toggleMute) {
                    Image(systemName: isMuted ? mutedButtonIcon : activeButtonIcon)
                        .font(.system(size: 11))
                        .foregroundStyle(isMuted ? .red : .secondary)
                }
                .buttonStyle(.plain)
                .help(coordinator.recordingText(isMuted ? unmuteHelp : muteHelp))
            }

            Slider(
                value: volumeBinding,
                in: range,
                step: 0.05,
                onEditingChanged: onEditingChanged
            )
            .controlSize(.small)
            .disabled(isMuted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Voice Ducking

    private var duckingSection: some View {
        let audio = coordinator.audioSlice
        let mix = audio.audioMix
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Voice Ducking")

            settingCard {
                inspectorToggleRow(
                    Text(coordinator.recordingText("Auto-Duck System Audio")),
                    subtitle: Text(coordinator.recordingText("Lower system sound while speaking on mic.")),
                    isOn: coordinator.undoableBinding(
                        reading: audio,
                        \.audioMix.duckingEnabled,
                        writing: \.audioMix.duckingEnabled
                    ),
                    verticalPadding: 10
                )

                if mix.duckingEnabled {
                    cardDivider

                    inspectorSliderRow(
                        Text(coordinator.recordingText("Attenuation")),
                        valueText: String(format: "%.0f dB", mix.duckingAttenuationDB),
                        value: coordinator.coalescedUndoBinding(
                            reading: audio,
                            \.audioMix.duckingAttenuationDB,
                            writing: \.audioMix.duckingAttenuationDB
                        ),
                        range: -24 ... -3,
                        step: 1,
                        onEditingChanged: coordinator.handleAudioSliderEditingChanged
                    )

                    cardDivider

                    HStack {
                        Text(coordinator.recordingText("Attack / Release"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(
                            String(
                                format: "%.0fms / %.0fms",
                                mix.duckingAttackDuration * 1000,
                                mix.duckingReleaseDuration * 1000
                            )
                        )
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: mix.duckingEnabled)
        }
    }

    // MARK: - Loudness Normalization

    private var loudnessSection: some View {
        let audio = coordinator.audioSlice
        let mix = audio.audioMix
        let isNormalized = coordinator.unifiedNormalizeLoudness
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Loudness")

            settingCard {
                inspectorToggleRow(
                    Text(coordinator.recordingText("Normalize Loudness")),
                    subtitle: Text(coordinator.recordingText("Balance overall output level for playback.")),
                    isOn: Binding(
                        get: { coordinator.unifiedNormalizeLoudness },
                        set: { coordinator.setUnifiedNormalizeLoudness($0) }
                    ),
                    verticalPadding: 10
                )

                if isNormalized {
                    cardDivider

                    inspectorSliderRow(
                        Text(coordinator.recordingText("Target Level")),
                        valueText: String(format: "%.0f dBFS", mix.targetLoudnessDBFS),
                        value: coordinator.coalescedUndoBinding(
                            reading: audio,
                            \.audioMix.targetLoudnessDBFS,
                            writing: \.audioMix.targetLoudnessDBFS
                        ),
                        range: -24 ... -10,
                        step: 1,
                        onEditingChanged: coordinator.handleAudioSliderEditingChanged
                    )
                }
            }
            .animation(.easeInOut(duration: 0.15), value: isNormalized)
        }
    }
}
