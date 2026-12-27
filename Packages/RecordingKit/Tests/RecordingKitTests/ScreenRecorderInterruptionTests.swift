import Testing
import Foundation
@testable import RecordingKit

@Suite("ScreenRecorder interruption")
@MainActor
struct ScreenRecorderInterruptionTests {
    private struct StreamStopped: Error {}

    @Test("Stream stop while idle is ignored")
    func streamStopWhileIdleIsIgnored() {
        let recorder = ScreenRecorder()
        var interruptions = 0
        recorder.onStreamInterrupted = { _ in interruptions += 1 }

        recorder.handleStreamStopped(error: StreamStopped())

        #expect(interruptions == 0)
        #expect(recorder.state == .idle)
    }

    @Test("Stream stop while recording notifies the owner once")
    func streamStopWhileRecordingNotifiesOnce() {
        let recorder = ScreenRecorder()
        var interruptions = 0
        recorder.onStreamInterrupted = { _ in interruptions += 1 }
        recorder.state = .recording

        recorder.handleStreamStopped(error: StreamStopped())
        recorder.handleStreamStopped(error: StreamStopped())

        #expect(interruptions == 1)
    }

    @Test("Stream stop while paused notifies the owner")
    func streamStopWhilePausedNotifies() {
        let recorder = ScreenRecorder()
        var interruptions = 0
        recorder.onStreamInterrupted = { _ in interruptions += 1 }
        recorder.state = .paused

        recorder.handleStreamStopped(error: StreamStopped())

        #expect(interruptions == 1)
    }

    @Test("Stopping after an interruption always returns to idle")
    func stopAfterInterruptionResetsToIdle() async {
        let recorder = ScreenRecorder()
        recorder.onStreamInterrupted = { _ in }
        recorder.state = .recording
        recorder.handleStreamStopped(error: StreamStopped())

        do {
            _ = try await recorder.stopRecording()
            Issue.record("Expected stopRecording to throw when nothing was written")
        } catch RecordingError.noFramesCaptured {
            // Expected: no frames were captured before the stream stopped.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(recorder.state == .idle)

        // A fresh recording session can be interrupted (and reported) again.
        var interruptions = 0
        recorder.onStreamInterrupted = { _ in interruptions += 1 }
        recorder.state = .recording
        recorder.handleStreamStopped(error: StreamStopped())
        #expect(interruptions == 1)
    }
}

@Suite("Agent recording stop deadlines")
@MainActor
struct AgentRecordingStopTests {
    private let source = AgentRecordingSource(agentName: "Atlas", appName: "Canvas",
                                               bundleID: "test.canvas", windowTitle: "Drawing")

    @Test("No callback from the stream still seals the movie and ignores a late callback")
    func stopTimeout() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        try Data([1]).write(to: file)
        InterruptedRecording.mark(file, agentSource: source, defaults: defaults)
        let result = RecordingResult(fileURL: file, duration: 2, format: .video, size: .zero)
        var late: AgentRecordingStop.Completion?
        var writes = 0
        let movie = try await AgentRecordingStop.finish(result, hasFrames: true, limit: .milliseconds(30),
            defaults: defaults, stopStream: { late = $0 }, finishWriter: { done in
                writes += 1
                done(.sealed)
            })
        #expect(movie.stopInterrupted)
        #expect(InterruptedRecording.prepareAgentRecovery(defaults: defaults).map(\.videoURL) == [file])
        InterruptedRecording.forget(file, defaults: defaults)
        // The previous stream answers twice, during the next stop and after its writer completes.
        InterruptedRecording.mark(file, agentSource: source, defaults: defaults)
        let next = try await AgentRecordingStop.finish(result, hasFrames: true, defaults: defaults,
            stopStream: { done in late?(false); done(true) }, finishWriter: { $0(.sealed) })
        late?(true)
        await Task.yield()
        #expect(!next.stopInterrupted)
        #expect(writes == 1)
    }

    @Test("Writer timeout and writer failure leave recovery intact", arguments: [true, false])
    func unsealedMovie(missingCallback: Bool) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        try Data([2]).write(to: file)
        InterruptedRecording.mark(file, agentSource: source, defaults: defaults)
        let result = RecordingResult(fileURL: file, duration: 2, format: .video, size: .zero)
        var late: AgentRecordingStop.WriterCompletion?
        let start = ContinuousClock.now
        do {
            _ = try await AgentRecordingStop.finish(result, hasFrames: true, limit: .milliseconds(30),
                defaults: defaults, stopStream: { _ in }, finishWriter: { done in
                    late = done
                    if !missingCallback { done(.unfinished) }
                })
            Issue.record("Unsealed movie returned")
        } catch let error as UnfinishedAgentRecording {
            #expect(error.fileURL == file)
        }
        #expect(ContinuousClock.now - start < .seconds(2))
        let other = file.appendingPathExtension("next")
        InterruptedRecording.mark(other, defaults: defaults)
        late?(.sealed)
        await Task.yield()
        #expect(defaults.string(forKey: InterruptedRecording.key) == other.path)
        #expect(InterruptedRecording.pendingAgentRecordings(defaults: defaults).map(\.videoURL) == [file])
        #expect(try Data(contentsOf: file) == Data([2]))
    }
}
