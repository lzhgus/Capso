import EditorKit
import SwiftUI

struct AudioSettingsSectionView: View {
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
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Track Mix")

            settingCard {
                HStack {
                    Label("Detected Tracks", systemImage: "waveform")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(coordinator.audioTrackCount == 0 ? "None" : "\(coordinator.audioTrackCount)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                cardDivider

                // System Audio
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("System Audio", systemImage: coordinator.project.audioMix.systemMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Text("\(Int((coordinator.project.audioMix.systemMuted ? 0 : coordinator.project.audioMix.systemVolume) * 100))%")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.tertiary)
                        Button {
                            coordinator.recordUndoSnapshot()
                            coordinator.project.audioMix.systemMuted.toggle()
                        } label: {
                            Image(systemName: coordinator.project.audioMix.systemMuted ? "speaker.slash" : "speaker.wave.1")
                                .font(.system(size: 11))
                                .foregroundStyle(coordinator.project.audioMix.systemMuted ? .red : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help(coordinator.project.audioMix.systemMuted ? "Unmute System Audio" : "Mute System Audio")
                    }

                    Slider(
                        value: $coordinator.project.audioMix.systemVolume,
                        in: 0...2.0,
                        step: 0.05
                    )
                    .controlSize(.small)
                    .disabled(coordinator.project.audioMix.systemMuted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                cardDivider

                // Microphone Audio
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("Microphone", systemImage: coordinator.project.audioMix.microphoneMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Text("\(Int((coordinator.project.audioMix.microphoneMuted ? 0 : coordinator.project.audioMix.microphoneVolume) * 100))%")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.tertiary)
                        Button {
                            coordinator.recordUndoSnapshot()
                            coordinator.project.audioMix.microphoneMuted.toggle()
                        } label: {
                            Image(systemName: coordinator.project.audioMix.microphoneMuted ? "mic.slash" : "mic")
                                .font(.system(size: 11))
                                .foregroundStyle(coordinator.project.audioMix.microphoneMuted ? .red : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help(coordinator.project.audioMix.microphoneMuted ? "Unmute Microphone" : "Mute Microphone")
                    }

                    Slider(
                        value: $coordinator.project.audioMix.microphoneVolume,
                        in: 0...2.0,
                        step: 0.05
                    )
                    .controlSize(.small)
                    .disabled(coordinator.project.audioMix.microphoneMuted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - Voice Ducking

    private var duckingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Voice Ducking")

            settingCard {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-Duck System Audio")
                            .font(.system(size: 12.5))
                        Text("Lower system sound while speaking on mic.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Toggle("", isOn: $coordinator.project.audioMix.duckingEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if coordinator.project.audioMix.duckingEnabled {
                    cardDivider

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Attenuation")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.0f dB", coordinator.project.audioMix.duckingAttenuationDB))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Slider(
                            value: $coordinator.project.audioMix.duckingAttenuationDB,
                            in: -24 ... -3,
                            step: 1
                        )
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    cardDivider

                    HStack {
                        Text("Attack / Release")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(
                            String(
                                format: "%.0fms / %.0fms",
                                coordinator.project.audioMix.duckingAttackDuration * 1000,
                                coordinator.project.audioMix.duckingReleaseDuration * 1000
                            )
                        )
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: coordinator.project.audioMix.duckingEnabled)
        }
    }

    // MARK: - Loudness Normalization

    private var loudnessSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Loudness")

            settingCard {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Normalize Loudness")
                            .font(.system(size: 12.5))
                        Text("Balance overall output level for playback.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Toggle("", isOn: $coordinator.project.audioMix.normalizeLoudness)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if coordinator.project.audioMix.normalizeLoudness {
                    cardDivider

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Target Level")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.0f dBFS", coordinator.project.audioMix.targetLoudnessDBFS))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Slider(
                            value: $coordinator.project.audioMix.targetLoudnessDBFS,
                            in: -24 ... -10,
                            step: 1
                        )
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: coordinator.project.audioMix.normalizeLoudness)
        }
    }

    // MARK: - Helpers

    private func sectionLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.tertiary)
            .textCase(.uppercase)
            .tracking(0.8)
            .padding(.leading, 2)
    }

    private var cardDivider: some View {
        Divider().background(Color.white.opacity(0.06))
    }

    private func settingCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
        )
    }
}
