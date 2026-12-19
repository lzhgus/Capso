// App/Sources/Recording/RecordingControlsWindow.swift
import AppKit
import SwiftUI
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
        let width: CGFloat = 292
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

    init(markerIndex: Int, timestamp: TimeInterval, anchorFrame: CGRect?, screen: NSScreen) {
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

        update(markerIndex: markerIndex, timestamp: timestamp)
    }

    func update(markerIndex: Int, timestamp: TimeInterval) {
        let view = RecordingMarkerHUDView(markerIndex: markerIndex, timestamp: timestamp)
        contentView = NSHostingView(rootView: view)
    }

    func flash(duration: TimeInterval = 1.2) {
        dismissTask?.cancel()
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            animator().alphaValue = 1
        }
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000)))
            guard let self, !Task.isCancelled else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                self.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.orderOut(nil)
                }
            })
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
            Text("Marker #\(markerIndex)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
            Text(formatTimestamp(timestamp))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.black.opacity(0.82), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.28), radius: 8, y: 3)
    }

    private func formatTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds))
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

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.red.opacity(0.95))
                    .frame(width: 28, height: 28)
                    .background(.red.opacity(0.14))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Stop recording")

            Text(formatTime(recorder.elapsedTime))
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(.red.opacity(0.95))
                .frame(minWidth: 52, alignment: .leading)

            Divider().frame(height: 18)

            Button(action: {
                if recorder.state == .recording {
                    onPause()
                } else if recorder.state == .paused {
                    onResume()
                }
            }) {
                Image(systemName: recorder.state == .paused ? "play.fill" : "pause.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(.white.opacity(0.08))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(recorder.state == .paused ? "Resume recording" : "Pause recording")

            Button(action: onAddMarker) {
                Image(systemName: "flag.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.yellow.opacity(0.92))
                    .frame(width: 28, height: 28)
                    .background(.white.opacity(0.08))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Add marker (⌃⌥M)")

            Button(action: onRestart) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 28, height: 28)
                    .background(.white.opacity(0.08))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Restart recording")

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .frame(width: 28, height: 28)
                    .background(.white.opacity(0.05))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Delete recording")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.black.opacity(0.78))
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(.white.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
