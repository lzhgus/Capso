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
