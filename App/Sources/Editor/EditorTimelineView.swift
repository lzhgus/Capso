import SwiftUI
import EditorKit

struct EditorTimelineView: View {
    @Bindable var coordinator: EditorCoordinator
    @State private var isScrubbingTimeline = false
    @State private var shouldResumePlaybackAfterScrub = false

    private let trimTrackHeight: Double = 36

    var body: some View {
        VStack(spacing: 6) {
            trimRegionRow

            GeometryReader { geo in
                let trackWidth = geo.size.width
                ZStack(alignment: .leading) {
                    // Track background
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.white.opacity(0.06))

                    // Trim regions (shaded)
                    ForEach(coordinator.project.trimRegions) { trim in
                        let startX = timeToX(trim.startTime, in: trackWidth)
                        let endX = timeToX(trim.endTime, in: trackWidth)
                        Rectangle()
                            .fill(Color.red.opacity(0.15))
                            .frame(width: max(1, endX - startX))
                            .offset(x: startX)
                    }

                    // Head trim handle
                    trimHandle(
                        time: coordinator.effectiveStartTime,
                        trackWidth: trackWidth,
                        edge: .leading,
                        onDrag: { newTime in
                            coordinator.setHeadTrim(to: newTime, exact: false)
                        },
                        onEnd: { newTime in
                            coordinator.setHeadTrim(to: newTime, exact: true)
                            coordinator.commitExactSeekIfNeeded()
                        }
                    )

                    // Tail trim handle
                    trimHandle(
                        time: coordinator.effectiveEndTime,
                        trackWidth: trackWidth,
                        edge: .trailing,
                        onDrag: { newTime in
                            coordinator.setTailTrim(to: newTime, exact: false)
                        },
                        onEnd: { newTime in
                            coordinator.setTailTrim(to: newTime, exact: true)
                            coordinator.commitExactSeekIfNeeded()
                        }
                    )

                    // Playhead (isolated subview so 30Hz currentTime updates
                    // don't invalidate the rest of the timeline)
                    TimelinePlayheadView(
                        coordinator: coordinator,
                        trackWidth: trackWidth,
                        trackHeight: trimTrackHeight
                    )
                }
                .contentShape(Rectangle())
                .gesture(trackScrubGesture(trackWidth: trackWidth))
            }
            .frame(height: trimTrackHeight)
            .clipped()

            EffectsTrackView(coordinator: coordinator)

            timeMarkers
        }
    }

    // MARK: - Scrub Gesture

    private func trackScrubGesture(trackWidth: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                beginScrubbing()
                scrub(to: value.location.x, trackWidth: trackWidth)
            }
            .onEnded { value in
                endScrubbing(at: value.location.x, trackWidth: trackWidth)
            }
    }

    // MARK: - Trim Handles

    private func trimHandle(
        time: TimeInterval,
        trackWidth: Double,
        edge: HorizontalEdge,
        onDrag: @escaping (TimeInterval) -> Void,
        onEnd: @escaping (TimeInterval) -> Void
    ) -> some View {
        let x = timeToX(time, in: trackWidth)
        let handleWidth: Double = 10
        let hitAreaWidth: Double = 24

        // Keep the visible bar inset from the edge so it's never clipped:
        // leading handle sits to the RIGHT of x, trailing sits to the LEFT.
        // This ensures both handles are always within the track bounds.
        let visibleOffset = edge == .leading
            ? max(0, x)                           // never goes negative
            : min(trackWidth - handleWidth, x - handleWidth)

        // The hit area is centered on the visible bar
        let hitOffset = visibleOffset - (hitAreaWidth - handleWidth) / 2

        return ZStack {
            // Invisible oversized tap/drag region gives a larger click target
            Color.clear
                .frame(width: hitAreaWidth, height: trimTrackHeight)

            RoundedRectangle(cornerRadius: 3)
                .fill(Color.orange.opacity(0.85))
                .frame(width: handleWidth, height: trimTrackHeight - 4)
        }
        .offset(x: hitOffset)
        // highPriorityGesture ensures the handle drag takes precedence over
        // the parent ZStack's onTapGesture (seek) handler.
        .highPriorityGesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    // value.location is in the ZStack coordinate space (0…trackWidth),
                    // so we can convert directly to time with xToTime.
                    let newTime = xToTime(value.location.x, in: trackWidth)
                    let clamped = max(0, min(coordinator.duration, newTime))
                    onDrag(clamped)
                }
                .onEnded { value in
                    let newTime = xToTime(value.location.x, in: trackWidth)
                    let clamped = max(0, min(coordinator.duration, newTime))
                    onEnd(clamped)
                }
        )
        .help(edge == .leading ? "Drag to trim start" : "Drag to trim end")
    }

    // MARK: - Trim Region Row

    private var trimRegionRow: some View {
        HStack {
            let segmentTrims = coordinator.project.trimRegions.filter {
                $0.startTime > 0.01 && $0.endTime < coordinator.duration - 0.01
            }
            if !segmentTrims.isEmpty {
                Text("Trimmed segments: \(segmentTrims.count)")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if coordinator.project.effectiveDuration < coordinator.duration {
                Text("Duration: \(coordinator.formatTime(coordinator.project.effectiveDuration))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Time Markers

    private var timeMarkers: some View {
        HStack {
            Text(coordinator.formatTime(0))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.quaternary)
            Spacer()
            Text(coordinator.formatTime(coordinator.duration / 2))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.quaternary)
            Spacer()
            Text(coordinator.formatTime(coordinator.duration))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.quaternary)
        }
    }

    // MARK: - Coordinate Conversion

    private func timeToX(_ time: TimeInterval, in width: Double) -> Double {
        guard coordinator.duration > 0 else { return 0 }
        return (time / coordinator.duration) * width
    }

    private func xToTime(_ x: Double, in width: Double) -> TimeInterval {
        guard width > 0 else { return 0 }
        return (x / width) * coordinator.duration
    }

    private func beginScrubbing() {
        guard !isScrubbingTimeline else { return }
        isScrubbingTimeline = true
        shouldResumePlaybackAfterScrub = coordinator.isPlaying
        if coordinator.isPlaying {
            coordinator.pause()
        }
    }

    private func scrub(to x: Double, trackWidth: Double) {
        let clampedX = max(0, min(trackWidth, x))
        let time = xToTime(clampedX, in: trackWidth)
        coordinator.scrub(to: time)
    }

    private func endScrubbing(at x: Double, trackWidth: Double) {
        guard isScrubbingTimeline else { return }
        isScrubbingTimeline = false
        let clampedX = max(0, min(trackWidth, x))
        let time = xToTime(clampedX, in: trackWidth)
        if shouldResumePlaybackAfterScrub {
            coordinator.play(from: time)
        } else {
            coordinator.seek(to: time, exact: true)
        }
        shouldResumePlaybackAfterScrub = false
    }
}

private struct TimelinePlayheadView: View {
    let coordinator: EditorCoordinator
    let trackWidth: Double
    let trackHeight: Double

    var body: some View {
        let x = coordinator.duration > 0
            ? (coordinator.currentTime / coordinator.duration) * trackWidth
            : 0
        let handleWidth: Double = 12
        let offsetX = max(0, min(trackWidth - handleWidth, x - handleWidth / 2))

        VStack(spacing: 0) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 10, height: 10)

            Rectangle()
                .fill(Color.accentColor)
                .frame(width: 2, height: trackHeight - 10)
        }
        .frame(width: handleWidth, height: trackHeight, alignment: .top)
        .offset(x: offsetX)
        .allowsHitTesting(false)
    }
}
