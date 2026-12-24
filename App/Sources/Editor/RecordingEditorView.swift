import SwiftUI
import EditorKit
import Translation

struct RecordingEditorView: View {
    @Bindable var coordinator: EditorCoordinator
    var onEditedChanged: (Bool) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var animate: Bool { !coordinator.ownsSourceFile || !reduceMotion }

    var body: some View {
        let canvas = coordinator.canvasSlice
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    EditorPreviewView(coordinator: coordinator)
                        .padding(16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .animation(animate ? .easeInOut(duration: 0.2) : nil, value: canvas.backgroundEnabled)
                        .animation(animate ? .easeInOut(duration: 0.15) : nil, value: canvas.backgroundShadowEnabled)

                    if let banner = coordinator.lastExportBanner, !coordinator.isExporting {
                        exportCompletionBanner(banner)
                            .padding(.top, 12)
                            .padding(.horizontal, 16)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    if coordinator.isExporting {
                        exportOverlay
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(animate ? .easeInOut(duration: 0.2) : nil, value: coordinator.lastExportBanner?.id)

                Divider()

                VStack(spacing: 8) {
                    EditorPlaybackControls(coordinator: coordinator)
                        .frame(height: 32)
                    EditorTimelineView(coordinator: coordinator)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(height: 294)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            EditorSettingsPanel(coordinator: coordinator)
                .frame(width: 310)
        }
        .sheet(isPresented: $coordinator.showingAcousticTrimSheet) {
            AcousticTrimSheetView(coordinator: coordinator)
        }
        .translationTask(coordinator.translationBridge.configuration) { session in
            await coordinator.translationBridge.handleTranslationTask(session: session)
        }
        .onChange(of: coordinator.hasUnsavedRecording, initial: true) { _, edited in
            if coordinator.ownsSourceFile { onEditedChanged(edited) }
        }
        .onAppear {
            coordinator.translationBridge.markAttached(true)
        }
        .onDisappear {
            coordinator.translationBridge.markAttached(false)
        }
    }

    private func exportCompletionBanner(_ banner: EditorCoordinator.ExportCompletionBanner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.green)

            VStack(alignment: .leading, spacing: 1) {
                Text(coordinator.completionMessage(for: banner))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)

                Text(coordinator.recordingText("You can continue editing or export another format."))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button {
                coordinator.revealLastExportInFinder()
            } label: {
                Label(coordinator.recordingText("Reveal in Finder"), systemImage: "folder")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            FloatingCloseButton(label: coordinator.recordingText("Dismiss")) {
                coordinator.dismissExportBanner()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.green.opacity(0.3), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
    }

    private var exportOverlay: some View {
        ZStack {
            Rectangle()
                .fill(.black.opacity(0.24))
                .ignoresSafeArea()

            VStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text(coordinator.exportMessage)
                        .font(.system(size: 13, weight: .medium))
                    Text("\(Int((coordinator.exportProgress * 100).rounded()))%")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                }

                ProgressView(value: coordinator.exportProgress)
                    .progressViewStyle(.linear)
                    .frame(width: 220)

                if !coordinator.ownsSourceFile {
                    Text("The editor will stay open so you can export additional formats.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }
}
