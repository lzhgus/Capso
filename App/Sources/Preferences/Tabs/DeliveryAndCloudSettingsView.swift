// App/Sources/Preferences/Tabs/DeliveryAndCloudSettingsView.swift
import AppKit
import ShareKit
import SharedKit
import SwiftUI

struct DeliveryAndCloudSettingsView: View {
    private struct CloudShareConfigSnapshot: Equatable {
        let provider: ShareProvider
        let urlPrefix: String
        let bucket: String
        let accountID: String?
        let region: String?
        let endpoint: String?
        let pathPrefix: String?
    }

    private enum InlineTestStatus: Equatable {
        case success(String)
        case failure(title: String, detail: String)
    }

    @Environment(\.colorScheme) private var colorScheme
    @Bindable var viewModel: PreferencesViewModel
    @State private var showWizard = false
    @State private var testing = false
    @State private var inlineTestStatus: InlineTestStatus?
    @State private var showingAutoUploadConfirmation = false
    @State private var showingResetConfirmation = false
    @State private var configGeneration: UInt64 = 0
    @State private var testRunID: UInt64 = 0

    private var displayedPath: String {
        viewModel.exportLocation.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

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
            Text("Delivery & Cloud")
                .font(.system(size: 20, weight: .bold))

            // MARK: Quick Access

            SettingGroup(title: "Quick Access") {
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

                    SettingRow(
                        label: "Swipe Gestures",
                        sublabel: "Swipe a preview toward the screen edge to close it, or down to tuck it away",
                        showDivider: true
                    ) {
                        Toggle("", isOn: $viewModel.quickAccessSwipeGestures)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .accessibilityLabel(Text("Swipe Gestures"))
                    }

                    SettingRow(label: "Auto-Close Preview", sublabel: "Unsaved recordings stay open", showDivider: true) {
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

                    SettingRow(
                        label: "Close After Dragging",
                        sublabel: "Close the preview once it's dropped into another app",
                        showDivider: true
                    ) {
                        Toggle("", isOn: $viewModel.quickAccessCloseAfterDrag)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            // MARK: Save Location

            SettingGroup(title: "Save Location") {
                SettingCard {
                    SettingRow(label: "Export To") {
                        HStack(spacing: 8) {
                            Text(displayedPath)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 200, alignment: .trailing)
                            Button("Choose…") {
                                chooseExportLocation()
                            }
                            .controlSize(.small)
                        }
                    }
                    SettingRow(
                        label: "Monthly Screenshot Folders",
                        sublabel: "Save screenshots into yyyy-MM subfolders",
                        showDivider: true
                    ) {
                        Toggle("", isOn: $viewModel.screenshotMonthlyFolders)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            // MARK: Cloud Share

            SettingGroup(title: "Cloud Share") {
                VStack(alignment: .leading, spacing: 12) {
                    if viewModel.isOfflineModeActive {
                        offlineNoticeBanner
                    }

                    if viewModel.isCloudShareConfigured {
                        configuredCloudShareView
                    } else {
                        notConfiguredCloudShareCard
                        if let inlineTestStatus {
                            SettingCard {
                                inlineStatusBanner(inlineTestStatus, showTopDivider: false)
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showWizard) {
            CloudShareWizardView(viewModel: viewModel, onComplete: {
                configGeneration &+= 1
                testing = false
                inlineTestStatus = nil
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
            if viewModel.isCloudShareConfigured {
                inlineTestStatus = nil
            }
        }
        .onChange(of: viewModel.isOfflineModeActive) { _, isOffline in
            configGeneration &+= 1
            if isOffline {
                testing = false
                inlineTestStatus = nil
            }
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
        .alert(
            String(localized: "Reset Cloud Share Configuration?"),
            isPresented: $showingResetConfirmation
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Reset"), role: .destructive) {
                resetConfig()
            }
        } message: {
            Text(String(localized: "This removes your Cloud Share settings and deletes saved credentials for all providers from Keychain."))
        }
    }

    private func chooseExportLocation() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Select")
        SavePanelPresentation.presentOpenPanel(panel) { urls in
            guard let url = urls.first else { return }
            viewModel.setExportLocation(url)
        }
    }

    private var offlineNoticeBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(nsColor: .recoveryWarning))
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
        .background(Color(nsColor: .recoveryWarning).opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color(nsColor: .recoveryWarning).opacity(0.28), lineWidth: 0.5)
        )
    }

    private var notConfiguredCloudShareCard: some View {
        SettingCard {
            VStack(spacing: 12) {
                Image(systemName: "icloud")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                VStack(spacing: 4) {
                    Text(String(localized: "Cloud Share is not set up yet"))
                        .font(.system(size: 14, weight: .semibold))
                    Text(String(localized: "Connect your own cloud storage bucket to share captures with one click."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Button(String(localized: "Set up Cloud Share")) {
                    showWizard = true
                }
                .controlSize(.regular)
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isOfflineModeActive)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
    }

    private var configuredCloudShareView: some View {
        VStack(alignment: .leading, spacing: 12) {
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

            SettingCard {
                SettingRow(label: "Change Provider", sublabel: "Update storage provider or credentials") {
                    Button(String(localized: "Configure…")) {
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
                if let inlineTestStatus {
                    inlineStatusBanner(inlineTestStatus)
                }
                SettingRow(label: "Reset Configuration", sublabel: "Remove all Cloud Share credentials", showDivider: true) {
                    Button(String(localized: "Reset"), role: .destructive) {
                        showingResetConfirmation = true
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private func inlineStatusBanner(_ status: InlineTestStatus, showTopDivider: Bool = true) -> some View {
        VStack(spacing: 0) {
            if showTopDivider {
                Divider()
                    .background(PreferencesGlassPalette.forScheme(colorScheme).divider.color)
            }
            HStack(alignment: .top, spacing: 8) {
                switch status {
                case .success(let detail):
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.green)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Connection works"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text(detail)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                case .failure(let title, let detail):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Color(nsColor: .recoveryWarning))
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                        PreferencesBoundedErrorText(
                            text: detail,
                            maxHeight: CloudShareWizardLayout.errorDetailMaxHeight
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
                Button {
                    inlineTestStatus = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help("Dismiss status")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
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
            inlineTestStatus = .failure(
                title: String(localized: "Test failed"),
                detail: ShareError.offline.localizedSummary
            )
            return
        }
        guard
            let providerRaw = viewModel.cloudShareProvider,
            let provider = ShareProvider(rawValue: providerRaw),
            let urlPrefix = viewModel.cloudShareURLPrefix,
            let bucket = viewModel.cloudShareBucket
        else {
            inlineTestStatus = .failure(
                title: String(localized: "Not configured"),
                detail: String(localized: "Cloud Share isn't fully set up yet — re-run the wizard.")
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
        inlineTestStatus = nil
        let (accessKey, secretKey): (String, String) = await Task.detached(priority: .userInitiated) {
            let keychain = KeychainHelper(service: "com.awesomemacapps.capso.share.\(snapshot.provider.rawValue)")
            let access = ((try? keychain.get(account: "accessKey")) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let secret = ((try? keychain.get(account: "secretKey")) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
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
            inlineTestStatus = .failure(
                title: String(localized: "Credentials missing"),
                detail: String(localized: "Couldn't read the Access Key or Secret Access Key from Keychain. Re-run the wizard to re-enter them.")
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
            secretKey: secretKey,
            networkPolicy: viewModel.networkPolicy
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
            inlineTestStatus = .success(
                String(format: String(localized: "Round-trip in %.1fs · Test file uploaded and removed cleanly."), dt)
            )
        case .failure(let err):
            inlineTestStatus = .failure(
                title: String(localized: "Test failed"),
                detail: err.localizedSummary
            )
        }
    }

    private func resetConfig() {
        configGeneration &+= 1
        testing = false
        inlineTestStatus = nil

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

        // 5. If Keychain delete failed for either entry, show inline warning.
        if !keychainErrors.isEmpty {
            let list = keychainErrors.joined(separator: ", ")
            inlineTestStatus = .failure(
                title: String(localized: "Couldn't fully clear Keychain"),
                detail: String(format: String(localized: "Some credentials may still be in Keychain: %@.\n\nOpen 'Keychain Access.app' and search for 'com.awesomemacapps.capso.share' to remove them manually."), list)
            )
        }
    }
}
