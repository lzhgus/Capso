import SwiftUI
import EditorKit

struct EffectsTrackView: View {
    @Bindable var coordinator: EditorCoordinator
    @Environment(\.colorScheme) private var colorScheme
    @State private var activeDrag: TimelineDragState?

    private let laneHeight: Double = 30
    private let laneGap: Double = 6
    private let handleWidth: Double = 10

    private enum TimelineDragAction: Equatable {
        case move
        case resizeLeading
        case resizeTrailing
    }

    private struct TimelineDragState {
        let id: UUID
        let action: TimelineDragAction
        let startTime: TimeInterval
        let endTime: TimeInterval
    }

    var body: some View {
        GeometryReader { geo in
            let trackWidth = geo.size.width

            VStack(spacing: laneGap) {
                cutLane(trackWidth: trackWidth)
                effectLane(.zoom, title: "Zoom", trackWidth: trackWidth)
                effectLane(.blur, title: "Blur", trackWidth: trackWidth)
                effectLane(.speed, title: "Speed", trackWidth: trackWidth)
                annotationLane(trackWidth: trackWidth)
            }
            // None at the sides: the lanes share their time scale with the track above.
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onTapGesture {
                coordinator.selectedEffectSegmentID = nil
                coordinator.selectedCutRegionID = nil
                coordinator.selectedAnnotationID = nil
            }
        }
        .frame(height: laneHeight * 5 + laneGap * 4 + 12)
        .animation(.default, value: coordinator.project.effectSegments.map(\.id))
        .animation(.default, value: coordinator.timelineCuts.map(\.id))
    }

    private func laneTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(.secondary)
            .opacity(colorScheme == .light ? 0.8 : 0.72)
            .padding(.leading, 6)
            .allowsHitTesting(false)
    }

    private func annotationLane(trackWidth: Double) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.black.opacity(0.08))
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { location in
                    coordinator.addAnnotation(at: xToTime(location.x, in: trackWidth))
                }
            laneTitle("Mark")
            ForEach(coordinator.project.annotations) { mark in
                annotationBlock(mark, trackWidth: trackWidth)
            }
        }
        .frame(height: laneHeight)
    }

    private func annotationBlock(_ mark: VideoAnnotation, trackWidth: Double) -> some View {
        let (x, width) = capsuleSpan(from: mark.startTime, to: mark.endTime, in: trackWidth)
        let selected = coordinator.selectedAnnotationID == mark.id
        let box = if case .box = mark.shape { true } else { false }
        let title: LocalizedStringKey = box ? "Box" : "Arrow"
        let color = Color.green.mix(with: .black, by: colorScheme == .light ? 0.33 : 0.2)
        return ZStack {
            RoundedRectangle(cornerRadius: 5)
                .fill(color.opacity(selected ? 1 : 0.88))
                .overlay(RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(.white.opacity(selected ? 0.95 : 0.3), lineWidth: selected ? 1.5 : 0.5))
            HStack(spacing: 5) {
                Image(systemName: box ? "rectangle" : "arrow.up.right")
                    .font(.system(size: 9, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .allowsHitTesting(false)
            HStack {
                annotationHandle(mark, action: .resizeLeading, width: trackWidth)
                Spacer(minLength: 0)
                annotationHandle(mark, action: .resizeTrailing, width: trackWidth)
            }
        }
        .frame(width: width, height: laneHeight - 4)
        .offset(x: x)
        .gesture(annotationDrag(mark, action: .move, width: trackWidth))
        .onTapGesture { coordinator.selectedAnnotationID = mark.id }
        .contextMenu { Button("Delete") { coordinator.removeAnnotation(mark.id) } }
    }

    private func annotationHandle(_ mark: VideoAnnotation, action: TimelineDragAction, width: Double) -> some View {
        resizeHandleChrome(isSelected: coordinator.selectedAnnotationID == mark.id)
            .frame(width: handleWidth, height: laneHeight - 4)
            .contentShape(Rectangle())
            .highPriorityGesture(annotationDrag(mark, action: action, width: width))
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
    }

    private func annotationDrag(_ mark: VideoAnnotation, action: TimelineDragAction, width: Double) -> some Gesture {
        DragGesture(minimumDistance: action == .move ? 4 : 2, coordinateSpace: .global)
            .onChanged { value in
                coordinator.selectedAnnotationID = mark.id
                let state = dragState(id: mark.id, action: action, startTime: mark.startTime, endTime: mark.endTime)
                let delta = timeDelta(for: value.translation.width, in: width)
                let duration = coordinator.duration
                let length = state.endTime - state.startTime
                coordinator.updateAnnotation(mark.id) { item in
                    switch action {
                    case .move:
                        item.startTime = max(0, min(duration - length, state.startTime + delta))
                        item.endTime = item.startTime + length
                    case .resizeLeading:
                        item.startTime = max(0, min(state.endTime - min(length, 0.1), state.startTime + delta))
                    case .resizeTrailing:
                        item.endTime = min(duration, max(state.startTime + min(length, 0.1), state.endTime + delta))
                    }
                }
            }
            .onEnded { _ in endDrag() }
    }

    private func cutLane(trackWidth: Double) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.black.opacity(0.08))
                // Only empty space waits for a double click. A cut must select on mouse-up.
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { location in
                    coordinator.addCut(at: xToTime(location.x, in: trackWidth))
                }

            laneTitle("Cut")

            ForEach(coordinator.timelineCuts) { cut in
                cutSegmentView(cut, trackWidth: trackWidth)
            }
        }
        .frame(height: laneHeight)
    }

    private func effectLane(_ kind: RecordingEffectKind, title: LocalizedStringKey, trackWidth: Double) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.black.opacity(0.08))
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { location in
                    let time = xToTime(location.x, in: trackWidth)
                    switch kind {
                    case .zoom:
                        coordinator.addZoomSegment(at: time)
                    case .blur:
                        coordinator.addBlurEffect(at: time)
                    case .speed:
                        coordinator.addSpeedSegment(at: time)
                    }
                }

            laneTitle(title)

            ForEach(Array(effects(of: kind).enumerated()), id: \.element.id) { index, segment in
                effectSegmentView(segment, trackWidth: trackWidth)
                    .transition(
                        .opacity.animation(
                            .easeOut(duration: 0.2).delay(Double(index) * 0.03)
                        )
                    )
            }
        }
        .frame(height: laneHeight)
    }

    private func effectSegmentView(_ segment: RecordingEffectSegment, trackWidth: Double) -> some View {
        let (x, width) = capsuleSpan(from: segment.startTime, to: segment.endTime, in: trackWidth)
        let isSelected = coordinator.selectedEffectSegmentID == segment.id
        let color = color(for: segment.kind)

        return ZStack {
            RoundedRectangle(cornerRadius: 5)
                .fill(color.opacity(isSelected ? 0.82 : 0.58))
                .overlay {
                    if segment.blurTrack != nil {
                        BlurRunBar(segment: segment)
                            .padding(.horizontal, 3)
                            .opacity(isSelected ? 1 : 0.8)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(
                            isSelected ? Color.white.opacity(0.75) : Color.white.opacity(0.2),
                            lineWidth: isSelected ? 1.2 : 0.5
                        )
                )

            HStack(spacing: 5) {
                Image(systemName: icon(for: segment))
                    .font(.system(size: 9, weight: .semibold))
                Text(label(for: segment))
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                if case .speed(let payload) = segment.payload, payload.muteAudio {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 8, weight: .semibold))
                }
            }
            .foregroundStyle(.white)
            .background {
                if segment.blurTrack != nil {
                    RoundedRectangle(cornerRadius: 3).fill(.black.opacity(0.4)).padding(.horizontal, -3)
                }
            }
            .allowsHitTesting(false)

            HStack {
                resizeHandle(segment: segment, edge: .leading, trackWidth: trackWidth)
                Spacer()
                resizeHandle(segment: segment, edge: .trailing, trackWidth: trackWidth)
            }
        }
        .frame(width: width, height: laneHeight - 4)
        .offset(x: x)
        .gesture(dragToMoveGesture(segment: segment, trackWidth: trackWidth))
        .onTapGesture {
            coordinator.selectedEffectSegmentID = segment.id
            coordinator.selectedCutRegionID = nil
        }
        .contextMenu {
            Button("Delete") { coordinator.removeEffectSegment(id: segment.id) }
            if case .zoom = segment.payload {
                Divider()
                Menu("Zoom Level") {
                    ForEach([1.25, 1.5, 1.8, 2.0, 2.5, 3.0], id: \.self) { level in
                        Button(String(format: "%.1fx", level)) {
                            coordinator.endEditTransaction()
                            coordinator.setZoomLevel(id: segment.id, level: level)
                        }
                    }
                }
            }
        }
    }

    private func cutSegmentView(_ cut: TrimRegion, trackWidth: Double) -> some View {
        let (x, width) = capsuleSpan(from: cut.startTime, to: cut.endTime, in: trackWidth)
        let isSelected = coordinator.selectedCutRegionID == cut.id

        return ZStack {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.orange.opacity(isSelected ? 0.86 : 0.62))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(
                            isSelected ? Color.white.opacity(0.75) : Color.white.opacity(0.2),
                            lineWidth: isSelected ? 1.2 : 0.5
                        )
                )

            HStack(spacing: 5) {
                Image(systemName: "scissors")
                    .font(.system(size: 9, weight: .semibold))
                Text(String(format: "%.1fs", cut.duration))
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .allowsHitTesting(false)

            HStack {
                cutResizeHandle(cut: cut, edge: .leading, trackWidth: trackWidth)
                Spacer()
                cutResizeHandle(cut: cut, edge: .trailing, trackWidth: trackWidth)
            }
        }
        .frame(width: width, height: laneHeight - 4)
        .offset(x: x)
        .gesture(cutDragGesture(cut: cut, trackWidth: trackWidth))
        .onTapGesture {
            coordinator.selectedCutRegionID = cut.id
            coordinator.selectedEffectSegmentID = nil
        }
        .contextMenu {
            Button("Delete") { coordinator.removeTrimRegion(id: cut.id) }
        }
    }

    private func cutResizeHandle(cut: TrimRegion, edge: HorizontalEdge, trackWidth: Double) -> some View {
        resizeHandleChrome(isSelected: coordinator.selectedCutRegionID == cut.id)
            .frame(width: handleWidth, height: laneHeight - 4)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        let action: TimelineDragAction = edge == .leading ? .resizeLeading : .resizeTrailing
                        let state = dragState(id: cut.id, action: action, startTime: cut.startTime, endTime: cut.endTime)
                        let delta = timeDelta(for: value.translation.width, in: trackWidth)
                        if edge == .leading {
                            coordinator.resizeCutRegion(id: cut.id, newStart: state.startTime + delta)
                        } else {
                            coordinator.resizeCutRegion(id: cut.id, newEnd: state.endTime + delta)
                        }
                    }
                    .onEnded { _ in endDrag() }
            )
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
    }

    private func cutDragGesture(cut: TrimRegion, trackWidth: Double) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                coordinator.selectedCutRegionID = cut.id
                coordinator.selectedEffectSegmentID = nil
                let state = dragState(id: cut.id, action: .move, startTime: cut.startTime, endTime: cut.endTime)
                coordinator.moveCutRegion(id: cut.id, to: state.startTime + timeDelta(for: value.translation.width, in: trackWidth))
            }
            .onEnded { _ in endDrag() }
    }

    private func resizeHandle(
        segment: RecordingEffectSegment,
        edge: HorizontalEdge,
        trackWidth: Double
    ) -> some View {
        resizeHandleChrome(isSelected: coordinator.selectedEffectSegmentID == segment.id)
            .frame(width: handleWidth, height: laneHeight - 4)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        let action: TimelineDragAction = edge == .leading ? .resizeLeading : .resizeTrailing
                        let state = dragState(id: segment.id, action: action, startTime: segment.startTime, endTime: segment.endTime)
                        let delta = timeDelta(for: value.translation.width, in: trackWidth)
                        if edge == .leading {
                            coordinator.resizeEffectSegment(id: segment.id, newStart: state.startTime + delta)
                        } else {
                            coordinator.resizeEffectSegment(id: segment.id, newEnd: state.endTime + delta)
                        }
                    }
                    .onEnded { _ in endDrag() }
            )
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
    }

    private func dragToMoveGesture(segment: RecordingEffectSegment, trackWidth: Double) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                coordinator.selectedEffectSegmentID = segment.id
                coordinator.selectedCutRegionID = nil
                let state = dragState(id: segment.id, action: .move, startTime: segment.startTime, endTime: segment.endTime)
                coordinator.moveEffectSegment(id: segment.id, to: state.startTime + timeDelta(for: value.translation.width, in: trackWidth))
            }
            .onEnded { _ in endDrag() }
    }

    private func resizeHandleChrome(isSelected: Bool) -> some View {
        Capsule(style: .continuous)
            .fill(Color.white.opacity(isSelected ? 0.95 : 0.72))
            .overlay {
                VStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 0.5)
                            .fill(Color.blue.opacity(0.65))
                            .frame(width: 3.5, height: 1)
                    }
                }
            }
            .padding(.vertical, -2)
    }

    private func endDrag() {
        activeDrag = nil
        coordinator.endEditTransaction()
    }

    /// Also opens the drag's undo transaction.
    private func dragState(
        id: UUID,
        action: TimelineDragAction,
        startTime: TimeInterval,
        endTime: TimeInterval
    ) -> TimelineDragState {
        coordinator.beginEditTransaction()
        if let activeDrag, activeDrag.id == id, activeDrag.action == action {
            return activeDrag
        }

        let state = TimelineDragState(id: id, action: action, startTime: startTime, endTime: endTime)
        activeDrag = state
        return state
    }

    private func timeDelta(for xDelta: Double, in width: Double) -> TimeInterval {
        guard width > 0, coordinator.duration > 0 else { return 0 }
        return (xDelta / width) * coordinator.duration
    }

    private func effects(of kind: RecordingEffectKind) -> [RecordingEffectSegment] {
        coordinator.project.effectSegments
            .filter { $0.kind == kind }
            .sorted { $0.startTime < $1.startTime }
    }

    private func color(for kind: RecordingEffectKind) -> Color {
        switch kind {
        case .zoom: .blue
        case .blur: .red
        case .speed: .teal
        }
    }

    private func icon(for segment: RecordingEffectSegment) -> String {
        switch segment.payload {
        case .zoom(let payload):
            payload.zoomLevel > 1.6 ? "wand.and.stars" : "magnifyingglass"
        case .blur:
            "drop.fill"
        case .speed:
            "speedometer"
        }
    }

    private func label(for segment: RecordingEffectSegment) -> String {
        switch segment.payload {
        case .zoom(let payload):
            String(format: "%.1fx", payload.zoomLevel)
        case .blur:
            "Blur"
        case .speed(let payload):
            payload.formattedRate
        }
    }

    /// Short segments are drawn wider than they last, without leaving the track.
    private func capsuleSpan(
        from start: TimeInterval, to end: TimeInterval, in trackWidth: Double
    ) -> (x: Double, width: Double) {
        let startX = timeToX(start, in: trackWidth)
        let width = max(28, timeToX(end, in: trackWidth) - startX)
        return (max(0, min(startX, trackWidth - width)), width)
    }

    private func timeToX(_ time: TimeInterval, in width: Double) -> Double {
        guard coordinator.duration > 0 else { return 0 }
        return (time / coordinator.duration) * width
    }

    private func xToTime(_ x: Double, in width: Double) -> TimeInterval {
        guard width > 0 else { return 0 }
        return (x / width) * coordinator.duration
    }
}
