import EditorKit
import Foundation
import Observation

extension RecordingEffectSegment {
    var blurTrack: BlurFollowTrack? {
        guard case .blur(let blur) = payload else { return nil }
        return blur.follow
    }

    var blurRuns: [BlurFollowTrack.Run] {
        guard endTime > startTime else { return [] }
        return blurTrack?.runs(in: startTime..<endTime) ?? []
    }
}

@MainActor @Observable
final class BlurFollowSession {
    enum OutsideReference { case playhead, box }

    var exportPrompt: BlurExportPrompt?
    var outsideReference: OutsideReference?
    var failure: BlurFollowAnalyzer.Failure?
    var duplicate: BlurFollowAnalyzer.Duplicate?
    var progress: Double?
    var revealEffects = UUID()
    var previewZoom = FrameTransform.identity
    var previewRect: NormalizedRect?
    @ObservationIgnored var analyzingSegment: RecordingEffectSegment?
    @ObservationIgnored var request: UUID?
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored var analyze = BlurFollowAnalyzer.analyzeForEditing(source:target:interval:referenceTime:progress:)

    deinit { task?.cancel() }

    func reset() {
        task?.cancel()
        task = nil
        request = nil
        analyzingSegment = nil
        progress = nil
        duplicate = nil
        outsideReference = nil
        failure = nil
        exportPrompt = nil
        previewRect = nil
    }

    func projectWillChange(from old: RecordingProject, to new: RecordingProject) {
        if exportPrompt?.warning != nil { exportPrompt = nil }
        guard old.effectSegments != new.effectSegments else { return }
        for segment in old.effectSegments where segment.blurTrack != nil {
            if !new.effectSegments.contains(segment) { BlurExportWarning.invalidate(segment.id) }
        }
        if let source = analyzingSegment, !new.effectSegments.contains(source) { reset() }
        duplicate = nil
        outsideReference = nil
        failure = nil
        previewRect = nil
    }
}

extension EditorCoordinator {
    func followBlur() {
        guard !isExporting, let segment = selectedEffectSegment, case .blur(let payload) = segment.payload,
              segment.duration > 0 else { return }
        let state = blurFollow
        state.reset()
        let boxTime = payload.boxTime ?? payload.follow?.referenceTime
        let reference = boxTime ?? currentTime
        guard segment.contains(reference) else {
            state.outsideReference = boxTime == nil ? .playhead : .box
            return
        }
        pause()
        seek(to: reference)
        let interval = segment.startTime...segment.endTime
        let source = project.sourceVideoURL
        let target = payload.follow?.target ?? payload.rect
        let id = UUID()
        state.request = id
        state.analyzingSegment = segment
        state.progress = 0
        let analyze = state.analyze
        let progress: @Sendable (Double) -> Void = { [weak state] value in
            Task { @MainActor in
                guard let state, state.request == id, let last = state.progress, value - last >= 0.01 else { return }
                state.progress = value
            }
        }
        // The decoder never owns the window or player. The request token also
        // protects a second analysis started while the first one is unwinding.
        state.task = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                try await analyze(source, target, interval, reference, progress)
            }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.blurFollow.request == id, !Task.isCancelled else { return }
            let pending = self.blurFollow.exportPrompt
            self.blurFollow.task = nil
            self.blurFollow.reset()
            guard self.selectedEffectSegment == segment, !self.isExporting else { return }
            switch result {
            case .success(let track):
                self.mutateProject { project in
                    guard let index = project.effectSegments.firstIndex(of: segment) else { return }
                    project.effectSegments[index].payload = .blur(
                        .init(follow: track, radius: payload.radius, boxTime: payload.boxTime)
                    )
                }
                if let pending {
                    self.requestExport(pending.destination, perform: pending.perform)
                }
            case .failure(let error as BlurFollowAnalyzer.Duplicate):
                self.pause()
                self.seek(to: error.time)
                self.blurFollow.duplicate = error
                self.blurFollow.failure = .nonUniqueContent
            case .failure(is CancellationError): break
            case .failure(let error):
                self.blurFollow.failure = error as? BlurFollowAnalyzer.Failure ?? .unreadableVideo
            }
        }
    }

    func stopFollowingBlur() {
        blurFollow.reset()
        guard let segment = selectedEffectSegment, let track = segment.blurTrack,
              case .blur(let payload) = segment.payload else { return }
        mutateProject { project in
            guard let index = project.effectSegments.firstIndex(of: segment) else { return }
            project.effectSegments[index].payload = .blur(
                .init(rect: track.target, radius: payload.radius, boxTime: payload.boxTime ?? track.referenceTime)
            )
        }
    }

    func reviewBlur(id: UUID, time: Double) {
        pause()
        selectedCutRegionID = nil
        selectedEffectSegmentID = id
        seek(to: time)
        blurFollow.revealEffects = UUID()
    }
}
