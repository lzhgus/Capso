// App/Sources/Preferences/Tabs/OCRSettingsView.swift
import SwiftUI
import SharedKit
import TranslationKit

struct TextAndTranslationSettingsView: View {
    @Bindable var viewModel: PreferencesViewModel
    @State private var translationLanguages: [(code: String, name: String)] = LanguagePreference.sortedLanguages()
    @State private var providerAPIKey: String = ""
    @State private var apiKeyLoadTask: Task<Void, Never>?
    @State private var providerStatusMessage: LocalizedStringKey?
    @State private var isTestingProvider = false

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
                    SettingRow(label: "Detect Links", sublabel: "Auto-detect and linkify URLs", showDivider: true) {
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
                            loadProviderAPIKey()
                        }
                    }
                    if !viewModel.isOfflineModeActive && viewModel.translationProvider.requiresAPIKey {
                        SettingRow(label: "API Key", sublabel: "Stored in Keychain", showDivider: true) {
                            HStack(spacing: 8) {
                                SecureField("API Key", text: $providerAPIKey)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 180)
                                    .onSubmit(saveProviderAPIKey)
                                Button(action: saveProviderAPIKey) {
                                    Image(systemName: "checkmark")
                                }
                                .buttonStyle(.borderless)
                                .help("Save API key")
                            }
                        }
                        if viewModel.translationProvider.supportsEndpoint {
                            SettingRow(label: "Endpoint", sublabel: "Leave empty to use the provider default", showDivider: true) {
                                TextField("", text: $viewModel.translationProviderEndpoint)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 260)
                            }
                        }
                        if viewModel.translationProvider.supportsModel {
                            SettingRow(label: "Model", sublabel: "Leave empty to use the provider default", showDivider: true) {
                                TextField("", text: $viewModel.translationProviderModel)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 180)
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
                                .disabled(isTestingProvider)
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
        }
    }

    private func loadProviderAPIKey() {
        apiKeyLoadTask?.cancel()
        apiKeyLoadTask = nil
        // Clear synchronously before async Keychain read so switching providers
        // never exposes or persists the previous provider's key.
        providerAPIKey = ""
        providerStatusMessage = nil
        guard !viewModel.isOfflineModeActive else {
            return
        }
        let provider = viewModel.translationProvider
        guard provider.requiresAPIKey else {
            return
        }
        apiKeyLoadTask = Task {
            let key = await Task.detached(priority: .userInitiated) {
                (try? KeychainHelper(service: "com.awesomemacapps.capso.translation")
                    .get(account: provider.rawValue)) ?? ""
            }.value
            guard !Task.isCancelled,
                  viewModel.translationProvider == provider,
                  providerAPIKey.isEmpty else { return }
            providerAPIKey = key
        }
    }

    private func saveProviderAPIKey() {
        apiKeyLoadTask?.cancel()
        apiKeyLoadTask = nil
        do {
            try viewModel.setTranslationAPIKey(providerAPIKey)
            providerStatusMessage = providerAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "API key cleared"
                : "API key saved"
        } catch {
            providerStatusMessage = "API key could not be saved"
        }
    }

    private func testProviderConnection() {
        apiKeyLoadTask?.cancel()
        apiKeyLoadTask = nil
        isTestingProvider = true
        providerStatusMessage = nil
        Task {
            do {
                try viewModel.setTranslationAPIKey(providerAPIKey)
                try await viewModel.testTranslationProviderConnection()
                await MainActor.run {
                    providerStatusMessage = "Connection works"
                    isTestingProvider = false
                }
            } catch {
                await MainActor.run {
                    providerStatusMessage = "Connection failed: \(error.localizedDescription)"
                    isTestingProvider = false
                }
            }
        }
    }
}
