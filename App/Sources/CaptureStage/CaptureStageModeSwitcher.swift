import CaptureKit
import SwiftUI

/// Live capture status displayed inside the fixed-width leading slot while
/// Scroll or Subtitles capture is actively running, preventing the bar from
/// collapsing or shifting horizontally when mode switching locks.
struct CaptureStageLiveStatus: Equatable {
    let text: String
    let isPaused: Bool

    init(text: String, isPaused: Bool = false) {
        self.text = text
        self.isPaused = isPaused
    }
}

/// Unified leading mode-switcher capsule (`Still | Scroll | Subtitles`) for the
/// single-row leading-anchored capture dock.
///
/// In `.staging`, the three mode buttons sit inside a recessed dark well with a
/// sliding active pill. In `.capturing`, `liveStatus` replaces the buttons inside
/// the exact same measured footprint (backed by an invisible copy of the rail) so
/// every locale keeps 0pt horizontal jump when capture starts.
struct CaptureStageModeSwitcher: View {
    let activeMode: CaptureStageMode
    let isEnabled: Bool
    let canSelectSubtitles: Bool
    let liveStatus: CaptureStageLiveStatus?
    let onSelect: (CaptureStageMode) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var activePillNamespace

    init(
        activeMode: CaptureStageMode,
        isEnabled: Bool = true,
        canSelectSubtitles: Bool = true,
        liveStatus: CaptureStageLiveStatus? = nil,
        onSelect: @escaping (CaptureStageMode) -> Void
    ) {
        self.activeMode = activeMode
        self.isEnabled = isEnabled
        self.canSelectSubtitles = canSelectSubtitles
        self.liveStatus = liveStatus
        self.onSelect = onSelect
    }

    var body: some View {
        ZStack {
            // Keep the exact localized 3-mode rail width even while liveStatus is shown.
            modeRail(interactive: liveStatus == nil)
                .opacity(liveStatus == nil ? 1 : 0)
                .allowsHitTesting(liveStatus == nil)
                .accessibilityHidden(liveStatus != nil)

            if let liveStatus {
                liveStatusPill(liveStatus)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .padding(2)
        .frame(height: 30)
        .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: activeMode)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: liveStatus)
    }

    private func modeRail(interactive: Bool) -> some View {
        HStack(spacing: 2) {
            modeChip(String(localized: "Still"), mode: .still, enabled: interactive && isEnabled)
            modeChip(String(localized: "Scroll"), mode: .scroll, enabled: interactive && isEnabled)
            modeChip(
                String(localized: "Subtitles"),
                mode: .subtitles,
                enabled: interactive && isEnabled && canSelectSubtitles
            )
        }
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
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                            .fill(Color.accentColor)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                    .stroke(Color.white.opacity(0.22), lineWidth: 0.5)
                            )
                            .matchedGeometryEffect(id: "activeModePill", in: activePillNamespace)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(CaptureStageModeChipButtonStyle())
        .focusEffectDisabled()
        .disabled(!enabled)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func liveStatusPill(_ status: CaptureStageLiveStatus) -> some View {
        let indicatorColor: Color = status.isPaused
            ? Color(red: 1.0, green: 0.58, blue: 0.0) // DESIGN.md warning #FF9400
            : Color(red: 0.19, green: 0.82, blue: 0.35) // DESIGN.md start-capture #30D158

        return HStack(spacing: 6) {
            Circle()
                .fill(indicatorColor)
                .frame(width: 6, height: 6)
            Text(verbatim: status.text)
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(status.isPaused ? Color(red: 1.0, green: 0.84, blue: 0.45) : .white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "lock.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.5))
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
        .accessibilityElement(children: .combine)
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
