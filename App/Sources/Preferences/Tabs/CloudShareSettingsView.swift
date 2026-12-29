// App/Sources/Preferences/Tabs/CloudShareSettingsView.swift
import AccountKit
import SwiftUI
import SharedKit
import ShareKit

struct CloudShareSettingsView: View {
    @Environment(\.settingsSearchTarget) private var target
    @Bindable var viewModel: PreferencesViewModel
    var access = CloudAccess.shared
    @State private var showWizard = false
    @State private var testing = false
    @State private var testResult: TestResultAlert?
    @State private var showingAutoUploadConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Cloud Share")
                .font(.system(size: 20, weight: .bold))
                .background {
                    if target?.tab == .cloudShare {
                        SettingHighlight().padding(-4)
                    }
                }

            if viewModel.isOfflineModeActive {
                offlineNoticeBanner
            }

            if access.isAvailable {
                CloudDestinationPicker(selected: access.selected) { value in
                    access.select(value)
                    AppDelegate.shared?.refreshShareCoordinator()
                }
            }

            if access.selected {
                if !viewModel.isOfflineModeActive && !viewModel.offlineMode {
                    CloudUploadStatus(access: access)
                }
                behavior
            } else if viewModel.isCloudShareConfigured {
                configuredView
            } else {
                notConfiguredView
            }
        }
        .sheet(isPresented: $showWizard) {
            CloudShareWizardView(viewModel: viewModel, onComplete: {
                showWizard = false
            })
        }
        .alert(item: $testResult) { result in
            Alert(
                title: Text(result.title),
                message: Text(result.message),
                dismissButton: .default(Text(String(localized: "OK")))
            )
        }
        .alert(
            String(localized: "Enable Automatic Uploads?"),
            isPresented: $showingAutoUploadConfirmation
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Enable")) {
                setAutomatic(true)
            }
        } message: {
            Text(String(localized: "Every new screenshot and recording will be uploaded to your configured storage. Each successful share link will replace the current clipboard contents."))
        }
    }

    private var offlineNoticeBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("Cloud Share is disabled in Offline Mode.")
                    .font(.system(size: 13, weight: .medium))
                Text("Your saved configuration is kept and will work again once Offline Mode is turned off.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.5)
        )
    }

    private var notConfiguredView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "icloud")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(String(localized: "Cloud Share is not set up yet"))
                .font(.headline)
            Text(String(localized: "Connect your own cloud storage bucket to share captures with one click."))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(String(localized: "Set up Cloud Share")) {
                showWizard = true
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.isOfflineModeActive)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var configuredView: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingGroup(title: "Status") {
                SettingCard {
                    SettingRow(label: "Provider") {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.system(size: 12))
                            Text(currentProvider?.displayName ?? viewModel.cloudShareProvider ?? "—")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                    SettingRow(label: "Public URL Prefix", showDivider: true) {
                        Text(viewModel.cloudShareURLPrefix ?? "—")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    SettingRow(label: "Bucket", showDivider: true) {
                        Text(viewModel.cloudShareBucket ?? "—")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    if let region = viewModel.cloudShareRegion, !region.isEmpty {
                        SettingRow(label: "Region / Endpoint", showDivider: true) {
                            Text(region)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    if let pathPrefix = viewModel.cloudSharePathPrefix, !pathPrefix.isEmpty {
                        SettingRow(label: "Path Prefix", showDivider: true) {
                            Text(pathPrefix)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            behavior

            SettingGroup(title: "Actions") {
                SettingCard {
                    SettingRow(label: "Change Provider", sublabel: "Update storage provider or credentials") {
                        Button(String(localized: "Configure")) {
                            showWizard = true
                        }
                        .controlSize(.small)
                        .disabled(viewModel.isOfflineModeActive)
                    }
                    SettingRow(label: "Test Connection", sublabel: "Verify the bucket is reachable", showDivider: true) {
                        Button {
                            Task { await testConnection() }
                        } label: {
                            HStack(spacing: 4) {
                                if testing {
                                    ProgressView()
                                        .controlSize(.small)
                                        .scaleEffect(0.7)
                                }
                                Text(testing ? String(localized: "Testing…") : String(localized: "Test"))
                            }
                        }
                        .controlSize(.small)
                        .disabled(testing || viewModel.isOfflineModeActive)
                    }
                    SettingRow(label: "Reset Configuration", sublabel: "Remove all Cloud Share credentials", showDivider: true) {
                        Button(String(localized: "Reset"), role: .destructive) {
                            resetConfig()
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var behavior: some View {
        CloudUploadBehavior(automatic: automaticUploadBinding, early: $viewModel.cloudShareCopyLinkWhenUploadStarts,
                            offline: viewModel.isOfflineModeActive)
    }

    private var currentProvider: ShareProvider? {
        guard let raw = viewModel.cloudShareProvider else { return nil }
        return ShareProvider(rawValue: raw)
    }

    private func setAutomatic(_ enabled: Bool) {
        if access.selected { access.automatic = enabled }
        else { viewModel.cloudShareAutoUploadEnabled = enabled }
    }

    private var automaticUploadBinding: Binding<Bool> {
        Binding(
            get: { access.selected ? access.automatic : viewModel.cloudShareAutoUploadEnabled },
            set: { enabled in
                if enabled {
                    showingAutoUploadConfirmation = true
                } else {
                    setAutomatic(false)
                }
            }
        )
    }

    private func testConnection() async {
        guard !viewModel.isOfflineModeActive else {
            testResult = TestResultAlert(
                title: String(localized: "Test failed"),
                message: humanize(.offline)
            )
            return
        }
        guard
            let providerRaw = viewModel.cloudShareProvider,
            let provider = ShareProvider(rawValue: providerRaw),
            let urlPrefix = viewModel.cloudShareURLPrefix,
            let bucket = viewModel.cloudShareBucket
        else {
            testResult = TestResultAlert(
                title: String(localized: "Not configured"),
                message: String(localized: "Cloud Share isn't fully set up yet — re-run the wizard.")
            )
            return
        }

        let keychain = KeychainHelper(service: "com.awesomemacapps.capso.share.\(provider.rawValue)")
        let accessKey = (try? keychain.get(account: "accessKey")) ?? ""
        let secretKey = (try? keychain.get(account: "secretKey")) ?? ""

        guard !accessKey.isEmpty, !secretKey.isEmpty else {
            testResult = TestResultAlert(
                title: String(localized: "Credentials missing"),
                message: String(localized: "Couldn't read the Access Key or Secret Access Key from Keychain. Re-run the wizard to re-enter them.")
            )
            return
        }

        testing = true
        var fields: [String: String] = [:]
        if let accountID = viewModel.cloudShareAccountID {
            fields["accountID"] = accountID
        }
        if let region = viewModel.cloudShareRegion {
            fields["region"] = region
        }
        if let endpoint = viewModel.cloudShareEndpoint {
            fields["endpoint"] = endpoint
        }
        if let pathPrefix = viewModel.cloudSharePathPrefix {
            fields["pathPrefix"] = pathPrefix
        }
        let result = await CloudShareTester.runTest(
            provider: provider,
            urlPrefix: urlPrefix,
            bucket: bucket,
            fields: fields,
            accessKey: accessKey,
            secretKey: secretKey
        )
        testing = false

        switch result {
        case .success(let dt):
            testResult = TestResultAlert(
                title: String(localized: "Connection works"),
                message: String(format: String(localized: "Round-trip in %.1fs · Test file uploaded and removed cleanly."), dt)
            )
        case .failure(let err):
            testResult = TestResultAlert(
                title: String(localized: "Test failed"),
                message: humanize(err)
            )
        }
    }

    private func humanize(_ err: ShareError) -> String {
        switch err {
        case .notConfigured:
            return String(localized: "Configuration is incomplete. Re-run the wizard.")
        case .invalidCredentials:
            return String(localized: "The storage provider rejected the credentials. Verify the access key, secret, and bucket permissions.")
        case .invalidURLPrefix(let reason):
            return String(format: String(localized: "Invalid public URL prefix: %@"), reason)
        case .network(let underlying):
            return String(format: String(localized: "Network error: %@"), underlying)
        case .quotaExceeded:
            return String(localized: "Storage quota exceeded — free up space in your provider dashboard.")
        case .publicAccessUnreachable:
            return String(localized: "Upload worked, but the file isn't publicly reachable. Enable public access or use a public custom domain.")
        case .offline:
            return String(localized: "Cloud Share is disabled in Offline Mode.")
        case .unknown(let s):
            return s
        }
    }

    private func resetConfig() {
        // 1. Clear AppSettings via viewModel for proper @Observable mutations.
        viewModel.cloudShareAutoUploadEnabled = false
        viewModel.cloudShareProvider = nil
        viewModel.cloudShareURLPrefix = nil
        viewModel.cloudShareAccountID = nil
        viewModel.cloudShareRegion = nil
        viewModel.cloudShareEndpoint = nil
        viewModel.cloudSharePathPrefix = nil
        viewModel.cloudShareBucket = nil

        // 2. Delete Keychain entries — surface failures instead of silently swallowing.
        var keychainErrors: [String] = []
        for provider in ShareProvider.allCases {
            let keychain = KeychainHelper(service: "com.awesomemacapps.capso.share.\(provider.rawValue)")
            do {
                try keychain.delete(account: "accessKey")
            } catch {
                keychainErrors.append("\(provider.displayName) Access Key (\(error.localizedDescription))")
            }
            do {
                try keychain.delete(account: "secretKey")
            } catch {
                keychainErrors.append("\(provider.displayName) Secret Access Key (\(error.localizedDescription))")
            }
        }

        // 3. Tear down the live coordinator so subsequent shares fail closed.
        // Use AppDelegate.shared (NSApp.delegate cast fails under SwiftUI adaptor).
        let appDelegate = AppDelegate.shared
        appDelegate?.refreshShareCoordinator()

        // 4. Force the History UI to re-render so the upload button on each row
        //    re-evaluates `coordinator.shareCoordinator != nil` (now false).
        appDelegate?.historyCoordinator?.loadEntries()

        // 5. Sanity check (debug builds only). After all the above, the live
        //    ShareCoordinator MUST be nil; if not, refresh didn't propagate.
        #if DEBUG
        assert(appDelegate?.shareCoordinator == nil,
               "ShareCoordinator should be nil after reset")
        assert(appDelegate?.historyCoordinator?.shareCoordinator == nil,
               "HistoryCoordinator.shareCoordinator should be nil after reset")
        #endif

        // 6. If Keychain delete failed for either entry, alert the user.
        if !keychainErrors.isEmpty {
            let list = keychainErrors.joined(separator: ", ")
            testResult = TestResultAlert(
                title: String(localized: "Couldn't fully clear Keychain"),
                message: String(format: String(localized: "Some credentials may still be in Keychain: %@.\n\nOpen 'Keychain Access.app' and search for 'com.awesomemacapps.capso.share' to remove them manually."), list)
            )
        }
    }
}

// Alert wrapper — `Identifiable` lets `.alert(item:)` re-trigger when a new
// result lands (binding-by-Bool would skip the second presentation if the
// user cancels then re-tests too quickly).
struct TestResultAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct CloudDestinationPicker: View {
    let selected: Bool
    let select: (Bool) -> Void

    var body: some View {
        SettingGroup(title: "Upload To") {
            SettingCard {
                choice(true, title: "Capso Cloud", detail: "Nothing to set up. Links are ready to share.")
                Divider()
                choice(false, title: "Your own storage", detail: "Cloudflare R2, Amazon S3, and others")
            }
        }
    }

    private func choice(_ cloud: Bool, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        Button { select(cloud) } label: {
            HStack(spacing: 12) {
                Image(systemName: cloud == selected ? "record.circle.fill" : "circle")
                    .foregroundStyle(cloud == selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13))
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(cloud == selected ? .isSelected : [])
    }
}

struct CloudUploadStatus: View {
    let access: CloudAccess
    @State private var checked = false

    var body: some View {
        let account = access.openedAccount
        // A previous visit may have cached an inactive subscription. Wait for this visit's check.
        status(checked ? account?.uploadAvailability ?? .unavailable : .checking)
            .task {
                guard access.selected else { return }
                await access.refreshAccountPage()?.value
                if !Task.isCancelled { checked = true }
            }
            .onChange(of: account?.status) { _, status in access.notices.statusChanged(status) }
    }

    @ViewBuilder
    private func status(_ availability: CloudAccount.UploadAvailability) -> some View {
        switch availability {
        case .active:
            EmptyView()
        case .checking, .unavailable:
            SettingGroup(title: "Capso Cloud") {
                SettingCard {
                    HStack(spacing: 10) {
                        if availability == .checking {
                            ProgressView().controlSize(.small)
                            Text("Checking your account…")
                            Spacer()
                        } else {
                            Text("Status unknown")
                            Spacer()
                            Button("Try Again") { Task { await access.openPage()?.refreshStatus(waitForDevices: false) } }
                                .controlSize(.small)
                        }
                    }
                    .font(.system(size: 13))
                    .padding(.horizontal, 14).padding(.vertical, 10)
                }
            }
        case .inactive, .signedOut:
            let signedIn = availability == .inactive
            SettingGroup(title: "Capso Cloud") {
                SettingCard {
                    HStack(spacing: 10) {
                        Circle().fill(.orange).frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(signedIn ? "Subscribe to upload" : "Sign in to upload").font(.system(size: 13))
                            Text("Your captures stay on this Mac until you do.").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            NotificationCenter.default.post(name: .preferencesSwitchTab, object: PreferencesTab.cloud)
                        } label: {
                            Text(signedIn ? "Subscribe…" : "Sign In…")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                }
                if signedIn { CloudPolicyLinks() }
            }
        }
    }
}

struct CloudUploadBehavior: View {
    @Binding var automatic: Bool
    @Binding var early: Bool
    var offline: Bool

    var body: some View {
        SettingGroup(title: "Behavior") {
            SettingCard {
                SettingRow(
                    label: "Automatically Upload New Captures",
                    sublabel: "Upload new screenshots and recordings, then copy the share link"
                ) {
                    Toggle("", isOn: $automatic)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(offline)
                }
                SettingRow(
                    label: "Copy Link When Upload Starts",
                    sublabel: "Paste the link right away; it works once the upload finishes",
                    showDivider: true
                ) {
                    Toggle("", isOn: $early)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(offline)
                }
            }
        }
    }
}
