import SwiftUI

/// One countdown face for a draggable self-timer and a click-through recording HUD.
struct CountdownView: View {
    static let size = CGSize(width: 112, height: 116)

    let value: Int
    var duration: TimeInterval = 3
    var startDate: Date = .now
    var isRecording = true
    var showCancel = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                Circle().stroke(.white.opacity(0.16), lineWidth: 3)
                TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                    let remaining = reduceMotion ? Double(value) : duration - context.date.timeIntervalSince(startDate)
                    Circle()
                        .trim(from: 0, to: min(1, max(0, remaining / max(1, duration))))
                        .stroke(isRecording ? Color.red : Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                if showCancel {
                    Image(systemName: "xmark").font(.system(size: 25, weight: .semibold))
                } else {
                    Text(verbatim: "\(value)")
                        .font(.system(size: 40, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: value)
                }
            }
            .frame(width: 74, height: 74)
            Text(showCancel ? String(localized: "Click to cancel") : String(localized: "Esc to cancel"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 6)
        .foregroundStyle(.white)
        .frame(width: Self.size.width, height: Self.size.height)
        .captureSurface(radius: 18)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isRecording ? String(localized: "Recording countdown") : String(localized: "Self-timer countdown"))
        .accessibilityValue(Text("\(value) seconds remaining"))
    }
}
