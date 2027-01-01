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

    /// Retain the motion estimates on either side of each sighting. A run
    /// with only estimates and no sighting cannot form a part by itself.
    var foundRanges: [Range<Double>] {
        var result: [Range<Double>] = []
        var start: Double?
        var found = false
        for run in blurRuns {
            if run.state == .unknown {
                if let start, found { result.append(start..<run.range.lowerBound) }
                start = nil
                found = false
            } else {
                if start == nil { start = run.range.lowerBound }
                if run.state == .visible { found = true }
            }
        }
        if let start, found { result.append(start..<endTime) }
        return result
    }
}

@MainActor @Observable
final class BlurFollowSession {
    struct Review {
        let parts: Int
        let edges: [(id: UUID, time: Double, after: Bool)]
        var index = 0
    }

    var review: Review?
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
        failure = nil
        review = nil
        previewRect = nil
    }

    func projectWillChange(from old: RecordingProject, to new: RecordingProject) {
        review = nil
        guard old.effectSegments != new.effectSegments else { return }
        for segment in old.effectSegments where segment.blurTrack != nil {
            if !new.effectSegments.contains(segment) { BlurExportWarning.invalidate(segment.id) }
        }
        if let source = analyzingSegment, !new.effectSegments.contains(source) { reset() }
        duplicate = nil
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
        let reference: Double
        if let track = payload.follow {
            guard let original = track.referenceTime else {
                state.failure = .noTrackableContent
                return
            }
            reference = original
        } else {
            guard segment.contains(currentTime) else {
                state.failure = .invalidRegion
                return
            }
            reference = currentTime
        }
        // A shortened part may no longer include the original reference.
        // Verify it again without changing the boundaries of the user's edit.
        let interval = min(segment.startTime, reference)...max(segment.endTime, reference)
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
            self.blurFollow.reset()
            guard self.selectedEffectSegment == segment, !self.isExporting else { return }
            switch result {
            case .success(let track):
                self.mutateProject { project in
                    guard let index = project.effectSegments.firstIndex(of: segment) else { return }
                    project.effectSegments[index].payload = .blur(.init(follow: track, radius: payload.radius))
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
            project.effectSegments[index].payload = .blur(.init(rect: track.target, radius: payload.radius))
        }
    }

    func reviewBlur(id: UUID, time: Double) {
        pause()
        selectedCutRegionID = nil
        selectedEffectSegmentID = id
        seek(to: time)
        blurFollow.revealEffects = UUID()
    }

    func keepFoundBlur() {
        guard let segment = selectedEffectSegment, !isExporting else { return }
        let ranges = segment.foundRanges
        guard !ranges.isEmpty else { return }
        var edges: [(UUID, Double, Bool)] = []
        let parts = ranges.enumerated().map { index, range in
            var part = segment
            if index > 0 { part.id = UUID() }
            part.startTime = range.lowerBound
            // Segment ends are inclusive. Leave the next sample unblurred.
            if range.upperBound < segment.endTime {
                part.endTime = range.upperBound.nextDown
                edges.append((part.id, range.upperBound, true))
            }
            if range.lowerBound > segment.startTime {
                // Seek inside the preceding held sample, including VFR media.
                let ticks = (range.lowerBound * Double(Self.seekScale)).rounded(.up)
                let before = max(0, (ticks - 1) / Double(Self.seekScale))
                edges.append((part.id, before.nextDown, false))
            }
            return part
        }
        guard !edges.isEmpty else { return }
        mutateProject { project in
            guard let index = project.effectSegments.firstIndex(of: segment) else { return }
            project.effectSegments.replaceSubrange(index...index, with: parts)
        }
        showBlurEdge(.init(parts: parts.count, edges: edges))
    }

    func showBlurEdge(_ review: BlurFollowSession.Review) {
        guard review.edges.indices.contains(review.index) else {
            blurFollow.review = nil
            return
        }
        let edge = review.edges[review.index]
        reviewBlur(id: edge.id, time: edge.time)
        blurFollow.review = review
    }
}
