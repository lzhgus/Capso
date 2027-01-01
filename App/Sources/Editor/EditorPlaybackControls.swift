import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SharedKit
import ExportKit

struct AddEffectButtons: View {
    let coordinator: EditorCoordinator

    var body: some View {
        Button {
            coordinator.addCut(at: coordinator.currentTime)
        } label: {
            Label("Cut", systemImage: "scissors")
        }

        Button {
            coordinator.addZoomSegment(at: coordinator.currentTime)
        } label: {
            Label("Zoom", systemImage: "magnifyingglass")
        }

        Button {
            coordinator.addBlurEffect(at: coordinator.currentTime)
        } label: {
            Label("Blur", systemImage: "drop.fill")
        }

        Button {
            coordinator.addSpeedSegment(at: coordinator.currentTime)
        } label: {
            Label("Speed", systemImage: "speedometer")
        }
        Divider()
        Button { coordinator.addAnnotation(at: coordinator.currentTime) } label: {
            Label("Highlight Box", systemImage: "rectangle")
        }
        Button { coordinator.addAnnotation(at: coordinator.currentTime, arrow: true) } label: {
            Label("Arrow", systemImage: "arrow.up.right")
        }
    }
}

// Observe the playback clock separately so the effect menus stay intact between ticks.
private struct PlaybackTimeLabel: View {
    let coordinator: EditorCoordinator

    var body: some View {
        Text(coordinator.formatTime(coordinator.effectiveCurrentTime))
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
    }
}

struct EditorPlaybackControls: View {
    @Bindable var coordinator: EditorCoordinator

    private func showing(_ destination: BlurExportPrompt.Destination) -> Binding<Bool> {
        Binding(
            get: { coordinator.blurFollow.exportPrompt?.destination == destination },
            set: { presented in
                if !presented, coordinator.blurFollow.exportPrompt?.destination == destination {
                    coordinator.blurFollow.exportPrompt = nil
                }
            }
        )
    }

    @ViewBuilder private var exportPopover: some View {
        let session = coordinator.blurFollow
        if let prompt = session.exportPrompt, let warning = prompt.warning {
            BlurWarningPopover(warning: warning, review: {
                session.exportPrompt = nil
                coordinator.reviewBlur(id: warning.segmentID, time: warning.time)
            }) {
                session.exportPrompt = nil
                prompt.perform(coordinator)
            }
        } else if let progress = session.progress {
            VStack(alignment: .leading, spacing: 9) {
                Text("Still following the content…").fontWeight(.semibold)
                Text("Export starts when this finishes.")
                HStack {
                    ProgressView(value: progress).progressViewStyle(.linear)
                    Text(progress.formatted(.percent)).monospacedDigit()
                }
                Button("Cancel") { session.exportPrompt = nil }
                    .keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(16).frame(width: 330)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            // Play/Pause
            Button(action: { coordinator.togglePlayback() }) {
                Image(systemName: coordinator.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])

            // Time display
            PlaybackTimeLabel(coordinator: coordinator)

            Text("/")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            Text(coordinator.formatTime(coordinator.project.effectiveDuration))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)

            Divider()
                .frame(height: 18)

            Menu {
                AddEffectButtons(coordinator: coordinator)
            } label: {
                Label("Add Effect", systemImage: "plus")
                    .labelStyle(.titleAndIcon)
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .controlSize(.small)

            HStack(spacing: 4) {
                Button { coordinator.undo() } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .disabled(!coordinator.canUndo)
                .help("Undo")

                Button { coordinator.redo() } label: {
                    Label("Redo", systemImage: "arrow.uturn.forward")
                }
                .disabled(!coordinator.canRedo)
                .help("Redo")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            if coordinator.isExporting {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(coordinator.exportStatusMessage ?? "Exporting…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        ProgressView(value: coordinator.exportProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 160)
                            .controlSize(.small)
                        Text("\(Int(coordinator.exportProgress * 100))%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                }
            } else {
                Text(verbatim: coordinator.estimatedExportSizeText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .help("Estimated Size")

                Button {
                    coordinator.requestExport(.save, perform: Self.exportToFile)
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .popover(isPresented: showing(.save), arrowEdge: .top) { exportPopover }

                Button {
                    coordinator.requestExport(.copy, perform: Self.exportToClipboard)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .popover(isPresented: showing(.copy), arrowEdge: .top) { exportPopover }
            }
        }
    }

    private static func exportToFile(_ coordinator: EditorCoordinator) {
        let outputFormat = coordinator.outputFormat
        let panel = NSSavePanel()
        panel.allowedContentTypes = [outputFormat.contentType]
        panel.nameFieldStringValue = outputFormat.defaultFilename
        panel.canCreateDirectories = true

        SavePanelPresentation.present(panel) { url in
            coordinator.onRestoreFocus?()
            guard let url else { return }
            Task {
                do {
                    _ = try await coordinator.exportVideo(
                        format: outputFormat.exportFormat,
                        quality: coordinator.exportQuality,
                        codec: coordinator.videoCodec,
                        destination: url
                    )
                    // Close the editor window on successful export
                    coordinator.closeEditor()
                } catch {
                    await showExportError(error)
                }
            }
        }
    }

    private static func exportToClipboard(_ coordinator: EditorCoordinator) {
        let outputFormat = coordinator.outputFormat
        let tempDir = FileManager.default.temporaryDirectory
        let tempURL = tempDir
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(outputFormat.fileExtension)

        Task {
            do {
                let url = try await coordinator.exportVideo(
                    format: outputFormat.exportFormat,
                    quality: coordinator.exportQuality,
                    codec: coordinator.videoCodec,
                    destination: tempURL
                )
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([url as NSURL])
                // Close the editor window on successful export
                coordinator.closeEditor()
            } catch {
                await showExportError(error)
            }
        }
    }

    @MainActor
    private static func showExportError(_ error: Error) {
        if error is CancellationError { return }
        if case ExportError.cancelled = error { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Export Failed")
        alert.informativeText = String(describing: error)
        alert.alertStyle = .warning
        alert.runModal()
    }
}
