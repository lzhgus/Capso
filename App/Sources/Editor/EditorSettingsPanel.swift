import SwiftUI
import EditorKit
import SharedKit

struct EditorSettingsPanel: View {
    @Bindable var coordinator: EditorCoordinator

    @State private var lastAutoZoomRun: AutoZoomRunResult = .idle
    @State private var autoZoomRevertTask: Task<Void, Never>?
    /// How many silences the last run cut, shown for a few seconds.
    @State private var lastSilenceCutCount: Int?
    @State private var silenceCutRevertTask: Task<Void, Never>?
    @State private var captionListHeight: CGFloat = 180
    @FocusState private var focusedCaptionID: UUID?

    private enum AutoZoomRunResult: Equatable {
        case idle
        case ranEmpty   // 0 segments — show inline "no moments" hint for a few seconds
        case ranNonEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                backgroundSection
                timelineEffectsSection
                cursorSection
                if coordinator.hasKeystrokes {
                    keystrokeSection
                }
                if coordinator.project.cameraVideoURL != nil {
                    cameraSection
                }
                if coordinator.outputFormat == .mp4 && !coordinator.project.audioTracks.isEmpty {
                    audioSection
                }
                captionsSection
                exportSection
            }
            .padding(16)
        }
    }

    // MARK: - Background Section

    private var backgroundSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Background")

            settingCard {
                settingToggleRow(
                    "Enabled",
                    isOn: discreteBinding(\.backgroundStyle.enabled)
                )

                if coordinator.project.backgroundStyle.enabled {
                    cardDivider

                    // Color type picker
                    settingPickerRow("Style", selection: discreteBinding(\.backgroundStyle.colorType), width: 130) {
                        Text("Solid").tag(BackgroundColorType.solid)
                        Text("Gradient").tag(BackgroundColorType.gradient)
                        Text("Liquid Glass").tag(BackgroundColorType.liquidGlass)
                    }

                    cardDivider

                    switch coordinator.project.backgroundStyle.colorType {
                    case .solid:
                        colorPresetRow
                        cardDivider
                    case .gradient:
                        gradientPresetGrid
                        cardDivider
                    case .liquidGlass:
                        EmptyView()
                    }

                    settingPickerRow("Ratio", selection: discreteBinding(\.backgroundStyle.aspectRatio)) {
                        ForEach(VideoAspectRatio.allCases) { ratio in
                            Text(LocalizedStringKey(ratio.displayName)).tag(ratio)
                        }
                    }

                    cardDivider

                    // Padding — vertical layout for full-width slider
                    verticalSliderRow(
                        "Padding",
                        value: continuousBinding(\.backgroundStyle.padding),
                        range: 0...80,
                        unit: "px"
                    )

                    // Corner radius
                    verticalSliderRow(
                        "Corner Radius",
                        value: continuousBinding(\.backgroundStyle.cornerRadius),
                        range: 0...BackgroundStyle.maxCornerRadius,
                        unit: "px"
                    )

                    cardDivider

                    // Shadow
                    settingToggleRow(
                        "Shadow",
                        isOn: discreteBinding(\.backgroundStyle.shadowEnabled)
                    )

                    if coordinator.project.backgroundStyle.shadowEnabled {
                        verticalSliderRow(
                            "Shadow Radius",
                            value: continuousBinding(\.backgroundStyle.shadowRadius),
                            range: 0...30,
                            unit: "px"
                        )

                        verticalSliderRow(
                            "Shadow Opacity",
                            value: continuousBinding(\.backgroundStyle.shadowOpacity),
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

    // MARK: - Color Presets
    //
    // 2×4 grid: 7 warm-desaturated presets + 1 custom-color cell that hands
    // off to SwiftUI's native `ColorPicker` (which uses the standard macOS
    // color panel). Palette and naming follow .impeccable.md — warm
    // restraint, no pure #000/#fff, no AI-slop gradients.

    /// The 7 presets, in grid order. A single source of truth — used both
    /// to render the swatches and to detect whether the current solid color
    /// falls outside the preset set (→ "Custom" cell shows active state).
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
        // Column-major-ish: presets fill rows left-to-right; the 8th cell
        // (bottom-right) is always the custom picker.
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
                isSelected: preset.matches(coordinator.project.backgroundStyle)
            )
        }
        .buttonStyle(.plain)
    }

    /// "Custom" cell — a plain SwiftUI `Button` styled identically to the
    /// preset swatches. Tapping opens the shared `NSColorPanel` directly
    /// (skipping `ColorPicker` / `NSColorWell`, which impose their own
    /// chunky blue-ringed "active well" chrome that can't be styled away).
    ///
    /// States:
    ///   • Preset active → neutral `white.opacity(0.05)` fill + dim `+`
    ///     icon, 0.5pt `white.opacity(0.15)` border (matches unselected
    ///     preset chrome exactly).
    ///   • Custom active → cell filled with current color; 2pt
    ///     `Color.accentColor` border (matches selected preset chrome).
    private var customColorCell: some View {
        let currentColor = coordinator.project.backgroundStyle.solidColor
        let isCustom = !Self.solidColorPresets.contains { $0.color == currentColor }

        // Structure kept identical to `colorPresetButton` (which we know
        // is hittable) — Button wraps the whole VStack, swatch uses a
        // single RoundedRectangle with stacked .overlay modifiers. No
        // inner ZStack, no .contentShape: both interfered with Button hit
        // testing in the previous implementation and meant clicks were
        // dropped silently.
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

    /// Open the shared `NSColorPanel` wired to the current solid color.
    /// `ColorPanelBridge` keeps a long-lived target/action the panel can
    /// notify as the user drags — we can't lean on closure capture because
    /// `NSColorPanel` uses @objc target/action and the panel outlives any
    /// transient closure.
    @MainActor
    private func openCustomColorPanel() {
        ColorPanelBridge.shared.coordinator = coordinator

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
        // `NSColorPanel` exposes target/action via Objective-C setters
        // only — no Swift property form is synthesized for these (unlike
        // most NSControl subclasses). Use the explicit setter methods.
        panel.setTarget(ColorPanelBridge.shared)
        panel.setAction(#selector(ColorPanelBridge.colorPanelColorChanged(_:)))
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: - Cursor Section

    private var cursorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Cursor")

            settingCard {
                settingToggleRow(
                    "Smoothing",
                    isOn: discreteBinding(\.cursorSmoothing.enabled)
                )

                if coordinator.project.cursorSmoothing.enabled {
                    cardDivider

                    settingPickerRow("Style", selection: smoothingPresetBinding) {
                        Text("Snappy").tag(CursorSmoothingPreset.snappy)
                        Text("Smooth").tag(CursorSmoothingPreset.smooth)
                        Text("Floaty").tag(CursorSmoothingPreset.floaty)
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: coordinator.project.cursorSmoothing.enabled)

            settingCard {
                settingToggleRow(
                    "Hide when idle",
                    isOn: discreteBinding(\.hidesIdleCursor)
                )

                if coordinator.project.showsCursor {
                    cardDivider

                    verticalSliderRow(
                        "Cursor Size",
                        value: continuousBinding(\.cursorScale),
                        range: RecordingProject.cursorScaleRange,
                        unit: "×",
                        precision: 1,
                        step: 0.1
                    )
                }
            }
        }
    }

    // MARK: - Keystroke Section

    private enum KeySize: Hashable {
        case regular(KeystrokeOverlaySize)
        case extraLarge
    }

    private var keystrokeSection: some View {
        let overlay = coordinator.project.keystrokeOverlay
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Keystrokes")

            settingCard {
                keystrokeToggleRow("Show Keystrokes", isOn: Binding(
                    get: { coordinator.project.keystrokeOverlay.enabled },
                    set: { coordinator.setKeystrokeOverlayEnabled($0) }
                ))

                if overlay.enabled {
                    cardDivider
                    settingPickerRow("Key Style", selection: Binding(
                        get: { overlay.presentation },
                        set: { style in
                            coordinator.mutateProject {
                                $0.keystrokeOverlay.presentation = style
                                $0.keystrokeOverlay.size = style == .keycaps ? .large : .medium
                                $0.keystrokeOverlay.extraScale = 1
                            }
                        }
                    ), width: 146) {
                        Text("Classic").tag(KeystrokeOverlayStyle.Presentation.classic)
                        Text("Keycaps").tag(KeystrokeOverlayStyle.Presentation.keycaps)
                    }
                    if overlay.presentation == .keycaps {
                        cardDivider
                        settingToggleRow("Show Key Names", isOn: discreteBinding(\.keystrokeOverlay.showsKeyNames))
                    }
                    cardDivider

                    keystrokeToggleRow(
                        "Shortcuts Only",
                        subtext: "Hide regular typing, show modifier shortcuts only.",
                        isOn: Binding(
                            get: { coordinator.project.keystrokeOverlay.shortcutsOnly },
                            set: { coordinator.setKeystrokeShortcutsOnly($0) }
                        )
                    )

                    cardDivider

                    settingPickerRow("Position", selection: Binding(
                        get: { coordinator.project.keystrokeOverlay.position },
                        set: { coordinator.setKeystrokePosition($0) }
                    ), width: 146) {
                        Text("Bottom Center").tag(KeystrokeOverlayPosition.bottomCenter)
                        Text("Bottom Left").tag(KeystrokeOverlayPosition.bottomLeft)
                        Text("Bottom Right").tag(KeystrokeOverlayPosition.bottomRight)
                        Text("Top Center").tag(KeystrokeOverlayPosition.topCenter)
                    }

                    cardDivider

                    settingPickerRow("Size", selection: Binding(
                        get: { overlay.extraScale > 1 ? KeySize.extraLarge : .regular(overlay.size) },
                        set: { size in
                            coordinator.mutateProject {
                                switch size {
                                case .regular(let value):
                                    $0.keystrokeOverlay.size = value
                                    $0.keystrokeOverlay.extraScale = 1
                                case .extraLarge:
                                    $0.keystrokeOverlay.size = .large
                                    $0.keystrokeOverlay.extraScale = 1.3
                                }
                            }
                        }
                    ), width: 146) {
                        Text("Small").tag(KeySize.regular(.small))
                        Text("Medium").tag(KeySize.regular(.medium))
                        Text("Large").tag(KeySize.regular(.large))
                        if overlay.presentation == .keycaps { Text("Extra Large").tag(KeySize.extraLarge) }
                    }

                    cardDivider

                    settingPickerRow("Style", selection: Binding(
                        get: { coordinator.project.keystrokeOverlay.appearance },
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
        let overlay = coordinator.project.cameraOverlay
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Camera")

            settingCard {
                settingToggleRow("Show Camera", isOn: discreteBinding(\.cameraOverlay.enabled))

                if overlay.enabled {
                    cardDivider

                    settingPickerRow("Position", selection: discreteBinding(\.cameraOverlay.position), width: 130) {
                        Text("Top Left").tag(CameraOverlayPosition.topLeft)
                        Text("Top Right").tag(CameraOverlayPosition.topRight)
                        Text("Bottom Left").tag(CameraOverlayPosition.bottomLeft)
                        Text("Bottom Right").tag(CameraOverlayPosition.bottomRight)
                    }

                    cardDivider

                    settingPickerRow("Shape", selection: discreteBinding(\.cameraOverlay.shape), width: 130) {
                        Text("Rounded").tag(CameraOverlayShape.roundedRect)
                        Text("Circle").tag(CameraOverlayShape.circle)
                        Text("Square").tag(CameraOverlayShape.square)
                    }

                    cardDivider

                    verticalSliderRow(
                        "Size",
                        value: continuousBinding(\.cameraOverlay.sizePercent),
                        range: 10...40,
                        unit: "%"
                    )

                    if overlay.shape == .roundedRect {
                        verticalSliderRow(
                            "Corner Radius",
                            value: continuousBinding(\.cameraOverlay.cornerRadius),
                            range: CameraOverlayStyle.cornerRadiusRange,
                            unit: "px"
                        )
                    }

                    cardDivider

                    settingToggleRow("Mirror", isOn: discreteBinding(\.cameraOverlay.mirrored))

                    cardDivider

                    settingToggleRow("Shadow", isOn: discreteBinding(\.cameraOverlay.shadowEnabled))

                    cardDivider

                    settingToggleRow("Shrink on Zoom", isOn: discreteBinding(\.cameraOverlay.shrinkOnZoom))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: overlay.enabled)
            .animation(.easeInOut(duration: 0.15), value: overlay.shape)
        }
    }

    // MARK: - Audio Section

    private var audioSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Audio")

            settingCard {
                ForEach(coordinator.project.audioTracks) { track in
                    if track.id != coordinator.project.audioTracks.first?.id {
                        cardDivider
                    }
                    audioTrackRow(track)
                }
                if coordinator.hasAudio {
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
        let isEnabled = !coordinator.project.isAllAudioMuted && !coordinator.isExporting
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                Text("Normalize Audio")
                    .font(.system(size: 13))
                Spacer()
                Toggle(isOn: Binding(
                    get: { coordinator.project.normalizeAudio },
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
        guard coordinator.project.normalizeAudio, !coordinator.project.isAllAudioMuted else {
            return String(localized: "Balances volume to -16 dBFS without clipping.")
        }
        if coordinator.isAnalyzingNormalization { return String(localized: "Analyzing audio loudness…") }
        let plan = coordinator.normalizationPlan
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
        let isEnabled = !coordinator.isDetectingSilences && !coordinator.project.isAllAudioMuted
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
                    get: { coordinator.project.audioTracks.first { $0.id == track.id }?.volume ?? 1 },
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
        let style = coordinator.project.captionStyle
        let hasCaptions = !coordinator.project.captions.isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Captions")

            settingCard {
                VStack(alignment: .leading, spacing: 8) {
                    // Some languages need more room than a single row has.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { captionSourceButtons }
                        VStack(alignment: .leading, spacing: 8) { captionSourceButtons }
                    }
                    captionLanguagePicker
                    if hasCaptions {
                        Button("Export SRT…") { coordinator.presentExportSubtitlesPanel() }
                    }
                    captionFeedback
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if hasCaptions {
                    cardDivider

                    keystrokeToggleRow("Show Captions", isOn: Binding(
                        get: { coordinator.project.captionStyle.enabled },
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
        .task { await coordinator.loadCaptionLanguages() }
        .onChange(of: focusedCaptionID) { _, id in
            // Typing in one caption is a single undo step.
            if id == nil { coordinator.endEditTransaction() }
        }
    }

    @ViewBuilder
    private var captionSourceButtons: some View {
        if coordinator.isGeneratingCaptions && !coordinator.recognizingTranscript {
            Button("Cancel") { coordinator.cancelCaptionGeneration() }
        } else {
            Button {
                Task { await coordinator.generateCaptions() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "captions.bubble")
                    Text("Auto-Generate")
                }
                .fixedSize()
            }
            .disabled(!coordinator.canGenerateCaptions)
        }

        Button { coordinator.presentImportSubtitlesPanel() } label: {
            Text("Import…").fixedSize()
        }
        .disabled(coordinator.isGeneratingCaptions)
    }

    private var captionLanguagePicker: some View {
        let languages = coordinator.captionLanguages
        return HStack {
            Text("Language")
                .font(.system(size: 13))
                .accessibilityHidden(true)
            Spacer()
            RecognitionLanguagePicker(coordinator: coordinator)
                .frame(width: 146, alignment: .trailing)
        }
        .disabled(coordinator.isGeneratingCaptions || languages == nil)
    }

    @ViewBuilder
    private var captionFeedback: some View {
        switch coordinator.recognizingTranscript ? nil : coordinator.captionPhase {
        case .downloading(let locale, let progress):
            let language = coordinator.captionLanguages?.label(for: locale) ?? CaptionLanguages.name(locale)
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let percent = Int(min(1, max(0, progress.fractionCompleted)) * 100)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .lastTextBaseline, spacing: 4) {
                        Text("Downloading speech model for \(language)…")
                        Text(verbatim: (Double(percent) / 100).formatted(.percent))
                    }
                    .accessibilityHidden(true)
                    ProgressView(value: Double(percent), total: 100)
                        .progressViewStyle(.linear)
                        .accessibilityLabel(Text("Downloading speech model for \(language)…"))
                        .accessibilityValue(Text((Double(percent / 10) / 10).formatted(.percent)))
                }
            }
        case .generating:
            Text("Generating captions…")
        case nil:
            if !coordinator.statusIsTranscript, let message = coordinator.captionStatusMessage {
                Text(verbatim: message)
            }
        }
    }

    @ViewBuilder
    private var captionStyleRows: some View {
        settingPickerRow("Position", selection: Binding(
            get: { coordinator.project.captionStyle.position },
            set: { coordinator.setCaptionPosition($0) }
        ), width: 146) {
            Text("Bottom").tag(CaptionPosition.bottom)
            Text("Top").tag(CaptionPosition.top)
        }

        cardDivider

        settingPickerRow("Size", selection: Binding(
            get: { coordinator.project.captionStyle.size },
            set: { coordinator.setCaptionSize($0) }
        ), width: 146) {
            Text("Small").tag(CaptionSize.small)
            Text("Medium").tag(CaptionSize.medium)
            Text("Large").tag(CaptionSize.large)
        }

        cardDivider

        settingPickerRow("Style", selection: Binding(
            get: { coordinator.project.captionStyle.appearance },
            set: { coordinator.setCaptionAppearance($0) }
        ), width: 146) {
            Text("Pill").tag(CaptionAppearance.pill)
            Text("Outline").tag(CaptionAppearance.outline)
            Text("Light").tag(CaptionAppearance.light)
        }
    }

    private var captionList: some View {
        let speedMap = coordinator.project.speedMap
        return VStack(spacing: 6) {
            HStack {
                Text("\(coordinator.project.captions.count) cues")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Clear") { coordinator.clearCaptions() }
                    .controlSize(.small)
            }

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(coordinator.project.captions) { cue in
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

            let change = coordinator.captionVisibility.changes[cue.id]
            VStack(alignment: .leading, spacing: 2) {
                if let change, change.needsReview || change.removedCharacters.count < cue.text.count {
                    Label("Check caption", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                let markRemoved = focusedCaptionID != cue.id && change?.removedCharacters.isEmpty == false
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
                    .foregroundStyle(markRemoved ? Color.clear : Color.primary)
                    .overlay(alignment: .leading) {
                        if markRemoved, let change {
                            Text(Self.markedCaption(cue.text, removed: change.removedCharacters))
                                .font(.system(size: 12))
                                .lineLimit(5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
            }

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

    static func markedCaption(_ text: String, removed: IndexSet) -> AttributedString {
        var result = AttributedString(text)
        for range in removed.rangeView {
            let start = result.characters.index(result.startIndex, offsetBy: range.lowerBound)
            let end = result.characters.index(start, offsetBy: range.count)
            result[start..<end].foregroundColor = .secondary
            result[start..<end].strikethroughStyle = .single
        }
        return result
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
                        Label("Save Project…", systemImage: "folder.badge.plus")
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

    /// Every change is its own undo step.
    private func discreteBinding<Value>(
        _ keyPath: WritableKeyPath<RecordingProject, Value> & Sendable
    ) -> Binding<Value> {
        Binding(
            get: { coordinator.project[keyPath: keyPath] },
            set: { value in coordinator.mutateProject { $0[keyPath: keyPath] = value } }
        )
    }

    /// Changes made during one slider drag share an undo step.
    private func continuousBinding<Value>(
        _ keyPath: WritableKeyPath<RecordingProject, Value> & Sendable
    ) -> Binding<Value> {
        Binding(
            get: { coordinator.project[keyPath: keyPath] },
            set: { value in coordinator.updateProject { $0[keyPath: keyPath] = value } }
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
            get: {
                coordinator.project.cursorSmoothing.preset
            },
            set: { preset in
                coordinator.mutateProject { $0.cursorSmoothing = preset.config }
            }
        )
    }

    // MARK: - Timeline Effects Section

    private var timelineEffectsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Timeline Effects")

            settingCard {
                autoZoomRow

                cardDivider

                settingPickerRow("Motion Blur", selection: discreteBinding(\.motionBlur)) {
                    Text("Off").tag(MotionBlurLevel.off)
                    Text("Low").tag(MotionBlurLevel.low)
                    Text("Medium").tag(MotionBlurLevel.medium)
                    Text("High").tag(MotionBlurLevel.high)
                }

                cardDivider

                HStack {
                    Text("Add Effect")
                        .font(.system(size: 13))
                    Spacer()
                    addEffectMenu
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                cardDivider

                HStack {
                    Text("Effects")
                        .font(.system(size: 13))
                    Spacer()
                    Text("\(coordinator.project.effectSegments.count + coordinator.timelineCuts.count + coordinator.project.annotations.count)")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if let cut = coordinator.selectedCutRegion {
                    cardDivider

                    selectedCutControls(cut)

                    cardDivider

                    Button(role: .destructive) {
                        coordinator.removeTrimRegion(id: cut.id)
                    } label: {
                        Label("Delete Cut", systemImage: "trash")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                } else if let mark = coordinator.selectedAnnotation {
                    cardDivider
                    annotationControls(mark)
                } else if let segment = coordinator.selectedEffectSegment {
                    cardDivider

                    selectedEffectControls(segment)

                    cardDivider

                    Button(role: .destructive) {
                        coordinator.removeEffectSegment(id: segment.id)
                    } label: {
                        Label(segment.kind == .speed ? deleteSpeedTitle : deleteEffectTitle, systemImage: "trash")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                } else {
                    cardDivider

                    Text("Use Add Effect or double-click an effects lane.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            }
        }
    }

    private let deleteEffectTitle: LocalizedStringKey = "Delete Effect"
    private let deleteSpeedTitle: LocalizedStringKey = "Delete Speed"

    private var addEffectMenu: some View {
        Menu {
            AddEffectButtons(coordinator: coordinator)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .medium))
                Text("Add")
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    @ViewBuilder
    private func annotationControls(_ mark: VideoAnnotation) -> some View {
        let title: LocalizedStringKey = if case .box = mark.shape { "Selected Box" } else { "Selected Arrow" }
        Text(title)
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 2)

        HStack {
            Text("Color").font(.system(size: 13))
            Spacer()
            AnnotationColorControls(currentColor: Binding(get: { mark.color }, set: { color in
                coordinator.updateAnnotation(mark.id) { $0.color = color }
            }), presetsOnly: true, swatchSize: 14, spacing: 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        cardDivider
        verticalSliderRow("Line Width", value: Binding(get: { Double(mark.lineWidth) }, set: { width in
            coordinator.updateAnnotation(mark.id) { $0.lineWidth = width }
        }), range: 1...16, unit: " pt")
        if case .box = mark.shape {
            cardDivider
            settingToggleRow("Rounded Corners", isOn: Binding(get: { mark.rounded }, set: { rounded in
                coordinator.updateAnnotation(mark.id) { $0.rounded = rounded }
            }))
        }
        cardDivider
        Button(role: .destructive) {
            coordinator.removeAnnotation(mark.id)
        } label: {
            Label("Delete Mark", systemImage: "trash").font(.system(size: 12))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.red)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func selectedCutControls(_ cut: TrimRegion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Selected Cut")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            HStack {
                Text("Removed")
                    .font(.system(size: 13))
                Spacer()
                Text(coordinator.formatTime(cut.duration))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func selectedEffectControls(_ segment: RecordingEffectSegment) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            let title: LocalizedStringKey = segment.kind == .blur ? "Selected Blur" : "Selected \(segment.kind.displayName)"
            Text(title)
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
                "Blur",
                value: blurRadiusBinding(for: segment.id),
                range: 2...48,
                unit: "px",
                precision: 0,
                step: 1
            )
            cardDivider
            BlurFollowControls(coordinator: coordinator, segment: segment)
        case .speed(let payload):
            settingPickerRow("Speed", selection: speedRateBinding(for: segment.id)) {
                ForEach(speedRates(including: payload.rate), id: \.self) { rate in
                    Text(verbatim: SpeedEffectPayload(rate: rate).formattedRate).tag(rate)
                }
            }

            if payload.clampedRate > 1 {
                settingToggleRow("Show Label", isOn: Binding(
                    get: { speedPayload(for: segment.id).showLabel },
                    set: { coordinator.updateSpeedLabel(id: segment.id, show: $0) }
                ))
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

    private var autoZoomRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                Text("Suggest zooms")
                    .font(.system(size: 13))
                Spacer()
                autoZoomButton
            }

            Text(autoZoomSubtext)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .animation(.easeInOut(duration: 0.2), value: lastAutoZoomRun)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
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
        Button {
            let count = coordinator.autoZoom()
            lastAutoZoomRun = count > 0 ? .ranNonEmpty : .ranEmpty
            autoZoomRevertTask?.cancel()
            if count == 0 {
                autoZoomRevertTask = Task {
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    if lastAutoZoomRun == .ranEmpty {
                        lastAutoZoomRun = .idle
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
            .padding(.vertical, 5)
            .background(Color.purple.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color.purple.opacity(0.25), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .disabled(!coordinator.canAutoZoom)
        .opacity(coordinator.canAutoZoom ? 1.0 : 0.4)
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

    /// A project may hold a rate that isn't one of the presets.
    private func speedRates(including rate: Double) -> [Double] {
        Set(SpeedEffectPayload.ratePresets + [rate]).sorted()
    }

    private func speedPayload(for id: UUID) -> SpeedEffectPayload {
        guard let segment = coordinator.project.effectSegments.first(where: { $0.id == id }),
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

    private func sectionLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.tertiary)
            .textCase(.uppercase)
            .tracking(0.8)
            .padding(.leading, 2)
    }

    private var cardDivider: some View {
        Divider().background(Color.white.opacity(0.06))
    }

    private func settingCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
        )
    }

    private func settingToggleRow(_ label: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 13))
            Spacer()
            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 36)
    }

    /// Vertical layout slider: label + value on top row, full-width slider below.
    /// This gives the slider track maximum width for easy dragging.
    private func verticalSliderRow(
        _ label: LocalizedStringKey,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        unit: String,
        precision: Int = 0,
        step: Double = 1
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                if precision > 0 {
                    Text(String(format: "%.\(precision)f\(unit)", value.wrappedValue))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                } else {
                    Text("\(Int(value.wrappedValue))\(unit)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            Slider(value: value, in: range, step: step, onEditingChanged: sliderEditingChanged)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func settingPickerRow<SelectionValue: Hashable, Content: View>(
        _ label: LocalizedStringKey,
        selection: Binding<SelectionValue>,
        width: CGFloat = 110,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 13))
            Spacer()
            Picker("", selection: selection) {
                content()
            }
            .pickerStyle(.menu)
            // A menu may be narrower than its row's width; this keeps the right edges in line.
            .frame(width: width, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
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
//
// `NSColorPanel` is a long-lived singleton that notifies its observer via
// Objective-C target/action — it stays active across many user
// interactions (opening/closing the panel, dragging sliders) and survives
// SwiftUI view rebuilds. A plain closure capture doesn't survive those
// lifecycles, so we keep a single shared `NSObject` subclass that holds a
// weak reference to whichever `EditorCoordinator` should receive updates.
// The bridge is set fresh each time `openCustomColorPanel()` runs.
//
// `@objc` + `@MainActor` because `NSColorPanel`'s action is called on the
// main thread and `coordinator.project.backgroundStyle` is @MainActor state.

@MainActor
private final class ColorPanelBridge: NSObject {
    static let shared = ColorPanelBridge()

    weak var coordinator: EditorCoordinator?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(colorPanelWillClose),
            name: NSWindow.willCloseNotification,
            object: NSColorPanel.shared
        )
    }

    @objc private func colorPanelWillClose() {
        coordinator?.endEditTransaction()
    }

    @objc func colorPanelColorChanged(_ sender: NSColorPanel) {
        guard let coordinator else { return }
        let ns = sender.color.usingColorSpace(.sRGB) ?? sender.color
        coordinator.setBackgroundColorFromPanel(CodableColor(
            red: Double(ns.redComponent),
            green: Double(ns.greenComponent),
            blue: Double(ns.blueComponent)
        ))
    }
}

struct RecognitionLanguagePicker: View {
    let coordinator: EditorCoordinator

    var body: some View {
        let languages = coordinator.captionLanguages
        Picker("Language", selection: Binding(
            get: { coordinator.captionLanguages?.selected },
            set: { coordinator.selectCaptionLanguage($0) }
        )) {
            if languages?.selected == nil {
                Text("Choose a language").tag(nil as Locale?).disabled(true)
            }
            if let languages {
                ForEach(languages.preferred, id: \.self) { locale in
                    Text(verbatim: languages.label(for: locale)).tag(Optional(locale))
                }
                if !languages.preferred.isEmpty && !languages.other.isEmpty { Divider() }
                ForEach(languages.other, id: \.self) { locale in
                    Text(verbatim: languages.label(for: locale)).tag(Optional(locale))
                }
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.regular)
    }
}
