import AgentKit
import AppKit
import SwiftUI

struct AgentSettingsView: View {
    @Bindable var viewModel: PreferencesViewModel
    let service: AgentService
    @AppStorage("agentHideCredentials") private var hideCredentials = true
    @AppStorage("agentAllowUploads") private var allowUploads = false
    @State private var approvals: [Approval] = []
    @State private var approvalFailed = false
    @Environment(\.controlActiveState) private var activity
    @State private var emptyHistory: (start: Date, hidden: Int)?
    var connections = AgentConnections(bundle: .main)

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("AI Agents").font(.system(size: 20, weight: .bold))
            access
            clients
            approved
            privacy
        }
        .controlSize(.small)
        .toggleStyle(.switch)
        .task { await reloadApprovals() }
        .onReceive(NotificationCenter.default.publisher(for: AgentService.approvalsChanged)) { _ in
            Task { await reloadApprovals() }
        }
    }

    private var access: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingCard {
                SettingRow(label: "Allow AI agents to use Capso",
                           sublabel: "Read screenshots and annotations, and capture windows open on the current desktop") {
                    Toggle("Allow AI agents to use Capso", isOn: Binding(
                        get: { service.runtime.enabled }, set: { service.setEnabled($0) }
                    )).labelsHidden()
                }
            }
            Text("Agents can only see screenshots taken after you turn this on. They may read the original before you save redactions. Content is sent to the agent’s service provider.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Each window recording needs your permission. Opening the recording in the editor ends the agent’s access.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Videos already shared can’t be recalled.")
                .fixedSize(horizontal: false, vertical: true)
            if let failure = service.runtime.failure {
                HStack {
                    VStack(alignment: .leading) {
                        Text("Can’t start the local connection. Check folder permissions and close any other copy of Capso.")
                        if !(failure is AgentFailure) { Text(verbatim: failure.localizedDescription) }
                    }
                    Button("Retry") { service.runtime.retry() }
                }
            }
            if !viewModel.historyEnabled {
                HStack {
                    Text("Agents need screenshot history, which is off.")
                    Button("Enable History") { viewModel.historyEnabled = true }
                }
            } else if service.runtime.enabled && service.runtime.failure == nil {
                VStack(alignment: .leading) {
                    if let info = emptyHistory {
                        Text("Enabled on \(info.start.formatted()). Earlier screenshots hidden: \(info.hidden). Take a new screenshot.")
                    }
                }
                .task(id: activity) {
                    guard activity == .key else { return }
                    emptyHistory = nil
                    let info = await service.emptyHistory()
                    if !Task.isCancelled { emptyHistory = info }
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private var clients: some View {
        SettingGroup(title: "Connections") {
            SettingCard {
                SettingRow(label: "Claude Code") { control(.claude, "Claude Code") }
                SettingRow(label: "Codex", showDivider: true) { control(.codex, "Codex") }
                SettingRow(label: "Grok Build (Cursor)", showDivider: true) {
                    control(.grok, "Grok Build (Cursor)")
                }
                SettingRow(label: "Other Clients", showDivider: true) {
                    CopyAgentText(title: "Copy Configuration", context: Text("Other Clients"),
                                  value: connections.configuration)
                }
            }
            .disabled(!connections.installed || !service.runtime.enabled || service.runtime.failure != nil)
            if !connections.installed {
                Text("Move Capso to Applications and reopen it before connecting.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private func control(_ client: AgentClient, _ name: String) -> some View {
        ClientControl(requestedClient: client, name: name, connections: connections,
                      enabled: service.runtime.enabled && service.runtime.failure == nil && connections.installed)
    }

    private var approved: some View {
        SettingGroup(title: "Approved Agents") {
            SettingCard {
                if approvals.isEmpty && !approvalFailed {
                    Text("No approved agents").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
                ForEach(approvals, id: \.signer) { approval in
                    if approval.signer != approvals.first?.signer { Divider() }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Group {
                                if approval.signer.knownClient != nil {
                                    Text(verbatim: approval.displayName)
                                } else {
                                    Text("\(approval.displayName) (self-reported)")
                                }
                            }.font(.system(size: 13))
                            TimelineView(.everyMinute) { _ in
                                let when = approval.lastUsed.formatted(.relative(presentation: .numeric))
                                Group {
                                    if let name = approval.signer.developerName {
                                        Text("Signer: \(name) · Used \(when)")
                                    } else {
                                        Text("Development signature: \(approval.signer.team) · Used \(when)")
                                    }
                                }
                                .font(.system(size: 11)).foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        Button("Remove") {
                            Task {
                                do {
                                    try await service.approvals.remove(approval.signer)
                                } catch { approvalFailed = true }
                            }
                        }
                        .accessibilityLabel(Text("Remove") + Text(verbatim: " " + approval.displayName))
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                }
                if approvalFailed {
                    HStack {
                        Text("Couldn’t update approved agents.")
                        Button("Retry") { Task { await reloadApprovals() } }
                    }.padding(14)
                }
            }
            Text("“Only This Session” ends when the agent disconnects. To revoke access now, turn off the switch above.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var privacy: some View {
        SettingGroup(title: "Privacy") {
            SettingCard {
                SettingRow(label: "Hide Credentials",
                           sublabel: "Try to hide credentials in images and text. Some may be missed.") {
                    Toggle("Hide Credentials", isOn: $hideCredentials).labelsHidden()
                }
                if CloudAccess.shared.isAvailable {
                    Divider()
                    SettingRow(label: "Allow Upload Requests",
                               sublabel: "Ask every time before sharing a screenshot or recording on Capso Cloud.") {
                        Toggle("Allow Upload Requests", isOn: $allowUploads).labelsHidden()
                    }
                }
            }
            Text("When enabled, Capso checks sample frames before sharing a video. It can miss credentials between samples.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reloadApprovals() async {
        do {
            approvals = try await service.approvals.approvals().sorted { $0.lastUsed > $1.lastUsed }
            approvalFailed = false
        } catch { approvalFailed = true }
    }
}

private struct ClientControl: View {
    let requestedClient: AgentClient
    @State private var grokClient: AgentClient = .grok
    private var client: AgentClient { requestedClient == .grok ? grokClient : requestedClient }
    let name: String
    let connections: AgentConnections
    let enabled: Bool
    @Environment(\.controlActiveState) private var activity
    @State private var status: ConnectionState?
    @State private var updating = false
    @State private var failure: LocalizedStringKey?
    @State private var refresh = 0

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if updating || (enabled && status == nil) {
                ProgressView().accessibilityLabel(Text(verbatim: name))
            } else if !enabled {
                Button("Connect") {}.disabled(true)
            } else {
                switch status {
                case .connected:
                    HStack {
                        if client != .cursor {
                            CopyAgentText(title: "Copy Command", context: Text(verbatim: name),
                                          value: connections.copyCommand(client))
                        }
                        Label {
                            Text("Connected")
                        } icon: {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    }
                case .custom:
                    Text("Custom settings were kept. Update the connection in the client.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(maxWidth: 220, alignment: .trailing).fixedSize(horizontal: false, vertical: true)
                default:
                    if status == .unknown { Text("Status unknown").foregroundStyle(.secondary) }
                    HStack {
                        if client != .cursor {
                            CopyAgentText(title: "Copy Command", context: Text(verbatim: name),
                                          value: connections.copyCommand(client))
                        }
                        connectButton
                    }
                    if client != .cursor {
                        Text("Opens Terminal to run a command.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .frame(maxWidth: 220, alignment: .trailing).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let failure {
                Text(failure).font(.system(size: 11)).foregroundStyle(.secondary)
                    .frame(maxWidth: 210, alignment: .trailing).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: name))
        .task(id: refresh) {
            guard enabled, !updating else { return }
            status = nil
            if requestedClient == .grok {
                grokClient = connections.grokClient { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil }
            }
            let result = await connections.status(client)
            if !Task.isCancelled && !updating { status = result }
        }
        .onChange(of: enabled) { _, _ in
            status = nil
            failure = nil
            refresh += 1
        }
        .onChange(of: activity) { _, state in
            if state == .key && enabled && !updating { refresh += 1 }
        }
    }

    private var connectButton: some View {
        let title: LocalizedStringKey = if case .reconnect = status { "Reconnect" } else { "Connect" }
        return Button(title) {
            guard let status else { return }
            failure = nil
            updating = true
            Task {
                do {
                    let url = try await connections.prepare(client, expected: status)
                    if client == .cursor {
                        guard NSWorkspace.shared.open(url) else { throw ConnectionError.failed }
                    } else {
                        do {
                            let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
                            _ = try await NSWorkspace.shared.open([url], withApplicationAt: terminal,
                                                                  configuration: .init())
                        } catch {
                            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                            throw error
                        }
                    }
                } catch ConnectionError.customConfiguration {
                    failure = "Custom settings were kept. Update the connection in the client."
                } catch { failure = "Couldn’t connect. Try again." }
                updating = false
                refresh += 1
            }
        }
        .accessibilityLabel(Text(title) + Text(verbatim: " " + name))
    }
}

private struct CopyAgentText: View {
    let title: LocalizedStringKey
    let context: Text
    let value: String?
    @State private var copied = false

    var body: some View {
        Button {
            guard let value else { return }
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(value, forType: .string)
        } label: {
            if copied { Image(systemName: "checkmark") }
            Text(title)
        }
        .accessibilityLabel(Text(title) + Text(verbatim: " ") + context)
        .disabled(value == nil)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}
