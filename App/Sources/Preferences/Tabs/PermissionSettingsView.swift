import AppKit
import SwiftUI
import SharedKit

struct PermissionSettingsView: View {
    @Bindable var viewModel: PreferencesViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("Permissions")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                Button(action: refresh) {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            }

            SettingGroup(title: "Privacy & Security") {
                SettingCard {
                    permissionRow(
                        kind: .screenRecording,
                        title: "Screen Recording",
                        subtitle: "Required for screenshots and recording",
                        status: viewModel.permissionStatus(for: .screenRecording)
                    )
                    permissionRow(
                        kind: .accessibility,
                        title: "Accessibility",
                        subtitle: "Required for selected text translation",
                        status: viewModel.permissionStatus(for: .accessibility),
                        showDivider: true
                    )
                    permissionRow(
                        kind: .inputMonitoring,
                        title: "Input Monitoring",
                        subtitle: "Required to show key presses while recording",
                        status: viewModel.permissionStatus(for: .inputMonitoring),
                        showDivider: true
                    )
                    permissionRow(
                        kind: .camera,
                        title: "Camera",
                        subtitle: "Required for camera overlay",
                        status: viewModel.permissionStatus(for: .camera),
                        showDivider: true
                    )
                    permissionRow(
                        kind: .microphone,
                        title: "Microphone",
                        subtitle: "Required for microphone recording",
                        status: viewModel.permissionStatus(for: .microphone),
                        showDivider: true
                    )
                    permissionRow(
                        kind: .speechRecognition,
                        title: "Speech Recognition",
                        subtitle: "Required for on-device subtitle transcription",
                        status: viewModel.permissionStatus(for: .speechRecognition),
                        showDivider: true
                    )
                }
            }
        }
        .task {
            await viewModel.refreshPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func permissionRow(
        kind: PermissionKind,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
        status: PermissionAuthorizationStatus,
        showDivider: Bool = false
    ) -> some View {
        let isGranted = status.isGranted
        let action = kind.primaryAction(for: status)
        return SettingRow(label: title, sublabel: subtitle, showDivider: showDivider) {
            HStack(spacing: 10) {
                statusBadge(isGranted)
                Button(action: {
                    if isGranted {
                        viewModel.openPermissionSettings(kind)
                    } else {
                        request(kind)
                    }
                }) {
                    Label(Self.actionTitle(for: kind, status: status), systemImage: Self.actionIcon(for: kind, status: status))
                }
                .controlSize(.small)
                .help(action == .openSettings ? "Open System Settings" : "Request or manage access in System Settings")
            }
        }
    }

    private func statusBadge(_ isGranted: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(isGranted ? Color.green : Color(nsColor: .recoveryWarning))
                .frame(width: 7, height: 7)
            Text(isGranted ? "Allowed" : "Needs Access")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isGranted ? .secondary : .primary)
        }
        .frame(width: 96, alignment: .leading)
    }

    static func actionTitle(for kind: PermissionKind, status: PermissionAuthorizationStatus) -> LocalizedStringKey {
        switch kind.primaryAction(for: status) {
        case .request:
            return "Request"
        case .openSettings:
            return "Open Settings"
        }
    }

    static func actionIcon(for kind: PermissionKind, status: PermissionAuthorizationStatus) -> String {
        switch kind.primaryAction(for: status) {
        case .request:
            return "hand.tap"
        case .openSettings:
            return "gearshape"
        }
    }

    private func request(_ kind: PermissionKind) {
        Task { await viewModel.requestPermission(kind) }
    }

    private func refresh() {
        Task { await viewModel.refreshPermissions() }
    }
}
