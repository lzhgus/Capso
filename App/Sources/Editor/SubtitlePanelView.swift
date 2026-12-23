import AppKit
import EditorKit
import SpeechKit
import SwiftUI
import TranslationKit
import UniformTypeIdentifiers

struct SubtitlePanelView: EditorInspectorStyling {
    @Bindable var coordinator: EditorCoordinator
    @State private var srtStatusMessage: String?

    private static let translationLanguages: [(code: String, name: String)] = LanguagePreference.sortedLanguages()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            transcriptionSection
            smartCutSection
            bilingualSection
            srtSection
            styleSection
            cueEditorSection
        }
    }

    // MARK: - On-Device Speech Transcription

    private var transcriptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("On-Device Transcription")

            settingCard {
                inspectorPicker(Text(coordinator.recordingText("Language"))) {
                    Picker("", selection: $coordinator.transcriptionLocaleID) {
                        ForEach(LocalSpeechTranscriber.speechLocaleOptions) { item in
                            Text(coordinator.recordingText(item.name)).tag(item.id)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                cardDivider

                inspectorPicker(Text(coordinator.recordingText("Audio Source"))) {
                    Picker("", selection: $coordinator.transcriptionSource) {
                        ForEach(SpeechTranscriptionSource.allCases) { src in
                            Text(coordinator.recordingText(src.displayName)).tag(src)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                cardDivider

                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        coordinator.startTranscription()
                    } label: {
                        HStack {
                            if coordinator.isTranscribing {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "waveform.and.magnifyingglass")
                            }
                            Text(coordinator.recordingText(coordinator.isTranscribing ? "Transcribing…" : "Transcribe Speech"))
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(coordinator.isTranscribing)

                    if let error = coordinator.transcriptionError {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(error)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.orange)
                            if coordinator.transcriptionNeedsPermissionSettings {
                                Button {
                                    coordinator.openSpeechRecognitionSettings()
                                } label: {
                                    Label(coordinator.recordingText("Open Speech Recognition Settings"), systemImage: "gearshape")
                                        .font(.system(size: 10.5, weight: .medium))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - Acoustic Smart Cut

    private var smartCutSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Smart Cut")

            settingCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text(coordinator.recordingText("Detect long pauses, breaths, and filler words to trim in one click."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Button {
                        coordinator.showingAcousticTrimSheet = true
                        coordinator.startAcousticAnalysis()
                    } label: {
                        Label(coordinator.recordingText("Review Pauses & Fillers…"), systemImage: "scissors.badge.ellipsis")
                            .font(.system(size: 12, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - Zero-Config macOS Bilingual Translation

    private var bilingualSection: some View {
        let captions = coordinator.captionSlice
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Bilingual Subtitles")

            settingCard {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(coordinator.recordingText("Show Bilingual"))
                            .font(.system(size: 12.5))
                        Text(coordinator.recordingText("Zero-config macOS offline translation."))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Toggle("", isOn: coordinator.undoableBinding(
                        reading: captions,
                        \.subtitleStyle.showBilingual,
                        writing: \.subtitleStyle.showBilingual
                    ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                cardDivider

                inspectorPicker(Text("Target Language"), width: 140) {
                    Picker("", selection: $coordinator.translationTargetLanguage) {
                        ForEach(Self.translationLanguages, id: \.code) { lang in
                            Text(lang.name).tag(lang.code)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                cardDivider

                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        coordinator.startTranslation()
                    } label: {
                        HStack {
                            if captions.isTranslatingSubtitles {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "translate")
                            }
                            Text(coordinator.recordingText(captions.isTranslatingSubtitles ? "Translating…" : "Translate Cues"))
                                .font(.system(size: 12, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(captions.isTranslatingSubtitles || captions.subtitleCues.isEmpty)

                    if let error = captions.translationError {
                        Text(error)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }
    }

    // MARK: - SRT Import / Export

    private var srtSection: some View {
        let captions = coordinator.captionSlice
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("SRT Subtitles")

            settingCard {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Button {
                            importSRTPanel()
                        } label: {
                            Label(coordinator.recordingText("Import .srt"), systemImage: "square.and.arrow.down")
                                .font(.system(size: 11.5, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            exportSRTPanel()
                        } label: {
                            Label(coordinator.recordingText("Export .srt"), systemImage: "square.and.arrow.up")
                                .font(.system(size: 11.5, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(captions.subtitleCues.isEmpty)
                    }

                    if let msg = srtStatusMessage {
                        Text(msg)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - Subtitle Style

    private var styleSection: some View {
        let captions = coordinator.captionSlice
        let style = captions.subtitleStyle
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Caption Style")

            settingCard {
                HStack {
                    Text(coordinator.recordingText("Burn / Preview Captions"))
                        .font(.system(size: 12.5))
                        .fixedSize(horizontal: false, vertical: coordinator.ownsSourceFile)
                    Spacer()
                    Toggle("", isOn: coordinator.undoableBinding(
                        reading: captions,
                        \.subtitleStyle.enabled,
                        writing: \.subtitleStyle.enabled
                    ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                if style.enabled {
                    cardDivider

                    inspectorPicker(Text("Position"), width: 150, style: .segmented) {
                        Picker("", selection: coordinator.undoableBinding(
                            reading: captions,
                            \.subtitleStyle.position,
                            writing: \.subtitleStyle.position
                        )) {
                            Text(coordinator.recordingText("Top")).tag(SubtitlePosition.top)
                            Text("Center").tag(SubtitlePosition.center)
                            Text(coordinator.recordingText("Bottom")).tag(SubtitlePosition.bottom)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    cardDivider

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Font Size")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int(style.fontSize)) pt")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Slider(
                            value: coordinator.coalescedUndoBinding(
                                reading: captions,
                                \.subtitleStyle.fontSize,
                                writing: \.subtitleStyle.fontSize
                            ),
                            in: 18...72,
                            step: 2,
                            onEditingChanged: coordinator.handleUndoableSliderEditingChanged
                        )
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    cardDivider

                    HStack {
                        Text(coordinator.recordingText("Backdrop Pill"))
                            .font(.system(size: 12.5))
                        Spacer()
                        Toggle("", isOn: coordinator.undoableBinding(
                            reading: captions,
                            \.subtitleStyle.backgroundEnabled,
                            writing: \.subtitleStyle.backgroundEnabled
                        ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    cardDivider

                    HStack {
                        Text(coordinator.recordingText("Drop Shadow"))
                            .font(.system(size: 12.5))
                        Spacer()
                        Toggle("", isOn: coordinator.undoableBinding(
                            reading: captions,
                            \.subtitleStyle.shadowEnabled,
                            writing: \.subtitleStyle.shadowEnabled
                        ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    // MARK: - Inline Cue Editor

    private var cueEditorSection: some View {
        let captions = coordinator.captionSlice
        let cues = captions.subtitleCues
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionLabel(Text(verbatim: coordinator.recordingText("Cues (%lld)", cues.count)))
                Spacer()
                Button {
                    coordinator.addSubtitleCue(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Add Cue"), systemImage: "plus")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            settingCard {
                if cues.isEmpty {
                    Text(coordinator.recordingText("No subtitles yet. Transcribe speech, import an .srt file, or add a cue manually."))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                } else {
                    let lastCueID = cues.last?.id
                    let showBilingual = captions.subtitleStyle.showBilingual
                    LazyVStack(spacing: 0) {
                        ForEach(cues) { cue in
                            SubtitleCueRowView(
                                coordinator: coordinator,
                                cue: cue,
                                isSelected: captions.selectedSubtitleCueID == cue.id,
                                showSecondary: showBilingual || cue.secondaryText != nil,
                                isLast: cue.id == lastCueID
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Panels

    private func importSRTPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try coordinator.importSRT(from: url)
                srtStatusMessage = coordinator.recordingText("Imported %lld cues.", coordinator.project.subtitleCues.count)
            } catch {
                srtStatusMessage = error.localizedDescription
            }
        }
    }

    private func exportSRTPanel() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        panel.nameFieldStringValue = "Subtitles.srt"
        panel.canCreateDirectories = true
        SavePanelPresentation.present(panel) { url in
            guard let url else { return }
            do {
                try coordinator.exportSRT(to: url)
                srtStatusMessage = coordinator.recordingText("Saved %@.", url.lastPathComponent)
            } catch {
                srtStatusMessage = error.localizedDescription
            }
        }
    }
}

private struct SubtitleCueRowView: View {
    let coordinator: EditorCoordinator
    let cue: SubtitleCue
    let isSelected: Bool
    let showSecondary: Bool
    let isLast: Bool

    private enum Field: Hashable {
        case primary
        case secondary
    }

    @FocusState private var focusedField: Field?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Button {
                        coordinator.selectSubtitleCue(cue.id)
                        coordinator.seek(to: cue.startTime, exact: true)
                    } label: {
                        Text("\(coordinator.formatTime(cue.startTime)) – \(coordinator.formatTime(cue.endTime))")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        coordinator.removeSubtitleCue(id: cue.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10))
                            .foregroundStyle(.red.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                }

                TextField(
                    coordinator.recordingText("Primary subtitle"),
                    text: Binding(
                        get: { cue.primaryText },
                        set: { newValue in
                            coordinator.updateSubtitleCueText(id: cue.id, primaryText: newValue)
                        }
                    ),
                    axis: .vertical
                )
                .focused($focusedField, equals: .primary)
                .onSubmit {
                    coordinator.commitUndoGroup(owner: .subtitleText(cueID: cue.id, isSecondary: false))
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))

                if showSecondary {
                    TextField(
                        coordinator.recordingText("Secondary (translated)"),
                        text: Binding(
                            get: { cue.secondaryText ?? "" },
                            set: { newValue in
                                coordinator.updateSubtitleCueText(
                                    id: cue.id,
                                    secondaryText: .some(newValue.isEmpty ? nil : newValue)
                                )
                            }
                        ),
                        axis: .vertical
                    )
                    .focused($focusedField, equals: .secondary)
                    .onSubmit {
                        coordinator.commitUndoGroup(owner: .subtitleText(cueID: cue.id, isSecondary: true))
                    }
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(isSelected ? Color.accentColor.opacity(0.08) : Color.clear)

            if !isLast {
                Divider()
                    .opacity(0.35)
                    .padding(.leading, 14)
            }
        }
        .onChange(of: focusedField) { previous, _ in
            switch previous {
            case .primary:
                coordinator.commitUndoGroup(owner: .subtitleText(cueID: cue.id, isSecondary: false))
            case .secondary:
                coordinator.commitUndoGroup(owner: .subtitleText(cueID: cue.id, isSecondary: true))
            case nil:
                break
            }
        }
        .onDisappear {
            coordinator.commitUndoGroup(owner: .subtitleText(cueID: cue.id, isSecondary: false))
            coordinator.commitUndoGroup(owner: .subtitleText(cueID: cue.id, isSecondary: true))
        }
    }
}
