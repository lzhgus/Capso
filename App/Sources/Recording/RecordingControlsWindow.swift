// App/Sources/Recording/RecordingControlsWindow.swift
import AppKit
import SwiftUI
import RecordingKit

@MainActor
final class RecordingControlsWindow: NSPanel {
    init(recordingFrame: CGRect, screen: NSScreen, recorder: ScreenRecorder, onStop: @escaping () -> Void) {
        let width: CGFloat = 172
        let height: CGFloat = 60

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
        // No window shadow: it would trace the rainbow glow as a dark halo.
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .transient]
        self.isMovableByWindowBackground = true
        self.sharingType = RecordingOverlayCapture.sharingType
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let barFrame = container.bounds.insetBy(dx: Self.glowMargin, dy: Self.glowMargin)
        let controls = NSHostingView(rootView: RecordingControlsView(
            recorder: recorder, onStop: onStop
        ))
        controls.sizingOptions = []
        let bar = Self.makeGlass(frame: barFrame, content: controls)
        bar.autoresizingMask = [.width, .height]
        container.addSubview(bar)

        // The rainbow edge sits above the glass, with room for its glow.
        let ring = ClickThroughHostingView(rootView: RainbowRing(shape: Capsule()).padding(Self.glowMargin))
        ring.sizingOptions = []
        ring.frame = container.bounds
        ring.autoresizingMask = [.width, .height]
        container.addSubview(ring)

        self.contentView = container
    }

    private static let glowMargin: CGFloat = 6

    /// The system's own Liquid Glass view on macOS 26, a blurred material before.
    private static func makeGlass(frame: NSRect, content: NSView) -> NSView {
        let radius = frame.height / 2
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .regular
            glass.cornerRadius = radius
            glass.contentView = content
            return glass
        }
#endif
        let material = NSVisualEffectView(frame: frame)
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = radius
        material.layer?.masksToBounds = true
        content.frame = material.bounds
        content.autoresizingMask = [.width, .height]
        material.addSubview(content)
        return material
    }

    func show() { makeKeyAndOrderFront(nil) }
}

/// Draws on top without taking clicks, so the buttons below stay usable.
private final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Timer, then finish and pause side by side.
private struct RecordingControlsView: View {
    let recorder: ScreenRecorder
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(formatTime(recorder.elapsedTime))
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(.red.opacity(0.95))
                .frame(minWidth: 52, alignment: .leading)

            HStack(spacing: 8) {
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

                Button(action: {
                    if recorder.state == .recording {
                        recorder.pause()
                    } else if recorder.state == .paused {
                        recorder.resume()
                    }
                }) {
                    Image(systemName: recorder.state == .paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 28, height: 28)
                        .background(.primary.opacity(0.08))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help(recorder.state == .paused ? "Resume recording" : "Pause recording")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
