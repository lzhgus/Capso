// App/Sources/Support/LiquidGlass.swift
import AppKit
import SwiftUI

extension View {
    /// Apple's Liquid Glass on macOS 26 and later, the closest material before.
    @ViewBuilder
    func liquidGlass<S: Shape>(in shape: S) -> some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
#else
        self.background(.ultraThinMaterial, in: shape)
#endif
    }
}

/// A small round native-glass close button for capture cards.
struct GlassCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .frame(width: 24, height: 24)
                .liquidGlass(in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Close")
        .accessibilityLabel(Text("Close"))
    }
}

/// The colors of the light that circles a recording.
enum RecordingRainbow {
    static let nsColors: [NSColor] = [
        NSColor(srgbRed: 0.20, green: 0.55, blue: 1.00, alpha: 1),
        NSColor(srgbRed: 0.55, green: 0.35, blue: 1.00, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.25, blue: 0.60, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.45, blue: 0.20, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.80, blue: 0.20, alpha: 1),
        NSColor(srgbRed: 0.30, green: 0.85, blue: 0.55, alpha: 1),
        NSColor(srgbRed: 0.20, green: 0.55, blue: 1.00, alpha: 1),
    ]
    static let colors: [Color] = nsColors.map(Color.init(nsColor:))

    /// Seconds for one lap.
    static let lapDuration: TimeInterval = 4
}

/// A rainbow edge that keeps circling `shape`, like the recording border.
struct RainbowRing<S: InsettableShape>: View {
    let shape: S
    var lineWidth: CGFloat = 1.5

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let progress = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: RecordingRainbow.lapDuration) / RecordingRainbow.lapDuration
            let gradient = AngularGradient(
                colors: RecordingRainbow.colors,
                center: .center,
                angle: .degrees(progress * 360)
            )
            ZStack {
                // Soft glow under a sharp edge.
                shape.strokeBorder(gradient, lineWidth: lineWidth * 3)
                    .blur(radius: 3)
                    .opacity(0.6)
                shape.strokeBorder(gradient, lineWidth: lineWidth)
            }
        }
        .allowsHitTesting(false)
    }
}
