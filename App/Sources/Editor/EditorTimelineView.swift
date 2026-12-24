import SwiftUI
import EditorKit

struct EditorTimelineView: View {
    @Bindable var coordinator: EditorCoordinator
    @State private var isScrubbingTimeline = false
    @State private var shouldResumePlaybackAfterScrub = false
    @State private var isDraggingTrimHandle = false

    private static let mainTrackCoordinateSpace = "EditorTimelineView.mainTrack"

    private let markerRulerHeight: Double = 16
    private let mainTrackHeight: Double = 44

    var body: some View {
        VStack(spacing: 5) {
            timelineHeaderRow

            GeometryReader { geo in
                let trackWidth = geo.size.width
                VStack(spacing: 2) {
                    markerRuler(trackWidth: trackWidth)
                        .frame(height: markerRulerHeight)

                    mainVideoTrack(trackWidth: trackWidth)
                        .frame(height: mainTrackHeight)
                }
            }
            .frame(height: markerRulerHeight + mainTrackHeight + 2)
            .disabled(coordinator.isExporting)
            .allowsHitTesting(!coordinator.isExporting)
            .opacity(coordinator.isExporting ? 0.6 : 1.0)

            EffectsTrackView(coordinator: coordinator)
                .disabled(coordinator.isExporting)
                .allowsHitTesting(!coordinator.isExporting)
                .opacity(coordinator.isExporting ? 0.6 : 1.0)

            timeMarkers
        }
    }

    // MARK: - Header Row

    @ViewBuilder private var timelineHeaderRow: some View {
        let outputDuration = coordinator.timelineSlice.effectiveOutputDuration
        if coordinator.ownsSourceFile {
            ViewThatFits(in: .horizontal) {
                timelineHeader(compact: false, outputDuration: outputDuration)
                timelineHeader(compact: true, outputDuration: outputDuration)
            }
            .lineLimit(1)
        } else {
            timelineHeader(compact: false, outputDuration: outputDuration)
        }
    }

    @ViewBuilder
    private func editCount(_ key: String, _ count: Int, icon: String, compact: Bool) -> some View {
        let title = coordinator.recordingText(key, count)
        if compact {
            Label(count.formatted(), systemImage: icon)
                .accessibilityLabel(title)
                .help(title)
        } else {
            Label(title, systemImage: icon)
        }
    }

    private func timelineHeader(compact: Bool, outputDuration: TimeInterval) -> some View {
        let timeline = coordinator.timelineSlice
        let audio = coordinator.audioSlice
        let playback = coordinator.playbackSlice
        let isRecording = coordinator.ownsSourceFile
        return HStack(spacing: 10) {
            let cuts = timeline.timelineCuts.count
            if cuts > 0 {
                editCount("%lld cuts", cuts, icon: "scissors", compact: compact)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            if !timeline.markers.isEmpty {
                editCount("%lld markers", timeline.markers.count,
                          icon: isRecording ? "flag.fill" : "diamond.fill", compact: compact)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.yellow.opacity(0.9))
            }

            let speeds = timeline.speedSegments.count
            let freezes = timeline.freezeFrameSegments.count
            if speeds > 0 || freezes > 0 {
                let title = coordinator.recordingText("%lld speed · %lld freeze", speeds, freezes)
                Group {
                    if compact {
                        HStack(spacing: 10) {
                            Label(speeds.formatted(), systemImage: "gauge.with.needle")
                            Label(freezes.formatted(), systemImage: "snowflake")
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(title)
                        .help(title)
                    } else {
                        Label(title, systemImage: "gauge.with.needle")
                    }
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.cyan.opacity(0.9))
            }

            Spacer()

            Button {
                coordinator.showingAcousticTrimSheet = true
                coordinator.startAcousticAnalysis()
            } label: {
                Label("\(coordinator.recordingText("Smart Cut"))…", systemImage: "scissors.badge.ellipsis")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.5)
                    )
            }
            .buttonStyle(.plain)
            .disabled(coordinator.isExporting)
            .opacity(coordinator.isExporting ? 0.4 : 1.0)
            .help(coordinator.recordingText("Detect long pauses, breaths, and filler words to trim in one click."))

            Button {
                coordinator.addMarker(at: coordinator.currentTime)
            } label: {
                Label {
                    Text(coordinator.recordingText("Marker"))
                } icon: {
                    Image(systemName: isRecording ? "flag.fill" : "diamond")
                        .foregroundStyle(isRecording ? Color.yellow : Color.secondary)
                }
                .font(.system(size: 10, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(coordinator.isExporting)
            .help(coordinator.recordingText("Drop a timeline marker at the playhead"))

            Button {
                coordinator.showsAudioWaveform.toggle()
            } label: {
                Label(coordinator.recordingText("Waveform"), systemImage: audio.showsAudioWaveform ? "waveform" : "waveform.slash")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(audio.showsAudioWaveform ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help(coordinator.recordingText("Toggle audio waveform overlay"))

            if abs(outputDuration - playback.duration) > 0.05 {
                Text(coordinator.recordingText("Out: %@", coordinator.formatTime(outputDuration)))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Top Marker Ruler

    private func markerRuler(trackWidth: Double) -> some View {
        let timeline = coordinator.timelineSlice
        let isRecording = coordinator.ownsSourceFile
        return ZStack(alignment: .leading) {
            Rectangle()
                .fill(Color.white.opacity(0.03))
                .clipShape(RoundedRectangle(cornerRadius: 3))

            ForEach(timeline.markers) { marker in
                let x = timeToX(marker.time, in: trackWidth)
                let time = coordinator.formatTime(marker.time)
                let title = marker.label.isEmpty
                    ? coordinator.recordingText("Marker @ %@", time)
                    : "\(marker.label) (\(time))"
                MarkerDiamondPin(title: title)
                    .accessibilityLabel(Text(title), isEnabled: isRecording)
                    .position(x: max(10, min(trackWidth - 10, x)), y: markerRulerHeight / 2)
                    .onTapGesture {
                        guard !coordinator.isExporting else { return }
                        coordinator.seek(to: marker.time, exact: true)
                    }
                    .contextMenu {
                        Button(coordinator.recordingText("Jump to Marker")) {
                            guard !coordinator.isExporting else { return }
                            coordinator.seek(to: marker.time, exact: true)
                        }
                        .disabled(coordinator.isExporting)
                        Divider()
                        Button(coordinator.recordingText("Delete Marker"), role: .destructive) {
                            guard !coordinator.isExporting else { return }
                            coordinator.removeMarker(id: marker.id)
                        }
                        .disabled(coordinator.isExporting)
                    }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { location in
            guard !coordinator.isExporting else { return }
            let hitRadius: Double = 10
            let tappedExistingMarker = timeline.markers.contains { marker in
                let markerX = max(10, min(trackWidth - 10, timeToX(marker.time, in: trackWidth)))
                return abs(markerX - location.x) <= hitRadius
            }
            guard !tappedExistingMarker else { return }
            let time = xToTime(location.x, in: trackWidth)
            coordinator.addMarker(at: time)
        }
    }

    // MARK: - Main Video Track (Filmstrip + Waveform + Trims + Playhead)

    private func mainVideoTrack(trackWidth: Double) -> some View {
        let timeline = coordinator.timelineSlice
        let audio = coordinator.audioSlice
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.white.opacity(0.06))

            // Filmstrip thumbnail strip
            if !timeline.timelineThumbnails.isEmpty {
                filmstripLayer(trackWidth: trackWidth)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .allowsHitTesting(false)
            }

            // Toggleable audio waveform overlay
            if audio.showsAudioWaveform {
                if !audio.waveformData.isEmpty && audio.hasAudio {
                    TimelineWaveformView(coordinator: coordinator)
                        .frame(width: trackWidth, height: mainTrackHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .allowsHitTesting(false)
                } else if !audio.audioWaveformPeaks.isEmpty {
                    AudioWaveformOverlay(peaks: audio.audioWaveformPeaks)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .allowsHitTesting(false)
                }
            }

            // Trim regions (shaded)
            ForEach(timeline.trimRegions) { trim in
                let startX = timeToX(trim.startTime, in: trackWidth)
                let endX = timeToX(trim.endTime, in: trackWidth)
                Rectangle()
                    .fill(Color.red.opacity(0.28))
                    .overlay(
                        Rectangle()
                            .stroke(Color.red.opacity(0.55), lineWidth: 0.5)
                    )
                    .frame(width: max(1, endX - startX))
                    .offset(x: startX)
                    .allowsHitTesting(false)
            }

            // Active snap guide line
            if let snapTime = timeline.activeSnapGuideTime {
                let snapX = timeToX(snapTime, in: trackWidth)
                Rectangle()
                    .fill(Color.yellow.opacity(0.9))
                    .frame(width: 1.5, height: mainTrackHeight)
                    .offset(x: max(0, min(trackWidth - 1.5, snapX)))
                    .allowsHitTesting(false)
            }

            // Head trim handle
            trimHandle(
                time: timeline.effectiveStartTime,
                trackWidth: trackWidth,
                edge: .leading,
                onDrag: { newTime in
                    if !isDraggingTrimHandle {
                        isDraggingTrimHandle = true
                        coordinator.beginUndoGroup(owner: .timelineDrag)
                    }
                    let snapped = coordinator.snapTime(newTime, trackWidth: trackWidth)
                    coordinator.setHeadTrim(to: min(snapped, max(0, coordinator.effectiveEndTime - 0.2)), exact: false)
                },
                onEnd: { newTime in
                    let snapped = coordinator.snapTime(newTime, trackWidth: trackWidth)
                    coordinator.setHeadTrim(to: min(snapped, max(0, coordinator.effectiveEndTime - 0.2)), exact: true)
                    coordinator.commitExactSeekIfNeeded()
                    coordinator.clearSnapGuide()
                    if isDraggingTrimHandle {
                        isDraggingTrimHandle = false
                        coordinator.commitUndoGroup(owner: .timelineDrag)
                    }
                }
            )

            // Tail trim handle
            trimHandle(
                time: coordinator.effectiveEndTime,
                trackWidth: trackWidth,
                edge: .trailing,
                onDrag: { newTime in
                    if !isDraggingTrimHandle {
                        isDraggingTrimHandle = true
                        coordinator.beginUndoGroup(owner: .timelineDrag)
                    }
                    let snapped = coordinator.snapTime(newTime, trackWidth: trackWidth)
                    coordinator.setTailTrim(to: max(snapped, min(coordinator.duration, coordinator.effectiveStartTime + 0.2)), exact: false)
                },
                onEnd: { newTime in
                    let snapped = coordinator.snapTime(newTime, trackWidth: trackWidth)
                    coordinator.setTailTrim(to: max(snapped, min(coordinator.duration, coordinator.effectiveStartTime + 0.2)), exact: true)
                    coordinator.commitExactSeekIfNeeded()
                    coordinator.clearSnapGuide()
                    if isDraggingTrimHandle {
                        isDraggingTrimHandle = false
                        coordinator.commitUndoGroup(owner: .timelineDrag)
                    }
                }
            )

            // Playhead (isolated subview)
            TimelinePlayheadView(
                coordinator: coordinator,
                trackWidth: trackWidth,
                trackHeight: mainTrackHeight
            )
        }
        .coordinateSpace(name: Self.mainTrackCoordinateSpace)
        .clipped()
        .contentShape(Rectangle())
        .gesture(trackScrubGesture(trackWidth: trackWidth))
    }

    private func filmstripLayer(trackWidth: Double) -> some View {
        let count = coordinator.timelineThumbnails.count
        let tileWidth = count > 0 ? trackWidth / Double(count) : trackWidth
        return HStack(spacing: 0) {
            ForEach(coordinator.timelineThumbnails) { item in
                Image(decorative: item.image, scale: 1.0)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: tileWidth, height: mainTrackHeight)
                    .clipped()
            }
        }
        .opacity(0.62)
    }

    // MARK: - Scrub Gesture

    private func trackScrubGesture(trackWidth: Double) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.mainTrackCoordinateSpace))
            .onChanged { value in
                guard !coordinator.isExporting else { return }
                beginScrubbing()
                scrub(to: value.location.x, trackWidth: trackWidth)
            }
            .onEnded { value in
                guard !coordinator.isExporting else {
                    isScrubbingTimeline = false
                    shouldResumePlaybackAfterScrub = false
                    return
                }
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

        let visibleOffset = edge == .leading
            ? max(0, x)
            : min(trackWidth - handleWidth, x - handleWidth)

        let hitOffset = visibleOffset - (hitAreaWidth - handleWidth) / 2

        return ZStack {
            Color.clear
                .frame(width: hitAreaWidth, height: mainTrackHeight)

            RoundedRectangle(cornerRadius: 3)
                .fill(Color.orange.opacity(0.9))
                .frame(width: handleWidth, height: mainTrackHeight - 4)
        }
        .offset(x: hitOffset)
        .highPriorityGesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.mainTrackCoordinateSpace))
                .onChanged { value in
                    guard !coordinator.isExporting else { return }
                    let newTime = xToTime(value.location.x, in: trackWidth)
                    let clamped = max(0, min(coordinator.duration, newTime))
                    coordinator.beginEditTransaction()
                    onDrag(clamped)
                }
                .onEnded { value in
                    guard !coordinator.isExporting else {
                        if isDraggingTrimHandle {
                            isDraggingTrimHandle = false
                            coordinator.clearSnapGuide()
                            coordinator.commitUndoGroup(owner: .timelineDrag)
                        }
                        return
                    }
                    let newTime = xToTime(value.location.x, in: trackWidth)
                    let clamped = max(0, min(coordinator.duration, newTime))
                    onEnd(clamped)
                }
        )
        .help(edge == .leading ? "Drag to trim start" : "Drag to trim end")
    }

    // MARK: - Time Markers

    private var timeMarkers: some View {
        HStack {
            Text(coordinator.formatTime(0))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.quaternary)
            Spacer()
            Text(coordinator.formatTime(coordinator.duration / 4))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.quaternary)
            Spacer()
            Text(coordinator.formatTime(coordinator.duration / 2))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.quaternary)
            Spacer()
            Text(coordinator.formatTime(coordinator.duration * 0.75))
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
private struct MarkerDiamondPin: View {
    let title: String

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.yellow)
                .overlay(Rectangle().stroke(Color.black.opacity(0.45), lineWidth: 0.75))
                .frame(width: 8, height: 8)
                .rotationEffect(.degrees(45))
        }
        .frame(width: 20, height: 20)
        .contentShape(Rectangle())
        .help(title)
    }
}

private struct AudioWaveformOverlay: View {
    let peaks: [Float]

    var body: some View {
        Canvas { context, size in
            guard !peaks.isEmpty, size.width > 0, size.height > 0 else { return }
            let barStep = size.width / CGFloat(peaks.count)
            let barWidth = max(1.0, barStep * 0.72)
            let baselineY = size.height
            let maxBarHeight = size.height * 0.55

            var path = Path()
            for (index, peak) in peaks.enumerated() {
                let h = max(1.5, CGFloat(peak) * maxBarHeight)
                let x = CGFloat(index) * barStep
                let rect = CGRect(x: x, y: baselineY - h, width: barWidth, height: h)
                path.addRoundedRect(in: rect, cornerSize: CGSize(width: 0.5, height: 0.5))
            }

            context.fill(path, with: .color(Color.cyan.opacity(0.55)))
        }
    }
}

private struct TimelinePlayheadView: View {
    let coordinator: EditorCoordinator
    let trackWidth: Double
    let trackHeight: Double

    var body: some View {
        let playback = coordinator.playbackSlice
        let x = playback.duration > 0
            ? (playback.currentTime / playback.duration) * trackWidth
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

/// A view of its own so that it isn't drawn again every time the playhead moves
/// or unrelated project properties (zoom, blur, background) change.
private struct TimelineWaveformView: View {
    let coordinator: EditorCoordinator

    private static let barWidth: Double = 2
    private static let barSpacing: Double = 1
    private static let minimumBarHeight: Double = 1.5

    var body: some View {
        let audio = coordinator.audioSlice
        let amplitudes = audio.displayedWaveformAmplitudes
        let waveformDuration = audio.waveformData.duration
        let duration = coordinator.playbackSlice.duration
        let trims = coordinator.timelineSlice.mergedTrimRangesSnapshot
        let keptColor = audio.normalizeAudio
            ? Color.accentColor.opacity(0.58) : Color.cyan.opacity(0.55)

        Canvas { context, size in
            guard duration > 0, waveformDuration > 0, !amplitudes.isEmpty, size.width > 0 else { return }
            let pitch = Self.barWidth + Self.barSpacing
            let barCount = Int(size.width / pitch)
            guard barCount > 0 else { return }
            let bucketsPerPoint = duration / size.width / waveformDuration * Double(amplitudes.count)
            let timePerPoint = duration / size.width
            let halfBar = Self.barWidth * 0.5
            let maxBarHeight = size.height - 8
            let corner = CGSize(width: 0.75, height: 0.75)

            var kept = Path()
            var trimmed = Path()
            // Two-pointer sweep over sorted merged trim ranges: O(Bars + Trims) instead of O(Bars * Trims).
            var trimIdx = 0
            let trimCount = trims.count

            for index in 0..<barCount {
                let x = Double(index) * pitch
                let first = Int(x * bucketsPerPoint)
                let last = min(amplitudes.count - 1, max(first, Int((x + pitch) * bucketsPerPoint) - 1))
                var amplitude: Float = 0
                if first <= last {
                    for b in first...last {
                        let v = amplitudes[b]
                        if v > amplitude { amplitude = v }
                    }
                }
                let height = max(
                    Self.minimumBarHeight,
                    AudioWaveformData.displayHeight(forAmplitude: amplitude) * maxBarHeight
                )
                let bar = CGRect(x: x, y: (size.height - height) * 0.5, width: Self.barWidth, height: height)
                let time = (x + halfBar) * timePerPoint
                while trimIdx < trimCount && trims[trimIdx].end <= time {
                    trimIdx += 1
                }
                if trimIdx < trimCount && trims[trimIdx].start <= time {
                    trimmed.addRoundedRect(in: bar, cornerSize: corner)
                } else {
                    kept.addRoundedRect(in: bar, cornerSize: corner)
                }
            }
            if !kept.isEmpty {
                context.fill(kept, with: .color(keptColor))
            }
            if !trimmed.isEmpty {
                context.fill(trimmed, with: .color(.white.opacity(0.14)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
