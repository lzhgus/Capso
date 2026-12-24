import CaptureKit
import SwiftUI

/// Symmetric top mode-switcher pill (`Still | Scroll | Subtitles`) shared across
/// all three screenshot stage modes so switching feels like one continuous container.
struct CaptureStageModeSwitcher: View {
    let activeMode: CaptureStageMode
    let isEnabled: Bool
    let canSelectSubtitles: Bool
    let onSelect: (CaptureStageMode) -> Void

    init(
        activeMode: CaptureStageMode,
        isEnabled: Bool = true,
        canSelectSubtitles: Bool = true,
        onSelect: @escaping (CaptureStageMode) -> Void
    ) {
        self.activeMode = activeMode
        self.isEnabled = isEnabled
        self.canSelectSubtitles = canSelectSubtitles
        self.onSelect = onSelect
    }

    var body: some View {
        HStack(spacing: 2) {
            modeChip(String(localized: "Still"), mode: .still, enabled: isEnabled)
            modeChip(String(localized: "Scroll"), mode: .scroll, enabled: isEnabled)
            modeChip(String(localized: "Subtitles"), mode: .subtitles, enabled: isEnabled && canSelectSubtitles)
        }
        .padding(2)
        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func modeChip(_ title: String, mode: CaptureStageMode, enabled: Bool) -> some View {
        let isSelected = activeMode == mode
        return Button {
            guard enabled, mode != activeMode else { return }
            onSelect(mode)
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? .white : .white.opacity(enabled ? 0.74 : 0.36))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(
                    isSelected ? Color.accentColor : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(CaptureStageModeChipButtonStyle())
        .focusEffectDisabled()
        .disabled(!enabled)
    }
}

private struct CaptureStageModeChipButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StyledBody(configuration: configuration)
    }

    private struct StyledBody: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .opacity(isEnabled ? (configuration.isPressed ? 0.84 : 1) : 0.45)
                .brightness(isEnabled && isHovered ? 0.06 : 0)
                .onHover { hovering in
                    isHovered = isEnabled && hovering
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled { isHovered = false }
                }
        }
    }
}
