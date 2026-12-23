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
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Track Mix")

            settingCard {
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

                // System Audio
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("System Audio", systemImage: mix.systemMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Text("\(Int((mix.systemMuted ? 0 : mix.systemVolume) * 100))%")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.tertiary)
                        Button {
                            coordinator.recordUndoSnapshot()
                            coordinator.project.audioMix.systemMuted.toggle()
                        } label: {
                            Image(systemName: mix.systemMuted ? "speaker.slash" : "speaker.wave.1")
                                .font(.system(size: 11))
                                .foregroundStyle(mix.systemMuted ? .red : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help(coordinator.recordingText(mix.systemMuted ? "Unmute System Audio" : "Mute System Audio"))
                    }

                    Slider(
                        value: coordinator.coalescedUndoBinding(
                            reading: audio,
                            \.audioMix.systemVolume,
                            writing: \.audioMix.systemVolume
                        ),
                        in: 0...2.0,
                        step: 0.05,
                        onEditingChanged: coordinator.handleAudioSliderEditingChanged
                    )
                    .controlSize(.small)
                    .disabled(mix.systemMuted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                cardDivider

                // Microphone Audio
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("Microphone", systemImage: mix.microphoneMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Text("\(Int((mix.microphoneMuted ? 0 : mix.microphoneVolume) * 100))%")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.tertiary)
                        Button {
                            coordinator.recordUndoSnapshot()
                            coordinator.project.audioMix.microphoneMuted.toggle()
                        } label: {
                            Image(systemName: mix.microphoneMuted ? "mic.slash" : "mic")
                                .font(.system(size: 11))
                                .foregroundStyle(mix.microphoneMuted ? .red : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help(coordinator.recordingText(mix.microphoneMuted ? "Unmute Microphone" : "Mute Microphone"))
                    }

                    Slider(
                        value: coordinator.coalescedUndoBinding(
                            reading: audio,
                            \.audioMix.microphoneVolume,
                            writing: \.audioMix.microphoneVolume
                        ),
                        in: 0...2.0,
                        step: 0.05,
                        onEditingChanged: coordinator.handleAudioSliderEditingChanged
                    )
                    .controlSize(.small)
                    .disabled(mix.microphoneMuted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - Voice Ducking

    private var duckingSection: some View {
        let audio = coordinator.audioSlice
        let mix = audio.audioMix
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Voice Ducking")

            settingCard {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(coordinator.recordingText("Auto-Duck System Audio"))
                            .font(.system(size: 12.5))
                        Text(coordinator.recordingText("Lower system sound while speaking on mic."))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Toggle("", isOn: coordinator.undoableBinding(
                        reading: audio,
                        \.audioMix.duckingEnabled,
                        writing: \.audioMix.duckingEnabled
                    ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if mix.duckingEnabled {
                    cardDivider

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(coordinator.recordingText("Attenuation"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.0f dB", mix.duckingAttenuationDB))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Slider(
                            value: coordinator.coalescedUndoBinding(
                                reading: audio,
                                \.audioMix.duckingAttenuationDB,
                                writing: \.audioMix.duckingAttenuationDB
                            ),
                            in: -24 ... -3,
                            step: 1,
                            onEditingChanged: coordinator.handleAudioSliderEditingChanged
                        )
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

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
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(coordinator.recordingText("Normalize Loudness"))
                            .font(.system(size: 12.5))
                        Text(coordinator.recordingText("Balance overall output level for playback."))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Toggle("", isOn: coordinator.undoableBinding(
                        reading: audio,
                        \.audioMix.normalizeLoudness,
                        writing: \.audioMix.normalizeLoudness
                    ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if mix.normalizeLoudness {
                    cardDivider

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(coordinator.recordingText("Target Level"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.0f dBFS", mix.targetLoudnessDBFS))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Slider(
                            value: coordinator.coalescedUndoBinding(
                                reading: audio,
                                \.audioMix.targetLoudnessDBFS,
                                writing: \.audioMix.targetLoudnessDBFS
                            ),
                            in: -24 ... -10,
                            step: 1,
                            onEditingChanged: coordinator.handleAudioSliderEditingChanged
                        )
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: mix.normalizeLoudness)
        }
    }
}
