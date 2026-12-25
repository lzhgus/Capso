import SwiftUI
import EditorKit
import Translation

struct EditorBannerLayoutSnapshot: Equatable {
    var previewBounds: CGRect = .zero
    var bannerFrame: CGRect = .zero
    var revealButtonFrame: CGRect = .zero
}

struct EditorBannerLayoutSnapshotKey: PreferenceKey {
    static let defaultValue = EditorBannerLayoutSnapshot()

    static func reduce(value: inout EditorBannerLayoutSnapshot, nextValue: () -> EditorBannerLayoutSnapshot) {
        let next = nextValue()
        if next.previewBounds != .zero {
            value.previewBounds = next.previewBounds
        }
        if next.bannerFrame != .zero {
            value.bannerFrame = next.bannerFrame
        }
        if next.revealButtonFrame != .zero {
            value.revealButtonFrame = next.revealButtonFrame
        }
    }
}

struct RecordingEditorView: View {
    @Bindable var coordinator: EditorCoordinator
    var onEditedChanged: (Bool) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let timelineContainerHeight: CGFloat = 294

    static func showsRevealInFinder(for banner: EditorCoordinator.ExportCompletionBanner) -> Bool {
        !banner.copiedToClipboard
    }

    private var animate: Bool { !coordinator.ownsSourceFile || !reduceMotion }

    var body: some View {
        let canvas = coordinator.canvasSlice
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ZStack(alignment: .topTrailing) {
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
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: EditorBannerLayoutSnapshotKey.self,
                            value: EditorBannerLayoutSnapshot(previewBounds: geo.frame(in: .global))
                        )
                    }
                )
                .animation(animate ? .easeInOut(duration: 0.2) : nil, value: coordinator.lastExportBanner?.id)

                Divider()

                timelineContainerContent
                    .frame(height: Self.timelineContainerHeight)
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

    var timelineContainerContent: some View {
        VStack(spacing: 6) {
            EditorPlaybackControls(coordinator: coordinator)
                .frame(height: 30)
            EditorTimelineView(coordinator: coordinator)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    func exportCompletionBanner(_ banner: EditorCoordinator.ExportCompletionBanner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.green)

            VStack(alignment: .leading, spacing: 1) {
                Text(coordinator.completionMessage(for: banner))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(coordinator.recordingText("You can continue editing or export another format."))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if Self.showsRevealInFinder(for: banner) {
                Button {
                    coordinator.revealLastExportInFinder()
                } label: {
                    Label(coordinator.recordingText("Reveal in Finder"), systemImage: "folder")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("editor.exportBanner.revealInFinder")
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: EditorBannerLayoutSnapshotKey.self,
                            value: EditorBannerLayoutSnapshot(revealButtonFrame: geo.frame(in: .global))
                        )
                    }
                )
            }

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
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: EditorBannerLayoutSnapshotKey.self,
                    value: EditorBannerLayoutSnapshot(bannerFrame: geo.frame(in: .global))
                )
            }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.exportBanner")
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
