// App/Sources/Recording/RecordingControlsWindow.swift
import AppKit
import KeyboardShortcuts
import Observation
import RecordingKit
import SwiftUI

struct RecordingControlsWarningAction {
    let title: String
    let isProminent: Bool
    let perform: () -> Void
}

@MainActor
@Observable
final class RecordingControlsState {
    struct MarkerPill: Equatable {
        let index: Int
        let timestamp: TimeInterval
    }

    struct WarningBanner: Identifiable {
        let id = UUID()
        let message: String
        let actions: [RecordingControlsWarningAction]

        /// Aligns button order with macOS HIG and sibling banners:
        /// dismiss/secondary actions on the left, primary/destructive action on the right.
        var orderedActions: [RecordingControlsWarningAction] {
            actions.filter { !$0.isProminent } + actions.filter { $0.isProminent }
        }
    }

    struct DiscardPrompt: Equatable {
        let action: RecordingCoordinator.DiscardAction
        let title: String
        let detail: String
        let confirmTitle: String
        let cancelTitle: String

        static func make(for action: RecordingCoordinator.DiscardAction) -> DiscardPrompt {
            DiscardPrompt(
                action: action,
                title: action == .restart
                    ? String(localized: "Discard and restart recording?")
                    : String(localized: "Delete this recording?"),
                detail: action == .restart
                    ? String(localized: "This recording will be discarded when the new recording starts.")
                    : String(localized: "The current recording will be permanently discarded."),
                confirmTitle: action == .restart
                    ? String(localized: "Discard and Restart")
                    : String(localized: "Delete"),
                cancelTitle: String(localized: "Cancel")
            )
        }
    }

    var activeMarker: MarkerPill?
    var activeWarning: WarningBanner?
    var pendingDiscard: DiscardPrompt?
    @ObservationIgnored var onConfirmDiscard: (() -> Void)?
    @ObservationIgnored var onCancelDiscard: (() -> Void)?
}

@MainActor
final class RecordingControlsWindow: NSPanel {
    static let stripWidth: CGFloat = 326
    static let stripHeight: CGFloat = 52
    static let bannerWidth: CGFloat = 340

    let state = RecordingControlsState()
    let onPauseForTesting: () -> Void
    let onResumeForTesting: () -> Void

    private let targetScreen: NSScreen
    private let hostingView: NSHostingView<RecordingControlsView>
    private var markerDismissTask: Task<Void, Never>?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(
        recordingFrame: CGRect,
        screen: NSScreen,
        recorder: ScreenRecorder,
        onStop: @escaping () -> Void,
        onRestart: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onAddMarker: @escaping () -> Void = {},
        onPause: @escaping () -> Void = {},
        onResume: @escaping () -> Void = {}
    ) {
        self.targetScreen = screen
        self.onPauseForTesting = onPause
        self.onResumeForTesting = onResume
        let width: CGFloat = Self.stripWidth
        let height: CGFloat = Self.stripHeight

        let screenFrame = screen.visibleFrame
        var x = recordingFrame.midX - width / 2
        var y = recordingFrame.minY - height - 18

        // If there isn't enough room below, place above the selection instead.
        if y < screenFrame.minY + 8 {
            y = recordingFrame.maxY + 18
        }

        // Clamp horizontally and vertically to the visible screen.
        x = max(screenFrame.minX + 8, min(x, screenFrame.maxX - width - 8))
        y = max(screenFrame.minY + 8, min(y, screenFrame.maxY - height - 8))

        let view = RecordingControlsView(
            recorder: recorder,
            state: state,
            onStop: onStop,
            onPause: onPause,
            onResume: onResume,
            onRestart: onRestart,
            onDelete: onDelete,
            onAddMarker: onAddMarker
        )
        let host = NSHostingView(rootView: view)
        self.hostingView = host

        super.init(
            contentRect: NSRect(x: x, y: y, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = OverlayWindowLevel.recordingControls
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.isMovableByWindowBackground = true
        self.sharingType = .none
        self.hidesOnDeactivate = false
        installContent(host)
        host.sizingOptions = [.intrinsicContentSize]
    }

    func show() { orderFrontRegardless() }

    /// Flashes a transient marker pill attached above the recording controls strip.
    func flashMarker(index: Int, timestamp: TimeInterval, duration: TimeInterval = 1.2) {
        markerDismissTask?.cancel()
        state.activeMarker = RecordingControlsState.MarkerPill(index: index, timestamp: timestamp)
        resizeToFitContent()

        markerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000)))
            guard let self, !Task.isCancelled else { return }
            self.state.activeMarker = nil
            self.resizeToFitContent()
            self.markerDismissTask = nil
        }
    }

    /// Shows a non-modal amber audio warning banner attached above the control strip.
    func showWarning(message: String, actions: [RecordingControlsWarningAction]) {
        state.activeWarning = RecordingControlsState.WarningBanner(message: message, actions: actions)
        resizeToFitContent()
    }

    func dismissWarning() {
        guard state.activeWarning != nil else { return }
        state.activeWarning = nil
        resizeToFitContent()
    }

    /// Shows an inline non-modal Discard / Restart confirmation banner attached above the strip.
    func showDiscardConfirmation(
        for action: RecordingCoordinator.DiscardAction,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        state.pendingDiscard = RecordingControlsState.DiscardPrompt.make(for: action)
        state.onConfirmDiscard = onConfirm
        state.onCancelDiscard = onCancel
        resizeToFitContent()
    }

    func dismissDiscardConfirmation() {
        guard state.pendingDiscard != nil else { return }
        state.pendingDiscard = nil
        state.onConfirmDiscard = nil
        state.onCancelDiscard = nil
        resizeToFitContent()
    }

    /// Expands or collapses the panel upward while keeping the bottom control strip anchored.
    func resizeToFitContent() {
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let hasBanner = state.activeWarning != nil || state.pendingDiscard != nil
        let targetWidth = max(hasBanner ? Self.bannerWidth : Self.stripWidth, ceil(fitting.width))
        let targetHeight = max(Self.stripHeight, ceil(fitting.height))

        let visible = (screen ?? targetScreen).visibleFrame
        let anchorMidX = frame.midX
        let anchorMinY = frame.minY

        let clampedX = max(visible.minX + 8, min(anchorMidX - targetWidth / 2, visible.maxX - targetWidth - 8))
        let clampedY = max(visible.minY + 8, min(anchorMinY, visible.maxY - targetHeight - 8))
        let targetFrame = NSRect(x: clampedX.rounded(), y: clampedY.rounded(), width: targetWidth, height: targetHeight)
        if frame != targetFrame {
            setFrame(targetFrame, display: true, animate: false)
        }
    }

    override func close() {
        markerDismissTask?.cancel()
        markerDismissTask = nil
        state.activeMarker = nil
        state.activeWarning = nil
        state.pendingDiscard = nil
        state.onConfirmDiscard = nil
        state.onCancelDiscard = nil
        super.close()
    }
}

private struct RecordingElapsedTimeView: View {
    let recorder: ScreenRecorder

    var body: some View {
        Text(Self.formatSeconds(recorder.displayedElapsedSeconds))
            .font(.system(size: 13, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .monospacedDigit()
    }

    static func formatSeconds(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        if clamped >= 3600 {
            return String(format: "%02d:%02d:%02d", clamped / 3600, clamped / 60 % 60, clamped % 60)
        }
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }
}

private struct RecordingControlsView: View {
    let recorder: ScreenRecorder
    @Bindable var state: RecordingControlsState
    let onStop: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onRestart: () -> Void
    let onDelete: () -> Void
    let onAddMarker: () -> Void

    @State private var markerShortcutDescription: String? =
        KeyboardShortcuts.getShortcut(for: .addRecordingMarker)?.description
    @State private var lastMarkerShortcutRawValue: String? =
        UserDefaults.standard.string(forKey: "KeyboardShortcuts_addRecordingMarker")

    private var paused: Bool { recorder.state == .paused }

    private var status: String {
        if recorder.state == .stopping { return String(localized: "Stopping…") }
        return paused ? String(localized: "Paused") : String(localized: "Recording…")
    }

    var body: some View {
        VStack(spacing: 8) {
            if let warning = state.activeWarning {
                warningBanner(warning)
            }

            if let discard = state.pendingDiscard {
                discardConfirmationBanner(discard)
            }

            if let marker = state.activeMarker {
                markerPill(marker)
            }

            controlStrip
        }
        .frame(maxWidth: .infinity, alignment: .bottom)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let raw = UserDefaults.standard.string(forKey: "KeyboardShortcuts_addRecordingMarker")
            guard raw != lastMarkerShortcutRawValue else { return }
            lastMarkerShortcutRawValue = raw
            let updated = KeyboardShortcuts.getShortcut(for: .addRecordingMarker)?.description
            if updated != markerShortcutDescription {
                markerShortcutDescription = updated
            }
        }
    }

    private func markerPill(_ marker: RecordingControlsState.MarkerPill) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "flag.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.yellow)
            Text(String(localized: "Marker \(marker.index)"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
            Text(Self.formatMarkerTimestamp(marker.timestamp))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
                .monospacedDigit()
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .captureSurface()
    }

    private func warningBanner(_ warning: RecordingControlsState.WarningBanner) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(nsColor: .recoveryWarning))
                Text(warning.message)
                    .font(.system(size: 12))
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let ordered = warning.orderedActions
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { Spacer(minLength: 0); warningButtons(ordered) }
                VStack(alignment: .trailing, spacing: 6) { warningButtons(ordered) }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(12)
        .frame(width: RecordingControlsWindow.bannerWidth, alignment: .leading)
        .background(Color(nsColor: .recoveryWarning).opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .captureSurface()
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .recoveryWarning).opacity(0.45), lineWidth: 0.75)
        )
    }

    private func warningButtons(_ actions: [RecordingControlsWarningAction]) -> some View {
        ForEach(actions.indices, id: \.self) { index in
            let action = actions[index]
            Button(action.title, action: action.perform)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(.system(size: 12, weight: action.isProminent ? .semibold : .regular))
                .foregroundStyle(action.isProminent ? Color(red: 1, green: 0.5, blue: 0.5) : .white)
                .fixedSize()
        }
    }

    private func discardConfirmationBanner(_ prompt: RecordingControlsState.DiscardPrompt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(nsColor: .recoveryWarning))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(prompt.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(prompt.detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(prompt.cancelTitle) {
                    state.onCancelDiscard?()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .foregroundStyle(.white)

                Button(prompt.confirmTitle, role: .destructive) {
                    state.onConfirmDiscard?()
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.79, green: 0.15, blue: 0.2))
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: RecordingControlsWindow.bannerWidth, alignment: .leading)
        .captureSurface()
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .recoveryWarning).opacity(0.40), lineWidth: 0.75)
        )
    }

    private var controlStrip: some View {
        HStack(spacing: 6) {
            CaptureIconButton(symbol: "stop.fill", title: String(localized: "Stop recording"),
                              tint: .white, fill: Color(red: 0.79, green: 0.15, blue: 0.2),
                              usesFloatingHelp: false, action: onStop)
            VStack(alignment: .leading, spacing: 1) {
                Text(status)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(paused ? Color.yellow : Color(red: 1, green: 0.45, blue: 0.45))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                RecordingElapsedTimeView(recorder: recorder)
            }
            .frame(width: 86, alignment: .leading)
            .accessibilityElement(children: .combine)

            CaptureIconButton(symbol: paused ? "play.fill" : "pause.fill",
                              title: paused ? String(localized: "Resume recording") : String(localized: "Pause recording"),
                              fill: .white.opacity(0.08),
                              usesFloatingHelp: false, action: paused ? onResume : onPause)
            CaptureIconButton(symbol: "flag.fill", title: String(localized: "Add marker"),
                              shortcut: markerShortcutDescription,
                              tint: .yellow, usesFloatingHelp: false, action: onAddMarker)
            Divider().frame(height: 20)
            CaptureIconButton(symbol: "arrow.counterclockwise",
                              title: String(localized: "Discard and restart recording…"),
                              usesFloatingHelp: false, action: onRestart)
            CaptureIconButton(symbol: "trash", title: String(localized: "Delete recording…"),
                              tint: .white.opacity(0.85), usesFloatingHelp: false, action: onDelete)
        }
        .padding(8)
        .frame(width: RecordingControlsWindow.stripWidth, height: RecordingControlsWindow.stripHeight)
        .captureSurface()
        .disabled(!recorder.state.isActive || state.pendingDiscard != nil)
    }

    private static func formatMarkerTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }
}
