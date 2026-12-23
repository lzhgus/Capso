import AppKit
import SwiftUI
import EditorKit
import SharedKit
import UniformTypeIdentifiers

struct EditorSettingsPanel: EditorInspectorStyling {
    @Bindable var coordinator: EditorCoordinator

    @State private var lastAutoZoomRun: AutoZoomRunResult = .idle
    @State private var isAutoZoomRunning = false
    @State private var autoZoomRunGeneration: UInt64 = 0
    @State private var autoZoomTask: Task<Void, Never>?
    @State private var autoZoomRevertTask: Task<Void, Never>?
    @FocusState private var focusedDeviceField: DeviceFrameTextFieldKind?

    private enum DeviceFrameTextFieldKind: Hashable {
        case title
        case url
    }

    /// How many silences the last run cut, shown for a few seconds.
    @State private var lastSilenceCutCount: Int?
    @State private var silenceCutRevertTask: Task<Void, Never>?
    @State private var captionListHeight: CGFloat = 180
    @FocusState private var focusedCaptionID: UUID?

    private enum AutoZoomRunResult: Equatable {
        case idle
        case ranEmpty
        case ranNonEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch coordinator.selectedInspectorTab {
                    case .frameStyle:
                        scenePresetsSection
                        backgroundSection
                        deviceFrameSection
                        cropAndAspectSection
                        if coordinator.canvasSlice.cameraVideoURL != nil {
                            cameraSection
                        }
                        exportSection
                    case .effects:
                        timelineEffectsSection
                        cursorSection
                        if coordinator.hasKeystrokes {
                            keystrokeSection
                        }
                    case .audio:
                        AudioSettingsSectionView(coordinator: coordinator)
                        if coordinator.outputFormat == .mp4 && !coordinator.audioSlice.audioTracks.isEmpty {
                            audioSection
                        }
                    case .subtitles:
                        SubtitlePanelView(coordinator: coordinator)
                        captionsSection
                    case .motion:
                        MotionTemplatePickerView(coordinator: coordinator)
                    }
                }
                .padding(14)
            }

            if let notice = coordinator.gifBudgetAdjustmentNotice {
                Divider()
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                    Text(notice)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
            }
        }
    }

    // MARK: - Compact 5-Tab Bar

    private var tabBar: some View {
        HStack(spacing: 2) {
            ForEach(EditorCoordinator.InspectorTab.allCases) { tab in
                let isSelected = coordinator.selectedInspectorTab == tab
                Button {
                    coordinator.selectedInspectorTab = tab
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        Text(coordinator.recordingText(tab.title))
                            .font(.system(size: 9.5, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    // MARK: - Tab 1: Frame & Style

    private var scenePresetsSection: some View {
        let isRecording = coordinator.ownsSourceFile
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Scene Presets")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: isRecording ? .top : .center, spacing: 8) {
                    ForEach(ScenePreset.builtInPresets) { preset in
                        Button {
                            coordinator.applyScenePreset(preset)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(swatchColor(for: preset.backgroundStyle))
                                    .frame(width: 78, height: 34)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 3)
                                            .fill(Color.white.opacity(0.18))
                                            .padding(6)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5)
                                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                                    )
                                Text(coordinator.recordingText(preset.name))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(isRecording ? nil : 1)
                            }
                            .frame(width: 78)
                        }
                        .buttonStyle(.plain)
                        .help(coordinator.recordingText(preset.subtitle))
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func swatchColor(for bg: EditorKit.BackgroundStyle) -> AnyShapeStyle {
        switch bg.colorType {
        case .solid:
            return AnyShapeStyle(Color(red: bg.solidColor.red, green: bg.solidColor.green, blue: bg.solidColor.blue))
        case .gradient:
            return AnyShapeStyle(
                LinearGradient(
                    colors: [
                        Color(red: bg.gradientFrom.red, green: bg.gradientFrom.green, blue: bg.gradientFrom.blue),
                        Color(red: bg.gradientTo.red, green: bg.gradientTo.green, blue: bg.gradientTo.blue),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        case .liquidGlass:
            return AnyShapeStyle(
                LinearGradient(
                    colors: [Color.cyan.opacity(0.45), Color.indigo.opacity(0.55)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        }
    }

    private var backgroundSection: some View {
        let canvas = coordinator.canvasSlice
        let bg = canvas.backgroundStyle
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Background")

            settingCard {
                settingToggleRow(
                    "Enabled",
                    isOn: coordinator.undoableBinding(
                        reading: canvas,
                        \.backgroundStyle.enabled,
                        writing: \.backgroundStyle.enabled
                    )
                )

                if bg.enabled {
                    cardDivider

                    settingPickerRow(
                        "Style",
                        selection: coordinator.undoableBinding(
                            reading: canvas,
                            \.backgroundStyle.colorType,
                            writing: \.backgroundStyle.colorType
                        ),
                        width: 130
                    ) {
                        Text("Solid").tag(BackgroundColorType.solid)
                        Text("Gradient").tag(BackgroundColorType.gradient)
                        Text("Liquid Glass").tag(BackgroundColorType.liquidGlass)
                    }

                    switch bg.colorType {
                    case .solid:
                        cardDivider
                        colorPresetRow
                    case .gradient:
                        cardDivider
                        gradientPresetGrid
                        cardDivider
                        verticalSliderRow(
                            "Angle",
                            value: coordinator.coalescedUndoBinding(
                                reading: canvas,
                                \.backgroundStyle.gradientAngle,
                                writing: \.backgroundStyle.gradientAngle
                            ),
                            range: 0...360,
                            unit: "°",
                            step: 5
                        )
                    case .liquidGlass:
                        EmptyView()
                    }

                    cardDivider

                    settingPickerRow(
                        "Ratio",
                        selection: discreteBinding(
                            reading: canvas,
                            \.backgroundStyle.aspectRatio,
                            writing: \.backgroundStyle.aspectRatio
                        )
                    ) {
                        ForEach(VideoAspectRatio.allCases) { ratio in
                            Text(LocalizedStringKey(ratio.displayName)).tag(ratio)
                        }
                    }

                    cardDivider

                    verticalSliderRow(
                        "Padding",
                        value: coordinator.coalescedUndoBinding(
                            reading: canvas,
                            \.backgroundStyle.padding,
                            writing: \.backgroundStyle.padding
                        ),
                        range: 0...80,
                        unit: "px"
                    )

                    verticalSliderRow(
                        "Corner Radius",
                        value: coordinator.coalescedUndoBinding(
                            reading: canvas,
                            \.backgroundStyle.cornerRadius,
                            writing: \.backgroundStyle.cornerRadius
                        ),
                        range: 0...EditorKit.BackgroundStyle.maxCornerRadius,
                        unit: "px"
                    )

                    cardDivider

                    settingToggleRow(
                        "Shadow",
                        isOn: coordinator.undoableBinding(
                            reading: canvas,
                            \.backgroundStyle.shadowEnabled,
                            writing: \.backgroundStyle.shadowEnabled
                        )
                    )

                    if bg.shadowEnabled {
                        verticalSliderRow(
                            "Shadow Radius",
                            value: coordinator.coalescedUndoBinding(
                                reading: canvas,
                                \.backgroundStyle.shadowRadius,
                                writing: \.backgroundStyle.shadowRadius
                            ),
                            range: 0...30,
                            unit: "px"
                        )

                        verticalSliderRow(
                            "Shadow Opacity",
                            value: coordinator.coalescedUndoBinding(
                                reading: canvas,
                                \.backgroundStyle.shadowOpacity,
                                writing: \.backgroundStyle.shadowOpacity
                            ),
                            range: 0...1,
                            unit: "",
                            precision: 2,
                            step: 0.05
                        )
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: canvas.backgroundEnabled)
            .animation(.easeInOut(duration: 0.15), value: canvas.backgroundShadowEnabled)
        }
    }

    private var deviceFrameSection: some View {
        let canvas = coordinator.canvasSlice
        let frame = canvas.deviceFrame
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Device Frame")

            settingCard {
                settingPickerRow(
                    "Frame",
                    selection: coordinator.undoableBinding(
                        reading: canvas,
                        \.deviceFrame.kind,
                        writing: \.deviceFrame.kind
                    )
                ) {
                    ForEach(DeviceFrameKind.allCases, id: \.self) { kind in
                        Text(coordinator.recordingText(kind.displayName)).tag(kind)
                    }
                }

                if frame.kind != .none {
                    cardDivider

                    settingPickerRow(
                        "Appearance",
                        selection: coordinator.undoableBinding(
                            reading: canvas,
                            \.deviceFrame.appearance,
                            writing: \.deviceFrame.appearance
                        )
                    ) {
                        Text(coordinator.recordingText("Dark")).tag(DeviceFrameAppearance.dark)
                        Text(coordinator.recordingText("Light")).tag(DeviceFrameAppearance.light)
                    }

                    if frame.kind == .macOSWindow {
                        cardDivider
                        HStack {
                            Text(coordinator.recordingText("Title"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            TextField(
                                coordinator.recordingText("Window title"),
                                text: coordinator.coalescedTextUndoBinding(
                                    reading: canvas,
                                    \.deviceFrame.title,
                                    writing: \.deviceFrame.title,
                                    owner: .deviceFrameTitle
                                )
                            )
                            .focused($focusedDeviceField, equals: .title)
                            .onSubmit {
                                coordinator.commitUndoGroup(owner: .deviceFrameTitle)
                            }
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    } else if frame.kind == .minimalBrowser {
                        cardDivider
                        HStack {
                            Text(coordinator.recordingText("URL"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            TextField(
                                "https://example.com",
                                text: coordinator.coalescedTextUndoBinding(
                                    reading: canvas,
                                    \.deviceFrame.urlText,
                                    writing: \.deviceFrame.urlText,
                                    owner: .deviceFrameURL
                                )
                            )
                            .focused($focusedDeviceField, equals: .url)
                            .onSubmit {
                                coordinator.commitUndoGroup(owner: .deviceFrameURL)
                            }
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }
                }
            }
            .animation(.easeInOut(duration: 0.15), value: frame.kind)
            .onChange(of: focusedDeviceField) { previous, _ in
                switch previous {
                case .title:
                    coordinator.commitUndoGroup(owner: .deviceFrameTitle)
                case .url:
                    coordinator.commitUndoGroup(owner: .deviceFrameURL)
                case nil:
                    break
                }
            }
            .onDisappear {
                coordinator.commitUndoGroup(owner: .deviceFrameTitle)
                coordinator.commitUndoGroup(owner: .deviceFrameURL)
            }
        }
    }

    private var cropAndAspectSection: some View {
        let canvas = coordinator.canvasSlice
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Crop & Aspect Ratio")

            settingCard {
                settingPickerRow(
                    "Aspect Ratio",
                    selection: coordinator.undoableBinding(
                        reading: canvas,
                        \.aspectRatio,
                        writing: \.aspectRatio
                    )
                ) {
                    ForEach(CanvasAspectRatio.presets, id: \.self) { ratio in
                        Text(coordinator.recordingText(ratio.displayName)).tag(ratio)
                    }
                }

                cardDivider

                HStack(spacing: 8) {
                    Button {
                        coordinator.toggleCropMode()
                    } label: {
                        Label(
                            coordinator.recordingText(canvas.isCropModeActive ? "Done Cropping" : "Edit Crop"),
                            systemImage: "crop"
                        )
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if canvas.cropRect != nil {
                        Button("Reset") {
                            coordinator.resetCrop()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - Color Presets

    private static let solidColorPresets: [(color: CodableColor, label: LocalizedStringKey)] = [
        (.ink,   "Ink"),
        (.stone, "Stone"),
        (.mist,  "Mist"),
        (.sand,  "Sand"),
        (.dusk,  "Dusk"),
        (.sage,  "Sage"),
        (.clay,  "Clay"),
    ]

    private var colorPresetRow: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                ForEach(0..<4, id: \.self) { i in
                    colorPresetButton(
                        Self.solidColorPresets[i].color,
                        label: Self.solidColorPresets[i].label
                    )
                }
            }
            HStack(spacing: 10) {
                ForEach(4..<7, id: \.self) { i in
                    colorPresetButton(
                        Self.solidColorPresets[i].color,
                        label: Self.solidColorPresets[i].label
                    )
                }
                customColorCell
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func colorPresetButton(_ color: CodableColor, label: LocalizedStringKey) -> some View {
        let isSelected = coordinator.canvasSlice.backgroundStyle.solidColor == color
        return Button {
            coordinator.mutateProject { $0.backgroundStyle.solidColor = color }
        } label: {
            swatchLabel(
                fill: Color(red: color.red, green: color.green, blue: color.blue),
                label: label,
                isSelected: isSelected
            )
        }
        .buttonStyle(.plain)
    }

    private func swatchLabel(
        fill: some ShapeStyle, label: LocalizedStringKey, isSelected: Bool
    ) -> some View {
        VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 4)
                .fill(fill)
                .frame(width: 32, height: 22)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.white.opacity(0.15),
                            lineWidth: isSelected ? 2 : 0.5
                        )
                )
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(isSelected ? .primary : .tertiary)
        }
    }

    private var gradientPresetGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
            ForEach(BackgroundGradientPreset.allCases) { preset in
                gradientPresetButton(preset)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func gradientPresetButton(_ preset: BackgroundGradientPreset) -> some View {
        let points = BackgroundStyle(gradientAngle: preset.angle).gradientUnitPoints
        return Button {
            coordinator.mutateProject {
                $0.backgroundStyle.gradientFrom = preset.from
                $0.backgroundStyle.gradientTo = preset.to
                $0.backgroundStyle.gradientAngle = preset.angle
            }
        } label: {
            swatchLabel(
                fill: LinearGradient(
                    colors: [preset.from, preset.to].map { Color(red: $0.red, green: $0.green, blue: $0.blue) },
                    startPoint: UnitPoint(x: points.start.x, y: points.start.y),
                    endPoint: UnitPoint(x: points.end.x, y: points.end.y)
                ),
                label: LocalizedStringKey(preset.displayName),
                isSelected: preset.matches(coordinator.canvasSlice.backgroundStyle)
            )
        }
        .buttonStyle(.plain)
    }

    private var customColorCell: some View {
        let currentColor = coordinator.canvasSlice.backgroundStyle.solidColor
        let isCustom = !Self.solidColorPresets.contains { $0.color == currentColor }

        return Button {
            openCustomColorPanel()
        } label: {
            VStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(
                        isCustom
                            ? AnyShapeStyle(Color(red: currentColor.red, green: currentColor.green, blue: currentColor.blue))
                            : AnyShapeStyle(Color.white.opacity(0.05))
                    )
                    .frame(width: 32, height: 22)
                    .overlay(
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.45))
                            .opacity(isCustom ? 0 : 1)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(
                                isCustom ? Color.accentColor : Color.white.opacity(0.15),
                                lineWidth: isCustom ? 2 : 0.5
                            )
                    )

                Text("Custom")
                    .font(.system(size: 9))
                    .foregroundStyle(isCustom ? .primary : .tertiary)
            }
        }
        .buttonStyle(.plain)
    }

    @MainActor
    private func openCustomColorPanel() {
        ColorPanelBridge.shared.attach(to: coordinator)

        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        let current = coordinator.project.backgroundStyle.solidColor
        // Assigning `color` fires the action, which would count as an edit.
        panel.setTarget(nil)
        panel.color = NSColor(
            srgbRed: CGFloat(current.red),
            green: CGFloat(current.green),
            blue: CGFloat(current.blue),
            alpha: 1.0
        )
        panel.setTarget(ColorPanelBridge.shared)
        panel.setAction(#selector(ColorPanelBridge.colorPanelColorChanged(_:)))
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: - Tab 2: Effects & Cursor

    private var cursorSection: some View {
        let cursor = coordinator.cursorSlice
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Cursor & Pointer")

            settingCard {
                settingToggleRow(
                    "Smoothing",
                    isOn: coordinator.undoableBinding(
                        reading: cursor,
                        \.cursorSmoothing.enabled,
                        writing: \.cursorSmoothing.enabled
                    )
                )

                if cursor.cursorSmoothing.enabled {
                    cardDivider

                    settingPickerRow("Motion", selection: smoothingPresetBinding) {
                        Text("Snappy").tag(CursorSmoothingPreset.snappy)
                        Text("Smooth").tag(CursorSmoothingPreset.smooth)
                        Text("Floaty").tag(CursorSmoothingPreset.floaty)
                    }
                }

                cardDivider

                settingToggleRow(
                    "Hide when idle",
                    isOn: coordinator.undoableBinding(
                        reading: cursor,
                        \.hidesIdleCursor,
                        writing: \.hidesIdleCursor
                    )
                )

                cardDivider

                settingPickerRow(
                    "Pointer",
                    selection: coordinator.undoableBinding(
                        reading: cursor,
                        \.cursorStyle.pointerStyle,
                        writing: \.cursorStyle.pointerStyle
                    )
                ) {
                    ForEach(CursorPointerStyle.allCases, id: \.self) { style in
                        Text(coordinator.recordingText(style.displayName)).tag(style)
                    }
                }

                verticalSliderRow(
                    "Cursor Scale",
                    value: coordinator.coalescedUndoBinding(
                        reading: cursor,
                        \.cursorStyle.scale,
                        writing: \.cursorStyle.scale
                    ),
                    range: CursorStyleConfig.minScale...CursorStyleConfig.maxScale,
                    unit: "x",
                    precision: 2,
                    step: 0.1
                )

                if cursor.showsCursor {
                    verticalSliderRow(
                        "Cursor Size",
                        value: continuousBinding(
                            reading: cursor,
                            \.cursorScale,
                            writing: \.cursorScale
                        ),
                        range: RecordingProject.cursorScaleRange,
                        unit: "×",
                        precision: 1,
                        step: 0.1
                    )
                }

                cardDivider

                settingToggleRow(
                    "Click Ripple",
                    isOn: coordinator.undoableBinding(
                        reading: cursor,
                        \.cursorStyle.clickRippleEnabled,
                        writing: \.cursorStyle.clickRippleEnabled
                    )
                )

                if cursor.cursorStyle.clickRippleEnabled {
                    verticalSliderRow(
                        "Ripple Intensity",
                        value: coordinator.coalescedUndoBinding(
                            reading: cursor,
                            \.cursorStyle.clickRippleIntensity,
                            writing: \.cursorStyle.clickRippleIntensity
                        ),
                        range: 0.05...1.0,
                        unit: "",
                        precision: 2,
                        step: 0.05
                    )
                }
            }
            .animation(.easeInOut(duration: 0.2), value: cursor.cursorSmoothing.enabled)
        }
    }

    // MARK: - Keystroke Section

    private var keystrokeSection: some View {
        let canvas = coordinator.canvasSlice
        let overlay = canvas.keystrokeOverlay
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Keystrokes")

            settingCard {
                keystrokeToggleRow("Show Keystrokes", isOn: Binding(
                    get: { canvas.keystrokeOverlay.enabled },
                    set: { coordinator.setKeystrokeOverlayEnabled($0) }
                ))

                if overlay.enabled {
                    cardDivider

                    keystrokeToggleRow(
                        "Shortcuts Only",
                        subtext: "Hide regular typing, show modifier shortcuts only.",
                        isOn: Binding(
                            get: { canvas.keystrokeOverlay.shortcutsOnly },
                            set: { coordinator.setKeystrokeShortcutsOnly($0) }
                        )
                    )

                    cardDivider

                    settingPickerRow("Position", selection: Binding(
                        get: { canvas.keystrokeOverlay.position },
                        set: { coordinator.setKeystrokePosition($0) }
                    ), width: 146) {
                        Text("Bottom Center").tag(KeystrokeOverlayPosition.bottomCenter)
                        Text("Bottom Left").tag(KeystrokeOverlayPosition.bottomLeft)
                        Text("Bottom Right").tag(KeystrokeOverlayPosition.bottomRight)
                        Text("Top Center").tag(KeystrokeOverlayPosition.topCenter)
                    }

                    cardDivider

                    settingPickerRow("Size", selection: Binding(
                        get: { canvas.keystrokeOverlay.size },
                        set: { coordinator.setKeystrokeSize($0) }
                    ), width: 146) {
                        Text("Small").tag(KeystrokeOverlaySize.small)
                        Text("Medium").tag(KeystrokeOverlaySize.medium)
                        Text("Large").tag(KeystrokeOverlaySize.large)
                    }

                    cardDivider

                    settingPickerRow("Style", selection: Binding(
                        get: { canvas.keystrokeOverlay.appearance },
                        set: { coordinator.setKeystrokeAppearance($0) }
                    ), width: 146) {
                        Text("Dark").tag(KeystrokeOverlayAppearance.dark)
                        Text("Light").tag(KeystrokeOverlayAppearance.light)
                        Text("Accent").tag(KeystrokeOverlayAppearance.accent)
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: overlay.enabled)
            .disabled(coordinator.isExporting)
        }
    }

    private func keystrokeToggleRow(
        _ label: LocalizedStringKey, subtext: LocalizedStringKey? = nil, isOn: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                Text(label)
                    .font(.system(size: 13))
                Spacer()
                Toggle(isOn: isOn) { Text(label) }
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }

            if let subtext {
                Text(subtext)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Camera Section

    private var cameraSection: some View {
        let canvas = coordinator.canvasSlice
        let overlay = canvas.cameraOverlay
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Camera")

            settingCard {
                settingToggleRow(
                    "Show Camera",
                    isOn: discreteBinding(reading: canvas, \.cameraOverlay.enabled, writing: \.cameraOverlay.enabled)
                )

                if overlay.enabled {
                    cardDivider

                    settingPickerRow(
                        "Position",
                        selection: discreteBinding(reading: canvas, \.cameraOverlay.position, writing: \.cameraOverlay.position),
                        width: 130
                    ) {
                        Text("Top Left").tag(CameraOverlayPosition.topLeft)
                        Text("Top Right").tag(CameraOverlayPosition.topRight)
                        Text("Bottom Left").tag(CameraOverlayPosition.bottomLeft)
                        Text("Bottom Right").tag(CameraOverlayPosition.bottomRight)
                    }

                    cardDivider

                    settingPickerRow(
                        "Shape",
                        selection: discreteBinding(reading: canvas, \.cameraOverlay.shape, writing: \.cameraOverlay.shape),
                        width: 130
                    ) {
                        Text("Rounded").tag(CameraOverlayShape.roundedRect)
                        Text("Circle").tag(CameraOverlayShape.circle)
                        Text("Square").tag(CameraOverlayShape.square)
                    }

                    cardDivider

                    verticalSliderRow(
                        "Size",
                        value: continuousBinding(reading: canvas, \.cameraOverlay.sizePercent, writing: \.cameraOverlay.sizePercent),
                        range: 10...40,
                        unit: "%"
                    )

                    if overlay.shape == .roundedRect {
                        verticalSliderRow(
                            "Corner Radius",
                            value: continuousBinding(reading: canvas, \.cameraOverlay.cornerRadius, writing: \.cameraOverlay.cornerRadius),
                            range: CameraOverlayStyle.cornerRadiusRange,
                            unit: "px"
                        )
                    }

                    cardDivider

                    settingToggleRow(
                        "Mirror",
                        isOn: discreteBinding(reading: canvas, \.cameraOverlay.mirrored, writing: \.cameraOverlay.mirrored)
                    )

                    cardDivider

                    settingToggleRow(
                        "Shadow",
                        isOn: discreteBinding(reading: canvas, \.cameraOverlay.shadowEnabled, writing: \.cameraOverlay.shadowEnabled)
                    )

                    cardDivider

                    settingToggleRow(
                        "Shrink on Zoom",
                        isOn: discreteBinding(reading: canvas, \.cameraOverlay.shrinkOnZoom, writing: \.cameraOverlay.shrinkOnZoom)
                    )
                }
            }
            .animation(.easeInOut(duration: 0.2), value: overlay.enabled)
            .animation(.easeInOut(duration: 0.15), value: overlay.shape)
        }
    }

    // MARK: - Audio Section

    private var audioSection: some View {
        let audio = coordinator.audioSlice
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Audio")

            settingCard {
                ForEach(audio.audioTracks) { track in
                    if track.id != audio.audioTracks.first?.id {
                        cardDivider
                    }
                    audioTrackRow(track)
                }
                if audio.hasAudio {
                    cardDivider
                    normalizeAudioRow
                    cardDivider
                    cutSilencesRow
                }
            }
            .disabled(coordinator.isExporting)
        }
    }

    private var normalizeAudioRow: some View {
        let audio = coordinator.audioSlice
        let isEnabled = !audio.isAllAudioMuted && !coordinator.isExporting
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                Text("Normalize Audio")
                    .font(.system(size: 13))
                Spacer()
                Toggle(isOn: Binding(
                    get: { audio.normalizeAudio },
                    set: { coordinator.setNormalizeAudio($0) }
                )) {
                    Text("Normalize Audio")
                }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel(Text("Normalize Audio"))
            }

            Text(normalizeAudioSubtext)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.4)
    }

    private var normalizeAudioSubtext: String {
        let audio = coordinator.audioSlice
        guard audio.normalizeAudio, !audio.isAllAudioMuted else {
            return String(localized: "Balances volume to -16 dBFS without clipping.")
        }
        if audio.isAnalyzingNormalization { return String(localized: "Analyzing audio loudness…") }
        let plan = audio.normalizationPlan
        guard !plan.isIdentity else { return String(localized: "Already balanced") }
        let gain = plan.gainDecibels.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always()))
        return String(localized: "Balanced (\(gain) dB, peak-limited)")
    }

    private var cutSilencesRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                Text("Cut Silences")
                    .font(.system(size: 13))
                Spacer()
                cutSilencesButton
            }

            Text(cutSilencesSubtext)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .animation(.easeInOut(duration: 0.2), value: lastSilenceCutCount)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var cutSilencesSubtext: String {
        switch lastSilenceCutCount {
        case nil: String(localized: "Removes silences longer than 1 second.")
        case 0?: String(localized: "No long silences found")
        case let count?: String(localized: "Silences cut: \(count)")
        }
    }

    private var cutSilencesButton: some View {
        let audio = coordinator.audioSlice
        let isEnabled = !audio.isDetectingSilences && !audio.isAllAudioMuted
        return Button {
            silenceCutRevertTask?.cancel()
            silenceCutRevertTask = Task {
                lastSilenceCutCount = nil
                let count = await coordinator.cutSilences()
                guard !Task.isCancelled else { return }
                lastSilenceCutCount = count
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                lastSilenceCutCount = nil
            }
        } label: {
            HStack(spacing: 4) {
                if coordinator.isDetectingSilences {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "waveform.badge.minus")
                        .font(.system(size: 10))
                }
                Text("Cut")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(Color.orange.opacity(0.9))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.orange.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color.orange.opacity(0.25), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Cut Silences"))
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.4)
    }

    private func audioTrackRow(_ track: AudioTrackMix) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: audioTrackIcon(track))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                audioTrackName(track)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Spacer()
                Group {
                    if track.isMuted {
                        Text("Muted")
                    } else {
                        Text(verbatim: "\(Int((track.volume * 100).rounded()))%")
                    }
                }
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)

                Button {
                    coordinator.setAudioTrackMuted(id: track.id, isMuted: !track.isMuted)
                } label: {
                    Image(systemName: track.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 11))
                        .frame(width: 22, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(track.isMuted ? Color.red : Color.secondary)
                .help(track.isMuted ? "Unmute" : "Mute")
                .accessibilityLabel(track.isMuted ? Text("Unmute") : Text("Mute"))
            }

            Slider(
                value: Binding(
                    get: { coordinator.audioSlice.audioTracks.first { $0.id == track.id }?.volume ?? 1 },
                    set: { coordinator.setAudioTrackVolume(id: track.id, volume: $0) }
                ),
                in: 0...1,
                step: 0.05,
                onEditingChanged: sliderEditingChanged
            )
            .controlSize(.small)
            .disabled(track.isMuted)
            .opacity(track.isMuted ? 0.45 : 1)
            .accessibilityLabel(audioTrackName(track))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func audioTrackName(_ track: AudioTrackMix) -> Text {
        switch track.label {
        case "System Audio": Text("System Audio")
        case "Microphone": Text("Microphone")
        case "Audio": Text("Audio")
        default: Text(verbatim: track.label)
        }
    }

    private func audioTrackIcon(_ track: AudioTrackMix) -> String {
        switch track.label {
        case "System Audio": track.isMuted ? "speaker.slash" : "speaker.wave.2"
        case "Microphone": track.isMuted ? "mic.slash" : "mic"
        default: track.isMuted ? "waveform.slash" : "waveform"
        }
    }

    // MARK: - Captions Section

    private var captionsSection: some View {
        let captions = coordinator.captionSlice
        let style = captions.captionStyle
        let hasCaptions = !captions.captions.isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Captions")

            settingCard {
                VStack(alignment: .leading, spacing: 8) {
                    // Some languages need more room than a single row has.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { captionSourceButtons }
                        VStack(alignment: .leading, spacing: 8) { captionSourceButtons }
                    }
                    if hasCaptions {
                        Button("Export SRT…") { coordinator.presentExportSubtitlesPanel() }
                    }
                    if let message = captions.captionStatusMessage {
                        Text(verbatim: message)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if hasCaptions {
                    cardDivider

                    keystrokeToggleRow("Show Captions", isOn: Binding(
                        get: { captions.captionStyle.enabled },
                        set: { coordinator.setCaptionsEnabled($0) }
                    ))

                    if style.enabled {
                        cardDivider
                        captionStyleRows
                    }

                    cardDivider
                    captionList
                }
            }
            .animation(.easeInOut(duration: 0.2), value: style.enabled)
            .disabled(coordinator.isExporting)
        }
        .onChange(of: focusedCaptionID) { _, id in
            // Typing in one caption is a single undo step.
            if id == nil { coordinator.endEditTransaction() }
        }
    }

    @ViewBuilder
    private var captionSourceButtons: some View {
        Button {
            Task { await coordinator.generateCaptions() }
        } label: {
            HStack(spacing: 4) {
                if coordinator.isGeneratingCaptions {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "captions.bubble")
                }
                Text("Auto-Generate")
            }
            .fixedSize()
        }
        .disabled(!coordinator.canGenerateCaptions)

        Button { coordinator.presentImportSubtitlesPanel() } label: {
            Text("Import…").fixedSize()
        }
        .disabled(coordinator.isGeneratingCaptions)
    }

    @ViewBuilder
    private var captionStyleRows: some View {
        let captions = coordinator.captionSlice
        settingPickerRow("Position", selection: Binding(
            get: { captions.captionStyle.position },
            set: { coordinator.setCaptionPosition($0) }
        ), width: 146) {
            Text("Bottom").tag(CaptionPosition.bottom)
            Text("Top").tag(CaptionPosition.top)
        }

        cardDivider

        settingPickerRow("Size", selection: Binding(
            get: { captions.captionStyle.size },
            set: { coordinator.setCaptionSize($0) }
        ), width: 146) {
            Text("Small").tag(CaptionSize.small)
            Text("Medium").tag(CaptionSize.medium)
            Text("Large").tag(CaptionSize.large)
        }

        cardDivider

        settingPickerRow("Style", selection: Binding(
            get: { captions.captionStyle.appearance },
            set: { coordinator.setCaptionAppearance($0) }
        ), width: 146) {
            Text("Pill").tag(CaptionAppearance.pill)
            Text("Outline").tag(CaptionAppearance.outline)
            Text("Light").tag(CaptionAppearance.light)
        }
    }

    private var captionList: some View {
        let captions = coordinator.captionSlice
        let speedMap = coordinator.timelineSlice.cachedSpeedMap
        return VStack(spacing: 6) {
            HStack {
                Text("\(captions.captions.count) cues")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Clear") { coordinator.clearCaptions() }
                    .controlSize(.small)
            }

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(captions.captions) { cue in
                        captionRow(cue, time: speedMap.effectiveTime(forSourceTime: cue.startTime))
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { captionListHeight = $0 }
            }
            .frame(height: min(180, captionListHeight))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// - Parameter time: When the caption starts in the edited recording, as the playhead shows it.
    private func captionRow(_ cue: CaptionCue, time: TimeInterval) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Button {
                focusedCaptionID = nil
                // Just past the start, as seeking rounds down to 1/600 s.
                coordinator.seek(to: cue.startTime + 0.002)
            } label: {
                Text(verbatim: coordinator.formatTime(time))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Go to Caption")
            .accessibilityHint(Text("Go to Caption"))

            TextField("Caption", text: Binding(
                get: { cue.text },
                set: { text in
                    guard text != cue.text else { return }
                    coordinator.beginEditTransaction(for: .captionText(cue.id))
                    coordinator.updateCaptionText(id: cue.id, text: text)
                }
            ), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .lineLimit(1...5)
                .focused($focusedCaptionID, equals: cue.id)
                .onSubmit { focusedCaptionID = nil }
                .onExitCommand { focusedCaptionID = nil }

            Button {
                focusedCaptionID = nil
                coordinator.deleteCaption(id: cue.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete Caption")
            .accessibilityLabel(Text("Delete Caption"))
        }
    }

    // MARK: - Export Section

    private var exportSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Export")

            settingCard {
                settingPickerRow("Quality", selection: $coordinator.exportQuality, width: 130) {
                    Text("Maximum").tag(ExportQuality.maximum)
                    Text("Social").tag(ExportQuality.social)
                    Text("Web").tag(ExportQuality.web)
                }

                if coordinator.outputFormat == .mp4 {
                    cardDivider

                    settingPickerRow("Codec", selection: $coordinator.videoCodec, width: 130) {
                        ForEach(VideoCodec.allCases, id: \.self) { codec in
                            Text(verbatim: codec.displayName).tag(codec)
                        }
                    }
                }

                cardDivider

                HStack {
                    Text("Estimated Size")
                        .font(.system(size: 13))
                    Spacer()
                    Text(verbatim: coordinator.estimatedExportSizeText)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                cardDivider

                HStack {
                    if let status = coordinator.projectSaveStatusText {
                        Text(verbatim: status)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(action: { coordinator.presentSaveProjectPanel() }) {
                        Label("Save Project…", systemImage: "square.and.arrow.down")
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .disabled(coordinator.isExporting)
        }
    }

    // MARK: - Undoable Bindings

    /// Every change is its own undo step, reading from a granular `@Observable` slice.
    private func discreteBinding<Slice: AnyObject, Value>(
        reading slice: Slice,
        _ sliceKeyPath: KeyPath<Slice, Value>,
        writing projectKeyPath: WritableKeyPath<RecordingProject, Value> & Sendable
    ) -> Binding<Value> {
        Binding(
            get: { slice[keyPath: sliceKeyPath] },
            set: { value in coordinator.mutateProject { $0[keyPath: projectKeyPath] = value } }
        )
    }

    /// Changes made during one slider drag share an undo step, reading from a granular slice.
    private func continuousBinding<Slice: AnyObject, Value>(
        reading slice: Slice,
        _ sliceKeyPath: KeyPath<Slice, Value>,
        writing projectKeyPath: WritableKeyPath<RecordingProject, Value> & Sendable
    ) -> Binding<Value> {
        Binding(
            get: { slice[keyPath: sliceKeyPath] },
            set: { value in coordinator.updateProject { $0[keyPath: projectKeyPath] = value } }
        )
    }

    private func sliderEditingChanged(_ isEditing: Bool) {
        if isEditing {
            coordinator.beginEditTransaction()
        } else {
            coordinator.endEditTransaction()
        }
    }

    // MARK: - Smoothing Preset

    private var smoothingPresetBinding: Binding<CursorSmoothingPreset> {
        Binding(
            get: { coordinator.cursorSlice.cursorSmoothing.preset },
            set: { preset in
                coordinator.mutateProject { $0.cursorSmoothing = preset.config }
            }
        )
    }

    private var timelineEffectsSection: some View {
        let timeline = coordinator.timelineSlice
        let canvas = coordinator.canvasSlice
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Timeline Effects")

            settingCard {
                autoZoomRow

                cardDivider

                settingPickerRow(
                    "Motion Blur",
                    selection: discreteBinding(reading: canvas, \.motionBlur, writing: \.motionBlur)
                ) {
                    Text("Off").tag(MotionBlurLevel.off)
                    Text("Low").tag(MotionBlurLevel.low)
                    Text("Medium").tag(MotionBlurLevel.medium)
                    Text("High").tag(MotionBlurLevel.high)
                }

                cardDivider

                HStack {
                    Text(coordinator.recordingText("Add Segment"))
                        .font(.system(size: 12.5))
                    Spacer()
                    addEffectMenu
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                cardDivider

                let totalCount = timeline.effectSegments.count +
                    timeline.timelineCuts.count +
                    timeline.speedSegments.count +
                    timeline.freezeFrameSegments.count
                HStack {
                    Text(coordinator.recordingText("Active Segments"))
                        .font(.system(size: 12.5))
                    Spacer()
                    Text("\(totalCount)")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                if let cut = timeline.selectedCutRegion {
                    cardDivider
                    selectedCutControls(cut)
                    cardDivider
                    deleteButton(coordinator.recordingText("Delete Cut")) { coordinator.removeTrimRegion(id: cut.id) }
                } else if let speed = timeline.selectedSpeedSegment {
                    cardDivider
                    selectedSpeedControls(speed)
                    cardDivider
                    deleteButton(coordinator.recordingText("Delete Speed")) { coordinator.removeSpeedSegment(id: speed.id) }
                } else if let freeze = timeline.selectedFreezeSegment {
                    cardDivider
                    selectedFreezeControls(freeze)
                    cardDivider
                    deleteButton(coordinator.recordingText("Delete Freeze Frame")) { coordinator.removeFreezeFrame(id: freeze.id) }
                } else if let segment = timeline.selectedEffectSegment {
                    cardDivider
                    selectedEffectControls(segment)
                    cardDivider
                    deleteButton(coordinator.recordingText("Delete %@", coordinator.recordingText(segment.kind.displayName))) {
                        coordinator.removeEffectSegment(id: segment.id)
                    }
                } else {
                    cardDivider
                    Text(coordinator.recordingText("Select a segment on the timeline or add a new effect above."))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            }
        }
    }

    private func deleteButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) {
            Label(title, systemImage: "trash")
                .font(.system(size: 12))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.red)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var addEffectMenu: some View {
        Menu {
            Button { coordinator.addCut(at: coordinator.currentTime) } label: {
                Label("Cut", systemImage: "scissors")
            }
            Button { coordinator.addSpeedSegment(at: coordinator.currentTime, rate: 2.0) } label: {
                Label(coordinator.recordingText("Speed (2x)"), systemImage: "gauge.with.needle")
            }
            Button { coordinator.addFreezeFrame(at: coordinator.currentTime) } label: {
                Label(coordinator.recordingText("Freeze Frame"), systemImage: "snowflake")
            }
            Divider()
            Button { coordinator.addZoomSegment(at: coordinator.currentTime) } label: {
                Label("Zoom", systemImage: "magnifyingglass")
            }
            Button { coordinator.addMotion3DEffect(at: coordinator.currentTime) } label: {
                Label(coordinator.recordingText("3D Motion"), systemImage: "cube")
            }
            Button { coordinator.addBlurEffect(at: coordinator.currentTime) } label: {
                Label("Blur", systemImage: "drop.fill")
            }
            Button { coordinator.addSpotlightEffect(at: coordinator.currentTime) } label: {
                Label("Spotlight", systemImage: "light.max")
            }
            Button { coordinator.addStickerEffect(at: coordinator.currentTime) } label: {
                Label(coordinator.recordingText("Sticker"), systemImage: "face.smiling")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .medium))
                Text("Add")
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func selectedCutControls(_ cut: TrimRegion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Selected Cut")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            HStack {
                Text("Removed")
                    .font(.system(size: 12.5))
                Spacer()
                Text(coordinator.formatTime(cut.duration))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func selectedSpeedControls(_ speed: SpeedSegment) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(coordinator.recordingText("Selected Speed"))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 14)
                .padding(.top, 8)

            verticalSliderRow(
                "Playback Rate",
                value: Binding(
                    get: { speed.rate },
                    set: { coordinator.setSpeedRate(id: speed.id, rate: $0) }
                ),
                range: SpeedSegment.minRate...SpeedSegment.maxRate,
                unit: "x",
                precision: 2,
                step: 0.25
            )

            settingToggleRow(
                "Preserve Pitch",
                isOn: Binding(
                    get: { speed.preservesPitch },
                    set: { coordinator.setSpeedPreservesPitch(id: speed.id, preservesPitch: $0) }
                )
            )
        }
    }

    private func selectedFreezeControls(_ freeze: FreezeFrameSegment) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(coordinator.recordingText("Selected Freeze Frame"))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 14)
                .padding(.top, 8)

            verticalSliderRow(
                "Hold Duration",
                value: Binding(
                    get: { freeze.duration },
                    set: { coordinator.setFreezeDuration(id: freeze.id, duration: $0) }
                ),
                range: 0.25...10.0,
                unit: "s",
                precision: 2,
                step: 0.25
            )
        }
    }

    @ViewBuilder
    private func selectedEffectControls(_ segment: RecordingEffectSegment) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Selected \(coordinator.recordingText(segment.kind.displayName))")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 2)

        switch segment.payload {
        case .zoom:
            verticalSliderRow(
                "Zoom Level",
                value: zoomLevelBinding(for: segment.id),
                range: 1.25...5.0,
                unit: "x",
                precision: 1,
                step: 0.25
            )

            settingPickerRow("Focus", selection: focusModeBinding(for: segment.id)) {
                Text("Follow Cursor").tag(ZoomFocusTag.followCursor)
                Text("Center").tag(ZoomFocusTag.center)
            }

        case .blur:
            verticalSliderRow(
                "Blur Radius",
                value: blurRadiusBinding(for: segment.id),
                range: 2...48,
                unit: "px",
                precision: 0,
                step: 1
            )
        case .spotlight(let payload):
            verticalSliderRow(
                "Dim Opacity",
                value: Binding(
                    get: { payload.dimOpacity },
                    set: { coordinator.updateSpotlight(id: segment.id, dimOpacity: $0) }
                ),
                range: 0.1...0.95,
                unit: "",
                precision: 2,
                step: 0.05
            )
            verticalSliderRow(
                "Corner Radius",
                value: Binding(
                    get: { payload.cornerRadius },
                    set: { coordinator.updateSpotlight(id: segment.id, cornerRadius: $0) }
                ),
                range: 0...80,
                unit: "px",
                step: 2
            )
            verticalSliderRow(
                "Feather",
                value: Binding(
                    get: { payload.feather },
                    set: { coordinator.updateSpotlight(id: segment.id, feather: $0) }
                ),
                range: 0...60,
                unit: "px",
                step: 2
            )

        case .motion3d(let payload):
            verticalSliderRow(
                "Tilt X",
                value: Binding(
                    get: { payload.tiltX },
                    set: { coordinator.updateMotion3D(id: segment.id, tiltX: $0) }
                ),
                range: -25...25,
                unit: "°",
                precision: 0,
                step: 1
            )
            verticalSliderRow(
                "Tilt Y",
                value: Binding(
                    get: { payload.tiltY },
                    set: { coordinator.updateMotion3D(id: segment.id, tiltY: $0) }
                ),
                range: -25...25,
                unit: "°",
                precision: 0,
                step: 1
            )
            verticalSliderRow(
                "Push Scale",
                value: Binding(
                    get: { payload.pushScale },
                    set: { coordinator.updateMotion3D(id: segment.id, pushScale: $0) }
                ),
                range: 0.85...1.35,
                unit: "x",
                precision: 2,
                step: 0.02
            )

        case .sticker(let payload):
            settingPickerRow(
                "Icon",
                selection: Binding(
                    get: { payload.assetIdentifier },
                    set: { coordinator.updateSticker(id: segment.id, assetIdentifier: $0) }
                )
            ) {
                ForEach(EditorCoordinator.stickerChoices, id: \.id) { choice in
                    inspectorLabel(choice.title).tag(choice.id)
                }
            }

            HStack {
                Text(coordinator.recordingText("Custom Image"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Choose…") {
                    chooseStickerImage(for: segment.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)

            verticalSliderRow(
                "Opacity",
                value: Binding(
                    get: { payload.opacity },
                    set: { coordinator.updateSticker(id: segment.id, opacity: $0) }
                ),
                range: 0.1...1.0,
                unit: "",
                precision: 2,
                step: 0.05
            )

        case .htmlOverlay:
            HStack {
                Text(coordinator.recordingText("Edit HTML parameters in Motion tab."))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(coordinator.recordingText("Open Motion")) {
                    coordinator.selectedInspectorTab = .motion
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

        case .speed(let payload):
            settingPickerRow("Speed", selection: speedRateBinding(for: segment.id)) {
                ForEach(speedRates(including: payload.rate), id: \.self) { rate in
                    Text(verbatim: SpeedEffectPayload(rate: rate).formattedRate).tag(rate)
                }
            }

            if coordinator.outputFormat == .mp4 && coordinator.hasAudio {
                settingToggleRow("Mute Audio", isOn: speedMuteBinding(for: segment.id))
            }

            HStack {
                Text("Duration")
                    .font(.system(size: 13))
                Spacer()
                Text(verbatim: String(
                    format: "%.1fs → %.1fs", segment.duration, segment.duration / payload.clampedRate
                ))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func chooseStickerImage(for segmentID: UUID) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .svg, .heic]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            coordinator.updateSticker(id: segmentID, customImagePath: .some(url.path))
        }
    }

    private var autoZoomRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                Text("Suggest zooms")
                    .font(.system(size: 12.5))
                Spacer()
                autoZoomButton
            }

            Text(autoZoomSubtext)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .animation(.easeInOut(duration: 0.2), value: lastAutoZoomRun)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var autoZoomSubtext: String {
        switch lastAutoZoomRun {
        case .ranEmpty:
            return String(localized: "No clear moments detected — try recording with more clicks.")
        case .idle, .ranNonEmpty:
            return String(localized: "Analyzes clicks + pauses.")
        }
    }

    private var autoZoomButton: some View {
        let canTrigger = coordinator.canAutoZoom && !isAutoZoomRunning
        return Button {
            guard !isAutoZoomRunning else { return }
            autoZoomTask?.cancel()
            autoZoomRevertTask?.cancel()
            autoZoomRunGeneration &+= 1
            let generation = autoZoomRunGeneration
            isAutoZoomRunning = true
            if lastAutoZoomRun == .ranEmpty {
                lastAutoZoomRun = .idle
            }

            autoZoomTask = Task {
                let count = await coordinator.autoZoom()
                guard !Task.isCancelled, autoZoomRunGeneration == generation else { return }
                isAutoZoomRunning = false
                lastAutoZoomRun = count > 0 ? .ranNonEmpty : .ranEmpty
                if count == 0 {
                    autoZoomRevertTask = Task {
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled, autoZoomRunGeneration == generation else { return }
                        if lastAutoZoomRun == .ranEmpty {
                            lastAutoZoomRun = .idle
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 10))
                Text("Detect")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(Color.purple.opacity(0.9))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.purple.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color.purple.opacity(0.25), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .disabled(!canTrigger)
        .opacity(canTrigger ? 1.0 : 0.4)
        .onDisappear {
            autoZoomTask?.cancel()
            autoZoomTask = nil
            autoZoomRevertTask?.cancel()
            autoZoomRevertTask = nil
            isAutoZoomRunning = false
        }
    }

    private enum ZoomFocusTag {
        case followCursor, center
    }

    private func zoomLevelBinding(for id: UUID) -> Binding<Double> {
        Binding(
            get: {
                guard let segment = coordinator.timelineSlice.effectSegments.first(where: { $0.id == id }),
                      case .zoom(let payload) = segment.payload else { return 1.5 }
                return payload.zoomLevel
            },
            set: { coordinator.setZoomLevel(id: id, level: $0) }
        )
    }

    private func focusModeBinding(for id: UUID) -> Binding<ZoomFocusTag> {
        Binding(
            get: {
                guard let segment = coordinator.timelineSlice.effectSegments.first(where: { $0.id == id }),
                      case .zoom(let payload) = segment.payload else { return .followCursor }
                if case .followCursor = payload.focusMode { return .followCursor }
                return .center
            },
            set: { tag in
                switch tag {
                case .followCursor: coordinator.setZoomFocusMode(id: id, mode: .followCursor)
                case .center: coordinator.setZoomFocusMode(id: id, mode: .manual(x: 0.5, y: 0.5))
                }
            }
        )
    }

    private func blurRadiusBinding(for id: UUID) -> Binding<Double> {
        Binding(
            get: {
                guard let segment = coordinator.timelineSlice.effectSegments.first(where: { $0.id == id }),
                      case .blur(let payload) = segment.payload else { return 18 }
                return payload.radius
            },
            set: { coordinator.setBlurRadius(id: id, radius: $0) }
        )
    }

    /// A project may hold a rate that isn't one of the presets.
    private func speedRates(including rate: Double) -> [Double] {
        Set(SpeedEffectPayload.ratePresets + [rate]).sorted()
    }

    private func speedPayload(for id: UUID) -> SpeedEffectPayload {
        guard let segment = coordinator.timelineSlice.effectSegments.first(where: { $0.id == id }),
              case .speed(let payload) = segment.payload else { return SpeedEffectPayload() }
        return payload
    }

    private func speedRateBinding(for id: UUID) -> Binding<Double> {
        Binding(
            get: { speedPayload(for: id).rate },
            set: { coordinator.updateSpeedRate(id: id, rate: $0) }
        )
    }

    private func speedMuteBinding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { speedPayload(for: id).muteAudio },
            set: { coordinator.updateSpeedMuteAudio(id: id, muteAudio: $0) }
        )
    }

    // MARK: - Reusable Components

    private func settingToggleRow(_ label: String, isOn: Binding<Bool>) -> some View {
        HStack {
            inspectorLabel(label)
                .font(.system(size: 12.5))
            Spacer()
            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 34)
    }

    private func verticalSliderRow(
        _ label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        unit: String,
        precision: Int = 0,
        step: Double = 1
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                inspectorLabel(label)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                if precision > 0 {
                    let format = "%.\(precision)f\(unit)"
                    let display = unit == "x"
                        ? coordinator.effectMultiplier(value.wrappedValue, importedFormat: format)
                        : coordinator.recordingText(format, value.wrappedValue)
                    Text(display)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                } else {
                    Text("\(Int(value.wrappedValue))\(unit)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            Slider(
                value: value,
                in: range,
                step: step,
                onEditingChanged: coordinator.handleUndoableSliderEditingChanged
            )
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func settingPickerRow<SelectionValue: Hashable, Content: View>(
        _ label: String,
        selection: Binding<SelectionValue>,
        width: CGFloat = 110,
        @ViewBuilder content: () -> Content
    ) -> some View {
        inspectorPicker(inspectorLabel(label), width: max(124, width)) {
            Picker("", selection: selection) {
                content()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

private extension CameraOverlayStyle {
    /// Rounded, so that a whole percentage is never displayed as the one below it.
    var sizePercent: Double {
        get { (sizeFraction * 100).rounded() }
        set { sizeFraction = newValue / 100 }
    }
}

// MARK: - NSColorPanel Bridge

@MainActor
final class ColorPanelBridge: NSObject {
    static let shared = ColorPanelBridge()

    weak var coordinator: EditorCoordinator?
    private var closeObserver: NSObjectProtocol?

    private override init() {
        super.init()
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: NSColorPanel.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.coordinator?.commitUndoGroup(owner: .backgroundSolidColorPanel)
                self?.coordinator?.endEditTransaction()
            }
        }
    }

    func attach(to newCoordinator: EditorCoordinator) {
        if let previous = coordinator, previous !== newCoordinator {
            previous.commitUndoGroup(owner: .backgroundSolidColorPanel)
        }
        coordinator = newCoordinator
    }

    func detachIfCurrent(_ closingCoordinator: EditorCoordinator) {
        guard coordinator === closingCoordinator else { return }
        closingCoordinator.commitUndoGroup(owner: .backgroundSolidColorPanel)
        coordinator = nil
    }

    @objc func colorPanelColorChanged(_ sender: NSColorPanel) {
        guard let coordinator, !coordinator.isShutDown else { return }
        let ns = sender.color.usingColorSpace(.sRGB) ?? sender.color
        let newColor = CodableColor(
            red: Double(ns.redComponent),
            green: Double(ns.greenComponent),
            blue: Double(ns.blueComponent)
        )
        coordinator.updateBackgroundSolidColorFromPanel(newColor)
    }
}
