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
                    case .effects:
                        timelineEffectsSection
                        cursorSection
                    case .audio:
                        AudioSettingsSectionView(coordinator: coordinator)
                    case .subtitles:
                        SubtitlePanelView(coordinator: coordinator)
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
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Scene Presets")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: coordinator.project.ownsSourceFile ? .top : .center, spacing: 8) {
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
                                    .lineLimit(coordinator.project.ownsSourceFile ? nil : 1)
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
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Background")

            settingCard {
                settingToggleRow(
                    "Enabled",
                    isOn: coordinator.undoableBinding(\.backgroundStyle.enabled)
                )

                if coordinator.project.backgroundStyle.enabled {
                    cardDivider

                    settingPickerRow("Style", selection: coordinator.undoableBinding(\.backgroundStyle.colorType)) {
                        Text("Solid").tag(BackgroundColorType.solid)
                        Text("Gradient").tag(BackgroundColorType.gradient)
                        Text("Liquid Glass").tag(BackgroundColorType.liquidGlass)
                    }

                    if coordinator.project.backgroundStyle.colorType == .solid {
                        cardDivider
                        colorPresetRow
                    } else if coordinator.project.backgroundStyle.colorType == .gradient {
                        cardDivider
                        verticalSliderRow(
                            "Angle",
                            value: coordinator.coalescedUndoBinding(\.backgroundStyle.gradientAngle),
                            range: 0...360,
                            unit: "°",
                            step: 5
                        )
                    }

                    cardDivider

                    verticalSliderRow(
                        "Padding",
                        value: coordinator.coalescedUndoBinding(\.backgroundStyle.padding),
                        range: 0...80,
                        unit: "px"
                    )

                    verticalSliderRow(
                        "Corner Radius",
                        value: coordinator.coalescedUndoBinding(\.backgroundStyle.cornerRadius),
                        range: 0...EditorKit.BackgroundStyle.maxCornerRadius,
                        unit: "px"
                    )

                    cardDivider

                    settingToggleRow(
                        "Shadow",
                        isOn: coordinator.undoableBinding(\.backgroundStyle.shadowEnabled)
                    )

                    if coordinator.project.backgroundStyle.shadowEnabled {
                        verticalSliderRow(
                            "Shadow Radius",
                            value: coordinator.coalescedUndoBinding(\.backgroundStyle.shadowRadius),
                            range: 0...30,
                            unit: "px"
                        )

                        verticalSliderRow(
                            "Shadow Opacity",
                            value: coordinator.coalescedUndoBinding(\.backgroundStyle.shadowOpacity),
                            range: 0...1,
                            unit: "",
                            precision: 2,
                            step: 0.05
                        )
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: coordinator.project.backgroundStyle.enabled)
            .animation(.easeInOut(duration: 0.15), value: coordinator.project.backgroundStyle.shadowEnabled)
        }
    }

    private var deviceFrameSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Device Frame")

            settingCard {
                settingPickerRow("Frame", selection: coordinator.undoableBinding(\.deviceFrame.kind)) {
                    ForEach(DeviceFrameKind.allCases, id: \.self) { kind in
                        Text(coordinator.recordingText(kind.displayName)).tag(kind)
                    }
                }

                if coordinator.project.deviceFrame.kind != .none {
                    cardDivider

                    settingPickerRow("Appearance", selection: coordinator.undoableBinding(\.deviceFrame.appearance)) {
                        Text(coordinator.recordingText("Dark")).tag(DeviceFrameAppearance.dark)
                        Text(coordinator.recordingText("Light")).tag(DeviceFrameAppearance.light)
                    }

                    if coordinator.project.deviceFrame.kind == .macOSWindow {
                        cardDivider
                        HStack {
                            Text(coordinator.recordingText("Title"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            TextField(
                                coordinator.recordingText("Window title"),
                                text: coordinator.coalescedTextUndoBinding(\.deviceFrame.title, owner: .deviceFrameTitle)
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
                    } else if coordinator.project.deviceFrame.kind == .minimalBrowser {
                        cardDivider
                        HStack {
                            Text(coordinator.recordingText("URL"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            TextField(
                                "https://example.com",
                                text: coordinator.coalescedTextUndoBinding(\.deviceFrame.urlText, owner: .deviceFrameURL)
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
            .animation(.easeInOut(duration: 0.15), value: coordinator.project.deviceFrame.kind)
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
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Crop & Aspect Ratio")

            settingCard {
                settingPickerRow("Aspect Ratio", selection: coordinator.undoableBinding(\.aspectRatio)) {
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
                            coordinator.recordingText(coordinator.isCropModeActive ? "Done Cropping" : "Edit Crop"),
                            systemImage: "crop"
                        )
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if coordinator.project.cropRect != nil {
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
        let isSelected = coordinator.project.backgroundStyle.solidColor == color
        return Button {
            coordinator.recordUndoSnapshot()
            coordinator.project.backgroundStyle.solidColor = color
        } label: {
            VStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(red: color.red, green: color.green, blue: color.blue))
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
        .buttonStyle(.plain)
    }

    private var customColorCell: some View {
        let currentColor = coordinator.project.backgroundStyle.solidColor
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
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Cursor & Pointer")

            settingCard {
                settingToggleRow(
                    "Smoothing",
                    isOn: coordinator.undoableBinding(\.cursorSmoothing.enabled)
                )

                if coordinator.project.cursorSmoothing.enabled {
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
                    isOn: coordinator.undoableBinding(\.hidesIdleCursor)
                )

                cardDivider

                settingPickerRow("Pointer", selection: coordinator.undoableBinding(\.cursorStyle.pointerStyle)) {
                    ForEach(CursorPointerStyle.allCases, id: \.self) { style in
                        Text(coordinator.recordingText(style.displayName)).tag(style)
                    }
                }

                verticalSliderRow(
                    "Cursor Scale",
                    value: coordinator.coalescedUndoBinding(\.cursorStyle.scale),
                    range: CursorStyleConfig.minScale...CursorStyleConfig.maxScale,
                    unit: "x",
                    precision: 2,
                    step: 0.1
                )

                cardDivider

                settingToggleRow(
                    "Click Ripple",
                    isOn: coordinator.undoableBinding(\.cursorStyle.clickRippleEnabled)
                )

                if coordinator.project.cursorStyle.clickRippleEnabled {
                    verticalSliderRow(
                        "Ripple Intensity",
                        value: coordinator.coalescedUndoBinding(\.cursorStyle.clickRippleIntensity),
                        range: 0.05...1.0,
                        unit: "",
                        precision: 2,
                        step: 0.05
                    )
                }
            }
            .animation(.easeInOut(duration: 0.2), value: coordinator.project.cursorSmoothing.enabled)
        }
    }

    private var smoothingPresetBinding: Binding<CursorSmoothingPreset> {
        Binding(
            get: { coordinator.project.cursorSmoothing.preset },
            set: { preset in
                coordinator.recordUndoSnapshot()
                coordinator.project.cursorSmoothing = preset.config
            }
        )
    }

    private var timelineEffectsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Timeline Effects")

            settingCard {
                autoZoomRow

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

                let totalCount = coordinator.project.effectSegments.count +
                    coordinator.timelineCuts.count +
                    coordinator.project.speedSegments.count +
                    coordinator.project.freezeFrameSegments.count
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

                if let cut = coordinator.selectedCutRegion {
                    cardDivider
                    selectedCutControls(cut)
                    cardDivider
                    deleteButton(coordinator.recordingText("Delete Cut")) { coordinator.removeTrimRegion(id: cut.id) }
                } else if let speed = coordinator.selectedSpeedSegment {
                    cardDivider
                    selectedSpeedControls(speed)
                    cardDivider
                    deleteButton(coordinator.recordingText("Delete Speed")) { coordinator.removeSpeedSegment(id: speed.id) }
                } else if let freeze = coordinator.selectedFreezeSegment {
                    cardDivider
                    selectedFreezeControls(freeze)
                    cardDivider
                    deleteButton(coordinator.recordingText("Delete Freeze Frame")) { coordinator.removeFreezeFrame(id: freeze.id) }
                } else if let segment = coordinator.selectedEffectSegment {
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
            Button { coordinator.addSpeedSegment(at: coordinator.currentTime) } label: {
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
                guard let segment = coordinator.project.effectSegments.first(where: { $0.id == id }),
                      case .zoom(let payload) = segment.payload else { return 1.5 }
                return payload.zoomLevel
            },
            set: { coordinator.setZoomLevel(id: id, level: $0) }
        )
    }

    private func focusModeBinding(for id: UUID) -> Binding<ZoomFocusTag> {
        Binding(
            get: {
                guard let segment = coordinator.project.effectSegments.first(where: { $0.id == id }),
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
                guard let segment = coordinator.project.effectSegments.first(where: { $0.id == id }),
                      case .blur(let payload) = segment.payload else { return 18 }
                return payload.radius
            },
            set: { coordinator.setBlurRadius(id: id, radius: $0) }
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
        @ViewBuilder content: () -> Content
    ) -> some View {
        inspectorPicker(inspectorLabel(label), width: 124) {
            Picker("", selection: selection) {
                content()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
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
