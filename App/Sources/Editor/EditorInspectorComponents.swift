import EditorKit
import SwiftUI

extension RecordingEffectKind {
    /// Unified timeline & canvas accent color across `EffectsTrackView` and `RegionEffectOverlay`.
    var accentColor: Color {
        switch self {
        case .zoom: .blue
        case .blur: .red
        case .spotlight: .yellow
        case .motion3d: .purple
        case .sticker: .pink
        case .htmlOverlay: .teal
        case .speed: .mint
        }
    }
}

/// Shared visual chrome helpers adopted by the four editor inspector panels.
protocol EditorInspectorStyling: View {
    var coordinator: EditorCoordinator { get }
}

extension EditorInspectorStyling {
    func inspectorLabel(_ title: String) -> Text {
        coordinator.ownsSourceFile
            ? Text(verbatim: coordinator.recordingText(title))
            : Text(LocalizedStringKey(title))
    }

    @ViewBuilder
    func inspectorPicker<Content: View>(
        _ title: Text, width: CGFloat = 145, style: some PickerStyle = .menu,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let picker = content().labelsHidden().pickerStyle(style).controlSize(.small)
        let label = title.font(.system(size: 12.5))
        if coordinator.ownsSourceFile {
            ViewThatFits(in: .horizontal) {
                HStack {
                    label
                    Spacer()
                    picker.frame(minWidth: width, alignment: .trailing).fixedSize()
                }
                VStack(alignment: .leading, spacing: 5) {
                    label
                    picker
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack {
                label
                Spacer()
                picker.frame(width: width)
            }
        }
    }

    func sectionLabel(_ title: String) -> some View {
        sectionLabel(inspectorLabel(title))
    }

    func sectionLabel(_ title: Text) -> some View {
        title
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.tertiary)
            .textCase(.uppercase)
            .tracking(0.8)
            .padding(.leading, 2)
    }

    var cardDivider: some View {
        Divider().background(Color.white.opacity(0.06))
    }

    func settingCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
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

    func inspectorCardSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel(title)
            settingCard(content: content)
        }
    }

    func settingToggleRow(_ label: String, isOn: Binding<Bool>) -> some View {
        inspectorToggleRow(inspectorLabel(label), isOn: isOn)
            .frame(minHeight: 34)
    }

    func inspectorToggleRow(
        _ title: Text,
        subtitle: Text? = nil,
        isOn: Binding<Bool>,
        verticalPadding: CGFloat = 9,
        wrapsTitle: Bool = false
    ) -> some View {
        HStack {
            if let subtitle {
                VStack(alignment: .leading, spacing: 2) {
                    title
                        .font(.system(size: 12.5))
                    subtitle
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            } else {
                title
                    .font(.system(size: 12.5))
                    .fixedSize(horizontal: false, vertical: wrapsTitle)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, verticalPadding)
    }

    func compactToggleRow(
        _ label: LocalizedStringKey,
        subtext: Text? = nil,
        isOn: Binding<Bool>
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
                subtext
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    func inspectorSliderRow(
        _ label: Text,
        valueText: Text,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double = 1,
        readoutWeight: Font.Weight = .medium,
        onEditingChanged: ((Bool) -> Void)? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                label
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                valueText
                    .font(.system(size: 11, weight: readoutWeight, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Slider(
                value: value,
                in: range,
                step: step,
                onEditingChanged: onEditingChanged ?? coordinator.handleUndoableSliderEditingChanged
            )
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    func inspectorSliderRow(
        _ label: Text,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double = 1,
        readoutWeight: Font.Weight = .medium,
        onEditingChanged: ((Bool) -> Void)? = nil
    ) -> some View {
        inspectorSliderRow(
            label,
            valueText: Text(verbatim: valueText),
            value: value,
            range: range,
            step: step,
            readoutWeight: readoutWeight,
            onEditingChanged: onEditingChanged
        )
    }

    func verticalSliderRow(
        _ label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        unit: String,
        precision: Int = 0,
        step: Double = 1
    ) -> some View {
        let display: String
        if precision > 0 {
            let format = "%.\(precision)f\(unit)"
            display = unit == "x"
                ? coordinator.effectMultiplier(value.wrappedValue, importedFormat: format)
                : coordinator.recordingText(format, value.wrappedValue)
        } else {
            display = "\(Int(value.wrappedValue))\(unit)"
        }
        return inspectorSliderRow(
            inspectorLabel(label),
            valueText: display,
            value: value,
            range: range,
            step: step
        )
    }

    func settingPickerRow<SelectionValue: Hashable, Content: View>(
        _ label: String,
        selection: Binding<SelectionValue>,
        width: CGFloat = 110,
        style: some PickerStyle = .menu,
        @ViewBuilder content: () -> Content
    ) -> some View {
        settingPickerRow(
            inspectorLabel(label),
            selection: selection,
            width: max(124, width),
            style: style,
            content: content
        )
    }

    func settingPickerRow<SelectionValue: Hashable, Content: View>(
        _ title: Text,
        selection: Binding<SelectionValue>,
        width: CGFloat = 145,
        style: some PickerStyle = .menu,
        @ViewBuilder content: () -> Content
    ) -> some View {
        inspectorPicker(title, width: width, style: style) {
            Picker("", selection: selection) {
                content()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}
