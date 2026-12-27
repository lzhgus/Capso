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

    enum WriterResult: Sendable { case sealed, unfinished, noFrames }
    typealias WriterCompletion = @Sendable (WriterResult) -> Void

    // A separate latch per operation. A late callback cannot resume the next
    // phase, touch a newer recorder or consume its recovery marker.
    @MainActor private final class Phase<Value: Sendable> {
        var waiter: CheckedContinuation<Value, Never>?

        func resolve(_ value: Value) {
            waiter?.resume(returning: value)
            waiter = nil
        }
    }

    private static func wait<Value: Sendable>(limit: Duration, timeout: Value,
        begin: (@escaping @Sendable (Value) -> Void) -> Void) async -> Value {
        let phase = Phase<Value>()
        let timer = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            phase.resolve(timeout)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            phase.waiter = continuation
            begin { [weak phase] success in
                Task { @MainActor in phase?.resolve(success) }
            }
        }
    }

    static func finish(_ result: RecordingResult, hasFrames: Bool, limit: Duration = phaseLimit,
                       defaults: UserDefaults = .standard,
                       stopStream: (@escaping Completion) -> Void,
                       finishWriter: (@escaping WriterCompletion) -> Void) async throws -> RecordingResult {
        let timing = OSSignposter(subsystem: "com.awesomemacapps.capso", category: "AgentRecording")
        timing.emitEvent("Stop requested")
        let stopped = await wait(limit: limit, timeout: false, begin: stopStream)
        timing.emitEvent("Stream stopped")
        guard hasFrames else { throw RecordingError.noFramesCaptured }

        let written = await wait(limit: limit, timeout: WriterResult.unfinished, begin: finishWriter)
        guard written != .noFrames else {
            InterruptedRecording.clear(defaults: defaults)
            throw RecordingError.noFramesCaptured
        }
        // Even a timed-out writer may have left playable movie fragments.
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        guard written == .sealed else { throw UnfinishedAgentRecording(fileURL: result.fileURL) }
        timing.emitEvent("File finalized")
        var movie = result
        movie.stopInterrupted = !stopped
        return movie
    }
}
