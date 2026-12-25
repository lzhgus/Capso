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

/// Directional polarity for the right-side action tray morph inside the B1 dock.
enum CaptureStageTransitionDirection: Equatable {
    case forward
    case backward

    var insertionOffsetX: CGFloat {
        switch self {
        case .forward: return 14
        case .backward: return -14
        }
    }

    static func between(from previous: CaptureStageMode?, to current: CaptureStageMode) -> Self {
        guard let previous else { return .forward }
        return current.stageOrderIndex >= previous.stageOrderIndex ? .forward : .backward
    }
}

extension CaptureStageMode {
    var stageOrderIndex: Int {
        switch self {
        case .still: return 0
        case .scroll: return 1
        case .subtitles: return 2
        }
    }
}

/// Shared right-tray entrance animation used when transitioning across screenshot
/// modes or phases while the leading mode well remains bolted at 0pt drift.
struct CaptureStageRightTrayMotion: ViewModifier {
    let transitionKey: String
    let direction: CaptureStageTransitionDirection
    let animateInitialAppear: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSettled: Bool

    init(
        transitionKey: String,
        direction: CaptureStageTransitionDirection = .forward,
        animateInitialAppear: Bool = false
    ) {
        self.transitionKey = transitionKey
        self.direction = direction
        self.animateInitialAppear = animateInitialAppear
        _isSettled = State(initialValue: !animateInitialAppear)
    }

    func body(content: Content) -> some View {
        let shouldAnimate = !reduceMotion
        content
            .opacity(shouldAnimate && !isSettled ? 0 : 1)
            .offset(x: shouldAnimate && !isSettled ? direction.insertionOffsetX : 0)
            .blur(radius: shouldAnimate && !isSettled ? 2.5 : 0)
            .onAppear {
                guard animateInitialAppear, !isSettled else { return }
                guard !reduceMotion else {
                    isSettled = true
                    return
                }
                DispatchQueue.main.async {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        isSettled = true
                    }
                }
            }
            .onChange(of: transitionKey) { _, _ in
                guard !reduceMotion else {
                    isSettled = true
                    return
                }
                isSettled = false
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    isSettled = true
                }
            }
    }
}

extension View {
    func captureStageRightTrayMotion(
        key: String,
        direction: CaptureStageTransitionDirection = .forward,
        animateInitialAppear: Bool = false
    ) -> some View {
        modifier(
            CaptureStageRightTrayMotion(
                transitionKey: key,
                direction: direction,
                animateInitialAppear: animateInitialAppear
            )
        )
    }
}

/// Unified leading mode-switcher capsule (`Still | Scroll | Subtitles`) for the
/// single-row leading-anchored capture dock.
///
/// In `.staging`, the three mode buttons sit inside a recessed dark well with a
/// sliding active pill. Supplying `initialHighlightMode` lets the slider glide
/// smoothly from the outgoing mode even across Still ↔ LongCapture panel handoffs.
/// In `.capturing`, `liveStatus` replaces the buttons inside the exact same
/// measured footprint (backed by an invisible copy of the rail) so every locale
/// keeps 0pt horizontal jump when capture starts.
struct CaptureStageModeSwitcher: View {
    let activeMode: CaptureStageMode
    let isEnabled: Bool
    let canSelectSubtitles: Bool
    let liveStatus: CaptureStageLiveStatus?
    let initialHighlightMode: CaptureStageMode?
    let onSelect: (CaptureStageMode) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var activePillNamespace
    @State private var highlightedMode: CaptureStageMode

    init(
        activeMode: CaptureStageMode,
        isEnabled: Bool = true,
        canSelectSubtitles: Bool = true,
        liveStatus: CaptureStageLiveStatus? = nil,
        initialHighlightMode: CaptureStageMode? = nil,
        onSelect: @escaping (CaptureStageMode) -> Void
    ) {
        self.activeMode = activeMode
        self.isEnabled = isEnabled
        self.canSelectSubtitles = canSelectSubtitles
        self.liveStatus = liveStatus
        self.initialHighlightMode = initialHighlightMode
        self.onSelect = onSelect
        _highlightedMode = State(initialValue: initialHighlightMode ?? activeMode)
    }

    var body: some View {
        ZStack {
            // Keep the exact localized 3-mode rail width even while liveStatus is shown.
            modeRail(interactive: liveStatus == nil)
                .opacity(liveStatus == nil ? 1 : 0)
                .scaleEffect(liveStatus == nil ? 1 : 0.94)
                .blur(radius: liveStatus == nil ? 0 : 2)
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
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: highlightedMode)
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.88), value: liveStatus)
        .onAppear {
            guard highlightedMode != activeMode else { return }
            if reduceMotion {
                highlightedMode = activeMode
            } else {
                DispatchQueue.main.async {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        highlightedMode = activeMode
                    }
                }
            }
        }
        .onChange(of: activeMode) { _, newMode in
            if reduceMotion {
                highlightedMode = newMode
            } else {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    highlightedMode = newMode
                }
            }
        }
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
        let isHighlighted = highlightedMode == mode
        let isAuthoritativeSelected = activeMode == mode
        return Button {
            guard enabled, mode != activeMode else { return }
            onSelect(mode)
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isHighlighted ? .semibold : .medium))
                .foregroundStyle(isHighlighted ? .white : .white.opacity(enabled ? 0.74 : 0.36))
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background {
                    if isHighlighted {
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
        .accessibilityAddTraits(isAuthoritativeSelected ? .isSelected : [])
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
