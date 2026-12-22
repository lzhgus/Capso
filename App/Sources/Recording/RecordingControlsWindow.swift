// App/Sources/Recording/RecordingControlsWindow.swift
import AppKit
import SwiftUI
import KeyboardShortcuts
import RecordingKit

@MainActor
final class RecordingControlsWindow: NSPanel {
    let onPauseForTesting: () -> Void
    let onResumeForTesting: () -> Void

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
        self.onPauseForTesting = onPause
        self.onResumeForTesting = onResume
        let width: CGFloat = 326
        let height: CGFloat = 52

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

        super.init(
            contentRect: NSRect(x: x, y: y, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .transient]
        self.isMovableByWindowBackground = true
        self.sharingType = .none
        self.hidesOnDeactivate = false

        let view = RecordingControlsView(
            recorder: recorder,
            onStop: onStop,
            onPause: onPause,
            onResume: onResume,
            onRestart: onRestart,
            onDelete: onDelete,
            onAddMarker: onAddMarker
        )
        self.contentView = NSHostingView(rootView: view)
    }

    func show() { orderFrontRegardless() }
}

/// Non-captured transient HUD pill flashed whenever a recording marker is dropped.
@MainActor
final class RecordingMarkerHUDWindow: NSPanel {
    private var dismissTask: Task<Void, Never>?
    private let host: NSHostingView<RecordingMarkerHUDView>

    init(markerIndex: Int, timestamp: TimeInterval, anchorFrame: CGRect?, screen: NSScreen) {
        host = NSHostingView(rootView: RecordingMarkerHUDView(markerIndex: markerIndex, timestamp: timestamp))
        let size = NSSize(width: 176, height: 34)
        let visible = screen.visibleFrame
        let x: CGFloat
        let y: CGFloat
        if let anchor = anchorFrame {
            x = max(visible.minX + 8, min(anchor.midX - size.width / 2, visible.maxX - size.width - 8))
            let above = anchor.maxY + 10
            let below = anchor.minY - size.height - 10
            y = above + size.height <= visible.maxY - 8 ? above : max(visible.minY + 8, below)
        } else {
            x = visible.midX - size.width / 2
            y = visible.minY + 84
        }

        super.init(
            contentRect: NSRect(x: x, y: y, width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating + 1
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        // Never capture the marker flash HUD in recordings.
        sharingType = .none

        installContent(host)
    }

    func update(markerIndex: Int, timestamp: TimeInterval) {
        host.rootView = RecordingMarkerHUDView(markerIndex: markerIndex, timestamp: timestamp)
    }

    func flash(duration: TimeInterval = 1.2) {
        dismissTask?.cancel()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        alphaValue = reduceMotion ? 1 : 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduceMotion ? 0 : 0.14
            animator().alphaValue = 1
        }
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000)))
            guard let self, !Task.isCancelled else { return }
            await NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = reduceMotion ? 0 : 0.25
                self.animator().alphaValue = 0
            }
            guard !Task.isCancelled else { return }
            self.orderOut(nil)
        }
    }

    override func close() {
        dismissTask?.cancel()
        dismissTask = nil
        super.close()
    }
}

private struct RecordingMarkerHUDView: View {
    let markerIndex: Int
    let timestamp: TimeInterval

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "flag.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.yellow)
            Text(String(localized: "Marker \(markerIndex)"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
            Text(formatTimestamp(timestamp))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
                .monospacedDigit()
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .captureSurface()
    }

    private func formatTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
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
        HStack(spacing: 6) {
            CaptureIconButton(symbol: "stop.fill", title: String(localized: "Stop recording"),
                              tint: .white, fill: Color(red: 0.79, green: 0.15, blue: 0.2), action: onStop)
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
                              fill: .white.opacity(0.08), action: paused ? onResume : onPause)
            CaptureIconButton(symbol: "flag.fill", title: String(localized: "Add marker"),
                              shortcut: markerShortcutDescription,
                              tint: .yellow, action: onAddMarker)
            Divider().frame(height: 20)
            CaptureIconButton(symbol: "arrow.counterclockwise",
                              title: String(localized: "Discard and restart recording…"), action: onRestart)
            CaptureIconButton(symbol: "trash", title: String(localized: "Delete recording…"),
                              tint: .white.opacity(0.85), action: onDelete)
        }
        .padding(8)
        .captureSurface()
        .disabled(!recorder.state.isActive)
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
}
