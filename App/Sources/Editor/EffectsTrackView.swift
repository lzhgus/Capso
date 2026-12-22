import SwiftUI
import EditorKit
import MotionKit

struct EffectsTrackView: View {
    @Bindable var coordinator: EditorCoordinator
    @State private var activeDrag: TimelineDragState?

    static let timelineCoordinateSpace = "EffectsTrackView.timeline"

    private let laneHeight: Double = 24
    private let laneGap: Double = 4
    private let handleWidth: Double = 9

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

    private struct PartitionedLaneEffects {
        var zoomAnd3D: [RecordingEffectSegment] = []
        var blurAndSpotlight: [RecordingEffectSegment] = []
        var motionAndStickers: [RecordingEffectSegment] = []

        init(segments: [RecordingEffectSegment]) {
            for segment in segments {
                switch segment.kind {
                case .zoom, .motion3d:
                    zoomAnd3D.append(segment)
                case .blur, .spotlight:
                    blurAndSpotlight.append(segment)
                case .htmlOverlay, .sticker:
                    motionAndStickers.append(segment)
                case .speed:
                    // Speed segments are displayed on `cutSpeedFreezeLane` alongside cuts & freeze frames.
                    break
                }
            }
            zoomAnd3D.sort { $0.startTime < $1.startTime }
            blurAndSpotlight.sort { $0.startTime < $1.startTime }
            motionAndStickers.sort { $0.startTime < $1.startTime }
        }
    }

    var body: some View {
        let lanes = PartitionedLaneEffects(segments: coordinator.project.effectSegments)
        GeometryReader { geo in
            let trackWidth = max(1, geo.size.width - 12)

            ZStack(alignment: .leading) {
                VStack(spacing: laneGap) {
                    cutSpeedFreezeLane(trackWidth: trackWidth)
                    combinedEffectLane(
                        segments: lanes.zoomAnd3D,
                        title: "Zoom & 3D",
                        doubleClickKind: .zoom,
                        trackWidth: trackWidth
                    )
                    combinedEffectLane(
                        segments: lanes.blurAndSpotlight,
                        title: "Blur & Spotlight",
                        doubleClickKind: .blur,
                        trackWidth: trackWidth
                    )
                    subtitlesLane(trackWidth: trackWidth)
                    combinedEffectLane(
                        segments: lanes.motionAndStickers,
                        title: "Motion & Stickers",
                        doubleClickKind: .sticker,
                        trackWidth: trackWidth
                    )
                }

                if let snapTime = coordinator.activeSnapGuideTime {
                    let snapX = timeToX(snapTime, in: trackWidth)
                    Rectangle()
                        .fill(Color.yellow.opacity(0.85))
                        .frame(width: 1.5)
                        .offset(x: max(0, min(trackWidth - 1.5, snapX)))
                        .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: Self.timelineCoordinateSpace)
            .padding(6)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onTapGesture {
                coordinator.clearSelection()
            }
        }
        .frame(height: laneHeight * 5 + laneGap * 4 + 12)
        .animation(.default, value: coordinator.timelineStructureVersion)
    }

    // MARK: - Lane 1: Cut / Speed / Freeze

    private func cutSpeedFreezeLane(trackWidth: Double) -> some View {
        ZStack(alignment: .leading) {
            laneBackground(title: "Cut / Speed / Freeze")

            ForEach(coordinator.timelineCuts) { cut in
                cutSegmentView(cut, trackWidth: trackWidth)
            }

            ForEach(coordinator.project.speedSegments) { speed in
                speedSegmentView(speed, trackWidth: trackWidth)
            }

            ForEach(coordinator.project.freezeFrameSegments) { freeze in
                freezePinView(freeze, trackWidth: trackWidth)
            }
        }
        .frame(height: laneHeight)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { location in
            coordinator.addCut(at: xToTime(location.x, in: trackWidth))
        }
    }

    // MARK: - Combined Effect Lanes (Zoom & 3D, Blur & Spotlight, Motion & Stickers)

    private func combinedEffectLane(
        segments: [RecordingEffectSegment],
        title: String,
        doubleClickKind: RecordingEffectKind,
        trackWidth: Double
    ) -> some View {
        ZStack(alignment: .leading) {
            laneBackground(title: title)

            ForEach(segments) { segment in
                effectSegmentView(segment, trackWidth: trackWidth)
            }
        }
        .frame(height: laneHeight)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { location in
            let time = xToTime(location.x, in: trackWidth)
            switch doubleClickKind {
            case .zoom:
                coordinator.addZoomSegment(at: time)
            case .blur:
                coordinator.addBlurEffect(at: time)
            case .spotlight:
                coordinator.addSpotlightEffect(at: time)
            case .motion3d:
                coordinator.addMotion3DEffect(at: time)
            case .sticker:
                coordinator.addStickerEffect(at: time)
            case .htmlOverlay:
                if let first = BuiltInMotionTemplates.all.first {
                    coordinator.addHTMLOverlay(template: first, at: time)
                }
            case .speed:
                coordinator.addSpeedSegment(at: time)
            }
        }
    }

    // MARK: - Lane 4: Subtitles

    private func subtitleCueHit(at x: Double, trackWidth: Double) -> SubtitleCue? {
        for cue in coordinator.project.subtitleCues.reversed() {
            let startX = timeToX(cue.startTime, in: trackWidth)
            let endX = timeToX(cue.endTime, in: trackWidth)
            let width = max(24, endX - startX)
            if x >= startX && x <= startX + width {
                return cue
            }
        }
        return nil
    }

    private func subtitlesLane(trackWidth: Double) -> some View {
        let cues = coordinator.project.subtitleCues
        let selectedID = coordinator.selectedSubtitleCueID
        let selectedCue = selectedID.flatMap { id in cues.first(where: { $0.id == id }) }
        let duration = coordinator.duration
        let blockHeight = laneHeight - 4
        let blockY = (laneHeight - blockHeight) / 2

        return ZStack(alignment: .leading) {
            laneBackground(title: "Subtitles")

            // Draw all non-selected subtitle blocks in a single Canvas to avoid O(C)
            // SwiftUI subview/gesture/hover churn on every drag or slider tick.
            Canvas { context, size in
                guard duration > 0, !cues.isEmpty else { return }
                let fill = GraphicsContext.Shading.color(Color.green.opacity(0.52))
                let stroke = GraphicsContext.Shading.color(Color.white.opacity(0.2))
                for cue in cues where cue.id != selectedID {
                    let startX = (cue.startTime / duration) * trackWidth
                    let endX = (cue.endTime / duration) * trackWidth
                    let width = max(24, endX - startX)
                    let rect = CGRect(x: startX, y: blockY, width: width, height: blockHeight)
                    let path = Path(roundedRect: rect, cornerRadius: 4)
                    context.fill(path, with: fill)
                    context.stroke(path, with: stroke, lineWidth: 0.5)
                    if width > 32 && !cue.primaryText.isEmpty {
                        let textRect = rect.insetBy(dx: handleWidth + 2, dy: 0)
                        context.drawLayer { layer in
                            layer.clip(to: Path(textRect))
                            let text = Text(cue.primaryText)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.white)
                            layer.draw(
                                text,
                                at: CGPoint(x: textRect.midX, y: textRect.midY),
                                anchor: .center
                            )
                        }
                    }
                }
            }
            .frame(height: laneHeight)
            .allowsHitTesting(false)

            // Only the selected subtitle cue mounts full interactive resize handles + context menu.
            if let selectedCue {
                subtitleCueView(selectedCue, trackWidth: trackWidth)
            }
        }
        .frame(height: laneHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.timelineCoordinateSpace))
                .onChanged { value in
                    if activeDrag == nil {
                        guard let hit = subtitleCueHit(at: value.startLocation.x, trackWidth: trackWidth) else { return }
                        coordinator.beginUndoGroup(owner: .timelineDrag)
                        if coordinator.selectedSubtitleCueID != hit.id {
                            coordinator.selectSubtitleCue(hit.id)
                        }
                        _ = dragState(id: hit.id, action: .move, startTime: hit.startTime, endTime: hit.endTime)
                    }
                    guard let state = activeDrag, state.action == .move else { return }
                    let proposed = state.startTime + timeDelta(for: value.translation.width, in: trackWidth)
                    let snapped = coordinator.snapMovingSegmentStart(
                        proposed,
                        segmentDuration: state.endTime - state.startTime,
                        trackWidth: trackWidth,
                        excludingID: state.id
                    )
                    coordinator.moveSubtitleCue(id: state.id, to: snapped)
                }
                .onEnded { _ in
                    guard activeDrag != nil else { return }
                    activeDrag = nil
                    coordinator.clearSnapGuide()
                    coordinator.commitUndoGroup(owner: .timelineDrag)
                }
        )
        .onTapGesture(count: 2) { location in
            guard subtitleCueHit(at: location.x, trackWidth: trackWidth) == nil else { return }
            coordinator.addSubtitleCue(at: xToTime(location.x, in: trackWidth))
        }
        .onTapGesture(count: 1) { location in
            if let hit = subtitleCueHit(at: location.x, trackWidth: trackWidth) {
                coordinator.selectSubtitleCue(hit.id)
                coordinator.seek(to: hit.startTime, exact: true)
            } else {
                coordinator.clearSelection()
            }
        }
    }

    private func laneBackground(title: String) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.black.opacity(0.09))

            Text(coordinator.recordingText(title))
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.quaternary)
                .padding(.leading, 6)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Effect Segment View

    private func effectSegmentView(_ segment: RecordingEffectSegment, trackWidth: Double) -> some View {
        let startX = timeToX(segment.startTime, in: trackWidth)
        let endX = timeToX(segment.endTime, in: trackWidth)
        let width = max(26, endX - startX)
        let isSelected = coordinator.selectedEffectSegmentID == segment.id
        let color = segment.kind.accentColor

        return ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(color.opacity(isSelected ? 0.85 : 0.60))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(
                            isSelected ? Color.white.opacity(0.82) : Color.white.opacity(0.2),
                            lineWidth: isSelected ? 1.2 : 0.5
                        )
                )

            HStack(spacing: 4) {
                Image(systemName: icon(for: segment))
                    .font(.system(size: 8.5, weight: .semibold))
                Text(label(for: segment))
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                if case .speed(let payload) = segment.payload, payload.muteAudio {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 8, weight: .semibold))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, handleWidth + 2)
            .allowsHitTesting(false)

            HStack {
                resizeHandle(segment: segment, edge: .leading, trackWidth: trackWidth)
                Spacer()
                resizeHandle(segment: segment, edge: .trailing, trackWidth: trackWidth)
            }
        }
        .frame(width: width, height: laneHeight - 4)
        .offset(x: startX)
        .gesture(dragToMoveGesture(segment: segment, trackWidth: trackWidth))
        .onTapGesture {
            coordinator.selectEffect(segment.id)
        }
        .contextMenu {
            Button("Delete", role: .destructive) { coordinator.removeEffectSegment(id: segment.id) }
            if case .zoom = segment.payload {
                Divider()
                Menu("Zoom Level") {
                    ForEach([1.25, 1.5, 1.8, 2.0, 2.5, 3.0], id: \.self) { level in
                        Button(coordinator.effectMultiplier(level, importedFormat: "%.1fx")) {
                            coordinator.endEditTransaction()
                            coordinator.setZoomLevel(id: segment.id, level: level)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Cut / Speed / Freeze Segment Views

    private func cutSegmentView(_ cut: TrimRegion, trackWidth: Double) -> some View {
        let startX = timeToX(cut.startTime, in: trackWidth)
        let endX = timeToX(cut.endTime, in: trackWidth)
        let width = max(24, endX - startX)
        let isSelected = coordinator.selectedCutRegionID == cut.id

        return ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.orange.opacity(isSelected ? 0.88 : 0.64))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(
                            isSelected ? Color.white.opacity(0.8) : Color.white.opacity(0.2),
                            lineWidth: isSelected ? 1.2 : 0.5
                        )
                )

            HStack(spacing: 4) {
                Image(systemName: "scissors")
                    .font(.system(size: 8.5, weight: .semibold))
                Text(coordinator.recordingText("%.1fs", cut.duration))
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, handleWidth + 2)
            .allowsHitTesting(false)

            HStack {
                cutResizeHandle(cut: cut, edge: .leading, trackWidth: trackWidth)
                Spacer()
                cutResizeHandle(cut: cut, edge: .trailing, trackWidth: trackWidth)
            }
        }
        .frame(width: width, height: laneHeight - 4)
        .offset(x: startX)
        .gesture(cutDragGesture(cut: cut, trackWidth: trackWidth))
        .onTapGesture {
            coordinator.selectCut(cut.id)
        }
        .contextMenu {
            Button("Delete Cut", role: .destructive) { coordinator.removeTrimRegion(id: cut.id) }
        }
    }

    private func speedSegmentView(_ speed: SpeedSegment, trackWidth: Double) -> some View {
        let startX = timeToX(speed.startTime, in: trackWidth)
        let endX = timeToX(speed.endTime, in: trackWidth)
        let width = max(28, endX - startX)
        let isSelected = coordinator.selectedSpeedSegmentID == speed.id

        return ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.cyan.opacity(isSelected ? 0.85 : 0.60))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(
                            isSelected ? Color.white.opacity(0.85) : Color.white.opacity(0.2),
                            lineWidth: isSelected ? 1.2 : 0.5
                        )
                )

            HStack(spacing: 3) {
                Image(systemName: "gauge.with.needle")
                    .font(.system(size: 8.5, weight: .semibold))
                Text(coordinator.effectMultiplier(speed.rate, importedFormat: "%.2gx"))
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, handleWidth + 2)
            .allowsHitTesting(false)

            HStack {
                speedResizeHandle(speed: speed, edge: .leading, trackWidth: trackWidth)
                Spacer()
                speedResizeHandle(speed: speed, edge: .trailing, trackWidth: trackWidth)
            }
        }
        .frame(width: width, height: laneHeight - 4)
        .offset(x: startX)
        .gesture(speedDragGesture(speed: speed, trackWidth: trackWidth))
        .onTapGesture {
            coordinator.selectSpeed(speed.id)
        }
        .contextMenu {
            Menu(coordinator.recordingText("Playback Speed")) {
                ForEach([0.5, 1.5, 2.0, 3.0, 4.0], id: \.self) { rate in
                    Button(coordinator.effectMultiplier(rate, importedFormat: "%.2gx")) {
                        coordinator.setSpeedRate(id: speed.id, rate: rate)
                    }
                }
            }
            Divider()
            Button(coordinator.recordingText("Delete Speed"), role: .destructive) { coordinator.removeSpeedSegment(id: speed.id) }
        }
    }

    private func freezePinView(_ freeze: FreezeFrameSegment, trackWidth: Double) -> some View {
        let x = timeToX(freeze.sourceTime, in: trackWidth)
        let isSelected = coordinator.selectedFreezeSegmentID == freeze.id

        let pin = HStack(spacing: 2) {
            Image(systemName: "snowflake")
                .font(.system(size: 8.5, weight: .bold))
            Text(coordinator.recordingText("%.1fs", freeze.duration))
                .font(.system(size: 8.5, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 5)
        .frame(height: laneHeight - 4)
        .background(
            Capsule(style: .continuous)
                .fill(Color.mint.opacity(isSelected ? 0.92 : 0.72))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(isSelected ? Color.white : Color.white.opacity(0.25), lineWidth: isSelected ? 1.2 : 0.5)
                )
        )

        return Group {
            if coordinator.project.ownsSourceFile {
                pin.alignmentGuide(.leading) { size in
                    -max(0, min(trackWidth - size.width, x - size.width / 2))
                }
            } else {
                pin.offset(x: max(0, min(trackWidth - 42, x - 21)))
            }
        }
        .gesture(
            // Use the fixed timeline ancestor coordinate space so relayout/offset changes never skew drag deltas.
            DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.timelineCoordinateSpace))
                .onChanged { value in
                    if activeDrag == nil {
                        coordinator.beginUndoGroup(owner: .timelineDrag)
                    }
                    let state = dragState(id: freeze.id, action: .move, startTime: freeze.sourceTime, endTime: freeze.sourceTime)
                    let proposed = state.startTime + timeDelta(for: value.translation.width, in: trackWidth)
                    let snapped = coordinator.snapTime(proposed, trackWidth: trackWidth, excludingID: freeze.id)
                    coordinator.moveFreezeFrame(id: freeze.id, to: snapped)
                }
                .onEnded { _ in
                    activeDrag = nil
                    coordinator.clearSnapGuide()
                    coordinator.commitUndoGroup(owner: .timelineDrag)
                }
        )
        .onTapGesture {
            coordinator.selectFreeze(freeze.id)
            coordinator.seek(to: freeze.sourceTime, exact: true)
        }
        .contextMenu {
            Button(coordinator.recordingText("Delete Freeze Frame"), role: .destructive) {
                coordinator.removeFreezeFrame(id: freeze.id)
            }
        }
    }

    // MARK: - Subtitle Cue Segment View

    private func subtitleCueView(_ cue: SubtitleCue, trackWidth: Double) -> some View {
        let startX = timeToX(cue.startTime, in: trackWidth)
        let endX = timeToX(cue.endTime, in: trackWidth)
        let width = max(24, endX - startX)
        let isSelected = coordinator.selectedSubtitleCueID == cue.id

        return ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.green.opacity(isSelected ? 0.80 : 0.52))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(
                            isSelected ? Color.white.opacity(0.85) : Color.white.opacity(0.2),
                            lineWidth: isSelected ? 1.2 : 0.5
                        )
                )

            Text(cue.primaryText)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, handleWidth + 2)
                .allowsHitTesting(false)

            HStack {
                subtitleResizeHandle(cue: cue, edge: .leading, trackWidth: trackWidth)
                Spacer()
                subtitleResizeHandle(cue: cue, edge: .trailing, trackWidth: trackWidth)
            }
        }
        .frame(width: width, height: laneHeight - 4)
        .offset(x: startX)
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.timelineCoordinateSpace))
                .onChanged { value in
                    if activeDrag == nil {
                        coordinator.beginUndoGroup(owner: .timelineDrag)
                    }
                    if coordinator.selectedSubtitleCueID != cue.id {
                        coordinator.selectSubtitleCue(cue.id)
                    }
                    let state = dragState(id: cue.id, action: .move, startTime: cue.startTime, endTime: cue.endTime)
                    let proposed = state.startTime + timeDelta(for: value.translation.width, in: trackWidth)
                    let snapped = coordinator.snapMovingSegmentStart(
                        proposed,
                        segmentDuration: state.endTime - state.startTime,
                        trackWidth: trackWidth,
                        excludingID: cue.id
                    )
                    coordinator.moveSubtitleCue(id: cue.id, to: snapped)
                }
                .onEnded { _ in
                    activeDrag = nil
                    coordinator.clearSnapGuide()
                    coordinator.commitUndoGroup(owner: .timelineDrag)
                }
        )
        .onTapGesture {
            coordinator.selectSubtitleCue(cue.id)
            coordinator.seek(to: cue.startTime, exact: true)
        }
        .contextMenu {
            Button(coordinator.recordingText("Delete Subtitle"), role: .destructive) {
                coordinator.removeSubtitleCue(id: cue.id)
            }
        }
    }

    // MARK: - Resize & Move Gestures (with 6pt Snapping & Undo Coalescing)

    private func cutResizeHandle(cut: TrimRegion, edge: HorizontalEdge, trackWidth: Double) -> some View {
        resizeHandleChrome(isSelected: coordinator.selectedCutRegionID == cut.id)
            .frame(width: handleWidth, height: laneHeight - 4)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.timelineCoordinateSpace))
                    .onChanged { value in
                        if activeDrag == nil { coordinator.beginUndoGroup(owner: .timelineDrag) }
                        let action: TimelineDragAction = edge == .leading ? .resizeLeading : .resizeTrailing
                        let state = dragState(id: cut.id, action: action, startTime: cut.startTime, endTime: cut.endTime)
                        let delta = timeDelta(for: value.translation.width, in: trackWidth)
                        if edge == .leading {
                            let snapped = coordinator.snapTime(state.startTime + delta, trackWidth: trackWidth, excludingID: cut.id)
                            coordinator.resizeCutRegion(id: cut.id, newStart: snapped, exact: false)
                        } else {
                            let snapped = coordinator.snapTime(state.endTime + delta, trackWidth: trackWidth, excludingID: cut.id)
                            coordinator.resizeCutRegion(id: cut.id, newEnd: snapped, exact: false)
                        }
                    }
                    .onEnded { value in
                        if let state = activeDrag, state.id == cut.id {
                            let delta = timeDelta(for: value.translation.width, in: trackWidth)
                            if edge == .leading {
                                let snapped = coordinator.snapTime(state.startTime + delta, trackWidth: trackWidth, excludingID: cut.id)
                                coordinator.resizeCutRegion(id: cut.id, newStart: snapped, exact: true)
                            } else {
                                let snapped = coordinator.snapTime(state.endTime + delta, trackWidth: trackWidth, excludingID: cut.id)
                                coordinator.resizeCutRegion(id: cut.id, newEnd: snapped, exact: true)
                            }
                        }
                        activeDrag = nil
                        coordinator.clearSnapGuide()
                        coordinator.commitUndoGroup(owner: .timelineDrag)
                    }
            )
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
    }

    private func cutDragGesture(cut: TrimRegion, trackWidth: Double) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.timelineCoordinateSpace))
            .onChanged { value in
                if activeDrag == nil { coordinator.beginUndoGroup(owner: .timelineDrag) }
                if coordinator.selectedCutRegionID != cut.id {
                    coordinator.selectCut(cut.id)
                }
                let state = dragState(id: cut.id, action: .move, startTime: cut.startTime, endTime: cut.endTime)
                let proposed = state.startTime + timeDelta(for: value.translation.width, in: trackWidth)
                let snapped = coordinator.snapMovingSegmentStart(
                    proposed,
                    segmentDuration: state.endTime - state.startTime,
                    trackWidth: trackWidth,
                    excludingID: cut.id
                )
                coordinator.moveCutRegion(id: cut.id, to: snapped, exact: false)
            }
            .onEnded { value in
                if let state = activeDrag, state.id == cut.id, state.action == .move {
                    let proposed = state.startTime + timeDelta(for: value.translation.width, in: trackWidth)
                    let snapped = coordinator.snapMovingSegmentStart(
                        proposed,
                        segmentDuration: state.endTime - state.startTime,
                        trackWidth: trackWidth,
                        excludingID: cut.id
                    )
                    coordinator.moveCutRegion(id: cut.id, to: snapped, exact: true)
                }
                coordinator.commitExactSeekIfNeeded()
                coordinator.clearSnapGuide()
                activeDrag = nil
                coordinator.commitUndoGroup(owner: .timelineDrag)
            }
    }

    private func speedResizeHandle(speed: SpeedSegment, edge: HorizontalEdge, trackWidth: Double) -> some View {
        resizeHandleChrome(isSelected: coordinator.selectedSpeedSegmentID == speed.id)
            .frame(width: handleWidth, height: laneHeight - 4)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.timelineCoordinateSpace))
                    .onChanged { value in
                        if activeDrag == nil { coordinator.beginUndoGroup(owner: .timelineDrag) }
                        let action: TimelineDragAction = edge == .leading ? .resizeLeading : .resizeTrailing
                        let state = dragState(id: speed.id, action: action, startTime: speed.startTime, endTime: speed.endTime)
                        let delta = timeDelta(for: value.translation.width, in: trackWidth)
                        if edge == .leading {
                            let snapped = coordinator.snapTime(state.startTime + delta, trackWidth: trackWidth, excludingID: speed.id)
                            coordinator.resizeSpeedSegment(id: speed.id, newStart: snapped)
                        } else {
                            let snapped = coordinator.snapTime(state.endTime + delta, trackWidth: trackWidth, excludingID: speed.id)
                            coordinator.resizeSpeedSegment(id: speed.id, newEnd: snapped)
                        }
                    }
                    .onEnded { _ in
                        activeDrag = nil
                        coordinator.clearSnapGuide()
                        coordinator.commitUndoGroup(owner: .timelineDrag)
                    }
            )
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
    }

    private func speedDragGesture(speed: SpeedSegment, trackWidth: Double) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.timelineCoordinateSpace))
            .onChanged { value in
                if activeDrag == nil { coordinator.beginUndoGroup(owner: .timelineDrag) }
                if coordinator.selectedSpeedSegmentID != speed.id {
                    coordinator.selectSpeed(speed.id)
                }
                let state = dragState(id: speed.id, action: .move, startTime: speed.startTime, endTime: speed.endTime)
                let proposed = state.startTime + timeDelta(for: value.translation.width, in: trackWidth)
                let snapped = coordinator.snapMovingSegmentStart(
                    proposed,
                    segmentDuration: state.endTime - state.startTime,
                    trackWidth: trackWidth,
                    excludingID: speed.id
                )
                coordinator.moveSpeedSegment(id: speed.id, to: snapped)
            }
            .onEnded { _ in
                activeDrag = nil
                coordinator.clearSnapGuide()
                coordinator.commitUndoGroup(owner: .timelineDrag)
            }
    }

    private func subtitleResizeHandle(cue: SubtitleCue, edge: HorizontalEdge, trackWidth: Double) -> some View {
        resizeHandleChrome(isSelected: coordinator.selectedSubtitleCueID == cue.id)
            .frame(width: handleWidth, height: laneHeight - 4)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.timelineCoordinateSpace))
                    .onChanged { value in
                        if activeDrag == nil { coordinator.beginUndoGroup(owner: .timelineDrag) }
                        let action: TimelineDragAction = edge == .leading ? .resizeLeading : .resizeTrailing
                        let state = dragState(id: cue.id, action: action, startTime: cue.startTime, endTime: cue.endTime)
                        let delta = timeDelta(for: value.translation.width, in: trackWidth)
                        if edge == .leading {
                            let snapped = coordinator.snapTime(state.startTime + delta, trackWidth: trackWidth, excludingID: cue.id)
                            coordinator.resizeSubtitleCue(id: cue.id, newStart: snapped)
                        } else {
                            let snapped = coordinator.snapTime(state.endTime + delta, trackWidth: trackWidth, excludingID: cue.id)
                            coordinator.resizeSubtitleCue(id: cue.id, newEnd: snapped)
                        }
                    }
                    .onEnded { _ in
                        activeDrag = nil
                        coordinator.clearSnapGuide()
                        coordinator.commitUndoGroup(owner: .timelineDrag)
                    }
            )
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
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
                DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.timelineCoordinateSpace))
                    .onChanged { value in
                        if activeDrag == nil { coordinator.beginUndoGroup(owner: .timelineDrag) }
                        let action: TimelineDragAction = edge == .leading ? .resizeLeading : .resizeTrailing
                        let state = dragState(id: segment.id, action: action, startTime: segment.startTime, endTime: segment.endTime)
                        let delta = timeDelta(for: value.translation.width, in: trackWidth)
                        if edge == .leading {
                            let snapped = coordinator.snapTime(state.startTime + delta, trackWidth: trackWidth, excludingID: segment.id)
                            coordinator.resizeEffectSegment(id: segment.id, newStart: snapped)
                        } else {
                            let snapped = coordinator.snapTime(state.endTime + delta, trackWidth: trackWidth, excludingID: segment.id)
                            coordinator.resizeEffectSegment(id: segment.id, newEnd: snapped)
                        }
                    }
                    .onEnded { _ in
                        activeDrag = nil
                        coordinator.clearSnapGuide()
                        coordinator.commitUndoGroup(owner: .timelineDrag)
                    }
            )
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
    }

    private func dragToMoveGesture(segment: RecordingEffectSegment, trackWidth: Double) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.timelineCoordinateSpace))
            .onChanged { value in
                if activeDrag == nil { coordinator.beginUndoGroup(owner: .timelineDrag) }
                if coordinator.selectedEffectSegmentID != segment.id {
                    coordinator.selectEffect(segment.id)
                }
                let state = dragState(id: segment.id, action: .move, startTime: segment.startTime, endTime: segment.endTime)
                let proposed = state.startTime + timeDelta(for: value.translation.width, in: trackWidth)
                let snapped = coordinator.snapMovingSegmentStart(
                    proposed,
                    segmentDuration: state.endTime - state.startTime,
                    trackWidth: trackWidth,
                    excludingID: segment.id
                )
                coordinator.moveEffectSegment(id: segment.id, to: snapped)
            }
            .onEnded { _ in
                activeDrag = nil
                coordinator.clearSnapGuide()
                coordinator.commitUndoGroup(owner: .timelineDrag)
            }
    }

    private func resizeHandleChrome(isSelected: Bool) -> some View {
        Capsule(style: .continuous)
            .fill(Color.white.opacity(isSelected ? 0.95 : 0.68))
            .overlay {
                VStack(spacing: 1.5) {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 0.5)
                            .fill(Color.black.opacity(0.45))
                            .frame(width: 3, height: 1)
                    }
                }
            }
            .padding(.vertical, 1)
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

    private func icon(for segment: RecordingEffectSegment) -> String {
        switch segment.payload {
        case .zoom(let payload):
            payload.zoomLevel > 1.6 ? "wand.and.stars" : "magnifyingglass"
        case .blur:
            "drop.fill"
        case .spotlight:
            "light.max"
        case .motion3d:
            "cube"
        case .sticker:
            "face.smiling"
        case .htmlOverlay:
            "sparkles.rectangle.stack"
        case .speed:
            "speedometer"
        }
    }

    private func label(for segment: RecordingEffectSegment) -> String {
        switch segment.payload {
        case .zoom(let payload):
            coordinator.effectMultiplier(payload.zoomLevel, importedFormat: "%.1fx")
        case .blur:
            coordinator.recordingText("Blur")
        case .spotlight:
            coordinator.recordingText("Spotlight")
        case .motion3d:
            "3D"
        case .sticker(let payload):
            coordinator.stickerName(for: payload)
        case .htmlOverlay(let payload):
            coordinator.motionTemplateName(for: payload)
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
