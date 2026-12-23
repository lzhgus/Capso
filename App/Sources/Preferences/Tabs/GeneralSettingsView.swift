// App/Sources/Preferences/Tabs/GeneralSettingsView.swift
import SwiftUI
import LaunchAtLogin
import AppKit
import KeyboardShortcuts
import SharedKit

struct GeneralSettingsView: View {
    @Environment(InterfaceLanguage.self) private var interfaceLanguage
    @Bindable var viewModel: PreferencesViewModel
    let updateManager: UpdateManager?
    @State private var showHideMenuBarConfirmation = false
    @State private var showingAutomationURLs = false
    @State private var showingMenuBarItems = false

    private var menuBarToggleBinding: Binding<Bool> {
        Binding(
            get: { viewModel.showMenuBarIcon },
            set: { newValue in
                if newValue {
                    viewModel.showMenuBarIcon = true
                } else {
                    showHideMenuBarConfirmation = true
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("General")
                .font(.system(size: 20, weight: .bold))

            SettingGroup(title: "Language") {
                SettingCard {
                    SettingRow(label: "Interface Language") {
                        Picker("", selection: Binding(
                            get: { interfaceLanguage.selection },
                            set: { interfaceLanguage.select($0) }
                        )) {
                            Text("System Default").tag(nil as String?)
                            ForEach(InterfaceLanguage.options, id: \.code) { language in
                                Text(verbatim: language.name).tag(language.code)
                            }
                        }
                        .frame(width: 220, alignment: .trailing)
                    }
                    if interfaceLanguage.requiresRelaunch {
                        relaunchBanner
                    }
                }
            }

            SettingGroup(title: "Startup") {
                SettingCard {
                    SettingRow(label: "Launch at Login", sublabel: "Start Capso when you log in") {
                        LaunchAtLogin.Toggle { Text("") }
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Show Menu Bar Icon", sublabel: "Hide for a minimalist menu bar — shortcuts still work", showDivider: true) {
                        Toggle("", isOn: menuBarToggleBinding)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Menu Bar Icon Click") {
                SettingCard {
                    SettingRow(label: "Left Click", sublabel: "What a click on the menu bar icon does") {
                        MenuBarClickActionPicker(selection: $viewModel.menuBarLeftClickAction)
                    }
                    SettingRow(
                        label: "Right Click",
                        sublabel: "Also applies to Control-click. Option-click always shows the menu.",
                        showDivider: true
                    ) {
                        MenuBarClickActionPicker(selection: $viewModel.menuBarRightClickAction)
                    }
                    SettingRow(label: "Menu Bar Items", showDivider: true) {
                        Button("Customize…") {
                            showingMenuBarItems = true
                        }
                        .controlSize(.small)
                    }
                }
                .disabled(!viewModel.showMenuBarIcon)
            }

            SettingGroup(title: "Automation") {
                SettingCard {
                    SettingRow(
                        label: "Automation URLs",
                        sublabel: "Allow Alfred, Raycast, Shortcuts, and other apps to trigger captures"
                    ) {
                        Toggle("", isOn: $viewModel.automationURLsEnabled)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(
                        label: "Supported URLs",
                        sublabel: "View all commands for Raycast, Alfred, and Shortcuts",
                        showDivider: true
                    ) {
                        Button("View Commands…") {
                            showingAutomationURLs = true
                        }
                        .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Sound") {
                SettingCard {
                    SettingRow(label: "Shutter Sound", sublabel: "Play sound after capture") {
                        Toggle("", isOn: $viewModel.playShutterSound)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Privacy") {
                SettingCard {
                    SettingRow(
                        label: "Offline Mode",
                        sublabel: viewModel.isOfflineModeManaged
                            ? "Managed by your organization"
                            : "Disable update checks, Cloud Share, and online translation"
                    ) {
                        Toggle("", isOn: $viewModel.offlineMode)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(viewModel.isOfflineModeManaged)
                    }
                    if viewModel.offlineModeRequiresRelaunch {
                        relaunchBanner
                    }
                }
            }

            if let updateManager {
                UpdatesSettingsSection(updateManager: updateManager)
            }

            SettingGroup(title: "History") {
                SettingCard {
                    SettingRow(label: "Save to History", sublabel: "Automatically save all captures") {
                        Toggle("", isOn: $viewModel.historyEnabled)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Keep History", sublabel: "Auto-delete older captures", showDivider: true) {
                        Picker("", selection: $viewModel.historyRetention) {
                            Text("1 Week").tag("oneWeek")
                            Text("2 Weeks").tag("twoWeeks")
                            Text("1 Month").tag("oneMonth")
                            Text("Unlimited").tag("unlimited")
                        }
                        .frame(width: 130)
                    }
                }
            }

            SettingGroup(title: "Diagnostics") {
                SettingCard {
                    SettingRow(label: "Diagnostic Logging", sublabel: "Write local troubleshooting logs when enabled") {
                        Toggle("", isOn: $viewModel.diagnosticLoggingEnabled)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Diagnostic Logs", sublabel: "Open Capso's local log folder", showDivider: true) {
                        ExternalLinkButton(title: "Open", icon: "folder") {
                            openDiagnosticLogs()
                        }
                    }
                    SettingRow(label: "Crash Reports", sublabel: "Open macOS DiagnosticReports", showDivider: true) {
                        ExternalLinkButton(title: "Open", icon: "doc.text.magnifyingglass") {
                            openCrashReports()
                        }
                    }
                }
            }

            SettingGroup(title: "About") {
                SettingCard {
                    SettingRow(label: "Version") {
                        Text(viewModel.appVersion)
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .fontDesign(.monospaced)
                    }
                    SettingRow(label: "Report a Bug", sublabel: "Found something broken?", showDivider: true) {
                        ExternalLinkButton(title: "Report", icon: "ladybug") {
                            openURL("https://github.com/lzhgus/Capso/issues/new?template=bug_report.yml&labels=bug")
                        }
                    }
                    SettingRow(label: "Request a Feature", sublabel: "Have an idea?", showDivider: true) {
                        ExternalLinkButton(title: "Request", icon: "lightbulb") {
                            openURL("https://github.com/lzhgus/Capso/issues/new?template=feature_request.yml&labels=enhancement")
                        }
                    }
                    SettingRow(label: "Source Code", sublabel: "View on GitHub", showDivider: true) {
                        ExternalLinkButton(title: "Open", icon: "chevron.left.forwardslash.chevron.right") {
                            openURL("https://github.com/lzhgus/Capso")
                        }
                    }
                    SettingRow(label: "Follow on X", sublabel: "Updates from @lzhgus", showDivider: true) {
                        ExternalLinkButton(title: "Follow", icon: "at") {
                            openURL("https://x.com/lzhgus")
                        }
                    }
                }
            }

            MoreAppsSection()
        }
        .sheet(isPresented: $showingAutomationURLs) {
            AutomationURLsSheetView(isPresented: $showingAutomationURLs)
        }
        .sheet(isPresented: $showingMenuBarItems) {
            MenuBarItemsSheetView(isPresented: $showingMenuBarItems)
        }
        .alert("Hide menu bar icon?", isPresented: $showHideMenuBarConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Hide Icon", role: .destructive) {
                viewModel.showMenuBarIcon = false
            }
        } message: {
            Text(hideMenuBarMessage)
        }
    }

    @ViewBuilder
    private var relaunchBanner: some View {
        Divider()
            .background(Color.white.opacity(0.06))
        HStack(spacing: 10) {
            Image(systemName: "arrow.clockwise.circle")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Text("Restart Capso for this change to take effect")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Button("Relaunch") {
                AppDelegate.shared?.relaunchApplication()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var hideMenuBarMessage: String {
        let captureArea = shortcutDescription(for: .captureArea) ?? String(localized: "not set")
        let recordScreen = shortcutDescription(for: .recordScreen) ?? String(localized: "not set")
        let history = shortcutDescription(for: .screenshotHistory) ?? String(localized: "not set")
        return String(
            format: String(localized: "Capso will keep running, and your global shortcuts still work:\n\n• Capture Area: %@\n• Record Screen: %@\n• Screenshot History: %@\n\nTo open Preferences again, launch Capso from Spotlight, Launchpad, or Finder — even while it's still running."),
            captureArea, recordScreen, history
        )
    }

    private func shortcutDescription(for name: KeyboardShortcuts.Name) -> String? {
        guard let shortcut = KeyboardShortcuts.getShortcut(for: name) else { return nil }
        return shortcut.description
    }

    private func openURL(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }

    private func openDiagnosticLogs() {
        let logFileURL = DiagnosticLogger.prepareLogFile()
        NSWorkspace.shared.activateFileViewerSelecting([logFileURL])
    }

    private func openCrashReports() {
        let directory = DiagnosticLogger.diagnosticReportDirectories.first!
        NSWorkspace.shared.open(directory)
    }
}

private struct MenuBarClickActionPicker: View {
    @Binding var selection: MenuBarClickAction

    var body: some View {
        Picker("", selection: $selection) {
            Text(MenuBarClickAction.showMenu.localizedTitle).tag(MenuBarClickAction.showMenu)
            Divider()
            ForEach(MenuBarClickAction.allCases.filter { $0 != .showMenu }, id: \.self) { action in
                Text(action.localizedTitle).tag(action)
            }
        }
        .frame(width: 220)
    }
}

struct ExternalLinkButton: View {
    let title: LocalizedStringKey
    let icon: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                Text(title)
                    .font(.system(size: 12))
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(0.6)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .preferencesGlassActionBackground(isHovered: isHovered)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .onHover { isHovered = $0 }
    }
}
