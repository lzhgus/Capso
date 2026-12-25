import AppKit
import Observation
import SwiftUI

enum RecordingSelectionMode: CaseIterable, Equatable {
    case area
    case window
    case fullScreen
    case lastArea
    case cameraOnly

    init(action: CaptureOverlayShortcutAction) {
        switch action {
        case .selectArea: self = .area
        case .selectWindow: self = .window
        case .selectFullScreen: self = .fullScreen
        case .reuseLastArea: self = .lastArea
        case .selectCameraOnly: self = .cameraOnly
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .area: "Area"
        case .window: "Window"
        case .fullScreen: "Full Screen"
        case .lastArea: "Last Area"
        case .cameraOnly: "Camera"
        }
    }

    var shortcut: String {
        switch self {
        case .area: "A"
        case .window: "W"
        case .fullScreen: "F"
        case .lastArea: "R"
        case .cameraOnly: "C"
        }
    }

    var systemImage: String {
        switch self {
        case .area: "viewfinder"
        case .window: "macwindow"
        case .fullScreen: "rectangle.inset.filled"
        case .lastArea: "arrow.counterclockwise"
        case .cameraOnly: "video.fill"
        }
    }
}

@MainActor
@Observable
private final class RecordingSelectionModeState {
    var selectedMode: RecordingSelectionMode

    init(selectedMode: RecordingSelectionMode) {
        self.selectedMode = selectedMode
    }
}

@MainActor
final class RecordingSelectionModeWindow: NSPanel {
    private let onSelect: (RecordingSelectionMode) -> Void
    private let onCancel: () -> Void
    private let onHover: (Bool) -> Void
    private let canUseLastArea: Bool
    private let modeState: RecordingSelectionModeState
    private var selectedMode: RecordingSelectionMode {
        get { modeState.selectedMode }
        set { modeState.selectedMode = newValue }
    }
    var currentSelectedModeForTesting: RecordingSelectionMode { selectedMode }

    init(
        screen: NSScreen,
        selectedMode: RecordingSelectionMode,
        canUseLastArea: Bool,
        onSelect: @escaping (RecordingSelectionMode) -> Void,
        onCancel: @escaping () -> Void,
        onHover: @escaping (Bool) -> Void = { _ in }
    ) {
        self.onSelect = onSelect
        self.onCancel = onCancel
        self.onHover = onHover
        self.canUseLastArea = canUseLastArea
        self.modeState = RecordingSelectionModeState(selectedMode: selectedMode)

        let visible = screen.visibleFrame
        let size = NSSize(width: min(630, visible.width - 24), height: 48)
        let frame = NSRect(
            x: visible.midX - size.width / 2,
            y: visible.maxY - size.height - 24,
            width: size.width,
            height: size.height
        )

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = OverlayWindowLevel.stageCanvas
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        let host = makeContentView()
        contentView = host
        let width = min(visible.width - 24, max(size.width, ceil(host.fittingSize.width)))
        setFrame(NSRect(x: visible.midX - width / 2, y: frame.minY, width: width, height: size.height), display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func show() {
        orderFrontRegardless()
    }

    func setSelectedMode(_ mode: RecordingSelectionMode) {
        selectedMode = mode
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            if !event.isARepeat {
                EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
                onCancel()
            }
            return
        }
        if event.keyCode == 49 {
            if !event.isARepeat {
                selectMode(selectedMode == .window ? .area : .window)
            }
            return
        }
        if let action = CaptureOverlayShortcutAction(event: event) {
            guard !event.isARepeat else { return }
            let mode = RecordingSelectionMode(action: action)
            guard mode != .lastArea || canUseLastArea else {
                NSSound.beep()
                return
            }
            selectMode(mode)
            return
        }
        super.keyDown(with: event)
    }

    private func selectMode(_ mode: RecordingSelectionMode) {
        selectedMode = mode
        onSelect(mode)
    }

    override func mouseEntered(with event: NSEvent) {
        onHover(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHover(false)
    }

    private func makeContentView() -> NSView {
        let view = NSHostingView(rootView: RecordingSelectionModeRail(
            state: modeState,
            canUseLastArea: canUseLastArea,
            onSelect: { [weak self] mode in self?.selectMode(mode) }
        ))
        view.sizingOptions = []
        view.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
        return view
    }
}

private struct RecordingSelectionModeRail: View {
    let state: RecordingSelectionModeState
    let canUseLastArea: Bool
    let onSelect: (RecordingSelectionMode) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            modes(showTitle: true)
            modes(showTitle: false)
        }
        .padding(8)
        .captureSurface()
    }

    private func modes(showTitle: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(RecordingSelectionMode.allCases, id: \.self) { mode in
                let selected = state.selectedMode == mode
                let unavailable = mode == .lastArea && !canUseLastArea
                Button { onSelect(mode) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: mode.systemImage)
                            .font(.system(size: 13, weight: .semibold))
                        if showTitle {
                            Text(mode.title).font(.system(size: 12, weight: .medium)).fixedSize()
                        }
                        Text(verbatim: mode.shortcut)
                            .fixedSize()
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .foregroundStyle(.white)
                    .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(RecordingModeButtonStyle())
                .disabled(unavailable)
                .opacity(unavailable ? 0.42 : 1)
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(unavailable ? Text("Record an area once to enable Last Area") : Text(mode.title))
            }
        }
    }
}

private struct RecordingModeButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.86 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
