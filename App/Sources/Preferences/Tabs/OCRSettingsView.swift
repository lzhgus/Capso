// App/Sources/Preferences/Tabs/OCRSettingsView.swift
import SwiftUI
import SharedKit
import TranslationKit

struct TextAndTranslationSettingsView: View {
    static func canSaveAPIKey(
        draft: String,
        saved: String,
        isLoading: Bool,
        isOffline: Bool
    ) -> Bool {
        guard !isLoading, !isOffline else { return false }
        let trimmedDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSaved = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedDraft != trimmedSaved else { return false }
        return !trimmedDraft.isEmpty || !trimmedSaved.isEmpty
    }

    static func testConfiguration(
        draftAPIKey: String,
        endpoint: String,
        model: String
    ) -> TranslationProviderConfiguration {
        TranslationProviderConfiguration(
            apiKey: draftAPIKey.trimmingCharacters(in: .whitespacesAndNewlines),
            endpoint: endpoint,
            model: model
        )
    }

    @Bindable var viewModel: PreferencesViewModel
    @State private var translationLanguages: [(code: String, name: String)] = LanguagePreference.sortedLanguages()
    @State private var providerAPIKey: String = ""
    @State private var savedProviderAPIKey: String = ""
    @State private var apiKeyLoadTask: Task<Void, Never>?
    @State private var isLoadingAPIKey = false
    @State private var hasEditedAPIKey = false
    @State private var providerStatusMessage: LocalizedStringKey?
    @State private var isTestingProvider = false
    @State private var providerTestGeneration: UInt64 = 0

    private var canSaveAPIKey: Bool {
        Self.canSaveAPIKey(
            draft: providerAPIKey,
            saved: savedProviderAPIKey,
            isLoading: isLoadingAPIKey,
            isOffline: viewModel.isOfflineModeActive
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Text & Translation")
                .font(.system(size: 20, weight: .bold))

            SettingGroup(title: "Text Recognition") {
                SettingCard {
                    SettingRow(label: "Keep Line Breaks", sublabel: "Preserve original line structure") {
                        Toggle("", isOn: $viewModel.ocrKeepLineBreaks)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(
                        label: "Detect Links",
                        sublabel: "Show links from text and QR codes below the editor",
                        showDivider: true
                    ) {
                        Toggle("", isOn: $viewModel.ocrDetectLinks)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Translation") {
                SettingCard {
                    SettingRow(label: "Target Language", sublabel: "Language to translate text into") {
                        Picker("", selection: $viewModel.translationTargetLanguage) {
                            ForEach(translationLanguages, id: \.code) { lang in
                                Text(lang.name).tag(lang.code)
                            }
                        }
                        .frame(width: 180)
                        .onChange(of: viewModel.translationTargetLanguage) { _, _ in
                            providerTestGeneration &+= 1
                            isTestingProvider = false
                            providerStatusMessage = nil
                        }
                    }
                    SettingRow(
                        label: "Provider",
                        sublabel: viewModel.isOfflineModeActive
                            ? LocalizedStringKey("On-device Apple Translation only in Offline Mode")
                            : LocalizedStringKey(TranslationConnection(
                                viewModel.translationProvider, endpoint: viewModel.translationProviderEndpoint
                            ).summary),
                        showDivider: true
                    ) {
                        Picker(
                            "",
                            selection: viewModel.isOfflineModeActive
                                ? .constant(TranslationProviderKind.apple)
                                : $viewModel.translationProvider
                        ) {
                            ForEach(TranslationProviderKind.allCases, id: \.rawValue) { provider in
                                Text(provider.captureDisplayName).tag(provider)
                            }
                        }
                        .frame(width: 180)
                        .disabled(viewModel.isOfflineModeActive)
                        .onChange(of: viewModel.translationProvider) { _, _ in
                            providerTestGeneration &+= 1
                            isTestingProvider = false
                            loadProviderAPIKey()
                        }
                        .onChange(of: viewModel.isOfflineModeActive) { _, isOffline in
                            providerTestGeneration &+= 1
                            isTestingProvider = false
                            if isOffline {
                                apiKeyLoadTask?.cancel()
                                apiKeyLoadTask = nil
                                isLoadingAPIKey = false
                                providerStatusMessage = nil
                            } else {
                                loadProviderAPIKey()
                            }
                        }
                    }
                    if !viewModel.isOfflineModeActive && viewModel.translationProvider.requiresAPIKey {
                        SettingRow(label: "API Key", sublabel: "Stored in Keychain", showDivider: true) {
                            HStack(spacing: 8) {
                                SecureField("API Key", text: providerAPIKeyBinding)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 180)
                                    .onSubmit {
                                        if canSaveAPIKey {
                                            saveProviderAPIKey()
                                        }
                                    }
                                Button("Save", action: saveProviderAPIKey)
                                    .controlSize(.small)
                                    .help("Save API key")
                                    .disabled(!canSaveAPIKey)
                            }
                        }
                        if viewModel.translationProvider.supportsEndpoint {
                            SettingRow(label: "Endpoint", sublabel: "Leave empty to use the provider default", showDivider: true) {
                                TextField("", text: $viewModel.translationProviderEndpoint)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 260)
                                    .onChange(of: viewModel.translationProviderEndpoint) { _, _ in
                                        providerTestGeneration &+= 1
                                        isTestingProvider = false
                                        providerStatusMessage = nil
                                    }
                            }
                        }
                        if viewModel.translationProvider.supportsModel {
                            SettingRow(label: "Model", sublabel: "Leave empty to use the provider default", showDivider: true) {
                                TextField("", text: $viewModel.translationProviderModel)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 180)
                                    .onChange(of: viewModel.translationProviderModel) { _, _ in
                                        providerTestGeneration &+= 1
                                        isTestingProvider = false
                                        providerStatusMessage = nil
                                    }
                            }
                        }
                        SettingRow(label: "Connection", sublabel: "Verify the current provider settings", showDivider: true) {
                            HStack(spacing: 8) {
                                if isTestingProvider {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                                Button(action: testProviderConnection) {
                                    Label("Test Connection", systemImage: "network")
                                }
                                .controlSize(.small)
                                .disabled(isTestingProvider || isLoadingAPIKey)
                            }
                        }
                    }
                    if let providerStatusMessage {
                        SettingRow(label: providerStatusMessage, showDivider: true) {
                            EmptyView()
                        }
                    }
                    SettingRow(label: "Auto-Copy Translation", sublabel: "Copy result to clipboard automatically") {
                        Toggle("", isOn: $viewModel.translationAutoCopy)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Show Original Text", sublabel: "Display source text alongside translation") {
                        Toggle("", isOn: $viewModel.translationShowOriginal)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Auto-Dismiss", sublabel: "When to close the translation panel", showDivider: true) {
                        Picker("", selection: $viewModel.translationAutoDismiss) {
                            Text("Manual").tag(TranslationAutoDismiss.manual)
                            Text("Click outside").tag(TranslationAutoDismiss.clickOutside)
                            Text("After delay").tag(TranslationAutoDismiss.afterDelay)
                        }
                        .frame(width: 140)
                    }
                }
            }
        }
        .task {
            let codes = await LanguagePreference.loadSupportedLanguageCodes()
            translationLanguages = LanguagePreference.sortedLanguages(from: codes)
        }
        .onAppear {
            loadProviderAPIKey()
        }
        .onDisappear {
            apiKeyLoadTask?.cancel()
            apiKeyLoadTask = nil
            isLoadingAPIKey = false
            providerTestGeneration &+= 1
            isTestingProvider = false
        }
    }

    private var providerAPIKeyBinding: Binding<String> {
        Binding(
            get: { providerAPIKey },
            set: { newValue in
                providerAPIKey = newValue
                hasEditedAPIKey = true
                providerTestGeneration &+= 1
                isTestingProvider = false
                providerStatusMessage = nil
                if isLoadingAPIKey {
                    apiKeyLoadTask?.cancel()
                    apiKeyLoadTask = nil
                    isLoadingAPIKey = false
                }
            }
        )
    }

    private func loadProviderAPIKey() {
        apiKeyLoadTask?.cancel()
        apiKeyLoadTask = nil
        // Clear synchronously before async Keychain read so switching providers
        // never exposes or persists the previous provider's key.
        providerAPIKey = ""
        savedProviderAPIKey = ""
        hasEditedAPIKey = false
        providerStatusMessage = nil
        guard !viewModel.isOfflineModeActive else {
            isLoadingAPIKey = false
            return
        }
        let provider = viewModel.translationProvider
        guard provider.requiresAPIKey else {
            isLoadingAPIKey = false
            return
        }
        isLoadingAPIKey = true
        apiKeyLoadTask = Task {
            let key = await Task.detached(priority: .userInitiated) {
                AppSettings.translationAPIKey(for: provider) ?? ""
            }.value
            guard !Task.isCancelled,
                  viewModel.translationProvider == provider,
                  !viewModel.isOfflineModeActive else { return }
            isLoadingAPIKey = false
            savedProviderAPIKey = key
            guard !hasEditedAPIKey else { return }
            providerAPIKey = key
        }
    }

    private func saveProviderAPIKey() {
        guard canSaveAPIKey else { return }
        apiKeyLoadTask?.cancel()
        apiKeyLoadTask = nil
        let provider = viewModel.translationProvider
        let trimmed = providerAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        // Never overwrite/delete Keychain credentials with an empty string unless the user explicitly edited the field.
        if trimmed.isEmpty && !hasEditedAPIKey {
            return
        }
        providerTestGeneration &+= 1
        isTestingProvider = false
        do {
            try AppSettings.setTranslationAPIKey(providerAPIKey, for: provider)
            savedProviderAPIKey = trimmed
            providerAPIKey = trimmed
            hasEditedAPIKey = false
            providerStatusMessage = trimmed.isEmpty
                ? "API key cleared"
                : "API key saved"
        } catch {
            providerStatusMessage = "API key could not be saved"
        }
    }

    private func testProviderConnection() {
        guard !isLoadingAPIKey, !viewModel.isOfflineModeActive else { return }
        apiKeyLoadTask?.cancel()
        apiKeyLoadTask = nil
        // Freeze the complete test request configuration synchronously before launching the
        // async task so mid-flight edits to provider, endpoint, model, or key cannot mix fields.
        // Never persist an unsaved draft key to Keychain during a connection test; pass it
        // directly to the test request until the user explicitly clicks Save.
        let capturedProvider = viewModel.translationProvider
        let capturedAPIKey = providerAPIKey
        let capturedEndpoint = viewModel.translationProviderEndpoint
        let capturedModel = viewModel.translationProviderModel
        let capturedTargetLanguage = viewModel.translationTargetLanguage
        let capturedConfig = Self.testConfiguration(
            draftAPIKey: capturedAPIKey,
            endpoint: capturedEndpoint,
            model: capturedModel
        )
        providerTestGeneration &+= 1
        let capturedGeneration = providerTestGeneration
        isTestingProvider = true
        providerStatusMessage = nil
        Task {
            do {
                try await viewModel.testTranslationProviderConnection(
                    provider: capturedProvider,
                    config: capturedConfig,
                    targetLanguage: capturedTargetLanguage
                )
                await MainActor.run {
                    guard providerTestGeneration == capturedGeneration,
                          viewModel.translationProvider == capturedProvider,
                          viewModel.translationProviderEndpoint == capturedEndpoint,
                          viewModel.translationProviderModel == capturedModel,
                          viewModel.translationTargetLanguage == capturedTargetLanguage,
                          providerAPIKey == capturedAPIKey,
                          !viewModel.isOfflineModeActive else { return }
                    providerStatusMessage = "Connection works"
                    isTestingProvider = false
                }
            } catch {
                await MainActor.run {
                    guard providerTestGeneration == capturedGeneration,
                          viewModel.translationProvider == capturedProvider,
                          viewModel.translationProviderEndpoint == capturedEndpoint,
                          viewModel.translationProviderModel == capturedModel,
                          viewModel.translationTargetLanguage == capturedTargetLanguage,
                          providerAPIKey == capturedAPIKey,
                          !viewModel.isOfflineModeActive else { return }
                    providerStatusMessage = "Connection failed: \(error.localizedDescription)"
                    isTestingProvider = false
                }
            }
        }
    }
}
