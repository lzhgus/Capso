// App/Sources/Translation/TranslationResultView.swift
import SwiftUI
import Translation
import NaturalLanguage
import AppKit
import Observation
import OCRKit
import SharedKit
import TranslationKit

/// Shared observable state for the unified `TranslationPanel`, allowing in-place
/// transitions across `.compose`, `.recognizing`, `.ocrEmpty`, `.ocrFailed`,
/// `.permissionRequired`, and `.translating` without tearing down the panel.
@MainActor
@Observable
final class TranslationPanelState {
    enum Mode: Equatable {
        case compose
        case recognizing
        case ocrEmpty
        case ocrFailed(String)
        case permissionRequired(String)
        case translating
    }

    var mode: Mode = .recognizing
    var composeText: String = ""
    var target: String
    var provider: TranslationProviderKind
    var providerConfig: TranslationProviderConfiguration
    var autoCopy: Bool
    var showOriginal: Bool
    var showExternalProviderNotice: Bool
    var isPinned: Bool = false
    var isLanguagePickerPresented: Bool = false {
        didSet {
            guard isLanguagePickerPresented != oldValue else { return }
            onLanguagePickerPresentedChanged?(isLanguagePickerPresented)
        }
    }
    var height: CGFloat = 160
    var availableLanguageCodes: [String] = LanguagePreference.fallbackLanguageCodes
    /// Retained screenshot source image for image-initiated translation flows so the
    /// user can switch to the full editable `OCRWindow` at any time (`.recognizing` / `.translating`).
    /// Cleared on non-image flows and on window close.
    var sourceImage: CGImage?

    var showsHeaderOpenInOCR: Bool {
        sourceImage != nil && (mode == .recognizing || mode == .translating)
    }

    private(set) var regions: [TextRegion] = []
    private(set) var composedSourceText: String = ""
    private(set) var primaryRegion: TextRegion?
    private(set) var parsedOriginalBlocks: [TranslationTextBlock] = []
    private(set) var translationRunID = UUID()

    @ObservationIgnored var onClose: (() -> Void)?
    @ObservationIgnored var onPinChanged: ((Bool) -> Void)?
    @ObservationIgnored var onTargetLanguageChanged: ((String) -> Void)?
    @ObservationIgnored var onSubmitCompose: ((String) -> Void)?
    @ObservationIgnored var onRetryOCR: (() -> Void)?
    @ObservationIgnored var onOpenInOCR: (() -> Void)?
    @ObservationIgnored var onOpenAccessibilitySettings: (() -> Void)?
    @ObservationIgnored var onRetryPermission: (() -> Void)?
    @ObservationIgnored var onDismissExternalNotice: (() -> Void)?
    @ObservationIgnored var onTranslationStarted: (() -> Void)?
    @ObservationIgnored var onTranslationCompleted: (() -> Void)?
    @ObservationIgnored var onLanguagePickerPresentedChanged: ((Bool) -> Void)?
    @ObservationIgnored var onWindowDragged: ((NSPoint) -> Void)?

    init(
        target: String,
        provider: TranslationProviderKind,
        providerConfig: TranslationProviderConfiguration,
        autoCopy: Bool,
        showOriginal: Bool,
        showExternalProviderNotice: Bool = false
    ) {
        self.target = target
        self.provider = provider
        self.providerConfig = providerConfig
        self.autoCopy = autoCopy
        self.showOriginal = showOriginal
        self.showExternalProviderNotice = showExternalProviderNotice
    }

    func setTranslation(
        regions: [TextRegion],
        options: TranslationRequestOptions,
        precomposedSourceText: String? = nil,
        height: CGFloat
    ) {
        self.regions = regions
        self.target = options.target
        self.provider = options.connection.provider
        self.providerConfig = options.config
        self.autoCopy = options.autoCopy
        let source = precomposedSourceText ?? TranslationTextLayout.compose(regions.map {
            TranslationTextLine(text: $0.text, frame: $0.boundingBox)
        })
        self.composedSourceText = source
        self.primaryRegion = regions.first {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        self.parsedOriginalBlocks = showOriginal ? TranslationTextBlockParser.parse(source) : []
        self.height = height
        self.mode = .translating
        self.translationRunID = UUID()
        onTranslationStarted?()
    }

    func selectTargetLanguage(_ newCode: String) {
        guard newCode != target else {
            isLanguagePickerPresented = false
            return
        }
        target = newCode
        if mode == .translating {
            translationRunID = UUID()
            onTranslationStarted?()
        }
        isLanguagePickerPresented = false
        onTargetLanguageChanged?(newCode)
    }
}

struct TranslationResultView: View {
    @Bindable var state: TranslationPanelState

    /// Read-only accessors kept for source and test compatibility.
    var provider: TranslationProviderKind { state.provider }
    var target: String { state.target }
    var autoCopy: Bool { state.autoCopy }

    enum Phase {
        case loading
        case streaming(TranslatedRegion)
        case done([TranslatedRegion])
        case failed(String)
    }

    @Environment(\.colorScheme) private var scheme
    @State private var phase: Phase = .loading
    @State private var parsedTranslationBlocks: [TranslationTextBlock] = []
    @State private var runConfig: TranslationSession.Configuration?
    @State private var originalExpanded: Bool = false
    @State private var manualCopyShown: Bool = false
    @State private var providerTask: Task<Void, Never>?
    @State private var completionReported: Bool = false
    @State private var didLoadSupportedLanguages = false

    init(state: TranslationPanelState) {
        self.state = state
    }

    /// Convenience initializer for direct view usage/previews.
    init(
        regions: [TextRegion],
        target: String,
        provider: TranslationProviderKind,
        providerConfig: TranslationProviderConfiguration,
        autoCopy: Bool,
        showOriginal: Bool,
        onClose: @escaping () -> Void,
        onPinChanged: @escaping (Bool) -> Void,
        onTranslationCompleted: @escaping () -> Void,
        height: CGFloat,
        precomposedSourceText: String? = nil
    ) {
        let model = TranslationPanelState(
            target: target,
            provider: provider,
            providerConfig: providerConfig,
            autoCopy: autoCopy,
            showOriginal: showOriginal
        )
        let options = TranslationRequestOptions(
            connection: TranslationConnection(provider, endpoint: providerConfig.endpoint),
            config: providerConfig,
            autoCopy: autoCopy,
            target: target
        )
        model.setTranslation(
            regions: regions,
            options: options,
            precomposedSourceText: precomposedSourceText,
            height: height
        )
        model.onClose = onClose
        model.onPinChanged = onPinChanged
        model.onTranslationCompleted = onTranslationCompleted
        self.state = model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header(detectedCode: currentDetectedCode)

            if state.showExternalProviderNotice && state.provider != .apple {
                externalProviderNoticeBanner
            }

            middleContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            footer(copiedMessage: shouldShowCopied ? "Copied" : nil)
        }
        .frame(width: 420, height: state.height)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .onAppear {
            if state.mode == .translating {
                startTranslation()
            }
        }
        .onChange(of: state.mode) { _, newMode in
            if newMode == .translating {
                startTranslation()
            } else {
                cancelActiveTranslation()
            }
        }
        .onChange(of: state.translationRunID) { _, _ in
            if state.mode == .translating {
                startTranslation()
            }
        }
        .onDisappear { cancelActiveTranslation() }
        .translationTask(runConfig) { session in
            await runTranslation(using: session)
        }
    }

    private var externalProviderNoticeBanner: some View {
        let connection = TranslationConnection(state.provider, endpoint: state.providerConfig.endpoint)
        return HStack(spacing: 8) {
            Image(systemName: connection.usesCustomEndpoint ? "network" : "cloud")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(String(localized: "Text is sent to \(connection.displayName)"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button {
                state.showExternalProviderNotice = false
                state.onDismissExternalNotice?()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Close"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.04))
        .overlay(Divider().padding(.horizontal, 12), alignment: .bottom)
    }

    @ViewBuilder
    private var middleContent: some View {
        switch state.mode {
        case .compose:
            composeSection
        case .recognizing:
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text("Recognizing text…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ocrEmpty:
            ocrRecoveryView(
                symbol: "text.viewfinder",
                symbolColor: .secondary,
                message: String(localized: "No text detected")
            )
        case .ocrFailed(let message):
            ocrRecoveryView(
                symbol: "exclamationmark.triangle",
                symbolColor: Color(nsColor: .recoveryWarning),
                message: message
            )
        case .permissionRequired(let message):
            permissionRecoveryView(message: message)
        case .translating:
            translationContent
        }
    }

    private var composeInput: TypedTranslationInput {
        TypedTranslationInput(rawText: state.composeText)
    }

    private var composeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Original")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .tracking(1.0)
                .padding(.top, 10)

            PaperTextEditor(
                initialText: state.composeText,
                label: String(localized: "Original"),
                compact: true
            ) {
                state.composeText = $0
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    state.onClose?()
                }

                Button {
                    submitCompose()
                } label: {
                    Label("Translate", systemImage: "arrow.right.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!composeInput.canSubmit)
            }
            .padding(.bottom, 10)
        }
        .padding(.horizontal, 14)
        .background(PaperTextEditor.background(for: scheme).opacity(0.65))
    }

    private func submitCompose() {
        guard composeInput.canSubmit else { return }
        state.onSubmitCompose?(state.composeText)
    }

    private func ocrRecoveryView(symbol: String, symbolColor: Color, message: String) -> some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 18))
                    .foregroundStyle(symbolColor)
                    .accessibilityHidden(true)
                FailureReason(message: message)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    .frame(maxWidth: 315, alignment: .leading)
            }
            HStack(spacing: 8) {
                if let onOpenInOCR = state.onOpenInOCR {
                    Button("Open in OCR", action: onOpenInOCR)
                        .buttonStyle(RecoveryButtonStyle(primary: false))
                }
                if let onRetryOCR = state.onRetryOCR {
                    Button("Retry", action: onRetryOCR)
                        .buttonStyle(RecoveryButtonStyle())
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func permissionRecoveryView(message: String) -> some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color(nsColor: .recoveryWarning))
                    .accessibilityHidden(true)
                FailureReason(message: message)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    .frame(maxWidth: 315, alignment: .leading)
            }
            HStack(spacing: 8) {
                if let onRetryPermission = state.onRetryPermission {
                    Button("Retry", action: onRetryPermission)
                        .buttonStyle(RecoveryButtonStyle(primary: false))
                }
                if let onOpenAccessibilitySettings = state.onOpenAccessibilitySettings {
                    Button("Open Settings", action: onOpenAccessibilitySettings)
                        .buttonStyle(RecoveryButtonStyle())
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var translationContent: some View {
        switch phase {
        case .loading:
            VStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text("Translating…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 36)
        case .done, .streaming:
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if case .done(let regions) = phase {
                        doneSections(region: regions.first)
                    } else if case .streaming(let region) = phase {
                        streamingSection(region: region)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .failed(let message):
            TranslationFailureView(message: message, onRetry: retryTranslation, onSettings: openTranslationSettings)
        }
    }

    private func doneSections(region: TranslatedRegion?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let region {
                sectionLabel("TRANSLATION")
                renderedBlocks(
                    parsedTranslationBlocks,
                    bodyFont: .system(size: 15, weight: .medium),
                    bodyColor: .primary,
                    markerColor: .tertiary
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 14)

                Divider().padding(.horizontal, 12)

                if state.showOriginal {
                    HStack(spacing: 8) {
                        Button(action: toggleOriginal) {
                            HStack(spacing: 8) {
                                Text("ORIGINAL")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                                    .tracking(1.0)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                                    .rotationEffect(.degrees(originalExpanded ? 90 : 0))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity)

                        Button(action: { copyText(region.original.text) }) {
                            Image(systemName: "doc.on.doc")
                                .frame(width: 24, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Copy original")
                        .help("Copy original")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)

                    if originalExpanded {
                        renderedBlocks(
                            state.parsedOriginalBlocks,
                            bodyFont: .system(size: 13),
                            bodyColor: .secondary,
                            markerColor: .tertiary
                        )
                        .padding(.horizontal, 16)
                        .padding(.bottom, 14)
                        .transition(.opacity)
                    }
                }
            }
        }
    }

    private func streamingSection(region: TranslatedRegion) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionLabel("TRANSLATION")
            Text(region.translation)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.primary)
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 14)

            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Translating…")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private func renderedBlocks<BC: ShapeStyle, MC: ShapeStyle>(
        _ blocks: [TranslationTextBlock],
        bodyFont: Font,
        bodyColor: BC,
        markerColor: MC
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let body):
                    Text(body)
                        .font(bodyFont)
                        .foregroundStyle(bodyColor)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                case .bulletList(let items):
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("•")
                                    .font(bodyFont)
                                    .foregroundStyle(markerColor)
                                    .frame(width: 10, alignment: .center)
                                Text(item)
                                    .font(bodyFont)
                                    .foregroundStyle(bodyColor)
                                    .lineSpacing(3)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                case .numberedList(let items):
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("\(item.number).")
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundStyle(markerColor)
                                    .frame(width: 22, alignment: .trailing)
                                Text(item.text)
                                    .font(bodyFont)
                                    .foregroundStyle(bodyColor)
                                    .lineSpacing(3)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Header & Footer

    var canCopyTranslation: Bool {
        guard state.mode == .translating else { return false }
        switch phase {
        case .streaming(let region):
            return !region.translation.isEmpty
        case .done(let regions):
            return !(regions.first?.translation.isEmpty ?? true)
        case .loading, .failed:
            return false
        }
    }

    private func header(detectedCode: String?) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Button(action: togglePin) {
                    Image(systemName: state.isPinned ? "pin.fill" : "pin")
                        .foregroundStyle(state.isPinned ? Color(nsColor: .systemBlue) : Color.primary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(state.isPinned ? "Unpin" : "Pin to screen")
                .help(state.isPinned ? "Unpin" : "Pin to screen")

                if state.showsHeaderOpenInOCR, let onOpenInOCR = state.onOpenInOCR {
                    Button(action: onOpenInOCR) {
                        Image(systemName: "text.viewfinder")
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open in OCR")
                    .help("Open in OCR")
                }
            }

            Spacer(minLength: 0)

            Button(action: copyCurrent) {
                Image(systemName: "doc.on.doc")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canCopyTranslation)
            .opacity(canCopyTranslation ? 1 : 0.35)
            .accessibilityLabel("Copy translation")
            .help(String(localized: "Copy translation") + " (⇧⌘C)")
            .keyboardShortcut("c", modifiers: [.command, .shift])

            FloatingCloseButton {
                state.onClose?()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 37)
        .overlay {
            Button {
                state.isLanguagePickerPresented.toggle()
                loadSupportedLanguagesIfNeeded()
            } label: {
                HStack(spacing: 4) {
                    Text(languagePair(detectedCode: detectedCode))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: 250)
            .popover(isPresented: $state.isLanguagePickerPresented, arrowEdge: .bottom) {
                TranslationLanguagePickerPopover(
                    current: state.target,
                    available: state.availableLanguageCodes,
                    onPick: { newCode in
                        state.selectTargetLanguage(newCode)
                    },
                    onOpenSettings: {
                        state.isLanguagePickerPresented = false
                        openTranslationSettings()
                    }
                )
            }
        }
        .overlay(Divider().padding(.horizontal, 12), alignment: .bottom)
        .background(WindowDragHandle(onDragEnded: { origin in
            state.onWindowDragged?(origin)
        }))
    }

    private func loadSupportedLanguagesIfNeeded() {
        guard !didLoadSupportedLanguages else { return }
        didLoadSupportedLanguages = true
        Task { @MainActor in
            let codes = await LanguagePreference.loadSupportedLanguageCodes()
            if !codes.isEmpty {
                state.availableLanguageCodes = codes
            }
        }
    }

    private func footer(copiedMessage: String?) -> some View {
        HStack {
            Text(TranslationConnection(state.provider, endpoint: state.providerConfig.endpoint).displayName)
                .lineLimit(1)
                .truncationMode(.middle)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            if let copiedMessage {
                Circle().fill(Color.green).frame(width: 4, height: 4)
                Text(LocalizedStringKey(copiedMessage))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Text(footerShortcutHint)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.02))
        .overlay(Divider().padding(.horizontal, 12), alignment: .top)
    }

    private var footerShortcutHint: String {
        switch state.mode {
        case .compose:
            return "⌘↩  Esc"
        case .translating:
            return (state.autoCopy || !canCopyTranslation) ? "Esc" : "⇧⌘C  Esc"
        case .recognizing, .ocrEmpty, .ocrFailed, .permissionRequired:
            return "Esc"
        }
    }

    private func sectionLabel(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
            .tracking(1.0)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 6)
    }

    private func languagePair(detectedCode: String?) -> String {
        let source = detectedCode?.uppercased() ?? "Auto"
        let targetName = Locale.current.localizedString(forIdentifier: state.target) ?? state.target
        return "\(source) → \(targetName)"
    }

    private func toggleOriginal() {
        withAnimation(.easeOut(duration: 0.22)) {
            originalExpanded.toggle()
        }
    }

    private func togglePin() {
        state.isPinned.toggle()
        state.onPinChanged?(state.isPinned)
    }

    // MARK: - Derived state

    private var currentDetectedCode: String? {
        guard state.mode == .translating else { return nil }
        if case .done(let regions) = phase {
            return regions.first?.detectedSource.languageCode?.identifier
        }
        if case .streaming(let region) = phase {
            return region.detectedSource.languageCode?.identifier
        }
        return nil
    }

    private var isDone: Bool {
        guard state.mode == .translating else { return false }
        if case .done = phase { return true }
        return false
    }

    private var shouldShowCopied: Bool {
        if state.autoCopy && isDone { return true }
        return manualCopyShown
    }

    // MARK: - Logic

    private func cancelActiveTranslation() {
        providerTask?.cancel()
        providerTask = nil
        runConfig = nil
    }

    private func buildConfig() {
        let combined = sourceText
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(combined)
        let detected = recognizer.dominantLanguage?.rawValue

        if let detected, Self.normalizedCode(detected) == Self.normalizedCode(state.target) {
            let name = Locale.current.localizedString(forIdentifier: state.target) ?? state.target
            phase = .failed(String(localized: "This text is already in \(name). Choose another target language."))
            runConfig = nil
            return
        }

        let sourceLanguage = detected.map { Locale.Language(identifier: $0) }
        let targetLanguage = Locale.Language(identifier: state.target)
#if compiler(>=6.3)
        if #available(macOS 26.4, *) {
            runConfig = TranslationSession.Configuration(
                source: sourceLanguage,
                target: targetLanguage,
                preferredStrategy: .highFidelity
            )
            return
        }
#endif
        runConfig = TranslationSession.Configuration(
            source: sourceLanguage,
            target: targetLanguage
        )
    }

    private func startTranslation() {
        cancelActiveTranslation()
        originalExpanded = false
        manualCopyShown = false
        completionReported = false
        parsedTranslationBlocks = []
        phase = .loading

        guard state.provider == .apple else {
            providerTask = Task { await runProviderTranslation() }
            return
        }
        // Reset runConfig cleanly so re-triggering with the same language pair still fires.
        Task { @MainActor in
            await Task.yield()
            guard state.mode == .translating else { return }
            buildConfig()
        }
    }

    private func retryTranslation() {
        state.onTranslationStarted?()
        startTranslation()
    }

    private func openTranslationSettings() {
        NotificationCenter.default.post(name: .openPreferencesTab, object: PreferencesTab.ocr)
    }

    private func finishTranslation(with result: TranslatedRegion) {
        parsedTranslationBlocks = TranslationTextBlockParser.parse(result.translation)
        phase = .done([result])
        guard !completionReported else { return }
        completionReported = true
        state.onTranslationCompleted?()
    }

    private static func normalizedCode(_ code: String) -> String {
        code.lowercased()
    }

    static func visibleFailureMessage(for error: Error) -> String? {
        if error is CancellationError {
            return nil
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return nil
        }
        return error.localizedDescription
    }

    private func runTranslation(using session: TranslationSession) async {
        let joinedOriginal = sourceText
        let activeTarget = state.target
        guard !joinedOriginal.isEmpty else {
            phase = .failed(String(localized: "No text to translate."))
            return
        }

        nonisolated(unsafe) let s = session
        do {
            let response = try await s.translate(joinedOriginal)
            let translation = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            let detectedSource = response.sourceLanguage.languageCode?.identifier ?? ""

            if !detectedSource.isEmpty && detectedSource == activeTarget {
                let name = Locale.current.localizedString(forIdentifier: activeTarget) ?? activeTarget
                phase = .failed(String(localized: "This text is already in \(name). Choose another target language."))
                return
            }

            if translation.isEmpty {
                phase = .failed(String(localized: "Translation returned no results. Try changing the target language."))
                return
            }

            if state.autoCopy {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(response.targetText, forType: .string)
            }

            let merged = TextRegion(
                text: joinedOriginal,
                boundingBox: firstMeaningfulRegion?.boundingBox ?? .zero,
                confidence: 1.0
            )
            let result = TranslatedRegion(
                original: merged,
                translation: response.targetText,
                detectedSource: Locale.Language(identifier: detectedSource.isEmpty ? "en" : detectedSource)
            )
            finishTranslation(with: result)
        } catch {
            if let message = Self.visibleFailureMessage(for: error) {
                phase = .failed(message)
            }
        }
    }

    private func runProviderTranslation() async {
        let joinedOriginal = sourceText
        let activeTarget = state.target
        let activeProvider = state.provider
        let activeConfig = state.providerConfig
        guard !joinedOriginal.isEmpty else {
            phase = .failed(String(localized: "No text to translate."))
            return
        }
        let merged = TextRegion(
            text: joinedOriginal,
            boundingBox: firstMeaningfulRegion?.boundingBox ?? .zero,
            confidence: 1.0
        )
        do {
            var response: ProviderTranslationResult?
            var lastUIUpdateUptime: TimeInterval = 0
            let streamUpdateInterval: TimeInterval = 1.0 / 30.0
            for try await update in ProviderTranslationService.translationUpdates(
                text: joinedOriginal,
                target: activeTarget,
                provider: activeProvider,
                config: activeConfig
            ) {
                try Task.checkCancellation()
                response = update
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastUIUpdateUptime >= streamUpdateInterval {
                    lastUIUpdateUptime = now
                    phase = .streaming(TranslatedRegion(
                        original: merged,
                        translation: update.text,
                        detectedSource: Locale.Language(identifier: update.detectedSource ?? "und")
                    ))
                }
            }
            guard let response, !response.text.isEmpty else {
                phase = .failed(String(localized: "Translation returned no results. Try changing the target language."))
                return
            }

            if state.autoCopy {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(response.text, forType: .string)
            }

            let result = TranslatedRegion(
                original: merged,
                translation: response.text,
                detectedSource: Locale.Language(identifier: response.detectedSource ?? "und")
            )
            finishTranslation(with: result)
        } catch {
            if let message = Self.visibleFailureMessage(for: error) {
                phase = .failed(message)
            }
        }
    }

    private func copyCurrent() {
        guard canCopyTranslation else { return }
        switch phase {
        case .streaming(let region):
            copyText(region.translation)
        case .done(let regions):
            guard let region = regions.first else { return }
            copyText(region.translation)
        case .loading, .failed:
            return
        }
    }

    private var sourceText: String {
        state.composedSourceText
    }

    private var firstMeaningfulRegion: TextRegion? {
        state.primaryRegion
    }

    private func copyText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)

        withAnimation(.easeOut(duration: 0.2)) {
            manualCopyShown = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            withAnimation(.easeOut(duration: 0.3)) {
                manualCopyShown = false
            }
        }
    }
}

struct TranslationFailureView: View {
    let message: String
    let onRetry: () -> Void
    let onSettings: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 18))
                    .foregroundStyle(Color(nsColor: .recoveryWarning))
                    .accessibilityHidden(true)
                FailureReason(message: message)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    .frame(maxWidth: 315, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button("Open Settings", action: onSettings)
                    .buttonStyle(RecoveryButtonStyle(primary: false))
                Button("Retry", action: onRetry)
                    .buttonStyle(RecoveryButtonStyle())
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
