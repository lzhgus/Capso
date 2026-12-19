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

                    waveformLayer(trackWidth: trackWidth)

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
                        edge: .leading
                    ) { newTime in
                        coordinator.setHeadTrim(to: newTime)
                    }

                    // Tail trim handle
                    trimHandle(
                        time: coordinator.effectiveEndTime,
                        trackWidth: trackWidth,
                        edge: .trailing
                    ) { newTime in
                        coordinator.setTailTrim(to: newTime)
                    }

                    // Playhead
                    playhead(trackWidth: trackWidth)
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

    // MARK: - Waveform

    @ViewBuilder
    private func waveformLayer(trackWidth: Double) -> some View {
        if !coordinator.waveformData.isEmpty && coordinator.hasAudio {
            TimelineWaveformView(coordinator: coordinator)
                .frame(width: trackWidth, height: trimTrackHeight)
        }
    }

    // MARK: - Playhead

    private func playhead(trackWidth: Double) -> some View {
        let x = timeToX(coordinator.currentTime, in: trackWidth)
        let handleWidth: Double = 12
        let offsetX = max(0, min(trackWidth - handleWidth, x - handleWidth / 2))

        return VStack(spacing: 0) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 10, height: 10)

            Rectangle()
                .fill(Color.accentColor)
                .frame(width: 2, height: trimTrackHeight - 10)
        }
        .frame(width: handleWidth, height: trimTrackHeight, alignment: .top)
        .offset(x: offsetX)
        .allowsHitTesting(false)
    }

    private func trackScrubGesture(trackWidth: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                beginScrubbing()
                scrub(to: value.location.x, trackWidth: trackWidth)
            }
            .onEnded { _ in
                endScrubbing()
            }
    }

    // MARK: - Trim Handles

    private func trimHandle(
        time: TimeInterval,
        trackWidth: Double,
        edge: HorizontalEdge,
        onDrag: @escaping (TimeInterval) -> Void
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
                    coordinator.beginEditTransaction()
                    onDrag(clamped)
                }
                .onEnded { _ in coordinator.endEditTransaction() }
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
            if abs(coordinator.project.effectiveDuration - coordinator.duration) > 0.001 {
                Text("Duration: \(coordinator.formatTime(coordinator.project.effectiveDuration))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        // Reserved even when empty, so the tracks don't move when a text appears.
        .frame(height: 14)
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
        coordinator.seek(to: time)
    }

    private func endScrubbing() {
        guard isScrubbingTimeline else { return }
        isScrubbingTimeline = false
        if shouldResumePlaybackAfterScrub {
            coordinator.play()
        }
        shouldResumePlaybackAfterScrub = false
    }
}

/// A view of its own so that it isn't drawn again every time the playhead moves.
private struct TimelineWaveformView: View {
    let coordinator: EditorCoordinator

    private static let barWidth: Double = 2
    private static let barSpacing: Double = 1
    private static let minimumBarHeight: Double = 1.5

    var body: some View {
        let amplitudes = coordinator.displayedWaveformAmplitudes
        let waveformDuration = coordinator.waveformData.duration
        let duration = coordinator.duration
        let trims = coordinator.project.trimRegions
        let keptColor = coordinator.project.normalizeAudio
            ? Color.accentColor.opacity(0.58) : Color.white.opacity(0.42)

        Canvas { context, size in
            guard duration > 0, waveformDuration > 0, !amplitudes.isEmpty else { return }
            let pitch = Self.barWidth + Self.barSpacing
            let bucketsPerPoint = duration / size.width / waveformDuration * Double(amplitudes.count)
            var kept = Path()
            var trimmed = Path()

            for index in 0..<Int(size.width / pitch) {
                let x = Double(index) * pitch
                let first = Int(x * bucketsPerPoint)
                let last = min(amplitudes.count - 1, max(first, Int((x + pitch) * bucketsPerPoint) - 1))
                let amplitude = first <= last ? amplitudes[first...last].max() ?? 0 : 0
                let height = max(
                    Self.minimumBarHeight,
                    AudioWaveformData.displayHeight(forAmplitude: amplitude) * (size.height - 8)
                )
                let bar = CGRect(x: x, y: (size.height - height) / 2, width: Self.barWidth, height: height)
                let time = (x + Self.barWidth / 2) / size.width * duration
                if trims.contains(where: { $0.startTime <= time && time < $0.endTime }) {
                    trimmed.addRoundedRect(in: bar, cornerSize: CGSize(width: 0.75, height: 0.75))
                } else {
                    kept.addRoundedRect(in: bar, cornerSize: CGSize(width: 0.75, height: 0.75))
                }
            }
            context.fill(kept, with: .color(keptColor))
            context.fill(trimmed, with: .color(.white.opacity(0.14)))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
