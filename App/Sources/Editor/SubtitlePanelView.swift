import AppKit
import EditorKit
import SpeechKit
import SwiftUI
import TranslationKit
import UniformTypeIdentifiers

struct SubtitlePanelView: EditorInspectorStyling {
    @Bindable var coordinator: EditorCoordinator
    @State private var srtStatusMessage: String?

    private var translationLanguages: [(code: String, name: String)] {
        LanguagePreference.sortedLanguages()
    }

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
                HStack {
                    Text(coordinator.recordingText("Language"))
                        .font(.system(size: 12.5))
                    Spacer()
                    Picker("", selection: $coordinator.transcriptionLocaleID) {
                        ForEach(LocalSpeechTranscriber.speechLocaleOptions) { item in
                            Text(coordinator.recordingText(item.name)).tag(item.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 145)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                cardDivider

                HStack {
                    Text(coordinator.recordingText("Audio Source"))
                        .font(.system(size: 12.5))
                    Spacer()
                    Picker("", selection: $coordinator.transcriptionSource) {
                        ForEach(SpeechTranscriptionSource.allCases) { src in
                            Text(coordinator.recordingText(src.displayName)).tag(src)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 145)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                cardDivider

                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        Task { await coordinator.transcribeAudio() }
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
                        Task { await coordinator.analyzeAcousticCuts() }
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
        VStack(alignment: .leading, spacing: 8) {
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
                    Toggle("", isOn: coordinator.undoableBinding(\.subtitleStyle.showBilingual))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                cardDivider

                HStack {
                    Text("Target Language")
                        .font(.system(size: 12.5))
                    Spacer()
                    Picker("", selection: $coordinator.translationTargetLanguage) {
                        ForEach(translationLanguages, id: \.code) { lang in
                            Text(lang.name).tag(lang.code)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 140)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                cardDivider

                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        Task { await coordinator.translateSubtitles() }
                    } label: {
                        HStack {
                            if coordinator.isTranslatingSubtitles {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "translate")
                            }
                            Text(coordinator.recordingText(coordinator.isTranslatingSubtitles ? "Translating…" : "Translate Cues"))
                                .font(.system(size: 12, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(coordinator.isTranslatingSubtitles || coordinator.project.subtitleCues.isEmpty)

                    if let error = coordinator.translationError {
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
        VStack(alignment: .leading, spacing: 8) {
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
                        .disabled(coordinator.project.subtitleCues.isEmpty)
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
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Caption Style")

            settingCard {
                HStack {
                    Text(coordinator.recordingText("Burn / Preview Captions"))
                        .font(.system(size: 12.5))
                    Spacer()
                    Toggle("", isOn: coordinator.undoableBinding(\.subtitleStyle.enabled))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                if coordinator.project.subtitleStyle.enabled {
                    cardDivider

                    HStack {
                        Text("Position")
                            .font(.system(size: 12.5))
                        Spacer()
                        Picker("", selection: coordinator.undoableBinding(\.subtitleStyle.position)) {
                            Text(coordinator.recordingText("Top")).tag(SubtitlePosition.top)
                            Text("Center").tag(SubtitlePosition.center)
                            Text(coordinator.recordingText("Bottom")).tag(SubtitlePosition.bottom)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .frame(width: 150)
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
                            Text("\(Int(coordinator.project.subtitleStyle.fontSize)) pt")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Slider(
                            value: coordinator.coalescedUndoBinding(\.subtitleStyle.fontSize),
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
                        Toggle("", isOn: coordinator.undoableBinding(\.subtitleStyle.backgroundEnabled))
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
                        Toggle("", isOn: coordinator.undoableBinding(\.subtitleStyle.shadowEnabled))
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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionLabel(Text(verbatim: coordinator.recordingText("Cues (%lld)", coordinator.project.subtitleCues.count)))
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
                if coordinator.project.subtitleCues.isEmpty {
                    Text(coordinator.recordingText("No subtitles yet. Transcribe speech, import an .srt file, or add a cue manually."))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                } else {
                    VStack(spacing: 0) {
                        ForEach(coordinator.project.subtitleCues) { cue in
                            cueRow(cue)
                            if cue.id != coordinator.project.subtitleCues.last?.id {
                                cardDivider
                            }
                        }
                    }
                }
            }
        }
    }

    private func cueRow(_ cue: SubtitleCue) -> some View {
        let isSelected = coordinator.selectedSubtitleCueID == cue.id
        return VStack(alignment: .leading, spacing: 6) {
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
                        var copy = cue
                        copy.primaryText = newValue
                        coordinator.updateSubtitleCue(copy)
                    }
                ),
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 11.5))

            if coordinator.project.subtitleStyle.showBilingual || cue.secondaryText != nil {
                TextField(
                    coordinator.recordingText("Secondary (translated)"),
                    text: Binding(
                        get: { cue.secondaryText ?? "" },
                        set: { newValue in
                            var copy = cue
                            copy.secondaryText = newValue.isEmpty ? nil : newValue
                            coordinator.updateSubtitleCue(copy)
                        }
                    ),
                    axis: .vertical
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isSelected ? Color.accentColor.opacity(0.08) : Color.clear)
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
