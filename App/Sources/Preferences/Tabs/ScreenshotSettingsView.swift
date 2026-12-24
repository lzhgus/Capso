// App/Sources/Preferences/Tabs/ScreenshotSettingsView.swift
import SwiftUI
import AnnotationKit
import SharedKit

struct ScreenshotSettingsView: View {
    struct FilenameToken: Identifiable {
        let token: String
        let example: String
        var id: String { token }
    }

    static let filenameTokens: [FilenameToken] = [
        FilenameToken(token: "{date}", example: "2026-06-07"),
        FilenameToken(token: "{time}", example: "16.11.23"),
        FilenameToken(token: "{timestamp}", example: "2026-06-07 at 16.11.23"),
        FilenameToken(token: "{source}", example: " - Safari"),
        FilenameToken(token: "{app}", example: "Safari"),
        FilenameToken(token: "{window}", example: "Example Window"),
        FilenameToken(token: "{random}", example: "8-character random text"),
    ]

    static func insertingFilenameToken(_ token: String, into template: String) -> String {
        guard !template.isEmpty else { return token }
        if template.hasSuffix(" ") || template.hasSuffix("-") || template.hasSuffix("_") || token == "{source}" {
            return template + token
        }
        return template + " " + token
    }

    static func validatedPresetDimensions(widthText: String, heightText: String) -> (width: Int, height: Int)? {
        let trimmedWidth = widthText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHeight = heightText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let width = Int(trimmedWidth), let height = Int(trimmedHeight), width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }

    private struct PendingPresetDeletion {
        let index: Int
        let preset: CapturePreset
    }

    @Bindable var viewModel: PreferencesViewModel

    @State private var showingAddPreset = false
    @State private var showingAnnotateToolbar = false
    @State private var pendingPresetDeletion: PendingPresetDeletion?
    @State private var filenameTemplateDraft = ""
    @State private var newPresetType = 0  // 0 = aspect ratio, 1 = fixed size
    @State private var newWidth = ""
    @State private var newHeight = ""
    @State private var newName = ""

    /// Hides formats this Mac has no encoder for, as on Intel models lacking HEVC.
    private var availableScreenshotFormats: [ScreenshotOutputFormat] {
        ScreenshotOutputFormat.allCases.filter(\.isAvailable)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Screenshots")
                .font(.system(size: 20, weight: .bold))

            SettingGroup(title: "Smart Screenshot") {
                SettingCard {
                    SettingRow(
                        label: "Quick Screenshot",
                        sublabel: "Copy immediately after selecting. Hold ⌘ when releasing the mouse to show the toolbar instead."
                    ) {
                        Toggle("", isOn: $viewModel.quickScreenshot)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "After Capture") {
                SettingCard {
                    SettingRow(label: "Show Preview", sublabel: "Display thumbnail with quick actions") {
                        Toggle("", isOn: $viewModel.screenshotShowPreview)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Open Editor After Capture", sublabel: "Copy or save from the editor instead of the preview", showDivider: true) {
                        Toggle("", isOn: $viewModel.openEditorAfterCapture)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Copy to Clipboard", sublabel: "Copy screenshot immediately", showDivider: true) {
                        Toggle("", isOn: $viewModel.screenshotAutoCopy)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(
                        label: "Clipboard Content",
                        sublabel: clipboardContentDescription,
                        showDivider: true
                    ) {
                        Picker("", selection: $viewModel.screenshotClipboardContent) {
                            Text("Image").tag(ScreenshotClipboardContent.image)
                            Text("File Path").tag(ScreenshotClipboardContent.filePath)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    if viewModel.screenshotClipboardContent == .image {
                        SettingRow(
                            label: "Clipboard Format",
                            sublabel: "Used whenever a screenshot is copied",
                            showDivider: true
                        ) {
                            Picker("", selection: $viewModel.screenshotClipboardFormat) {
                                Text("PNG").tag(ScreenshotClipboardFormat.png)
                                Text("JPEG").tag(ScreenshotClipboardFormat.jpeg)
                                Text("TIFF").tag(ScreenshotClipboardFormat.tiff)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    SettingRow(label: "Auto Save", sublabel: "Save to file automatically", showDivider: true) {
                        Toggle("", isOn: $viewModel.screenshotAutoSave)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Format & Naming") {
                SettingCard {
                    SettingRow(
                        label: "Screenshot Format",
                        sublabel: "HEIC produces the smallest files; PNG is lossless"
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

            SettingGroup(title: "Capture") {
                SettingCard {
                    SettingRow(label: "Show Cursor", sublabel: "Include the mouse pointer in screenshots") {
                        Toggle("", isOn: $viewModel.screenshotShowsCursor)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Dim Screen While Selecting", showDivider: true) {
                        Toggle("", isOn: $viewModel.dimScreenWhileSelecting)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Capture Window Shadow", sublabel: "Include shadow in window captures", showDivider: true) {
                        Toggle("", isOn: $viewModel.captureWindowShadow)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Show Magnifier", sublabel: "Show pixel magnifier and color value while selecting", showDivider: true) {
                        Toggle("", isOn: $viewModel.showMagnifier)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Timestamp") {
                SettingCard {
                    SettingRow(label: "Add Timestamp", sublabel: "Draw the capture time onto screenshots") {
                        Toggle("", isOn: $viewModel.screenshotTimestampEnabled)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    if viewModel.screenshotTimestampEnabled {
                        SettingRow(label: "Position", showDivider: true) {
                            Picker("", selection: $viewModel.screenshotTimestampPosition) {
                                ForEach(ScreenshotTimestampPosition.allCases, id: \.self) { position in
                                    Text(position.displayName).tag(position)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 150)
                        }

                        SettingRow(label: "Format", showDivider: true) {
                            Picker("", selection: $viewModel.screenshotTimestampFormat) {
                                ForEach(ScreenshotTimestampFormat.allCases, id: \.self) { format in
                                    Text(format.displayName).tag(format)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 150)
                        }

                        SettingRow(label: "Color", showDivider: true) {
                            TextField("#FFFFFF", text: $viewModel.screenshotTimestampColorHex)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(width: 88)
                        }

                        SettingRow(label: "Font Size", showDivider: true) {
                            HStack(spacing: 8) {
                                Text("\(viewModel.screenshotTimestampFontSize) pt")
                                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                                    .frame(minWidth: 42, alignment: .trailing)
                                Stepper(
                                    "",
                                    value: $viewModel.screenshotTimestampFontSize,
                                    in: ScreenshotTimestampOptions.fontSizeRange
                                )
                                .labelsHidden()
                            }
                        }
                    }
                }
            }

            SettingGroup(title: "Annotate Window Toolbar") {
                SettingCard {
                    SettingRow(
                        label: "Toolbar Tools",
                        sublabel: "Reorder or hide tools shown in the editor toolbar"
                    ) {
                        Button("Customize…") {
                            showingAnnotateToolbar = true
                        }
                        .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Beautify") {
                SettingCard {
                    SettingRow(
                        label: "Beautify Every Screenshot",
                        sublabel: "Uses the background, padding, corners and shadow last set in the editor's Beautify panel"
                    ) {
                        Toggle("", isOn: $viewModel.autoBeautifyScreenshots)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Self-Timer") {
                SettingCard {
                    SettingRow(
                        label: "Default Duration",
                        sublabel: "Delay before the screenshot fires"
                    ) {
                        HStack(spacing: 8) {
                            Text("\(viewModel.selfTimerDurationSeconds)s")
                                .font(.system(size: 13, weight: .medium).monospacedDigit())
                                .frame(minWidth: 32, alignment: .trailing)
                            Stepper(
                                "",
                                value: $viewModel.selfTimerDurationSeconds,
                                in: AppSettings.selfTimerDurationRange
                            )
                            .labelsHidden()
                        }
                    }
                    SettingRow(
                        label: "Tick Sound",
                        sublabel: "Play a sound on each second of the countdown",
                        showDivider: true
                    ) {
                        Toggle("", isOn: $viewModel.selfTimerPlayTickSound)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }

                Text("Useful for capturing menus, hover states, and other UI that disappears the moment you move the mouse.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }

            SettingGroup(title: "Capture Presets") {
                SettingCard {
                    SettingRow(
                        label: "Capture Presets",
                        sublabel: "Constrain area capture to preset aspect ratios or fixed sizes"
                    ) {
                        Toggle("", isOn: $viewModel.capturePresetsEnabled)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }

                if viewModel.capturePresetsEnabled {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Press **R** to cycle presets during area capture", systemImage: "keyboard")
                        Label("**Right-click** to open the preset picker", systemImage: "cursorarrow.click.2")
                        Label("**Shift + R** to cycle in reverse", systemImage: "arrow.left.arrow.right")
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)

                    SettingCard {
                        let hiddenPresets = viewModel.hiddenBuiltinPresets
                        // Built-in aspect ratios (skip .freeform)
                        let aspectRatios = CapturePreset.builtinAspectRatios.filter {
                            if case .freeform = $0 { return false }
                            return true
                        }
                        ForEach(Array(aspectRatios.enumerated()), id: \.element.id) { index, preset in
                            let isHidden = hiddenPresets.contains(preset)
                            SettingRow(
                                label: "\(preset.localizedDisplayName(isBuiltIn: true))",
                                showDivider: index > 0
                            ) {
                                Toggle("", isOn: Binding(
                                    get: { !isHidden },
                                    set: { isOn in
                                        if isOn {
                                            viewModel.hiddenBuiltinPresets.remove(preset)
                                        } else {
                                            viewModel.hiddenBuiltinPresets.insert(preset)
                                        }
                                    }
                                ))
                                .toggleStyle(.switch)
                                .controlSize(.small)
                            }
                        }

                        // Built-in fixed sizes
                        ForEach(Array(CapturePreset.builtinFixedSizes.enumerated()), id: \.element.id) { _, preset in
                            let isHidden = hiddenPresets.contains(preset)
                            SettingRow(
                                label: "\(preset.localizedDisplayName(isBuiltIn: true))",
                                showDivider: true
                            ) {
                                Toggle("", isOn: Binding(
                                    get: { !isHidden },
                                    set: { isOn in
                                        if isOn {
                                            viewModel.hiddenBuiltinPresets.remove(preset)
                                        } else {
                                            viewModel.hiddenBuiltinPresets.insert(preset)
                                        }
                                    }
                                ))
                                .toggleStyle(.switch)
                                .controlSize(.small)
                            }
                        }

                        // Custom presets
                        ForEach(Array(viewModel.customCapturePresets.enumerated()), id: \.offset) { index, preset in
                            SettingRow(
                                label: "\(preset.localizedDisplayName(isBuiltIn: false))",
                                showDivider: true
                            ) {
                                Button {
                                    pendingPresetDeletion = PendingPresetDeletion(index: index, preset: preset)
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.red)
                                        .frame(minWidth: 24, minHeight: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Delete Custom Preset")
                            }
                        }
                    }

                    Button("Add Custom Preset") {
                        showingAddPreset = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.accentColor)
                    .padding(.leading, 2)
                } // if capturePresetsEnabled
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
        .sheet(isPresented: $showingAddPreset) {
            addPresetSheet
        }
        .sheet(isPresented: $showingAnnotateToolbar) {
            AnnotateToolbarSheetView(isPresented: $showingAnnotateToolbar)
        }
        .alert(
            "Delete Custom Preset?",
            isPresented: Binding(
                get: { pendingPresetDeletion != nil },
                set: { if !$0 { pendingPresetDeletion = nil } }
            ),
            presenting: pendingPresetDeletion
        ) { pending in
            Button("Cancel", role: .cancel) {
                pendingPresetDeletion = nil
            }
            Button("Delete", role: .destructive) {
                viewModel.removeCustomCapturePreset(at: pending.index, matching: pending.preset)
                pendingPresetDeletion = nil
            }
        } message: { pending in
            Text(
                String(
                    format: String(localized: "Remove \"%@\" from your custom capture presets?"),
                    pending.preset.localizedDisplayName(isBuiltIn: false)
                )
            )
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
                        Text("Extension is added automatically. Click a token to insert it.")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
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
                TokenWrapLayout(spacing: 6) {
                    ForEach(Self.filenameTokens) { item in
                        FilenameTokenChip(token: item.token, example: item.example) {
                            filenameTemplateDraft = Self.insertingFilenameToken(item.token, into: filenameTemplateDraft)
                        }
                    }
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

    private var clipboardContentDescription: LocalizedStringKey {
        switch viewModel.screenshotClipboardContent {
        case .image:
            "Copy image data to the clipboard"
        case .filePath:
            "Copy the saved path, or keep a temporary file for 24 hours"
        }
    }

    // MARK: - Add Preset Sheet

    private var validatedNewPresetDimensions: (width: Int, height: Int)? {
        Self.validatedPresetDimensions(widthText: newWidth, heightText: newHeight)
    }

    private var showsPresetDimensionValidationError: Bool {
        let trimmedWidth = newWidth.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHeight = newHeight.trimmingCharacters(in: .whitespacesAndNewlines)
        let widthInvalid = !trimmedWidth.isEmpty && (Int(trimmedWidth) ?? 0) <= 0
        let heightInvalid = !trimmedHeight.isEmpty && (Int(trimmedHeight) ?? 0) <= 0
        return widthInvalid || heightInvalid
    }

    @ViewBuilder
    private var addPresetSheet: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Add Custom Preset")
                .font(.system(size: 17, weight: .semibold))

            Picker("", selection: $newPresetType) {
                Text("Aspect Ratio").tag(0)
                Text("Fixed Size").tag(1)
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(newPresetType == 0 ? LocalizedStringKey("Width ratio") : LocalizedStringKey("Width (pt)"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("e.g. 16", text: $newWidth)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(newPresetType == 0 ? LocalizedStringKey("Height ratio") : LocalizedStringKey("Height (pt)"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("e.g. 9", text: $newHeight)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                if showsPresetDimensionValidationError {
                    Text("Width and height must be positive whole numbers.")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey("Name (optional)"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField("e.g. Widescreen", text: $newName)
                        .textFieldStyle(.roundedBorder)
                }
            }

            HStack {
                Button("Cancel") {
                    showingAddPreset = false
                    resetNewPresetFields()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Add") {
                    if addCustomPreset() {
                        showingAddPreset = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(validatedNewPresetDimensions == nil)
            }
        }
        .padding(24)
        .frame(width: 360)
    }

    // MARK: - Helpers

    @discardableResult
    private func addCustomPreset() -> Bool {
        guard let dims = validatedNewPresetDimensions else { return false }
        let name: String? = newName.trimmingCharacters(in: .whitespaces).isEmpty ? nil : newName.trimmingCharacters(in: .whitespaces)
        let preset: CapturePreset = newPresetType == 0
            ? .aspectRatio(width: dims.width, height: dims.height, name: name)
            : .fixedSize(width: dims.width, height: dims.height, name: name)
        viewModel.customCapturePresets.append(preset)
        resetNewPresetFields()
        return true
    }

    private func resetNewPresetFields() {
        newPresetType = 0
        newWidth = ""
        newHeight = ""
        newName = ""
    }
}

private struct FilenameTokenChip: View {
    let token: String
    let example: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(token)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(Color.primary.opacity(isHovered ? 0.12 : 0.06))
                )
                .overlay(
                    Capsule().strokeBorder(Color.primary.opacity(isHovered ? 0.22 : 0.10), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("\(token) — \(example)")
        .accessibilityLabel("Insert \(token)")
    }
}

private struct TokenWrapLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + spacing
            totalWidth = max(totalWidth, currentX - spacing)
        }
        return CGSize(width: min(maxWidth, totalWidth), height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: currentX, y: currentY), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + spacing
        }
    }
}
