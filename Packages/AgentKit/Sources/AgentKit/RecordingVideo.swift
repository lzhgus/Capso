import CoreGraphics
import Foundation
import os
import SharedKit

private let timing = OSSignposter(subsystem: "com.awesomemacapps.capso", category: "AgentRecording")

/// Keep one frame during a review only. Compare the decoder's full pixel data
/// off the main actor. Unknown formats and missing buffers always require OCR.
private actor PreviousFrame {
    private var last: CGImage?

    func matches(_ image: CGImage) -> Bool {
        defer { last = image }
        guard let last, last.width == image.width, last.height == image.height,
              last.bytesPerRow == image.bytesPerRow, last.bitsPerPixel == image.bitsPerPixel,
              last.bitsPerComponent == image.bitsPerComponent, last.bitmapInfo == image.bitmapInfo,
              last.renderingIntent == image.renderingIntent, last.decode == nil, image.decode == nil,
              let a = last.colorSpace, let b = image.colorSpace, a.model == .rgb, CFEqual(a, b),
              let left = last.dataProvider?.data, let right = image.dataProvider?.data,
              CFDataGetLength(left) == image.height * image.bytesPerRow else { return false }
        return CFEqual(left, right)
    }
}

/// A review stores only its returned key frames. With hiding off the caller
/// owns this object for one request only. Comparison state dies with the task.
@MainActor
final class FrameReview {
    private(set) var images: [JSON] = []
    private(set) var times: [JSON] = []
    private(set) var complete = false
    private(set) var withheld = false
    private(set) var interrupted = false
    private var task: Task<Void, Never>?

    static func samples(duration: Double) -> [Double] {
        let last = max(0, duration - 1.0 / 30)
        if last > 117 { return (0..<39).map { Double($0) * last / 39 } + [last] }
        return Array(stride(from: 0, to: last, by: 3)) + [last]
    }

    func start(saved: SavedRecording, marks: [Double], policy: CapturePolicy, captures: CaptureTools,
               foregroundBusy: @escaping @MainActor () -> Bool, changed: @escaping @MainActor () -> Void) {
        guard task == nil else { return }
        let keys = RecordingTools.times(marks: marks, duration: saved.duration)
        let samples = policy.hideCredentials ? Self.samples(duration: saved.duration).filter { !keys.contains($0) } : []
        task = Task(priority: .utility) {
            let interval = timing.beginInterval("Review", id: timing.makeSignpostID())
            defer {
                timing.endInterval("Review", interval)
                complete = true
                changed()
            }
            let previous = PreviousFrame()
            var lastKey: JSON?
            for (index, time) in (keys + samples).enumerated() {
                let keyFrame = index < keys.count
                if !keyFrame && withheld { return }
                do {
                    try Task.checkCancellation()
                    // Let an in-flight recognition finish, but do not start another during user work.
                    while foregroundBusy() { try await Task.sleep(for: .milliseconds(250)) }
                    guard try await captures.policy() == policy else { interrupted = true; return }
                    guard let image = await saved.frame(time) else { throw AgentFailure.recognition }
                    try Task.checkCancellation()
                    if policy.hideCredentials, await previous.matches(image) {
                        if !keyFrame { continue }
                        if let lastKey {
                            images.append(lastKey)
                            times.append(.number(time))
                            continue
                        }
                    }
                    let frame = try await captures.recordingFrame(image, config: policy, keyFrame: keyFrame)
                    lastKey = frame.image
                    if frame.sensitive { withheld = true }
                    if let image = frame.image {
                        images.append(image)
                        times.append(.number(time))
                    }
                } catch is CancellationError {
                    interrupted = true
                    return
                } catch AgentFailure.changed {
                    interrupted = true
                    return
                } catch {
                    lastKey = nil
                    if policy.hideCredentials { withheld = true }
                }
            }
        }
    }

    func cancel() { task?.cancel() }
}

@MainActor
final class RecordingVideo {
    let saved: SavedRecording
    private let files: RecordingExports?
    private var masked: FrameReview?
    private var rendering: Task<Void, Never>?
    private var stage: URL?
    private var delivered: URL?
    private var deliveredFingerprint: UploadFingerprint?

    func reviewedMovie(expires: ContinuousClock.Instant) throws -> ReviewedMovie {
        guard !revoked, hidden, let masked, masked.complete, !masked.interrupted, !masked.withheld,
              let delivered, let deliveredFingerprint else { throw AgentUploadFailure.review }
        guard try UploadFingerprint(delivered) == deliveredFingerprint else { throw AgentUploadFailure.changed }
        return ReviewedMovie(file: delivered, fingerprint: deliveredFingerprint, duration: saved.duration, expires: expires)
    }

    private var failed = false
    private var progress = 0.0
    private var hidden = true
    private var revoked = false
    private var blocked: Bool { hidden && masked?.withheld == true }

    init(_ saved: SavedRecording, files: RecordingExports?) {
        self.saved = saved
        self.files = files
    }

    func review(policy: CapturePolicy, marks: [Double], captures: CaptureTools,
                foregroundBusy: @escaping @MainActor () -> Bool, changed: @escaping @MainActor () -> Void) -> FrameReview {
        hidden = policy.hideCredentials
        if !hidden || masked?.interrupted == true {
            if masked?.complete == false || masked?.interrupted == true {
                masked?.cancel()
                masked = nil
            }
        }
        let review = hidden ? masked ?? FrameReview() : FrameReview()
        if hidden { masked = review }
        review.start(saved: saved, marks: marks, policy: policy, captures: captures,
                     foregroundBusy: foregroundBusy) { [weak self] in
            if self?.blocked == true { self?.cancelExport() }
            changed()
        }
        return review
    }

    var running: Bool { rendering != nil }
    var needsExport: Bool { !revoked && !failed && !blocked && delivered == nil && stage == nil && saved.canExport() }

    func startExport(changed: @escaping @MainActor () -> Void) {
        guard needsExport, let files, let export = saved.export,
              let destination = try? files.stage() else { failed = true; return }
        stage = destination
        progress = 0
        rendering = Task { [weak self] in
            let work = Task.detached(priority: .background) { [weak self] in
                try await ForegroundMedia.$backgroundExport.withValue(true) {
                    try Task.checkCancellation()
                    let interval = timing.beginInterval("Export", id: timing.makeSignpostID())
                    defer { timing.endInterval("Export", interval) }
                    try await export(destination) { [weak self] fraction in
                        Task { @MainActor in
                            guard self?.stage == destination else { return }
                            self?.progress = min(1, max(0, fraction))
                        }
                    }
                }
            }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard let self, stage == destination, !Task.isCancelled else {
                files.discard(destination)
                return
            }
            rendering = nil
            if case .failure = result {
                failed = true
                cancelExport()
            }
            changed()
        }
    }

    func cancelExport() {
        rendering?.cancel()
        rendering = nil
        if let stage { files?.discard(stage) }
        stage = nil
        progress = 0
    }

    func revoke() {
        revoked = true
        masked?.cancel()
        masked = nil
        cancelExport()
        if delivered != nil { files?.endAccess(saved.id) }
    }

    var finished: Bool { blocked || failed || delivered != nil || (stage != nil && !running) }

    /// Called only after the connection, access deadline and current policy were checked.
    func response(review: FrameReview, waitingForUser: Bool) -> JSON {
        if blocked {
            return ["status": "withheld", "message": "The video may contain credentials or could not be checked. Ask the user to review it in History."]
        }
        if failed {
            return ["status": "failed", "message": "Video export failed. Ask the user to export from History."]
        }
        if review.complete && !review.interrupted && !revoked && !running {
            if let stage, let files {
                do {
                    let output = try files.publish(stage, id: saved.id)
                    deliveredFingerprint = try? UploadFingerprint(output)
                    delivered = output
                    timing.emitEvent("Video delivered")
                    self.stage = nil
                } catch {
                    failed = true
                    cancelExport()
                }
            }
            if let delivered, FileManager.default.fileExists(atPath: delivered.path) {
                return ["status": "ready", "path": .string(delivered.path)]
            }
            if delivered != nil || failed {
                return ["status": "failed", "message": "The video is unavailable. Ask the user to export from History."]
            }
        }
        let message = waitingForUser
            ? "Waiting for the user’s recording or export to finish. Retry finish_recording shortly."
            : "Video preparation is in progress. Retry finish_recording with the same recording_id."
        return ["status": "rendering", "progress": .number(progress), "message": .string(message)]
    }
}
