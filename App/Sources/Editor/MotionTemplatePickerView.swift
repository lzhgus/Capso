import AppKit
import EditorKit
import MotionKit
import SwiftUI
import UniformTypeIdentifiers

struct MotionTemplatePickerView: EditorInspectorStyling {
    @Bindable var coordinator: EditorCoordinator
    @State private var importWarningMessage: String?
    @FocusState private var focusedTextParam: TextParamFocusKey?

    private struct TextParamFocusKey: Hashable {
        let segmentID: UUID
        let key: String
    }

    private var selectedHTMLSegment: RecordingEffectSegment? {
        guard let segment = coordinator.selectedEffectSegment,
              case .htmlOverlay = segment.payload else { return nil }
        return segment
    }

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            templateGallerySection
            customHTMLSection

            if let segment = selectedHTMLSegment,
               case .htmlOverlay(let payload) = segment.payload {
                activeOverlayInspector(segment: segment, payload: payload)
            }
        }
    }

    // MARK: - Built-in 6 HTML Templates Gallery

    private var templateGallerySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("HTML Motion Templates")

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(BuiltInMotionTemplates.all) { template in
                    Button {
                        coordinator.addHTMLOverlay(template: template, at: coordinator.currentTime)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Image(systemName: template.iconName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(colorFromHex(template.accentHex))
                                Spacer()
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                            }

                            Text(coordinator.recordingText(template.name))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(coordinator.project.ownsSourceFile ? nil : 1)

                            Text(coordinator.recordingText(template.description))
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(coordinator.project.ownsSourceFile ? nil : 2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, minHeight: 82, alignment: .topLeading)
                        .background(Color.white.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Import Custom .html

    private var customHTMLSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Custom Component")

            settingCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text(coordinator.recordingText("Import a self-contained offline .html overlay declaring <script id=\"capso-params\">."))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)

                    Button {
                        importCustomHTMLFile()
                    } label: {
                        Label(coordinator.recordingText("Import Custom .html…"), systemImage: "doc.badge.plus")
                            .font(.system(size: 12, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if let warning = importWarningMessage {
                        Text(warning)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - Dynamic Parameter Form for Selected HTML Overlay

    private func activeOverlayInspector(
        segment: RecordingEffectSegment,
        payload: HTMLOverlayPayload
    ) -> some View {
        let schema = coordinator.paramSchema(for: payload)
        let templateName = coordinator.motionTemplateName(for: payload)

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionLabel(Text(verbatim: coordinator.recordingText("Selected: %@", templateName)))
                Spacer()
                Button(role: .destructive) {
                    coordinator.removeEffectSegment(id: segment.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
            }

            settingCard {
                // Placement quick presets
                VStack(alignment: .leading, spacing: 6) {
                    Text(coordinator.recordingText("Placement"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    let primary = HStack(spacing: 6) {
                        placementButton("Full", rect: .fullFrame, segmentID: segment.id)
                        placementButton("Center", rect: NormalizedRect(x: 0.12, y: 0.25, width: 0.76, height: 0.50), segmentID: segment.id)
                    }
                    let secondary = HStack(spacing: 6) {
                        placementButton("Bottom", rect: NormalizedRect(x: 0.06, y: 0.74, width: 0.60, height: 0.18), segmentID: segment.id)
                        placementButton("Top-R", rect: NormalizedRect(x: 0.56, y: 0.08, width: 0.38, height: 0.22), segmentID: segment.id)
                    }
                    let row = HStack(spacing: 6) {
                        primary
                        secondary
                    }
                    if coordinator.project.ownsSourceFile {
                        ViewThatFits(in: .horizontal) {
                            row
                            VStack(alignment: .leading, spacing: 6) {
                                primary
                                secondary
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        row
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                if schema.isEmpty {
                    cardDivider
                    Text(coordinator.recordingText("No editable parameters declared in this HTML overlay."))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                } else {
                    ForEach(schema) { param in
                        cardDivider
                        dynamicParamControl(param: param, segmentID: segment.id, payload: payload)
                    }
                }
            }
            .onChange(of: focusedTextParam) { previous, _ in
                if let previous {
                    coordinator.commitUndoGroup(
                        owner: .htmlParamText(segmentID: previous.segmentID, key: previous.key)
                    )
                }
            }
            .onDisappear {
                if let active = focusedTextParam {
                    coordinator.commitUndoGroup(
                        owner: .htmlParamText(segmentID: active.segmentID, key: active.key)
                    )
                }
            }
        }
    }

    private func placementButton(_ title: String, rect: NormalizedRect, segmentID: UUID) -> some View {
        Button(coordinator.recordingText(title)) {
            coordinator.setEffectRect(id: segmentID, rect: rect)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }

    @ViewBuilder
    private func dynamicParamControl(
        param: HTMLParamSchema,
        segmentID: UUID,
        payload: HTMLOverlayPayload
    ) -> some View {
        let currentValue = payload.parameters[param.key] ?? param.defaultValue
        let builtIn = payload.nonBlankCustomHTML == nil
        let label = builtIn ? coordinator.recordingText(param.label) : param.label

        switch param.kind {
        case .text:
            let owner = EditorCoordinator.UndoGroupOwner.htmlParamText(segmentID: segmentID, key: param.key)
            let focusKey = TextParamFocusKey(segmentID: segmentID, key: param.key)
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                TextField(
                    label,
                    text: Binding(
                        get: { currentValue.stringValue ?? "" },
                        set: {
                            coordinator.setHTMLOverlayParameter(
                                id: segmentID,
                                key: param.key,
                                value: .string($0),
                                coalescedOwner: owner
                            )
                        }
                    )
                )
                .focused($focusedTextParam, equals: focusKey)
                .onSubmit {
                    coordinator.commitUndoGroup(owner: owner)
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .onDisappear {
                coordinator.commitUndoGroup(owner: owner)
            }

        case .color:
            let hex = currentValue.stringValue ?? "#38BDF8"
            let owner = EditorCoordinator.UndoGroupOwner.htmlParamColor(segmentID: segmentID, key: param.key)
            HStack {
                Text(label)
                    .font(.system(size: 12))
                Spacer()
                ColorPicker(
                    "",
                    selection: Binding(
                        get: { colorFromHex(hex) },
                        set: { newColor in
                            let newHex = hexFromColor(newColor)
                            coordinator.setHTMLOverlayParameter(
                                id: segmentID,
                                key: param.key,
                                value: .string(newHex),
                                coalescedOwner: owner,
                                idleCommitAfter: .milliseconds(600)
                            )
                        }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
                Text(hex.uppercased())
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .frame(width: 62, alignment: .trailing)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .onDisappear {
                coordinator.commitUndoGroup(owner: owner)
            }

        case .number:
            let val = currentValue.numberValue ?? param.defaultValue.numberValue ?? 0
            let minVal = param.minValue ?? 0
            let maxVal = param.maxValue ?? 100
            let step = param.step ?? 1
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(step >= 1 ? "\(Int(val.rounded()))" : String(format: "%.2f", val))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Slider(
                    value: Binding(
                        get: { val },
                        set: { coordinator.setHTMLOverlayParameter(id: segmentID, key: param.key, value: .number($0)) }
                    ),
                    in: minVal...maxVal,
                    step: step,
                    onEditingChanged: coordinator.handleUndoableSliderEditingChanged
                )
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

        case .boolean:
            let flag = currentValue.boolValue ?? param.defaultValue.boolValue ?? false
            HStack {
                Text(label)
                    .font(.system(size: 12.5))
                Spacer()
                Toggle(
                    "",
                    isOn: Binding(
                        get: { flag },
                        set: { coordinator.setHTMLOverlayParameter(id: segmentID, key: param.key, value: .bool($0)) }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

        case .select:
            let options = param.options ?? []
            let selected = currentValue.stringValue ?? options.first ?? ""
            HStack {
                Text(label)
                    .font(.system(size: 12.5))
                Spacer()
                Picker(
                    "",
                    selection: Binding(
                        get: { selected },
                        set: { coordinator.setHTMLOverlayParameter(id: segmentID, key: param.key, value: .string($0)) }
                    )
                ) {
                    ForEach(options, id: \.self) { opt in
                        Text(builtIn ? coordinator.recordingText(opt.capitalized) : opt.capitalized).tag(opt)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 115)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Import Helper

    private func importCustomHTMLFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let html = try String(contentsOf: url, encoding: .utf8)
                try HTMLMotionValidator.validate(html: html)
                let schema = try HTMLMotionContract.parseSchema(from: html)
                importWarningMessage = nil
                let templateID = url.deletingPathExtension().lastPathComponent
                coordinator.addCustomHTMLOverlay(
                    html: html,
                    templateID: templateID,
                    schema: schema,
                    at: coordinator.currentTime
                )
            } catch {
                importWarningMessage = coordinator.editorErrorMessage(error)
            }
        }
    }

    // MARK: - Color Hex Helpers

    private func colorFromHex(_ hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        guard cleaned.count == 6 else { return .teal }
        let r = Double((int >> 16) & 0xFF) / 255.0
        let g = Double((int >> 8) & 0xFF) / 255.0
        let b = Double(int & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    private func hexFromColor(_ color: Color) -> String {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.systemTeal
        let r = Int((ns.redComponent * 255.0).rounded())
        let g = Int((ns.greenComponent * 255.0).rounded())
        let b = Int((ns.blueComponent * 255.0).rounded())
        return String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }
}
