// App/Sources/Preferences/Tabs/QuickAccessSettingsView.swift
import SwiftUI
import SharedKit

struct QuickAccessSettingsView: View {
    @Bindable var viewModel: PreferencesViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Quick Access")
                .font(.system(size: 20, weight: .bold))

            SettingGroup(title: "Position") {
                SettingCard {
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Preview Position")
                                .font(.system(size: 13))
                                .foregroundStyle(.primary)
                            Text("Applies to screenshot and recording previews")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        Picker("", selection: $viewModel.quickAccessPosition) {
                            Text("↙ Bottom Left").tag(QuickAccessPosition.bottomLeft)
                            Text("◎ Center").tag(QuickAccessPosition.centerScreen)
                            Text("↘ Bottom Right").tag(QuickAccessPosition.bottomRight)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    SettingRow(label: "Card size", showDivider: true) {
                        Picker("Card size", selection: $viewModel.quickAccessCardSize) {
                            Text("Small").tag(QuickAccessCardSize.small)
                            Text("Default").tag(QuickAccessCardSize.default)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }

                    SettingRow(label: "Follow Pointer Across Displays", showDivider: true) {
                        Toggle("", isOn: $viewModel.quickAccessFollowsPointer)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .accessibilityLabel(Text("Follow Pointer Across Displays"))
                    }
                }
            }

            SettingGroup(title: "Trackpad") {
                SettingCard {
                    SettingRow(label: "Swipe Gestures", sublabel: "Swipe a preview toward the screen edge to close it, or down to tuck it away") {
                        Toggle("", isOn: $viewModel.quickAccessSwipeGestures)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .accessibilityLabel(Text("Swipe Gestures"))
                    }
                }
            }

            SettingGroup(title: "Screenshot Previews") {
                SettingCard {
                    SettingRow(label: "Auto-Close Preview", sublabel: "Unsaved recordings stay open") {
                        Toggle("", isOn: $viewModel.quickAccessAutoClose)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Close After", showDivider: true) {
                        Picker("", selection: $viewModel.quickAccessAutoCloseInterval) {
                            Text("5s").tag(5)
                            Text("10s").tag(10)
                            Text("15s").tag(15)
                            Text("30s").tag(30)
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                        .disabled(!viewModel.quickAccessAutoClose)
                    }
                    SettingRow(label: "Close After Dragging", sublabel: "Close the preview once it's dropped into another app", showDivider: true) {
                        Toggle("", isOn: $viewModel.quickAccessCloseAfterDrag)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }
        }
    }


}
