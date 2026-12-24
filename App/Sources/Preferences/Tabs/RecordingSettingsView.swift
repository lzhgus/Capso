// App/Sources/Preferences/Tabs/RecordingSettingsView.swift
import SwiftUI
import SharedKit

struct RecordingSettingsView: View {
    @Bindable var viewModel: PreferencesViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Recording")
                .font(.system(size: 20, weight: .bold))

            SettingGroup(title: "Cursor") {
                SettingCard {
                    SettingRow(label: "Show Cursor") {
                        Toggle("", isOn: $viewModel.showCursor)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Highlight Clicks", sublabel: "Radial pulse on mouse click", showDivider: true) {
                        Toggle("", isOn: $viewModel.highlightClicks)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(
                        label: "Show Key Presses",
                        sublabel: "KeyCastr-style overlay of keys while recording. Requires Input Monitoring. Off by default.",
                        showDivider: true
                    ) {
                        Toggle("", isOn: $viewModel.showKeyPressesWhileRecording)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Behavior") {
                SettingCard {
                    SettingRow(label: "Frame Rate", sublabel: "60 fps looks smoother but makes larger files. Doesn't apply to GIFs.") {
                        Picker("Frame Rate", selection: $viewModel.recordingFPS) {
                            Text("30 fps").tag(30)
                            Text("60 fps").tag(60)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 140)
                    }
                    SettingRow(label: "Show Countdown", sublabel: "3-second countdown before recording", showDivider: true) {
                        Toggle("", isOn: $viewModel.showCountdown)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Hide Desktop Icons", sublabel: "Cover desktop icons with the wallpaper while recording", showDivider: true) {
                        Toggle("", isOn: $viewModel.hideDesktopIconsWhileRecording)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "After Recording", showDivider: true) {
                        Picker("", selection: $viewModel.recordingCompletion) {
                            ForEach(RecordingCompletion.allCases, id: \.self) { action in
                                Text(action.title).tag(action)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    SettingRow(
                        label: "Copy to Clipboard",
                        sublabel: "Copy the finished recording as an MP4 or GIF file",
                        showDivider: true
                    ) {
                        Toggle("", isOn: $viewModel.recordingAutoCopy)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Remember Last Recording Area", showDivider: true) {
                        Toggle("", isOn: $viewModel.rememberLastRecordingArea)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Camera PiP") {
                SettingCard {
                    SettingRow(
                        label: "Fade on Hover",
                        sublabel: "Solid until you hover — then nearly transparent so you can see behind it. Stays solid in fullscreen. Recorded output matches what you see."
                    ) {
                        Toggle("", isOn: $viewModel.cameraPiPFadeOnHover)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(
                        label: "Click Through PiP",
                        sublabel: "While the pointer is over the small camera view, clicks pass through to whatever is behind it. Independent of Fade on Hover. Never applies in fullscreen.",
                        showDivider: true
                    ) {
                        Toggle("", isOn: $viewModel.cameraPiPClickThrough)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Format & Quality") {
                SettingCard {
                    SettingRow(label: "Default Recording Format", sublabel: "The toolbar remembers your last choice for each format.") {
                        Picker("", selection: $viewModel.recordingFormat) {
                            Text("MP4").tag(RecordingFormat.mp4)
                            Text("GIF").tag(RecordingFormat.gif)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 140)
                    }
                    Divider()
                        .background(Color.white.opacity(0.06))
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Export Quality")
                                .font(.system(size: 13))
                                .foregroundStyle(.primary)
                            Text("Sets the initial recording size. The recording toolbar remembers later choices.")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        Picker("", selection: $viewModel.exportQuality) {
                            Text("Maximum").tag(ExportQuality.maximum)
                            Text("Social").tag(ExportQuality.social)
                            Text("Web").tag(ExportQuality.web)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    SettingRow(
                        label: "Video Codec",
                        sublabel: "HEVC creates smaller files; H.264 is most compatible",
                        showDivider: true
                    ) {
                        Picker("", selection: $viewModel.videoExportCodec) {
                            ForEach(VideoCodec.allCases, id: \.self) { codec in
                                Text(verbatim: codec.displayName).tag(codec)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(width: 140)
                    }
                }
            }
        }
    }
}
