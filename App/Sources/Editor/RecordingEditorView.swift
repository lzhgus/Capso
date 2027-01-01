import SwiftUI
import EditorKit

struct RecordingEditorView: View {
    @Bindable var coordinator: EditorCoordinator

    @State private var showsTranscript = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ZStack {
                    EditorPreviewView(coordinator: coordinator)
                        .padding(16)
                        .animation(Animation.easeInOut(duration: 0.2), value: coordinator.project.backgroundStyle.enabled)
                        .animation(Animation.easeInOut(duration: 0.15), value: coordinator.project.backgroundStyle.padding)
                        .animation(Animation.easeInOut(duration: 0.15), value: coordinator.project.backgroundStyle.cornerRadius)
                        .animation(Animation.easeInOut(duration: 0.15), value: coordinator.project.backgroundStyle.shadowEnabled)

                    if coordinator.isExporting {
                        exportOverlay
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()

                VStack(spacing: 8) {
                    EditorPlaybackControls(coordinator: coordinator)
                        .frame(height: 32)
                    EditorTimelineView(coordinator: coordinator)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            VStack(spacing: 0) {
                EditorTabs(transcript: $showsTranscript)
                    .frame(height: 26)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                if showsTranscript {
                    TranscriptPanel(coordinator: coordinator)
                } else {
                    EditorSettingsPanel(coordinator: coordinator)
                        .onDisappear { coordinator.endEditTransaction() }
                }
            }
            .frame(width: 280)
        }
        .onChange(of: coordinator.blurFollow.revealEffects) { showsTranscript = false }
    }

    private var exportOverlay: some View {
        ZStack {
            Rectangle()
                .fill(.black.opacity(0.24))
                .ignoresSafeArea()

            VStack(spacing: 12) {
                ProgressView(value: coordinator.exportProgress)
                    .progressViewStyle(.linear)
                    .frame(width: 220)

                Text(coordinator.exportStatusMessage ?? "Exporting…")
                    .font(.system(size: 13, weight: .medium))

                Text("The editor will close when the export is finished.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Button("Cancel") {
                    coordinator.cancelExport()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
        }
        .transition(.opacity)
    }
}

private struct EditorTabs: NSViewRepresentable {
    @Binding var transcript: Bool

    @MainActor final class Target: NSObject {
        let selection: Binding<Bool>
        init(_ selection: Binding<Bool>) { self.selection = selection }
        @objc func changed(_ sender: NSSegmentedControl) { selection.wrappedValue = sender.selectedSegment == 1 }
    }

    func makeCoordinator() -> Target { Target($transcript) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: [String(localized: "Effects"), String(localized: "Transcript")],
                                         trackingMode: .selectOne, target: context.coordinator, action: #selector(Target.changed))
        control.segmentDistribution = .fillEqually
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        control.selectedSegment = transcript ? 1 : 0
    }
}
