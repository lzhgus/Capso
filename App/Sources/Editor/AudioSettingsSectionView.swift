import EditorKit
import SwiftUI

struct AudioSettingsSectionView: EditorInspectorStyling {
    @Bindable var coordinator: EditorCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            trackLevelsSection
            duckingSection
            loudnessSection
        }
    }

    // MARK: - Track Levels

    private var trackLevelsSection: some View {
        let audio = coordinator.audioSlice
        let mix = audio.audioMix
        return inspectorCardSection("Track Mix") {
            HStack {
                Label(coordinator.recordingText("Detected Tracks"), systemImage: "waveform")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(audio.audioTrackCount == 0 ? "None" : "\(audio.audioTrackCount)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            cardDivider

            audioMixChannelRow(
                label: "System Audio",
                volume: mix.systemVolume,
                isMuted: mix.systemMuted,
                activeIcon: "speaker.wave.2.fill",
                mutedIcon: "speaker.slash.fill",
                activeButtonIcon: "speaker.wave.1",
                mutedButtonIcon: "speaker.slash",
                muteHelp: "Mute System Audio",
                unmuteHelp: "Unmute System Audio",
                volumeBinding: coordinator.coalescedUndoBinding(
                    reading: audio,
                    \.audioMix.systemVolume,
                    writing: \.audioMix.systemVolume
                ),
                toggleMute: {
                    coordinator.recordUndoSnapshot()
                    coordinator.project.audioMix.systemMuted.toggle()
                }
            )

            cardDivider

            audioMixChannelRow(
                label: "Microphone",
                volume: mix.microphoneVolume,
                isMuted: mix.microphoneMuted,
                activeIcon: "mic.fill",
                mutedIcon: "mic.slash.fill",
                activeButtonIcon: "mic",
                mutedButtonIcon: "mic.slash",
                muteHelp: "Mute Microphone",
                unmuteHelp: "Unmute Microphone",
                volumeBinding: coordinator.coalescedUndoBinding(
                    reading: audio,
                    \.audioMix.microphoneVolume,
                    writing: \.audioMix.microphoneVolume
                ),
                toggleMute: {
                    coordinator.recordUndoSnapshot()
                    coordinator.project.audioMix.microphoneMuted.toggle()
                }
            )
        }
    }

    private func audioMixChannelRow(
        label: LocalizedStringKey,
        volume: Double,
        isMuted: Bool,
        activeIcon: String,
        mutedIcon: String,
        activeButtonIcon: String,
        mutedButtonIcon: String,
        muteHelp: String,
        unmuteHelp: String,
        volumeBinding: Binding<Double>,
        toggleMute: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(label, systemImage: isMuted ? mutedIcon : activeIcon)
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                Text("\(Int((isMuted ? 0 : volume) * 100))%")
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
                in: 0...2.0,
                step: 0.05,
                onEditingChanged: coordinator.handleAudioSliderEditingChanged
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
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Loudness")

            settingCard {
                inspectorToggleRow(
                    Text(coordinator.recordingText("Normalize Loudness")),
                    subtitle: Text(coordinator.recordingText("Balance overall output level for playback.")),
                    isOn: coordinator.undoableBinding(
                        reading: audio,
                        \.audioMix.normalizeLoudness,
                        writing: \.audioMix.normalizeLoudness
                    ),
                    verticalPadding: 10
                )

                if mix.normalizeLoudness {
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
            .animation(.easeInOut(duration: 0.15), value: mix.normalizeLoudness)
        }
    }
}
