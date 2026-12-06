// App/Sources/Recording/RecordingControlsWindow.swift
import AppKit
import SwiftUI
import RecordingKit

@MainActor
final class RecordingControlsWindow: NSPanel {
    init(recordingFrame: CGRect, screen: NSScreen, recorder: ScreenRecorder, onStop: @escaping () -> Void, onRestart: @escaping () -> Void, onDelete: @escaping () -> Void) {
        let width: CGFloat = 265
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
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .transient]
        self.isMovableByWindowBackground = true
        self.sharingType = RecordingOverlayCapture.sharingType
        // Apple's glass in its light look: a white, see-through bar.
        self.appearance = NSAppearance(named: .aqua)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let barFrame = container.bounds.insetBy(dx: Self.glowMargin, dy: Self.glowMargin)
        let controls = NSHostingView(rootView: RecordingControlsView(
            recorder: recorder, onStop: onStop, onRestart: onRestart, onDelete: onDelete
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
    /// How white the glass is: 0 is plain glass, 1 is solid white.
    private static let whiteTint: CGFloat = 0.5

    /// The system's own Liquid Glass view on macOS 26, a blurred material before.
    private static func makeGlass(frame: NSRect, content: NSView) -> NSView {
        let radius = frame.height / 2
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .regular
            glass.cornerRadius = radius
            // The glass follows what is behind it and turns dark over dark
            // windows; the white tint keeps it a white bar everywhere.
            glass.tintColor = NSColor.white.withAlphaComponent(Self.whiteTint)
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

private struct RecordingControlsView: View {
    private static let ink = Color.black.opacity(0.78)

    let recorder: ScreenRecorder
    let onStop: () -> Void
    let onRestart: () -> Void
    let onDelete: () -> Void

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

            Divider().frame(height: 18).opacity(0.5)

            Button(action: {
                if recorder.state == .recording {
                    recorder.pause()
                } else if recorder.state == .paused {
                    recorder.resume()
                }
            }) {
                Image(systemName: recorder.state == .paused ? "play.fill" : "pause.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Self.ink)
                    .frame(width: 28, height: 28)
                    .background(.black.opacity(0.06))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(recorder.state == .paused ? "Resume recording" : "Pause recording")

            Button(action: onRestart) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Self.ink)
                    .frame(width: 28, height: 28)
                    .background(.black.opacity(0.06))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Restart recording")

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.black.opacity(0.55))
                    .frame(width: 28, height: 28)
                    .background(.black.opacity(0.04))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Delete recording")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.colorScheme, .light)
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
