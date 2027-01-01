import Foundation
import EditorKit
import EffectsKit
import ExportKit
import SharedKit

/// The export snapshot has no dependency on the editor's player or preview caches.
struct RecordingProjectExporter: Sendable {
    let project: RecordingProject
    var workerLaunch = CompositionWorker.Launch()
    var loadedTelemetry: CursorTelemetryData?

    static func needsCompositor(
        _ project: RecordingProject, cursor: Bool, keystrokes: Bool, captions: Bool
    ) -> Bool {
        project.backgroundStyle.enabled || project.effectSegments.contains { $0.kind != .speed }
            || !project.annotations.isEmpty || !project.speedLabels.isEmpty
            || cursor || project.hasVisibleCameraOverlay || keystrokes || captions
    }

    func export(
        format: ExportFormat,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL,
        progress: @escaping @Sendable (Double) -> Void,
        status: @escaping @Sendable (ExportStatus) -> Void,
        worker: CompositionWorker? = nil
    ) async throws -> URL {
        let data = if let worker {
            worker.telemetry
        } else {
            loadedTelemetry ?? project.cursorTelemetryURL.flatMap { try? CursorTelemetry.load(from: $0) }
        }
        let keystrokeTimeline = KeystrokeTimeline(events: data?.keystrokes ?? [])
        let telemetry = data.flatMap { $0.events.isEmpty ? nil : $0 }
        let shouldRenderCursorOverlay = project.showsCursor && telemetry != nil
        // A worker receives an already filtered snapshot. Filtering it again
        // without the transcript would remove a second, proportional slice.
        let captionTimeline = worker == nil ? project.captionVisibility.timeline : CaptionTimeline(cues: project.captions)
        let hasVisibleKeystrokeOverlay = project.keystrokeOverlay.enabled
            && keystrokeTimeline.hasVisibleEvents(shortcutsOnly: project.keystrokeOverlay.shortcutsOnly)
        let hasVisibleCaptions = project.captionStyle.enabled && !captionTimeline.isEmpty
        guard Self.needsCompositor(
            project, cursor: shouldRenderCursorOverlay,
            keystrokes: hasVisibleKeystrokeOverlay, captions: hasVisibleCaptions
        ) else {
            return try await exportWithoutCompositor(
                format: format, quality: quality, codec: codec, destination: destination,
                progress: progress, status: status
            )
        }

        if format == .mp4, worker == nil {
            let child = ChildProcessExit()
            do {
                try await ExportStaging.write(to: destination, cleanup: child.removeAfterExit) { url in
                    try await CompositionWorker(
                        project: project, visibleCaptions: captionTimeline.cues, telemetry: data, quality: quality.rawValue, codec: codec.rawValue,
                        destination: url, background: ForegroundMedia.backgroundExport
                    ).run(child: child, launch: workerLaunch, progress: progress, status: status)
                }
                return destination
            } catch is CompositionWorker.Unavailable {
                // The worker has exited and its staging folder has been removed.
                // Continue with the same snapshot, task priority and cancellation.
                try Task.checkCancellation()
            }
        }

        let cursorTimeline = (!project.zoomSegments.isEmpty || shouldRenderCursorOverlay)
            ? telemetry.map { data in
                let config = project.cursorSmoothing.enabled
                    ? project.cursorSmoothing : CursorSmoothingConfig(enabled: false)
                return CursorSmoother(telemetry: data, config: config)
                    .buildSmoothedTimeline(fps: 60, duration: project.videoDuration)
            } : nil
        let zoomInterpolator = project.zoomSegments.isEmpty ? nil : ZoomInterpolator(
            segments: project.zoomSegments, frameSize: project.videoSize, cursorTimeline: cursorTimeline
        )
        let blurEffects = project.effectSegments.filter { $0.kind == .blur }
        let cursorSprites = shouldRenderCursorOverlay
            ? VectorCursorRenderer.makeBank(targetHeight: project.cursorTargetHeight * CGFloat(project.clampedCursorScale))
            : nil
        let cursorOverlayProvider = shouldRenderCursorOverlay ? telemetry.map {
            CursorOverlayProvider(events: $0.events, hidesIdleCursor: project.hidesIdleCursor)
        } : nil

        switch format {
        case .mp4:
            return try await CompositorExporter.export(
                source: project.sourceVideoURL,
                project: project,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoomInterpolator,
                blurEffects: blurEffects,
                cursorSprites: cursorSprites,
                cursorOverlayProvider: cursorOverlayProvider,
                keystrokeTimeline: keystrokeTimeline,
                keystrokeOverlay: project.keystrokeOverlay,
                captionTimeline: captionTimeline,
                captionStyle: project.captionStyle,
                applyTrimRegions: true,
                destination: destination,
                quality: quality,
                codec: codec,
                audioMix: project.audioTracks,
                normalizeAudio: project.normalizeAudio,
                progress: progress,
                status: status
            )
        case .gif:
            return try await CompositorExporter.exportGIF(
                source: project.sourceVideoURL,
                project: project,
                cursorTimeline: cursorTimeline,
                zoomInterpolator: zoomInterpolator,
                blurEffects: blurEffects,
                cursorSprites: cursorSprites,
                cursorOverlayProvider: cursorOverlayProvider,
                keystrokeTimeline: keystrokeTimeline,
                keystrokeOverlay: project.keystrokeOverlay,
                captionTimeline: captionTimeline,
                captionStyle: project.captionStyle,
                applyTrimRegions: true,
                destination: destination,
                quality: quality,
                progress: progress,
                status: status
            )
        }
    }

    private func exportWithoutCompositor(
        format: ExportFormat,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL,
        progress: @escaping @Sendable (Double) -> Void,
        status: @escaping @Sendable (ExportStatus) -> Void
    ) async throws -> URL {
        if !project.trimRegions.isEmpty || project.hasSpeedChanges {
            switch format {
            case .mp4:
                return try await CutExporter.exportMP4(
                    source: project.sourceVideoURL,
                    trimRegions: project.trimRegions,
                    speedSegments: project.effectSegments.speedSegments,
                    quality: quality,
                    codec: codec,
                    audioMix: project.audioTracks,
                    normalizeAudio: project.normalizeAudio,
                    destination: destination,
                    progress: progress,
                    status: status
                )
            case .gif:
                return try await CutExporter.exportGIF(
                    source: project.sourceVideoURL,
                    trimRegions: project.trimRegions,
                    speedSegments: project.effectSegments.speedSegments,
                    quality: quality,
                    destination: destination,
                    progress: progress,
                    status: status
                )
            }
        }
        return try await VideoExporter.export(
            source: project.sourceVideoURL,
            options: ExportOptions(
                format: format,
                quality: quality,
                codec: codec,
                destination: destination,
                audioMix: project.audioTracks,
                normalizeAudio: project.normalizeAudio
            ),
            progress: progress,
            status: status
        )
    }
}
