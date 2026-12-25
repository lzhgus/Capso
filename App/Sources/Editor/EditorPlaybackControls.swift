import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MotionKit
import SharedKit
import ExportKit

struct EditorPlaybackLayoutSnapshot: Equatable {
    enum ExportMode: Equatable {
        case inlinePickers
        case compactMenu
        case compactMenuIconOnly
    }

    var exportMode: ExportMode?
    var estimatedSizeFrame: CGRect = .zero
}

struct EditorPlaybackLayoutSnapshotKey: PreferenceKey {
    static let defaultValue = EditorPlaybackLayoutSnapshot()

    static func reduce(value: inout EditorPlaybackLayoutSnapshot, nextValue: () -> EditorPlaybackLayoutSnapshot) {
        let next = nextValue()
        if let mode = next.exportMode {
            value.exportMode = mode
        }
        if next.estimatedSizeFrame != .zero {
            value.estimatedSizeFrame = next.estimatedSizeFrame
        }
    }
}

struct EditorPlaybackControls: View {
    @Bindable var coordinator: EditorCoordinator

    private var isRecording: Bool { coordinator.ownsSourceFile }

    var body: some View {
        let playback = coordinator.playbackSlice
        HStack(spacing: 5) {
            // Transport Controls
            HStack(spacing: 1) {
                Button {
                    coordinator.stepFrame(forward: false)
                } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 11))
                        .frame(minWidth: 20, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(coordinator.recordingText("Previous Frame (←)"))

                Button(action: { coordinator.togglePlayback() }) {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.space, modifiers: [])

                Button {
                    coordinator.stepFrame(forward: true)
                } label: {
                    Image(systemName: "forward.frame.fill")
                        .font(.system(size: 11))
                        .frame(minWidth: 20, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(coordinator.recordingText("Next Frame (→)"))
            }

            if isRecording {
                timecode
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
            } else {
                timecode
            }

            Divider()
                .frame(height: 16)

            undoRedo
            if isRecording {
                ViewThatFits(in: .horizontal) {
                    addMenu(compact: false)
                    addMenu(compact: true)
                }
                .layoutPriority(1)
            } else {
                addMenu(compact: false)
            }
            Spacer(minLength: 2)

            ViewThatFits(in: .horizontal) {
                exportInlineBar
                    .fixedSize()
                exportMenuBar(iconOnlyActions: false)
                    .fixedSize()
                exportMenuBar(iconOnlyActions: true)
            }
        }
        .disabled(coordinator.isExporting)
    }

    var exportInlineBar: some View {
        HStack(spacing: 4) {
            estimatedSizeBadge
            exportPickers
            copyButton
            saveButton
        }
        .background(
            Color.clear.preference(
                key: EditorPlaybackLayoutSnapshotKey.self,
                value: EditorPlaybackLayoutSnapshot(exportMode: .inlinePickers)
            )
        )
    }

    func exportMenuBar(iconOnlyActions: Bool) -> some View {
        HStack(spacing: iconOnlyActions ? 4 : 5) {
            estimatedSizeBadge
            exportMenu
            if iconOnlyActions {
                copyButton.labelStyle(.iconOnly).help("Copy")
                saveButton.labelStyle(.iconOnly).help("Save")
            } else {
                copyButton
                saveButton
            }
        }
        .background(
            Color.clear.preference(
                key: EditorPlaybackLayoutSnapshotKey.self,
                value: EditorPlaybackLayoutSnapshot(
                    exportMode: iconOnlyActions ? .compactMenuIconOnly : .compactMenu
                )
            )
        )
    }

    private var timecode: some View {
        HStack(spacing: 3) {
            PlaybackCurrentTimeText(coordinator: coordinator)
            Text("/")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            Text(coordinator.formatTime(coordinator.playbackDuration))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(isRecording ? .secondary : .tertiary)
        }
    }

    private var undoRedo: some View {
        HStack(spacing: 1) {
            Button {
                coordinator.undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 11, weight: .medium))
                    .frame(minWidth: 20, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!coordinator.canUndo)
            .opacity(coordinator.canUndo ? 1 : 0.35)
            .help(coordinator.recordingText("Undo (⌘Z)"))

            Button {
                coordinator.redo()
            } label: {
                Image(systemName: "arrow.uturn.forward")
                    .font(.system(size: 11, weight: .medium))
                    .frame(minWidth: 20, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!coordinator.canRedo)
            .opacity(coordinator.canRedo ? 1 : 0.35)
            .help(coordinator.recordingText("Redo (⇧⌘Z)"))
        }
    }

    private func addMenu(compact: Bool) -> some View {
        Menu {
            Section(coordinator.recordingText("Timeline")) {
                Button {
                    coordinator.addCut(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Cut Region"), systemImage: "scissors")
                }

                Button {
                    coordinator.addSpeedSegment(at: coordinator.currentTime, rate: 2.0)
                } label: {
                    Label(coordinator.recordingText("Speed (2x)"), systemImage: "gauge.with.needle")
                }

                Button {
                    coordinator.addFreezeFrame(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Freeze Frame"), systemImage: "snowflake")
                }

                Button {
                    coordinator.addMarker(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Marker"), systemImage: isRecording ? "flag.fill" : "diamond")
                }
            }

            Section(coordinator.recordingText("Visual Effects")) {
                Button {
                    coordinator.addZoomSegment(at: coordinator.currentTime)
                } label: {
                    Label("Zoom", systemImage: "magnifyingglass")
                }

                Button {
                    coordinator.addMotion3DEffect(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("3D Motion"), systemImage: "cube")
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

            Section(coordinator.recordingText("Overlays & Captions")) {
                Button {
                    coordinator.addStickerEffect(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Sticker"), systemImage: "face.smiling")
                }

                Button {
                    if let first = BuiltInMotionTemplates.all.first {
                        coordinator.addHTMLOverlay(template: first, at: coordinator.currentTime)
                    }
                } label: {
                    Label(coordinator.recordingText("HTML Motion"), systemImage: "sparkles.rectangle.stack")
                }

                Button {
                    coordinator.addSubtitleCue(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Subtitle Cue"), systemImage: "captions.bubble")
                }
            }
        } label: {
            if compact {
                Label("Add", systemImage: "plus").labelStyle(.iconOnly)
            } else {
                Label("Add", systemImage: "plus").labelStyle(.titleAndIcon)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var estimatedSizeBadge: some View {
        Text(verbatim: coordinator.estimatedExportSizeText)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .help("Estimated Size")
            .accessibilityIdentifier("editor.playback.estimatedSize")
            .background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: EditorPlaybackLayoutSnapshotKey.self,
                        value: EditorPlaybackLayoutSnapshot(estimatedSizeFrame: geo.frame(in: .global))
                    )
                }
            )
    }

    @ViewBuilder
    private var exportPickers: some View {
        Picker("Format", selection: $coordinator.outputFormat) {
            ForEach(EditorOutputFormat.allCases) { fmt in
                Text(fmt.displayName).tag(fmt)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.small)
        .frame(width: 54)
        .help(coordinator.recordingText("Output format"))

        if coordinator.outputFormat.supportsVideoCodecSelection {
            Picker(coordinator.recordingText("Codec"), selection: $coordinator.exportCodec) {
                codecOptions
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(width: 62)
            .help(coordinator.recordingText("Video codec"))
        }

        if coordinator.outputFormat.supportsQualitySelection {
            Picker("Quality", selection: $coordinator.exportQuality) {
                qualityOptions
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(width: 74)
            .help(coordinator.gifBudgetAdjustmentNotice ?? coordinator.recordingText("Export quality preset"))
        }
    }

    private var exportMenu: some View {
        Menu {
            Picker("Format", selection: $coordinator.outputFormat) {
                ForEach(EditorOutputFormat.allCases) { format in
                    Text(format.displayName).tag(format)
                }
            }
            .pickerStyle(.inline)
            if coordinator.outputFormat.supportsVideoCodecSelection {
                Picker(coordinator.recordingText("Codec"), selection: $coordinator.exportCodec) {
                    codecOptions
                }
            }
            if coordinator.outputFormat.supportsQualitySelection {
                Picker("Quality", selection: $coordinator.exportQuality) {
                    qualityOptions
                }
            }
        } label: {
            Text(coordinator.outputFormat.displayName)
        }
        .controlSize(.small)
        .fixedSize()
        .help(coordinator.recordingText("Export options"))
        .accessibilityLabel(Text(coordinator.recordingText("Export options")))
        .accessibilityValue(coordinator.outputFormat.displayName)
    }

    @ViewBuilder
    private var codecOptions: some View {
        Text("H.264").tag(VideoCodec.h264)
        Text("HEVC").tag(VideoCodec.hevc)
    }

    @ViewBuilder
    private var qualityOptions: some View {
        Text("Maximum").tag(ExportQuality.maximum)
        Text("Social").tag(ExportQuality.social)
        Text("Web").tag(ExportQuality.web)
    }

    private var saveButton: some View {
        Button(action: { coordinator.saveExport() }) {
            Label("Save", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
    }

    private var copyButton: some View {
        Button(action: exportToClipboard) {
            Label("Copy", systemImage: "doc.on.doc")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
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
                guard !coordinator.isExporting else { return }
                _ = try await coordinator.exportVideo(
                    format: outputFormat.exportFormat,
                    quality: quality,
                    codec: codec,
                    destination: tempURL,
                    copyToClipboard: { url in
                        NSPasteboard.general.clearContents()
                        return NSPasteboard.general.writeObjects([url as NSURL])
                    }
                )
            } catch {
                coordinator.showExportError(error)
            }
        }
    }
}

extension EditorCoordinator {
    func saveExport(
        format: EditorOutputFormat? = nil,
        presentation: SavePanelPresentation = .live,
        onSaved: @escaping @MainActor () -> Void = {}
    ) {
        guard !isExporting, !SavePanelPresentation.isPresenting else { return }
        let outputFormat = format ?? self.outputFormat
        let codec = exportCodec
        let quality = exportQuality

        let panel = NSSavePanel()
        panel.allowedContentTypes = [outputFormat.contentType]
        panel.nameFieldStringValue = outputFormat.defaultFilename
        panel.canCreateDirectories = true

        presentation.present(panel) { [self] url in
            onRestoreFocus?()
            guard let url else { return }
            Task {
                guard !isExporting else { return }
                do {
                    _ = try await self.exportVideo(
                        format: outputFormat.exportFormat,
                        quality: quality,
                        codec: codec,
                        destination: url
                    )
                    onSaved()
                } catch {
                    self.showExportError(error)
                }
            }
        }
    }

    @MainActor
    fileprivate func showExportError(_ error: Error) {
        if error is CancellationError { return }
        if case ExportError.cancelled = error { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Export Failed")
        alert.informativeText = project.ownsSourceFile ? editorErrorMessage(error) : String(describing: error)
        alert.alertStyle = .warning
        alert.runModal()
    }
}

private struct PlaybackCurrentTimeText: View {
    let coordinator: EditorCoordinator

    var body: some View {
        Text(coordinator.formatTime(coordinator.playbackSlice.currentTime))
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
    }
}
