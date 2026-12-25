import SwiftUI
import EditorKit
import MotionKit

struct EffectsTrackView: View {
    @Bindable var coordinator: EditorCoordinator
    @State private var activeDrag: TimelineDragState?

    static let timelineCoordinateSpace = "EffectsTrackView.timeline"
    static let laneHeight: Double = 24
    static let laneGap: Double = 4
    static let preferredHeight: Double = laneHeight * 5 + laneGap * 4

    private let laneHeight: Double = EffectsTrackView.laneHeight
    private let laneGap: Double = EffectsTrackView.laneGap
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

    var body: some View {
        let timeline = coordinator.timelineSlice
        let lanes = timeline.partitionedLaneEffects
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

                if let snapTime = timeline.activeSnapGuideTime {
                    let snapX = timeToX(snapTime, in: trackWidth)
                    Rectangle()
                        .fill(Color.yellow.opacity(0.85))
                        .frame(width: 1.5)
                        .offset(x: max(0, min(trackWidth - 1.5, snapX)))
                        .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: Self.timelineCoordinateSpace)
            .padding(.horizontal, 6)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onTapGesture {
                guard !coordinator.isExporting else { return }
                coordinator.clearSelection()
            }
        }
        .frame(height: Self.preferredHeight)
        .disabled(coordinator.isExporting)
        .allowsHitTesting(!coordinator.isExporting)
        .animation(.default, value: timeline.timelineStructureVersion)
    }

    // MARK: - Lane 1: Cut / Speed / Freeze

    private func cutSpeedFreezeLane(trackWidth: Double) -> some View {
        let timeline = coordinator.timelineSlice
        return ZStack(alignment: .leading) {
            laneBackground(title: "Cut / Speed / Freeze")

            ForEach(timeline.timelineCuts) { cut in
                cutSegmentView(cut, trackWidth: trackWidth)
            }

            ForEach(timeline.speedSegments) { speed in
                speedSegmentView(speed, trackWidth: trackWidth)
            }

            ForEach(timeline.freezeFrameSegments) { freeze in
                freezePinView(freeze, trackWidth: trackWidth)
            }
        }
        .frame(height: laneHeight)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { location in
            guard !coordinator.isExporting else { return }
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
            guard !coordinator.isExporting else { return }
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
        for cue in coordinator.captionSlice.subtitleCues.reversed() {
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
        let captions = coordinator.captionSlice
        let cues = captions.subtitleCues
        let selectedID = captions.selectedSubtitleCueID
        let selectedCue = selectedID.flatMap { id in cues.first(where: { $0.id == id }) }
        let duration = coordinator.playbackSlice.duration
        let blockHeight = laneHeight - 4
        let blockY = (laneHeight - blockHeight) / 2

        return ZStack(alignment: .leading) {
            laneBackground(title: "Subtitles")

            // Draw all non-selected subtitle blocks in a single Canvas with a batched
            // Path fill/stroke and lightweight context clips (no per-cue offscreen layers).
            Canvas { context, size in
                guard duration > 0, !cues.isEmpty else { return }
                let fill = GraphicsContext.Shading.color(Color.green.opacity(0.52))
                let stroke = GraphicsContext.Shading.color(Color.white.opacity(0.2))
                let corner = CGSize(width: 4, height: 4)
                var blocksPath = Path()
                var labelItems: [(rect: CGRect, text: String)] = []

                for cue in cues where cue.id != selectedID {
                    let startX = (cue.startTime / duration) * trackWidth
                    let endX = (cue.endTime / duration) * trackWidth
                    let width = max(24, endX - startX)
                    let rect = CGRect(x: startX, y: blockY, width: width, height: blockHeight)
                    blocksPath.addRoundedRect(in: rect, cornerSize: corner)
                    if width > 32 && !cue.primaryText.isEmpty {
                        let textRect = rect.insetBy(dx: handleWidth + 2, dy: 0)
                        if textRect.width >= 8 {
                            labelItems.append((textRect, cue.primaryText))
                        }
                    }
                }
                if !blocksPath.isEmpty {
                    context.fill(blocksPath, with: fill)
                    context.stroke(blocksPath, with: stroke, lineWidth: 0.5)
                }
                for item in labelItems {
                    var clipped = context
                    clipped.clip(to: Path(item.rect))
                    let text = Text(item.text)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white)
                    clipped.draw(
                        text,
                        at: CGPoint(x: item.rect.midX, y: item.rect.midY),
                        anchor: .center
                    )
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
                    guard !coordinator.isExporting else { return }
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
            guard !coordinator.isExporting else { return }
            guard subtitleCueHit(at: location.x, trackWidth: trackWidth) == nil else { return }
            coordinator.addSubtitleCue(at: xToTime(location.x, in: trackWidth))
        }
        .onTapGesture(count: 1) { location in
            guard !coordinator.isExporting else { return }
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

    private func segmentChip<LabelContent: View>(
        startTime: TimeInterval,
        endTime: TimeInterval,
        minWidth: Double,
        color: Color,
        fillOpacity: Double,
        selectedStrokeOpacity: Double,
        isSelected: Bool,
        trackWidth: Double,
        @ViewBuilder label: () -> LabelContent,
        @ViewBuilder leadingHandle: () -> some View,
        @ViewBuilder trailingHandle: () -> some View
    ) -> some View {
        let startX = timeToX(startTime, in: trackWidth)
        let endX = timeToX(endTime, in: trackWidth)
        let width = max(minWidth, endX - startX)

        return ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(color.opacity(fillOpacity))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(
                            isSelected ? Color.white.opacity(selectedStrokeOpacity) : Color.white.opacity(0.2),
                            lineWidth: isSelected ? 1.2 : 0.5
                        )
                )

            label()
                .foregroundStyle(.white)
                .padding(.horizontal, handleWidth + 2)
                .allowsHitTesting(false)

            HStack {
                leadingHandle()
                Spacer()
                trailingHandle()
            }
        }
        .frame(width: width, height: laneHeight - 4)
        .offset(x: startX)
    }

    private func effectSegmentView(_ segment: RecordingEffectSegment, trackWidth: Double) -> some View {
        let isSelected = coordinator.selectedEffectSegmentID == segment.id
        return segmentChip(
            startTime: segment.startTime,
            endTime: segment.endTime,
            minWidth: 26,
            color: segment.kind.accentColor,
            fillOpacity: isSelected ? 0.85 : 0.60,
            selectedStrokeOpacity: 0.82,
            isSelected: isSelected,
            trackWidth: trackWidth,
            label: {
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
            },
            leadingHandle: {
                segmentResizeHandle(
                    id: segment.id,
                    startTime: segment.startTime,
                    endTime: segment.endTime,
                    isSelected: isSelected,
                    edge: .leading,
                    trackWidth: trackWidth,
                    onResize: { coordinator.resizeEffectSegment(id: segment.id, newStart: $0) }
                )
            },
            trailingHandle: {
                segmentResizeHandle(
                    id: segment.id,
                    startTime: segment.startTime,
                    endTime: segment.endTime,
                    isSelected: isSelected,
                    edge: .trailing,
                    trackWidth: trackWidth,
                    onResize: { coordinator.resizeEffectSegment(id: segment.id, newEnd: $0) }
                )
            }
        )
        .gesture(
            segmentMoveGesture(
                id: segment.id,
                startTime: segment.startTime,
                endTime: segment.endTime,
                isCurrentlySelected: { coordinator.selectedEffectSegmentID == segment.id },
                trackWidth: trackWidth,
                select: { coordinator.selectEffect(segment.id) },
                onMove: { coordinator.moveEffectSegment(id: segment.id, to: $0) }
            )
        )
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
        let isSelected = coordinator.selectedCutRegionID == cut.id
        return segmentChip(
            startTime: cut.startTime,
            endTime: cut.endTime,
            minWidth: 24,
            color: .orange,
            fillOpacity: isSelected ? 0.88 : 0.64,
            selectedStrokeOpacity: 0.8,
            isSelected: isSelected,
            trackWidth: trackWidth,
            label: {
                HStack(spacing: 4) {
                    Image(systemName: "scissors")
                        .font(.system(size: 8.5, weight: .semibold))
                    Text(coordinator.recordingText("%.1fs", cut.duration))
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                }
            },
            leadingHandle: {
                segmentResizeHandle(
                    id: cut.id,
                    startTime: cut.startTime,
                    endTime: cut.endTime,
                    isSelected: isSelected,
                    edge: .leading,
                    trackWidth: trackWidth,
                    onResize: { coordinator.resizeCutRegion(id: cut.id, newStart: $0, exact: false) },
                    onResizeEnd: { coordinator.resizeCutRegion(id: cut.id, newStart: $0, exact: true) }
                )
            },
            trailingHandle: {
                segmentResizeHandle(
                    id: cut.id,
                    startTime: cut.startTime,
                    endTime: cut.endTime,
                    isSelected: isSelected,
                    edge: .trailing,
                    trackWidth: trackWidth,
                    onResize: { coordinator.resizeCutRegion(id: cut.id, newEnd: $0, exact: false) },
                    onResizeEnd: { coordinator.resizeCutRegion(id: cut.id, newEnd: $0, exact: true) }
                )
            }
        )
        .gesture(
            segmentMoveGesture(
                id: cut.id,
                startTime: cut.startTime,
                endTime: cut.endTime,
                isCurrentlySelected: { coordinator.selectedCutRegionID == cut.id },
                trackWidth: trackWidth,
                select: { coordinator.selectCut(cut.id) },
                onMove: { coordinator.moveCutRegion(id: cut.id, to: $0, exact: false) },
                onMoveEnd: {
                    coordinator.moveCutRegion(id: cut.id, to: $0, exact: true)
                    coordinator.commitExactSeekIfNeeded()
                }
            )
        )
        .onTapGesture {
            coordinator.selectCut(cut.id)
        }
        .contextMenu {
            Button("Delete Cut", role: .destructive) { coordinator.removeTrimRegion(id: cut.id) }
        }
    }

    private func speedSegmentView(_ speed: SpeedSegment, trackWidth: Double) -> some View {
        let isSelected = coordinator.selectedSpeedSegmentID == speed.id
        return segmentChip(
            startTime: speed.startTime,
            endTime: speed.endTime,
            minWidth: 28,
            color: .cyan,
            fillOpacity: isSelected ? 0.85 : 0.60,
            selectedStrokeOpacity: 0.85,
            isSelected: isSelected,
            trackWidth: trackWidth,
            label: {
                HStack(spacing: 3) {
                    Image(systemName: "gauge.with.needle")
                        .font(.system(size: 8.5, weight: .semibold))
                    Text(coordinator.effectMultiplier(speed.rate, importedFormat: "%.2gx"))
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                }
            },
            leadingHandle: {
                segmentResizeHandle(
                    id: speed.id,
                    startTime: speed.startTime,
                    endTime: speed.endTime,
                    isSelected: isSelected,
                    edge: .leading,
                    trackWidth: trackWidth,
                    onResize: { coordinator.resizeSpeedSegment(id: speed.id, newStart: $0) }
                )
            },
            trailingHandle: {
                segmentResizeHandle(
                    id: speed.id,
                    startTime: speed.startTime,
                    endTime: speed.endTime,
                    isSelected: isSelected,
                    edge: .trailing,
                    trackWidth: trackWidth,
                    onResize: { coordinator.resizeSpeedSegment(id: speed.id, newEnd: $0) }
                )
            }
        )
        .gesture(
            segmentMoveGesture(
                id: speed.id,
                startTime: speed.startTime,
                endTime: speed.endTime,
                isCurrentlySelected: { coordinator.selectedSpeedSegmentID == speed.id },
                trackWidth: trackWidth,
                select: { coordinator.selectSpeed(speed.id) },
                onMove: { coordinator.moveSpeedSegment(id: speed.id, to: $0) }
            )
        )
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
            if coordinator.ownsSourceFile {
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
                    guard !coordinator.isExporting else { return }
                    if activeDrag == nil {
                        coordinator.beginUndoGroup(owner: .timelineDrag)
                    }
                    let state = dragState(id: freeze.id, action: .move, startTime: freeze.sourceTime, endTime: freeze.sourceTime)
                    let proposed = state.startTime + timeDelta(for: value.translation.width, in: trackWidth)
                    let snapped = coordinator.snapTime(proposed, trackWidth: trackWidth, excludingID: freeze.id)
                    coordinator.moveFreezeFrame(id: freeze.id, to: snapped)
                }
                .onEnded { _ in
                    guard activeDrag != nil else { return }
                    activeDrag = nil
                    coordinator.clearSnapGuide()
                    coordinator.commitUndoGroup(owner: .timelineDrag)
                }
        )
        .onTapGesture {
            guard !coordinator.isExporting else { return }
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
        let isSelected = coordinator.selectedSubtitleCueID == cue.id
        return segmentChip(
            startTime: cue.startTime,
            endTime: cue.endTime,
            minWidth: 24,
            color: .green,
            fillOpacity: isSelected ? 0.80 : 0.52,
            selectedStrokeOpacity: 0.85,
            isSelected: isSelected,
            trackWidth: trackWidth,
            label: {
                Text(cue.primaryText)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            },
            leadingHandle: {
                segmentResizeHandle(
                    id: cue.id,
                    startTime: cue.startTime,
                    endTime: cue.endTime,
                    isSelected: isSelected,
                    edge: .leading,
                    trackWidth: trackWidth,
                    onResize: { coordinator.resizeSubtitleCue(id: cue.id, newStart: $0) }
                )
            },
            trailingHandle: {
                segmentResizeHandle(
                    id: cue.id,
                    startTime: cue.startTime,
                    endTime: cue.endTime,
                    isSelected: isSelected,
                    edge: .trailing,
                    trackWidth: trackWidth,
                    onResize: { coordinator.resizeSubtitleCue(id: cue.id, newEnd: $0) }
                )
            }
        )
        .gesture(
            segmentMoveGesture(
                id: cue.id,
                startTime: cue.startTime,
                endTime: cue.endTime,
                isCurrentlySelected: { coordinator.selectedSubtitleCueID == cue.id },
                trackWidth: trackWidth,
                select: { coordinator.selectSubtitleCue(cue.id) },
                onMove: { coordinator.moveSubtitleCue(id: cue.id, to: $0) }
            )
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

    private func segmentResizeHandle(
        id: UUID,
        startTime: TimeInterval,
        endTime: TimeInterval,
        isSelected: Bool,
        edge: HorizontalEdge,
        trackWidth: Double,
        onResize: @escaping (TimeInterval) -> Void,
        onResizeEnd: ((TimeInterval) -> Void)? = nil
    ) -> some View {
        resizeHandleChrome(isSelected: isSelected)
            .frame(width: handleWidth, height: laneHeight - 4)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.timelineCoordinateSpace))
                    .onChanged { value in
                        guard !coordinator.isExporting else { return }
                        if activeDrag == nil { coordinator.beginUndoGroup(owner: .timelineDrag) }
                        let action: TimelineDragAction = edge == .leading ? .resizeLeading : .resizeTrailing
                        let state = dragState(id: id, action: action, startTime: startTime, endTime: endTime)
                        let delta = timeDelta(for: value.translation.width, in: trackWidth)
                        let anchor = edge == .leading ? state.startTime : state.endTime
                        let snapped = coordinator.snapTime(anchor + delta, trackWidth: trackWidth, excludingID: id)
                        onResize(snapped)
                    }
                    .onEnded { value in
                        guard activeDrag != nil else { return }
                        if !coordinator.isExporting, let onResizeEnd, let state = activeDrag, state.id == id {
                            let delta = timeDelta(for: value.translation.width, in: trackWidth)
                            let anchor = edge == .leading ? state.startTime : state.endTime
                            let snapped = coordinator.snapTime(anchor + delta, trackWidth: trackWidth, excludingID: id)
                            onResizeEnd(snapped)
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

    private func segmentMoveGesture(
        id: UUID,
        startTime: TimeInterval,
        endTime: TimeInterval,
        isCurrentlySelected: @escaping () -> Bool,
        trackWidth: Double,
        select: @escaping () -> Void,
        onMove: @escaping (TimeInterval) -> Void,
        onMoveEnd: ((TimeInterval) -> Void)? = nil
    ) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.timelineCoordinateSpace))
            .onChanged { value in
                guard !coordinator.isExporting else { return }
                if activeDrag == nil { coordinator.beginUndoGroup(owner: .timelineDrag) }
                if !isCurrentlySelected() { select() }
                let state = dragState(id: id, action: .move, startTime: startTime, endTime: endTime)
                let proposed = state.startTime + timeDelta(for: value.translation.width, in: trackWidth)
                let snapped = coordinator.snapMovingSegmentStart(
                    proposed,
                    segmentDuration: state.endTime - state.startTime,
                    trackWidth: trackWidth,
                    excludingID: id
                )
                onMove(snapped)
            }
            .onEnded { value in
                guard activeDrag != nil else { return }
                if !coordinator.isExporting, let onMoveEnd, let state = activeDrag, state.id == id, state.action == .move {
                    let proposed = state.startTime + timeDelta(for: value.translation.width, in: trackWidth)
                    let snapped = coordinator.snapMovingSegmentStart(
                        proposed,
                        segmentDuration: state.endTime - state.startTime,
                        trackWidth: trackWidth,
                        excludingID: id
                    )
                    onMoveEnd(snapped)
                }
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

    /// Returns the active drag baseline for `id`/`action` without disturbing the caller's
    /// `.timelineDrag` undo group owner.
    private func dragState(
        id: UUID,
        action: TimelineDragAction,
        startTime: TimeInterval,
        endTime: TimeInterval
    ) -> TimelineDragState {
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

    private func timeToX(_ time: TimeInterval, in width: Double) -> Double {
        guard coordinator.duration > 0 else { return 0 }
        return (time / coordinator.duration) * width
    }

    private func xToTime(_ x: Double, in width: Double) -> TimeInterval {
        guard width > 0 else { return 0 }
        return (x / width) * coordinator.duration
    }
}
