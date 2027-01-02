// App/Sources/Translation/TranslationResultView.swift
import SwiftUI
import Translation
import AppKit
import SharedKit
import TranslationKit

struct TranslationResultView: View {
    let card: TranslationCard
    let providers: TranslationProviders
    let autoCopy: Bool
    let showOriginal: Bool
    let onClose: () -> Void
    let onPinChanged: (Bool) -> Void
    let onInteraction: (Bool) -> Void
    let onShowImage: () -> Void
    let onHeight: (CGFloat) -> Void

    @State private var originalExpanded = false
    @State private var editorFocused = false
    @State private var pickingProvider = false
    @State private var pickingLanguage = false
    @State private var isPinned = false
    @State private var manualCopyShown = false

    private var preferredHeight: CGFloat {
        let base = TranslationResultWindow.preferredHeight(
            for: card.translation ?? card.text,
            original: originalExpanded ? card.text : nil
        )
        return card.canShowOnImage ? min(520, base + 16) : base
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header()
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    if let translation = card.translation {
                        if card.canShowOnImage {
                            imageAction
                        } else {
                            sectionLabel("TRANSLATION")
                        }
                        renderedText(
                            translation, bodyFont: .system(size: 15, weight: .medium),
                            bodyColor: .primary, markerColor: .tertiary
                        )
                        .padding(.horizontal, 16)
                        .padding(.bottom, 14)
                    }
                    if card.isBusy {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Translating…").foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, card.translation == nil ? 36 : 8)
                    }
                    if let message = card.failure {
                        failureSection(message)
                    }
                    if showOriginal { originalSection }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer(copiedMessage: shouldShowCopied ? "Copied" : nil)
        }
        .background(hiddenEscape)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
        .onChange(of: preferredHeight, initial: true) { _, height in onHeight(height) }
        .onChange(of: card.image?.isPresented) { _, shown in
            if shown == true { onShowImage() }
        }
        .onChange(of: interacting, initial: true) {
            _, interacting in onInteraction(interacting)
        }
        .background {
            if let image = card.image, let request = image.request {
                if request.provider == .apple {
                    Color.clear
                        .translationTask(configuration(for: request.direction)) { session in
                            await image.run(request) { AppleTranslationBatchSession(session) }
                        }
                        .id(request.id)
                } else {
                    Color.clear.task(id: request.id) {
                        await image.run(request) { try providers.batchSession(for: request.provider) }
                    }
                }
            }
            if let request = card.request, request.provider == .apple {
                // Recreate just the session, even when two edits use the same language pair.
                Color.clear
                    .translationTask(configuration(for: request.direction)) { session in
                        await runTranslation(using: session, request: request)
                    }
                    .id(request.id)
            }
        }
    }

    private var interacting: Bool {
        editorFocused || pickingLanguage || pickingProvider || card.isBusy || card.failure != nil
            || card.image?.request != nil || card.image?.failure != nil
    }

    private var imageAction: some View {
        let busy = card.image?.request != nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Image Translation")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: card.showOnImage) {
                    HStack(spacing: 5) {
                        if busy {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "photo")
                        }
                        Text(busy ? "Translating…" : "Show on Image")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .foregroundStyle(.white)
                    .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }
            if let message = card.image?.failure {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary).font(.callout)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
    }

    private var originalSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().padding(.horizontal, 12)
            HStack(spacing: 8) {
                Button {
                    originalExpanded.toggle()
                    if !originalExpanded { editorFocused = false }
                } label: {
                    HStack {
                        Text("Original (click to edit)")
                            .font(.system(size: 10, weight: .semibold))
                        Spacer()
                        Image(systemName: originalExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                    }
                    .contentShape(Rectangle())
                }
                Button { copyText(card.text) } label: { Image(systemName: "doc.on.doc") }
                    .help("Copy original")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if originalExpanded {
                TranslationOriginalEditor(card: card) { editorFocused = $0 }
                    .frame(height: TranslationResultWindow.editorHeight(for: card.text))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(editorFocused ? Color.accentColor : Color.secondary.opacity(0.3),
                                    lineWidth: editorFocused ? 2 : 1)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
            }
        }
    }

    private func failureSection(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(message).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button("Retry", action: card.start).buttonStyle(.borderedProminent)
                Button("Open Settings", action: openTranslationSettings)
            }
            .controlSize(.small)
        }
        .padding(16)
    }

    @ViewBuilder
    private func renderedText<BC: ShapeStyle, MC: ShapeStyle>(
        _ text: String,
        bodyFont: Font,
        bodyColor: BC,
        markerColor: MC
    ) -> some View {
        let blocks = TranslationTextBlockParser.parse(text)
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

    private func header() -> some View {
        HStack(spacing: 10) {
            closeDot
            Spacer()
            Button { pickingLanguage = true } label: {
                HStack(spacing: 5) {
                    Text(languagePair).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }
            .controlSize(.small)
            .popover(isPresented: $pickingLanguage) {
                TranslationLanguagePickerPopover(current: card.direction.target) { code in
                    pickingLanguage = false
                    card.pickTarget(code)
                }
            }
            Spacer()
            Button(action: togglePin) {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .foregroundStyle(isPinned ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.plain)
            .help(isPinned ? "Unpin" : "Pin to screen")
            Button(action: copyCurrent) { Image(systemName: "doc.on.doc") }
                .buttonStyle(.plain)
                .help("Copy translation")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .overlay(Divider().padding(.horizontal, 12), alignment: .bottom)
        .dragsWindow()
    }

    private func footer(copiedMessage: String?) -> some View {
        HStack {
            TranslationProviderMenu(
                providers: providers, current: card.provider,
                pick: card.pickProvider, openSettings: openTranslationSettings,
                tracking: { pickingProvider = $0 }
            )
            .fixedSize()
            if let copiedMessage {
                Circle().fill(Color.green).frame(width: 4, height: 4)
                Text(LocalizedStringKey(copiedMessage))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if originalExpanded {
                Text("Translates automatically after edits")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text(autoCopy ? "Esc" : "⌘C  Esc")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.02))
        .overlay(Divider().padding(.horizontal, 12), alignment: .top)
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

    private var closeDot: some View {
        Button(action: onClose) {
            Circle()
                .fill(Color.red.opacity(0.9))
                .frame(width: 11, height: 11)
                .overlay(Circle().stroke(Color.black.opacity(0.2), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .help("Close")
    }

    private var languagePair: String {
        let source = card.direction.source.map { LanguagePreference.localizedName(for: $0) } ?? "—"
        return "\(source) ⇄ \(LanguagePreference.localizedName(for: card.direction.target))"
    }

    private func togglePin() {
        isPinned.toggle()
        onPinChanged(isPinned)
    }

    private var shouldShowCopied: Bool {
        manualCopyShown || (autoCopy && !card.isBusy && card.failure == nil && card.translation != nil)
    }

    private func configuration(for direction: TranslationDirection) -> TranslationSession.Configuration {
        let sourceLanguage = direction.source.map { Locale.Language(identifier: $0) }
        let targetLanguage = Locale.Language(identifier: direction.target)
// `preferredStrategy:` needs the macOS 26.4 SDK, which first shipped with Swift 6.3.
#if compiler(>=6.3)
        if #available(macOS 26.4, *) {
            return TranslationSession.Configuration(
                source: sourceLanguage,
                target: targetLanguage,
                preferredStrategy: .highFidelity
            )
        }
#endif
        return TranslationSession.Configuration(
            source: sourceLanguage,
            target: targetLanguage
        )
    }

    private func openTranslationSettings() {
        NotificationCenter.default.post(name: .openPreferencesTab, object: PreferencesTab.ocr)
    }

    static func visibleFailureMessage(for error: Error) -> String? {
        TranslationCard.visibleFailureMessage(for: error)
    }

    private func runTranslation(using session: TranslationSession, request: TranslationCard.Request) async {
        guard card.request?.id == request.id, !Task.isCancelled else { return }
        nonisolated(unsafe) let s = session
        do {
            let response = try await s.translate(request.text)
            guard !Task.isCancelled else { return }
            if response.sourceLanguage.languageCode?.identifier == request.direction.target {
                let name = LanguagePreference.localizedName(for: request.direction.target)
                card.fail(String(localized: "Source is already \(name). Change target via the language pill above."), for: request)
                return
            }
            card.finish(response.targetText, for: request)
        } catch {
            card.fail(Self.visibleFailureMessage(for: error), for: request)
        }
    }

    private func copyCurrent() {
        if let translation = card.translation { copyText(translation) }
    }

    private func copyText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)

        // Show a brief "Copied" feedback so manual copy doesn't feel silent.
        // When `autoCopy` is on, the indicator is already visible; this still
        // re-asserts it, harmlessly.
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

    private var hiddenEscape: some View {
        Button(action: onClose) { EmptyView() }
            .keyboardShortcut(.escape, modifiers: [])
            .opacity(0)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
    }
}
