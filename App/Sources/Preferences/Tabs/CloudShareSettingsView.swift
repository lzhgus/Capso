// App/Sources/Preferences/Tabs/CloudShareSettingsView.swift
import SwiftUI
import SharedKit
import ShareKit

struct CloudShareSettingsView: View {
    private struct CloudShareConfigSnapshot: Equatable {
        let provider: ShareProvider
        let urlPrefix: String
        let bucket: String
        let accountID: String?
        let region: String?
        let endpoint: String?
        let pathPrefix: String?
    }

    @Bindable var viewModel: PreferencesViewModel
    @State private var showWizard = false
    @State private var testing = false
    @State private var testResult: TestResultAlert?
    @State private var showingAutoUploadConfirmation = false
    @State private var configGeneration: UInt64 = 0
    @State private var testRunID: UInt64 = 0

    private var configFingerprint: [String?] {
        [
            viewModel.cloudShareProvider,
            viewModel.cloudShareURLPrefix,
            viewModel.cloudShareBucket,
            viewModel.cloudShareAccountID,
            viewModel.cloudShareRegion,
            viewModel.cloudShareEndpoint,
            viewModel.cloudSharePathPrefix,
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Cloud Share")
                .font(.system(size: 20, weight: .bold))

            if viewModel.isOfflineModeActive {
                offlineNoticeBanner
            }

            if viewModel.isCloudShareConfigured {
                configuredView
            } else {
                notConfiguredView
            }
        }
        .sheet(isPresented: $showWizard) {
            CloudShareWizardView(viewModel: viewModel, onComplete: {
                configGeneration &+= 1
                testing = false
                showWizard = false
            })
        }
        .onChange(of: showWizard) { _, isPresented in
            if isPresented {
                configGeneration &+= 1
                testing = false
            }
        }
        .onChange(of: configFingerprint) { _, _ in
            configGeneration &+= 1
        }
        .onChange(of: viewModel.isOfflineModeActive) { _, isOffline in
            configGeneration &+= 1
            if isOffline {
                testing = false
            }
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
                viewModel.cloudShareAutoUploadEnabled = true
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

            SettingGroup(title: "Behavior") {
                SettingCard {
                    SettingRow(
                        label: "Automatically Upload New Captures",
                        sublabel: "Upload new screenshots and recordings, then copy the share link"
                    ) {
                        Toggle("", isOn: automaticUploadBinding)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(viewModel.isOfflineModeActive)
                    }
                    SettingRow(
                        label: "Copy Link When Upload Starts",
                        sublabel: "Paste the link right away; it works once the upload finishes",
                        showDivider: true
                    ) {
                        Toggle("", isOn: $viewModel.cloudShareCopyLinkWhenUploadStarts)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(viewModel.isOfflineModeActive)
                    }
                }
            }

            SettingGroup(title: "Actions") {
                SettingCard {
                    SettingRow(label: "Change Provider", sublabel: "Update storage provider or credentials") {
                        Button(String(localized: "Configure")) {
                            configGeneration &+= 1
                            testing = false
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

    private var currentProvider: ShareProvider? {
        guard let raw = viewModel.cloudShareProvider else { return nil }
        return ShareProvider(rawValue: raw)
    }

    private var automaticUploadBinding: Binding<Bool> {
        Binding(
            get: { viewModel.cloudShareAutoUploadEnabled },
            set: { enabled in
                if enabled {
                    showingAutoUploadConfirmation = true
                } else {
                    viewModel.cloudShareAutoUploadEnabled = false
                }
            }
        )
    }

    private func testConnection() async {
        guard !viewModel.isOfflineModeActive else {
            testResult = TestResultAlert(
                title: String(localized: "Test failed"),
                message: ShareError.offline.localizedSummary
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

        // Freeze the entire configuration and generation BEFORE awaiting Keychain
        // so concurrent wizard changes or resets cannot mix fields across providers
        // or surface stale results.
        let snapshot = CloudShareConfigSnapshot(
            provider: provider,
            urlPrefix: urlPrefix,
            bucket: bucket,
            accountID: viewModel.cloudShareAccountID,
            region: viewModel.cloudShareRegion,
            endpoint: viewModel.cloudShareEndpoint,
            pathPrefix: viewModel.cloudSharePathPrefix
        )
        let capturedGeneration = configGeneration
        testRunID &+= 1
        let currentRunID = testRunID

        testing = true
        let (accessKey, secretKey): (String, String) = await Task.detached(priority: .userInitiated) {
            let keychain = KeychainHelper(service: "com.awesomemacapps.capso.share.\(snapshot.provider.rawValue)")
            let access = (try? keychain.get(account: "accessKey")) ?? ""
            let secret = (try? keychain.get(account: "secretKey")) ?? ""
            return (access, secret)
        }.value

        guard configGeneration == capturedGeneration, !viewModel.isOfflineModeActive else {
            if testRunID == currentRunID {
                testing = false
            }
            return
        }

        guard !accessKey.isEmpty, !secretKey.isEmpty else {
            if testRunID == currentRunID {
                testing = false
            }
            testResult = TestResultAlert(
                title: String(localized: "Credentials missing"),
                message: String(localized: "Couldn't read the Access Key or Secret Access Key from Keychain. Re-run the wizard to re-enter them.")
            )
            return
        }
        var fields: [String: String] = [:]
        if let accountID = snapshot.accountID {
            fields["accountID"] = accountID
        }
        if let region = snapshot.region {
            fields["region"] = region
        }
        if let endpoint = snapshot.endpoint {
            fields["endpoint"] = endpoint
        }
        if let pathPrefix = snapshot.pathPrefix {
            fields["pathPrefix"] = pathPrefix
        }
        let result = await CloudShareTester.runTest(
            provider: snapshot.provider,
            urlPrefix: snapshot.urlPrefix,
            bucket: snapshot.bucket,
            fields: fields,
            accessKey: accessKey,
            secretKey: secretKey
        )

        guard configGeneration == capturedGeneration, !viewModel.isOfflineModeActive else {
            if testRunID == currentRunID {
                testing = false
            }
            return
        }
        if testRunID == currentRunID {
            testing = false
        }

        switch result {
        case .success(let dt):
            testResult = TestResultAlert(
                title: String(localized: "Connection works"),
                message: String(format: String(localized: "Round-trip in %.1fs · Test file uploaded and removed cleanly."), dt)
            )
        case .failure(let err):
            testResult = TestResultAlert(
                title: String(localized: "Test failed"),
                message: err.localizedSummary
            )
        }
    }

    private func resetConfig() {
        configGeneration &+= 1
        testing = false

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

        // 4. Sanity check (debug builds only). After all the above, the live
        //    ShareCoordinator MUST be nil; if not, refresh didn't propagate.
        #if DEBUG
        assert(appDelegate?.shareCoordinator == nil,
               "ShareCoordinator should be nil after reset")
        assert(appDelegate?.recordingCoordinator?.shareCoordinator == nil,
               "RecordingCoordinator.shareCoordinator should be nil after reset")
        #endif

        // 5. If Keychain delete failed for either entry, alert the user.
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
