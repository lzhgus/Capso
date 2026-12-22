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
        coordinator.project.ownsSourceFile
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
        if coordinator.project.ownsSourceFile {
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
}
