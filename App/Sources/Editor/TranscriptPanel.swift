import EditorKit
import SwiftUI

@MainActor @Observable
final class TranscriptSelection {
    @ObservationIgnored weak var reader: TranscriptTextView?
    private(set) var anchor: Int?
    private(set) var head: Int?
    var word: Int?
    var editing = false
    var message: String?
    var seam: Double?
    var range: ClosedRange<Int>? {
        guard let anchor, let head else { return nil }
        return min(anchor, head)...max(anchor, head)
    }

    func select(_ index: Int?, extending: Bool = false) {
        if !extending || anchor == nil { anchor = index }
        head = index
        word = nil
        message = nil
    }

    func auditionCut(in cuts: [TrimRegion], at time: Double) -> TrimRegion? {
        if range != nil, let seam,
           let cut = cuts.first(where: { $0.startTime <= seam && seam <= $0.endTime }) { return cut }
        func distance(_ cut: TrimRegion) -> Double {
            max(0, cut.startTime - time, time - cut.endTime)
        }
        return cuts.min { distance($0) < distance($1) }
    }
}

struct TranscriptPanel: View {
    let coordinator: EditorCoordinator
    @State private var selection = TranscriptSelection()
    @State private var confirm = false

    private var transcript: Transcript? { coordinator.project.transcript }
    private var unavailable: String? {
        if #unavailable(macOS 26) { return String(localized: "Text-based editing requires macOS 26 or later.") }
        if coordinator.outputFormat == .gif || !coordinator.hasAudio {
            return String(localized: "This recording has no audio to transcribe.")
        }
        if coordinator.project.isAllAudioMuted {
            return String(localized: "Unmute an audio track to transcribe.")
        }
        if coordinator.captionLanguages?.engine == .legacy { return SpeechCaptionError.unavailable.errorDescription }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if coordinator.isGeneratingCaptions && coordinator.recognizingTranscript {
                progress
            } else if let transcript {
                header
                Divider()
                if let notice = notice(for: transcript) {
                    Text(verbatim: notice)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(9)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                        .padding(.horizontal, 14)
                        .padding(.top, 10)
                }
                TranscriptReader(coordinator: coordinator, selection: selection, transcript: transcript)
                if selection.editing {
                    Text("Only the text and matching captions change. Video and audio stay the same.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(12)
                }
                if !coordinator.project.trimRegions.isEmpty {
                    Divider()
                    footer
                }
            } else {
                welcome.frame(maxHeight: coordinator.chaptersEnabled ? .infinity : nil)
            }
            if let page = coordinator.transcriptPage {
                TranscriptShareControls(state: page.state(for: coordinator.project), enabled: page.enabled,
                    sharing: Binding(get: { coordinator.project.showTranscriptOnSharePage }, set: { enabled in
                        selection.reader?.finishEditing()
                        coordinator.setTranscriptSharing(enabled)
                    }), retry: coordinator.retryTranscriptSharing)
            }
            if transcript != nil && !coordinator.recognizingTranscript && coordinator.chaptersEnabled {
                Divider()
                HStack(spacing: 8) {
                    Text("Chapters")
                    Spacer()
                    Text(coordinator.project.chapters.count.formatted())
                        .monospacedDigit().foregroundStyle(.secondary)
                    Button("Suggest") {
                        selection.reader?.finishEditing()
                        coordinator.suggestChapters()
                    }
                    .controlSize(.small)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(coordinator.isExporting)
        .task(id: coordinator.transcriptPage?.lookup) { await coordinator.transcriptPage?.refresh() }
        .task { await coordinator.loadCaptionLanguages() }
        .onChange(of: coordinator.isGeneratingCaptions) { _, generating in
            if generating && coordinator.recognizingTranscript { selection.select(nil) }
        }
        .alert("Replace the corrected transcript?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Transcribe Again", role: .destructive) { recognize() }
        } message: {
            Text("Transcribing again replaces your text corrections. Cuts and captions stay the same.")
        }
    }

    private var feedback: String? {
        if coordinator.transcriptCancelled { return String(localized: "Transcription cancelled.") }
        if coordinator.statusIsTranscript || coordinator.captionLanguages == nil {
            return coordinator.captionStatusMessage
        }
        return nil
    }

    private func notice(for transcript: Transcript) -> String? {
        if let message = selection.message ?? feedback ?? unavailable { return message }
        if transcript.detector == nil {
            return String(localized: "Transcribe again to edit this older transcript by pause.")
        }
        if !transcript.hasSelectableUnits(duration: coordinator.duration) {
            return String(localized: "No clear pauses found. You can correct words here and cut video in the timeline.")
        }
        let audible = coordinator.project.audioTracks.filter { $0.effectiveVolume > 0 }.map(\.id)
        if !coordinator.project.audioTracks.isEmpty && audible != transcript.trackIDs {
            return String(localized: "Audio tracks changed. Transcribe again to update the text.")
        }
        return nil
    }

    private var welcome: some View {
        VStack(spacing: 12) {
            Text("Edit Video with Text").font(.system(size: 14, weight: .semibold))
            if let unavailable {
                Text(verbatim: unavailable)
            } else {
                Text("Turn speech into text, then delete the parts you don’t want. Transcription runs on this Mac. Nothing is uploaded.")
                    .foregroundStyle(.secondary)
                if !coordinator.project.captions.isEmpty {
                    Text("Existing captions will be kept.").foregroundStyle(.secondary)
                }
                language
                if let feedback { Text(verbatim: feedback) }
                generate.buttonStyle(.borderedProminent)
            }
        }
        .font(.system(size: 12))
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 26)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack { language.fixedSize(); Spacer(minLength: 6); generate.fixedSize() }
            VStack(spacing: 6) { language; generate }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private var language: some View {
        RecognitionLanguagePicker(coordinator: coordinator)
            .fixedSize()
            .disabled(coordinator.isGeneratingCaptions || coordinator.captionLanguages == nil)
    }

    private var generate: some View {
        Button {
            selection.reader?.finishEditing()
            if transcript?.hasCorrections == true { confirm = true } else { recognize() }
        } label: {
            if feedback != nil { Text("Retry") }
            else if transcript == nil { Text("Transcribe") }
            else { Text("Transcribe Again") }
        }
        .disabled(unavailable != nil || !coordinator.canGenerateCaptions &&
                  (coordinator.captionLanguages != nil || coordinator.captionStatusMessage == nil))
    }

    private func recognize() {
        guard #available(macOS 26, *) else { return }
        selection.message = nil
        Task {
            await coordinator.loadCaptionLanguages()
            await coordinator.generateTranscript()
        }
    }

    private var progress: some View {
        VStack(spacing: 12) {
            if case .downloading(let locale, let progress) = coordinator.captionPhase {
                let language = coordinator.captionLanguages?.label(for: locale) ?? CaptionLanguages.name(locale)
                Text("Downloading speech model for \(language)…")
                ProgressView(progress).progressViewStyle(.linear)
            } else {
                ProgressView().controlSize(.small)
                Text("Transcribing on this Mac…")
            }
            Button("Cancel") { coordinator.cancelCaptionGeneration() }
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }

    private var footer: some View {
        let cuts = coordinator.project.trimRegions
        let seconds = cuts.reduce(0) { $0 + $1.duration }.formatted(.number.precision(.fractionLength(1)))
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                summary(seconds, cuts.count).fixedSize()
                Spacer(minLength: 0)
                seamButtons(cuts)
            }
            VStack(spacing: 5) {
                summary(seconds, cuts.count)
                seamButtons(cuts)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func summary(_ seconds: String, _ count: Int) -> some View {
        Text("Cuts: \(count) · \(seconds) s")
            .foregroundStyle(.secondary)
    }

    private func seamButtons(_ cuts: [TrimRegion]) -> some View {
        HStack(spacing: 6) {
            if selection.range != nil, selection.reader?.canRestore == true {
                Button("Restore") { selection.reader?.toggleCut() }
            }
            Button("Play Seam") {
                if let cut = selection.auditionCut(in: cuts, at: coordinator.currentTime) { coordinator.auditionSeam(cut) }
            }
            .fixedSize()
        }
        .fixedSize()
    }
}

private struct TranscriptReader: NSViewRepresentable {
    let coordinator: EditorCoordinator
    let selection: TranscriptSelection
    let transcript: Transcript

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let text = TranscriptTextView(frame: scroll.contentView.bounds)
        text.configure(editor: coordinator, selection: selection)
        scroll.documentView = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TranscriptTextView else { return }
        view.refresh(transcript: transcript, cuts: coordinator.project.trimRegions)
        view.track(time: coordinator.currentTime, playing: coordinator.isPlaying)
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: ()) {
        (view.documentView as? TranscriptTextView)?.finishEditing()
    }
}
