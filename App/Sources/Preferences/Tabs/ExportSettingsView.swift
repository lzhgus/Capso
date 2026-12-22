// App/Sources/Preferences/Tabs/ExportSettingsView.swift
import SwiftUI
import SharedKit

struct ExportSettingsView: View {
    @Bindable var viewModel: PreferencesViewModel
    @State private var showingFilenameTokens = false
    @State private var filenameTemplateDraft = ""

    private var displayedPath: String {
        viewModel.exportLocation.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    /// Hides formats this Mac has no encoder for, as on Intel models lacking HEVC.
    private var availableScreenshotFormats: [ScreenshotOutputFormat] {
        ScreenshotOutputFormat.allCases.filter(\.isAvailable)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Export")
                .font(.system(size: 20, weight: .bold))

            SettingGroup(title: "Quality") {
                SettingCard {
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Export Quality")
                                .font(.system(size: 13))
                                .foregroundStyle(.primary)
                            Text("Sets the initial recording size. The recording toolbar remembers later choices.")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        Picker("", selection: $viewModel.exportQuality) {
                            Text("Maximum").tag(ExportQuality.maximum)
                            Text("Social").tag(ExportQuality.social)
                            Text("Web").tag(ExportQuality.web)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    SettingRow(
                        label: "Video Codec",
                        sublabel: "HEVC creates smaller files; H.264 is most compatible",
                        showDivider: true
                    ) {
                        Picker("", selection: $viewModel.videoExportCodec) {
                            ForEach(VideoCodec.allCases, id: \.self) { codec in
                                Text(verbatim: codec.displayName).tag(codec)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(width: 140)
                    }
                    SettingRow(
                        label: "Screenshot Format",
                        sublabel: "HEIC produces the smallest files; PNG is lossless",
                        showDivider: true
                    ) {
                        Picker("", selection: $viewModel.screenshotOutputFormat) {
                            ForEach(availableScreenshotFormats, id: \.self) { format in
                                switch format {
                                case .png: Text("PNG").tag(format)
                                case .jpeg: Text("JPEG").tag(format)
                                case .heic: Text("HEIC").tag(format)
                                }
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(width: 120)
                    }
                    if viewModel.screenshotOutputFormat.isLossy {
                        SettingRow(label: "Screenshot Quality", showDivider: true) {
                            HStack(spacing: 8) {
                                Text("\(viewModel.screenshotOutputQualityPercent) %")
                                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                                    .frame(minWidth: 42, alignment: .trailing)
                                Stepper(
                                    "",
                                    value: $viewModel.screenshotOutputQualityPercent,
                                    in: ScreenshotOutputFormat.qualityPercentRange,
                                    step: 5
                                )
                                .labelsHidden()
                            }
                        }
                    }
                }
            }

            SettingGroup(title: "Save Location") {
                SettingCard {
                    SettingRow(label: "Export To") {
                        HStack(spacing: 8) {
                            Text(displayedPath)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 200, alignment: .trailing)
                            Button("Choose…") {
                                chooseExportLocation()
                            }
                            .controlSize(.small)
                        }
                    }
                    SettingRow(label: "Monthly Screenshot Folders", sublabel: "Save screenshots into yyyy-MM subfolders", showDivider: true) {
                        Toggle("", isOn: $viewModel.screenshotMonthlyFolders)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    filenameTemplateEditor
                }
            }

            SettingGroup(title: "Opened Images") {
                SettingCard {
                    SettingRow(
                        label: "When Saving an Opened Image",
                        sublabel: "Applies to images opened from Finder or the Open Image panel"
                    ) {
                        Picker("", selection: $viewModel.openedImageSaveBehavior) {
                            Text("Ask Every Time").tag(OpenedImageSaveBehavior.ask)
                            Text("Overwrite Original").tag(OpenedImageSaveBehavior.overwrite)
                            Text("Save New Copy").tag(OpenedImageSaveBehavior.copy)
                        }
                        .pickerStyle(.menu)
                        .frame(width: 180)
                    }
                }
            }
        }
        .onAppear {
            filenameTemplateDraft = viewModel.screenshotFilenameTemplate
        }
        .onDisappear {
            normalizeFilenameTemplate()
        }
        .onChange(of: filenameTemplateDraft) { _, newValue in
            viewModel.screenshotFilenameTemplate = newValue
        }
    }

    private func chooseExportLocation() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Select")
        SavePanelPresentation.presentOpenPanel(panel) { urls in
            guard let url = urls.first else { return }
            viewModel.setExportLocation(url)
        }
    }

    private var filenameTemplateEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
                .background(Color.white.opacity(0.06))
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Screenshot Filename")
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                        Text("Extension is added automatically")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Button {
                        showingFilenameTokens.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                    .help("Show available filename tokens")
                    .popover(isPresented: $showingFilenameTokens, arrowEdge: .bottom) {
                        filenameTokensPopover
                    }
                    Button {
                        viewModel.resetScreenshotFilenameTemplate()
                        filenameTemplateDraft = viewModel.screenshotFilenameTemplate
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                    .help("Reset to the default filename template")
                }
                TextField("", text: $filenameTemplateDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit {
                        normalizeFilenameTemplate()
                    }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
                .background(Color.white.opacity(0.06))
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Preview")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                Text(viewModel.screenshotFilenamePreview)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private func normalizeFilenameTemplate() {
        if filenameTemplateDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            viewModel.resetScreenshotFilenameTemplate()
            filenameTemplateDraft = viewModel.screenshotFilenameTemplate
        }
    }

    private var filenameTokensPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Filename Tokens")
                .font(.system(size: 13, weight: .semibold))
            tokenRow("{date}", "2026-06-07")
            tokenRow("{time}", "16.11.23")
            tokenRow("{timestamp}", "2026-06-07 at 16.11.23")
            tokenRow("{source}", " - Safari")
            tokenRow("{app}", "Safari")
            tokenRow("{window}", "Example Window")
            tokenRow("{random}", "8-character random text")
        }
        .padding(14)
        .frame(width: 300, alignment: .leading)
    }

    private func tokenRow(_ token: String, _ description: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(token)
                .font(.system(size: 11, design: .monospaced))
                .frame(width: 88, alignment: .leading)
            Text(description)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }
}
