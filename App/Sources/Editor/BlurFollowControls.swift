import EditorKit
import SwiftUI

private extension BlurFollowTrack.State {
    var title: LocalizedStringKey {
        switch self {
        case .visible: "Following"
        case .lost: "Covering wider"
        case .unknown: "Not found"
        }
    }

    var hint: LocalizedStringKey {
        switch self {
        case .visible: "Following the content."
        case .lost: "The content is unclear here. The blur widens with the motion."
        case .unknown: "Not found here. The whole strip is blurred, but content that moved sideways out of it is not covered."
        }
    }
}

private struct BlurSwatch: View {
    let state: BlurFollowTrack.State
    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(rect), with: .color(state == .unknown ? Color(red: 0.66, green: 0.08, blue: 0.12) : .red))
            if state == .visible { return }
            var stripes = Path()
            for x in stride(from: CGFloat.zero, to: size.width + size.height, by: state == .lost ? 6 : 3) {
                stripes.move(to: CGPoint(x: x, y: 0))
                stripes.addLine(to: CGPoint(x: x - size.height, y: size.height))
            }
            context.stroke(stripes, with: .color(.white.opacity(0.72)), lineWidth: 1)
        }
        .help(state.hint)
    }
}

struct BlurRunBar: View {
    let segment: RecordingEffectSegment

    var body: some View {
        GeometryReader { proxy in
            let scale = proxy.size.width / segment.duration
            ForEach(segment.blurRuns, id: \.range.lowerBound) { run in
                BlurSwatch(state: run.state)
                    .frame(width: max(1, run.duration * scale))
                    .overlay(alignment: .topLeading) {
                        if run.state == .unknown {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9)).foregroundStyle(.orange)
                                .offset(x: 1, y: -10)
                        }
                    }
                    .offset(x: (run.range.lowerBound - segment.startTime) * scale)
            }
        }
    }
}

struct BlurFollowControls: View {
    let coordinator: EditorCoordinator
    let segment: RecordingEffectSegment
    private var session: BlurFollowSession { coordinator.blurFollow }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { segment.blurTrack != nil || session.progress != nil },
                set: { enabled in
                    if enabled { coordinator.followBlur() }
                    else if session.progress != nil { session.reset() }
                    else { coordinator.stopFollowingBlur() }
                }
            )) {
                Text("Follow Content").frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .font(.system(size: 13))
            if let progress = session.progress {
                HStack {
                    ProgressView(value: progress).progressViewStyle(.linear)
                    Text(progress.formatted(.percent)).monospacedDigit()
                    Button("Cancel") { session.reset() }
                }
                .controlSize(.small)
            } else if let outside = session.outsideReference {
                switch outside {
                case .playhead:
                    note("Move the playhead into this blur segment, then try again.")
                case .box:
                    note("The frame you used is outside this blur segment. Redraw the box on a frame inside it.")
                }
            } else if let failure = session.failure {
                failureCard(failure)
            } else if let track = segment.blurTrack {
                summary(track)
            } else {
                note("Draw the box when the content is clear, with no highlight or pointer over it. Then turn this on.")
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .disabled(coordinator.isExporting)
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    static func shouldSuggestAnotherFrame(following: Double, duration: Double) -> Bool {
        following < min(duration, max(0.5, duration / 5))
    }

    @ViewBuilder private func summary(_ track: BlurFollowTrack) -> some View {
        let runs = segment.blurRuns
        let missing = runs.filter { $0.state == .unknown }
        let following = runs.filter { $0.state == .visible }.reduce(0) { $0 + $1.duration }
        if let reference = track.referenceTime {
            note("Following what was in the box at \(coordinator.formatTime(reference)).")
        }
        status(.visible, seconds: following)
        status(.lost, seconds: runs.filter { $0.state == .lost }.reduce(0) { $0 + $1.duration })
        if !missing.isEmpty {
            Button {
                let next = missing.first { $0.range.lowerBound > coordinator.currentTime + 0.00001 } ?? missing[0]
                coordinator.reviewBlur(id: segment.id, time: next.range.lowerBound)
            } label: {
                status(.unknown, seconds: missing.reduce(0) { $0 + $1.duration })
            }
            .buttonStyle(.plain)
        }
        if segment.startTime < track.start || segment.endTime > track.end {
            Button("Analyze Again") { coordinator.followBlur() }
        }
        if Self.shouldSuggestAnotherFrame(following: following, duration: segment.duration) {
            note("Only found for \(following.formatted(.number.precision(.fractionLength(1)))) s. If the content is visible for longer, redraw the box on a frame with no highlight or pointer over it.")
        }
        if !missing.isEmpty {
            note("Where it's not found, the whole strip is blurred. To blur less, drag the ends of this blur, then check the preview.")
        }
        note("Following is approximate. Where it says Not found, play the video and check that the content is covered.")
    }

    private func status(_ state: BlurFollowTrack.State, seconds: Double) -> some View {
        HStack(spacing: 7) {
            BlurSwatch(state: state).frame(width: 18, height: 12).clipShape(RoundedRectangle(cornerRadius: 3))
            Text(state.title)
            Spacer()
            Text("\(seconds.formatted(.number.precision(.fractionLength(1)))) s").monospacedDigit().foregroundStyle(.secondary)
            if state == .unknown {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .help(state.hint)
    }

    private func failureCard(_ failure: BlurFollowAnalyzer.Failure) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Can't follow this").bold()
            }
            switch failure {
            case .nonUniqueContent:
                if session.duplicate != nil {
                    Text("The same content shows up in another place, so Capso can't tell which one to follow.")
                } else {
                    Text("Capso couldn't tell which match to follow.")
                }
            case .mixedDirections: Text("The content moves both vertically and horizontally.")
            case .invalidRegion, .noTrackableContent: Text("No recognizable content in this box.")
            case .unreadableVideo: Text("Capso couldn't read this part of the video.")
            }
            if segment.blurTrack == nil {
                Text("Your blur is unchanged. It stays where you drew it.").fontWeight(.medium)
            } else { Text("Your blur is unchanged.") }
            if failure == .nonUniqueContent {
                Text("Try a bigger box that also covers the name next to it, then turn this on again.")
            } else {
                Text("Draw the box when the content is clear, with no highlight or pointer over it. Then turn this on.")
            }
            if segment.blurTrack != nil { Button("Analyze Again") { coordinator.followBlur() } }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.orange.opacity(0.4)))
    }
}
