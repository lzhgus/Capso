import EditorKit
import SpeechKit
import SwiftUI

struct AcousticTrimSheetView: View {
    @Bindable var coordinator: EditorCoordinator
    @Environment(\.dismiss) private var dismiss

    private var selectedCandidates: [AcousticCutCandidate] {
        coordinator.acousticCandidates.filter(\.isSelected)
    }

    private var canApply: Bool {
        !coordinator.isAnalyzingAcoustics && !selectedCandidates.isEmpty
    }

    private var totalSavedDuration: TimeInterval {
        selectedCandidates.reduce(0) { $0 + $1.duration }
    }

    private func cancelAndDismiss() {
        coordinator.cancelAcousticAnalysis()
        dismiss()
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            optionsBar
            Divider()
            candidateList
            Divider()
            footer
        }
        .frame(width: 560, height: 480)
        .onDisappear {
            coordinator.cancelAcousticAnalysis()
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(coordinator.recordingText("Smart Cut — Acoustic Pauses & Fillers"))
                    .font(.system(size: 15, weight: .semibold))
                Text(coordinator.recordingText("Review detected silences and filler words before applying cuts (reversible with ⌘Z)."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            FloatingCloseButton { cancelAndDismiss() }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var optionsBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(coordinator.recordingText("Min Pause"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(coordinator.recordingText("%.2fs", coordinator.acousticOptions.minPauseDuration))
                            .font(.system(size: 11, design: .monospaced))
                    }
                    Slider(value: $coordinator.acousticOptions.minPauseDuration, in: 0.25...2.0, step: 0.05)
                        .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(coordinator.recordingText("Breath Buffer"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        let milliseconds = Int(coordinator.acousticOptions.breathingBuffer * 1000)
                        let value = coordinator.ownsSourceFile
                            ? Text(coordinator.recordingText("%lldms", milliseconds))
                            : Text("\(milliseconds)ms")
                        value.font(.system(size: 11, design: .monospaced))
                    }
                    Slider(value: $coordinator.acousticOptions.breathingBuffer, in: 0.02...0.20, step: 0.01)
                        .controlSize(.small)
                }

                Button {
                    coordinator.startAcousticAnalysis()
                } label: {
                    Label(coordinator.recordingText("Re-analyze"), systemImage: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(coordinator.isAnalyzingAcoustics)
            }

            if coordinator.ownsSourceFile {
                ViewThatFits(in: .horizontal) {
                    filterRow
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 14) { filters }
                        HStack(spacing: 14) { selectionActions }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                filterRow
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.03))
    }

    private var filterRow: some View {
        HStack(spacing: 14) {
            filters
            Spacer()
            selectionActions
        }
    }

    @ViewBuilder private var filters: some View {
        Toggle(coordinator.recordingText("Silence Pauses"), isOn: $coordinator.acousticOptions.includeSilencePauses)
            .toggleStyle(.checkbox)
            .controlSize(.small)
        Toggle(coordinator.recordingText("Filler Words"), isOn: $coordinator.acousticOptions.includeFillerWords)
            .toggleStyle(.checkbox)
            .controlSize(.small)
        Toggle(coordinator.recordingText("Repeated Takes"), isOn: $coordinator.acousticOptions.includeRepeatedTakes)
            .toggleStyle(.checkbox)
            .controlSize(.small)
    }

    @ViewBuilder private var selectionActions: some View {
        Button(coordinator.recordingText("Select All")) {
            for idx in coordinator.acousticCandidates.indices {
                coordinator.acousticCandidates[idx].isSelected = true
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Color.accentColor)
        .disabled(coordinator.isAnalyzingAcoustics || coordinator.acousticCandidates.isEmpty)

        Button(coordinator.recordingText("Pauses Only")) {
            for idx in coordinator.acousticCandidates.indices {
                coordinator.acousticCandidates[idx].isSelected =
                    coordinator.acousticCandidates[idx].kind == .silencePause
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .disabled(coordinator.isAnalyzingAcoustics || coordinator.acousticCandidates.isEmpty)

        Button("None") {
            for idx in coordinator.acousticCandidates.indices {
                coordinator.acousticCandidates[idx].isSelected = false
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .disabled(coordinator.isAnalyzingAcoustics || coordinator.acousticCandidates.isEmpty)
    }

    private var candidateList: some View {
        Group {
            if coordinator.isAnalyzingAcoustics {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(coordinator.recordingText("Analyzing audio envelope and speech segments…"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = coordinator.acousticAnalysisError {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 24))
                        .foregroundStyle(Color(nsColor: .recoveryWarning))
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if coordinator.acousticCandidates.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 26))
                        .foregroundStyle(.green)
                    Text(coordinator.recordingText("No long pauses or filler segments detected."))
                        .font(.system(size: 13, weight: .medium))
                    Text(coordinator.recordingText("Try lowering the Min Pause threshold or transcribing speech first for filler detection."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach($coordinator.acousticCandidates) { $candidate in
                        HStack(spacing: 10) {
                            Toggle("", isOn: $candidate.isSelected)
                                .toggleStyle(.checkbox)
                                .labelsHidden()

                            Label(coordinator.recordingText(candidate.kind.displayName), systemImage: candidate.kind.systemImage)
                                .font(.system(size: 10.5, weight: .semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(badgeColor(for: candidate.kind).opacity(0.16), in: Capsule())
                                .foregroundStyle(badgeColor(for: candidate.kind))

                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(coordinator.formatTime(candidate.startTime)) → \(coordinator.formatTime(candidate.endTime))")
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                if let detail = coordinator.ownsSourceFile ? candidate.transcriptExcerpt : candidate.label {
                                    Text(detail)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            Text(coordinator.recordingText("%.2fs", -candidate.duration))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.orange)

                            Button {
                                coordinator.previewAcousticCandidate(candidate)
                            } label: {
                                Image(systemName: "play.circle")
                                    .font(.system(size: 14))
                            }
                            .buttonStyle(.plain)
                            .help(coordinator.recordingText("Audition segment in preview"))
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(coordinator.recordingText("%lld of %lld selected", selectedCandidates.count, coordinator.acousticCandidates.count))
                    .font(.system(size: 12, weight: .medium))
                Text(coordinator.recordingText("Estimated time saved: %.2fs", totalSavedDuration))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.green)
            }

            Spacer()

            Button("Cancel") {
                cancelAndDismiss()
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .keyboardShortcut(.cancelAction)

            Button(coordinator.recordingText("Apply %lld Cuts", selectedCandidates.count)) {
                guard canApply else { return }
                coordinator.applySelectedAcousticCuts()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(!canApply)
            .keyboardShortcut(canApply ? .defaultAction : nil)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func badgeColor(for kind: AcousticCutKind) -> Color {
        switch kind {
        case .silencePause: .orange
        case .fillerWord: .purple
        case .repeatedTake: .blue
        }
    }
}
