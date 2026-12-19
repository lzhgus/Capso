import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MotionKit
import SharedKit
import ExportKit

struct EditorPlaybackControls: View {
    @Bindable var coordinator: EditorCoordinator

    var body: some View {
        HStack(spacing: 8) {
            // Transport Controls
            HStack(spacing: 2) {
                Button {
                    coordinator.stepFrame(forward: false)
                } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 11))
                        .frame(width: 22, height: 24)
                }
                .buttonStyle(.plain)
                .help("Previous Frame (←)")

                Button(action: { coordinator.togglePlayback() }) {
                    Image(systemName: coordinator.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 28, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.space, modifiers: [])

                Button {
                    coordinator.stepFrame(forward: true)
                } label: {
                    Image(systemName: "forward.frame.fill")
                        .font(.system(size: 11))
                        .frame(width: 22, height: 24)
                }
                .buttonStyle(.plain)
                .help("Next Frame (→)")
            }

            // Time display (isolated subview)
            HStack(spacing: 4) {
                PlaybackCurrentTimeText(coordinator: coordinator)
                Text("/")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Text(coordinator.formatTime(coordinator.effectiveOutputDuration))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            Divider()
                .frame(height: 16)

            // Undo / Redo buttons
            HStack(spacing: 2) {
                Button {
                    coordinator.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(!coordinator.canUndo)
                .opacity(coordinator.canUndo ? 1 : 0.35)
                .help("Undo (⌘Z)")

                Button {
                    coordinator.redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(!coordinator.canRedo)
                .opacity(coordinator.canRedo ? 1 : 0.35)
                .help("Redo (⇧⌘Z)")
            }

            // Add Menu
            Menu {
                Section("Timeline") {
                    Button {
                        coordinator.addCut(at: coordinator.currentTime)
                    } label: {
                        Label("Cut Region", systemImage: "scissors")
                    }

                    Button {
                        coordinator.addSpeedSegment(at: coordinator.currentTime, rate: 2.0)
                    } label: {
                        Label("Speed (2x)", systemImage: "gauge.with.needle")
                    }

                    Button {
                        coordinator.addFreezeFrame(at: coordinator.currentTime)
                    } label: {
                        Label("Freeze Frame", systemImage: "snowflake")
                    }

                    Button {
                        coordinator.addMarker(at: coordinator.currentTime)
                    } label: {
                        Label("Marker", systemImage: "diamond")
                    }
                }

                Section("Visual Effects") {
                    Button {
                        coordinator.addZoomSegment(at: coordinator.currentTime)
                    } label: {
                        Label("Zoom", systemImage: "magnifyingglass")
                    }

                    Button {
                        coordinator.addMotion3DEffect(at: coordinator.currentTime)
                    } label: {
                        Label("3D Motion", systemImage: "cube")
                    }

                    Button {
                        coordinator.addBlurEffect(at: coordinator.currentTime)
                    } label: {
                        Label("Blur", systemImage: "drop.fill")
                    }

                    Button {
                        coordinator.addSpotlightEffect(at: coordinator.currentTime)
                    } label: {
                        Label("Spotlight", systemImage: "light.max")
                    }
                }

                Section("Overlays & Captions") {
                    Button {
                        coordinator.addStickerEffect(at: coordinator.currentTime)
                    } label: {
                        Label("Sticker", systemImage: "face.smiling")
                    }

                    Button {
                        if let first = BuiltInMotionTemplates.all.first {
                            coordinator.addHTMLOverlay(template: first, at: coordinator.currentTime)
                        }
                    } label: {
                        Label("HTML Motion", systemImage: "sparkles.rectangle.stack")
                    }

                    Button {
                        coordinator.addSubtitleCue(at: coordinator.currentTime)
                    } label: {
                        Label("Subtitle Cue", systemImage: "captions.bubble")
                    }
                }
            } label: {
                Label("Add", systemImage: "plus")
                    .labelStyle(.titleAndIcon)
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer(minLength: 8)

            // Export Controls Bar
            if coordinator.isExporting {
                VStack(alignment: .trailing, spacing: 3) {
                    Text(coordinator.exportStatusMessage ?? "Exporting…")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 6) {
                        ProgressView(value: coordinator.exportProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 140)
                            .controlSize(.small)
                        Text("\(Int(coordinator.exportProgress * 100))%")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                }
            } else {
                HStack(spacing: 6) {
                    Picker("Format", selection: $coordinator.outputFormat) {
                        ForEach(EditorOutputFormat.allCases) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 68)
                    .help("Output format")

                    if coordinator.outputFormat.supportsVideoCodecSelection {
                        Picker("Codec", selection: $coordinator.exportCodec) {
                            Text("H.264").tag(VideoCodec.h264)
                            Text("HEVC").tag(VideoCodec.hevc)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                        .frame(width: 72)
                        .help("Video codec")
                    }

                    if coordinator.outputFormat.supportsQualitySelection {
                        Picker("Quality", selection: $coordinator.exportQuality) {
                            Text("Maximum").tag(ExportQuality.maximum)
                            Text("Social").tag(ExportQuality.social)
                            Text("Web").tag(ExportQuality.web)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                        .frame(width: 86)
                        .help("Export quality preset")
                    }

                    Button(action: { exportToFile() }) {
                        Label("Save", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button(action: { exportToClipboard() }) {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private func exportToFile() {
        let outputFormat = coordinator.outputFormat
        let codec = coordinator.exportCodec
        let quality = coordinator.exportQuality

        let panel = NSSavePanel()
        panel.allowedContentTypes = [outputFormat.contentType]
        panel.nameFieldStringValue = outputFormat.defaultFilename
        panel.canCreateDirectories = true

        SavePanelPresentation.present(panel) { url in
            guard let url else { return }
            Task {
                do {
                    _ = try await coordinator.exportVideo(
                        format: outputFormat.exportFormat,
                        quality: quality,
                        codec: codec,
                        destination: url,
                        copiedToClipboard: false
                    )
                    // Persistent editor window: do NOT auto-close after export.
                    // The non-blocking completion banner offers "Reveal in Finder".
                } catch {
                    showExportError(error)
                }
            }
        }
    }

    private func exportToClipboard() {
        let outputFormat = coordinator.outputFormat
        let codec = coordinator.exportCodec
        let quality = coordinator.exportQuality

        let tempDir = FileManager.default.temporaryDirectory
        let tempURL = tempDir
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(outputFormat.fileExtension)

        Task {
            do {
                let url = try await coordinator.exportVideo(
                    format: outputFormat.exportFormat,
                    quality: quality,
                    codec: codec,
                    destination: tempURL,
                    copiedToClipboard: true
                )
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([url as NSURL])
                // Persistent editor window: do NOT auto-close after export.
            } catch {
                showExportError(error)
            }
        }
    }

    @MainActor
    private func showExportError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Export Failed")
        alert.informativeText = String(describing: error)
        alert.alertStyle = .warning
        alert.runModal()
    }
}

private struct PlaybackCurrentTimeText: View {
    let coordinator: EditorCoordinator

    var body: some View {
        Text(coordinator.formatTime(coordinator.currentTime))
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
    }
}
