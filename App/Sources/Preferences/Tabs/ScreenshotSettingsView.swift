// App/Sources/Preferences/Tabs/ScreenshotSettingsView.swift
import SwiftUI
import UniformTypeIdentifiers
import AnnotationKit
import SharedKit

struct ScreenshotSettingsView: View {
    @Bindable var viewModel: PreferencesViewModel

    @State private var showingAddPreset = false
    @State private var newPresetType = 0  // 0 = aspect ratio, 1 = fixed size
    @State private var newWidth = ""
    @State private var newHeight = ""
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Screenshots")
                .font(.system(size: 20, weight: .bold))

            SettingGroup(title: "After Capture") {
                SettingCard {
                    SettingRow(label: "Show Preview", sublabel: "Display thumbnail with quick actions") {
                        Toggle("", isOn: $viewModel.screenshotShowPreview)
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

            SettingGroup(title: "Capture") {
                SettingCard {
                    SettingRow(label: "Show Cursor", sublabel: "Include the mouse pointer in screenshots") {
                        Toggle("", isOn: $viewModel.screenshotShowsCursor)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    SettingRow(label: "Capture Window Shadow", sublabel: "Include shadow in window captures", showDivider: true) {
                        Toggle("", isOn: $viewModel.captureWindowShadow)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    // TODO: Re-enable the rows below once underlying
                    // behaviors are implemented (showMagnifier,
                    // rememberLastCaptureArea).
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

            SettingGroup(title: "Toolbar Tools") {
                AnnotationToolbarToolsSettings()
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
                    // Built-in aspect ratios (skip .freeform)
                    let aspectRatios = CapturePreset.builtinAspectRatios.filter {
                        if case .freeform = $0 { return false }
                        return true
                    }
                    ForEach(Array(aspectRatios.enumerated()), id: \.element.id) { index, preset in
                        let isHidden = viewModel.hiddenBuiltinPresets.contains(preset)
                        SettingRow(
                            label: LocalizedStringKey(preset.displayName),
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
                    ForEach(Array(CapturePreset.builtinFixedSizes.enumerated()), id: \.element.id) { index, preset in
                        let isHidden = viewModel.hiddenBuiltinPresets.contains(preset)
                        SettingRow(
                            label: LocalizedStringKey(preset.displayName),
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
                    ForEach(viewModel.customCapturePresets) { preset in
                        SettingRow(
                            label: LocalizedStringKey(preset.displayName),
                            showDivider: true
                        ) {
                            Button {
                                viewModel.customCapturePresets.removeAll { $0.id == preset.id }
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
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
        .sheet(isPresented: $showingAddPreset) {
            addPresetSheet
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
                        Text(newPresetType == 0 ? LocalizedStringKey("Width ratio") : LocalizedStringKey("Width (px)"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("e.g. 16", text: $newWidth)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(newPresetType == 0 ? LocalizedStringKey("Height ratio") : LocalizedStringKey("Height (px)"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("e.g. 9", text: $newHeight)
                            .textFieldStyle(.roundedBorder)
                    }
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
                    addCustomPreset()
                    showingAddPreset = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(Int(newWidth) == nil || Int(newHeight) == nil)
            }
        }
        .padding(24)
        .frame(width: 360)
    }

    // MARK: - Helpers

    private func addCustomPreset() {
        guard let w = Int(newWidth), let h = Int(newHeight) else { return }
        let name: String? = newName.trimmingCharacters(in: .whitespaces).isEmpty ? nil : newName.trimmingCharacters(in: .whitespaces)
        let preset: CapturePreset = newPresetType == 0
            ? .aspectRatio(width: w, height: h, name: name)
            : .fixedSize(width: w, height: h, name: name)
        viewModel.customCapturePresets.append(preset)
        resetNewPresetFields()
    }

    private func resetNewPresetFields() {
        newPresetType = 0
        newWidth = ""
        newHeight = ""
        newName = ""
    }
}


/// Settings card listing every annotation tool in toolbar order. Rows can be
/// dragged or moved with the arrow buttons to reorder the toolbar, and each
/// has a "show in toolbar" toggle; unchecked tools move under the chevron.
private struct AnnotationToolbarToolsSettings: View {
    @AppStorage(AppSettings.annotationHiddenToolsKey) private var hiddenToolsRaw = ""
    @AppStorage(AppSettings.annotationToolOrderKey) private var toolOrderRaw = ""
    @State private var draggedTool: AnnotationTool?

    private var orderedTools: [AnnotationTool] {
        AnnotationToolVisibility.orderedTools(from: toolOrderRaw)
    }

    var body: some View {
        SettingCard {
            HStack(alignment: .top, spacing: 12) {
                Text("Drag tools or use the arrows to reorder them. Hidden tools move under the chevron at the end of the tool group. You can also right-click a tool in the editor to hide or show it.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Reset") {
                    toolOrderRaw = ""
                    hiddenToolsRaw = ""
                }
                .controlSize(.small)
                .disabled(toolOrderRaw.isEmpty && hiddenToolsRaw.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            ForEach(Array(orderedTools.enumerated()), id: \.element) { index, tool in
                VStack(spacing: 0) {
                    Divider()
                        .background(Color.white.opacity(0.06))
                    row(for: tool, index: index)
                }
                .onDrag {
                    draggedTool = tool
                    return NSItemProvider(object: tool.rawValue as NSString)
                }
                .onDrop(
                    of: [.plainText],
                    delegate: ToolReorderDropDelegate(target: tool, draggedTool: $draggedTool, moveTool: moveTool)
                )
            }
        }
    }

    private func row(for tool: AnnotationTool, index: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
            AnnotationToolGlyph(tool: tool)
                .frame(width: 22)
            Text(tool.localizedToolName)
                .font(.system(size: 13))
            Spacer()
            Button { move(tool, by: -1) } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.borderless)
            .disabled(index == 0)
            .help("Move Up")
            Button { move(tool, by: 1) } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .disabled(index == orderedTools.count - 1)
            .help("Move Down")
            Toggle("", isOn: visibilityBinding(for: tool))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(draggedTool == tool ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
    }

    private func visibilityBinding(for tool: AnnotationTool) -> Binding<Bool> {
        Binding(
            get: { !AnnotationToolVisibility.hiddenTools(from: hiddenToolsRaw).contains(tool) },
            set: { isVisible in
                var hidden = AnnotationToolVisibility.hiddenTools(from: hiddenToolsRaw)
                if isVisible { hidden.remove(tool) } else { hidden.insert(tool) }
                hiddenToolsRaw = AnnotationToolVisibility.rawValue(for: hidden)
            }
        )
    }

    private func move(_ tool: AnnotationTool, by offset: Int) {
        var tools = orderedTools
        guard let from = tools.firstIndex(of: tool) else { return }
        let to = min(max(from + offset, 0), tools.count - 1)
        guard to != from else { return }
        tools.remove(at: from)
        tools.insert(tool, at: to)
        toolOrderRaw = AnnotationToolVisibility.rawValue(forOrder: tools)
    }

    private func moveTool(_ tool: AnnotationTool, to target: AnnotationTool) {
        var tools = orderedTools
        guard let from = tools.firstIndex(of: tool),
              let to = tools.firstIndex(of: target),
              from != to else { return }
        tools.remove(at: from)
        tools.insert(tool, at: to)
        toolOrderRaw = AnnotationToolVisibility.rawValue(forOrder: tools)
    }
}

/// Live reordering while a tool row is dragged over another row.
private struct ToolReorderDropDelegate: DropDelegate {
    let target: AnnotationTool
    @Binding var draggedTool: AnnotationTool?
    let moveTool: (AnnotationTool, AnnotationTool) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragged = draggedTool, dragged != target else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            moveTool(dragged, target)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggedTool = nil
        return true
    }
}
