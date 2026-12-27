import ShareKit
import SwiftUI

@MainActor
@Observable
final class UploadActivity {
    var progress: UploadProgress?
    @ObservationIgnored var task: Task<Void, Never>?

    func cancel() { task?.cancel() }
}

struct UploadProgressButton: View {
    let activity: UploadActivity
    let size: CGSize
    @State private var hovering = false

    var body: some View {
        let fraction = activity.progress?.fraction ?? 0
        Button { activity.cancel() } label: {
            UploadProgressFace(fraction: fraction, hovering: hovering)
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Cancel Upload")
        .accessibilityLabel("Cancel Upload")
        .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
    }
}

struct UploadProgressFace: View {
    let fraction: Double
    let hovering: Bool

    var body: some View {
        ZStack {
            if hovering {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .medium))
            } else {
                Circle().stroke(lineWidth: 2).opacity(0.3)
                Circle().trim(from: 0, to: fraction).stroke(lineWidth: 2)
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: 16, height: 16)
    }
}
