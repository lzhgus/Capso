import Foundation
import os

/// The movie is still owned by recovery. It must not be read as a finished file.
public struct UnfinishedAgentRecording: Error {
    public let fileURL: URL
}

extension ScreenRecorder {
    /// Allow both stop phases to time out, then leave room for cursor data and the UI handoff.
    public static let agentHandoffLimit: Duration = AgentRecordingStop.phaseLimit * 2 + .seconds(2)
}

@MainActor
final class AgentRecordingStop {
    static let phaseLimit: Duration = .seconds(5)
    typealias Completion = @Sendable (Bool) -> Void

    // A separate latch per operation. A late callback cannot resume the next
    // phase, touch a newer recorder or consume its recovery marker.
    private var waiter: CheckedContinuation<Bool, Never>?

    private static func wait(limit: Duration = phaseLimit, begin: (@escaping Completion) -> Void) async -> Bool {
        let phase = AgentRecordingStop()
        let timer = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            phase.resolve(false)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            phase.waiter = continuation
            begin { [weak phase] success in
                Task { @MainActor in phase?.resolve(success) }
            }
        }
    }

    private func resolve(_ success: Bool) {
        waiter?.resume(returning: success)
        waiter = nil
    }

    static func finish(_ result: RecordingResult, hasFrames: Bool, limit: Duration = phaseLimit,
                       defaults: UserDefaults = .standard,
                       stopStream: (@escaping Completion) -> Void,
                       finishWriter: (@escaping Completion) -> Void) async throws -> RecordingResult {
        let timing = OSSignposter(subsystem: "com.awesomemacapps.capso", category: "AgentRecording")
        timing.emitEvent("Stop requested")
        let stopped = await wait(limit: limit, begin: stopStream)
        timing.emitEvent("Stream stopped")
        guard hasFrames else { throw RecordingError.noFramesCaptured }

        let sealed = await wait(limit: limit, begin: finishWriter)
        // Even a timed-out writer may have left playable movie fragments.
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        guard sealed else { throw UnfinishedAgentRecording(fileURL: result.fileURL) }
        timing.emitEvent("File finalized")
        var movie = result
        movie.stopInterrupted = !stopped
        return movie
    }
}
