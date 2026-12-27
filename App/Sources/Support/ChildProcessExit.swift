import Foundation
import os

/// One observer per launch. The handler retains the latch, not the process.
/// A cancelled caller still waits for teardown before releasing its files.
final class ChildProcessExit: Sendable {
    let process = Process()

    private struct State {
        var stopping = false
        var confirmed = false
        var result: Bool?
        var waiter: CheckedContinuation<Bool, Never>?
        var deferredDirectory: URL?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {
        process.terminationHandler = { [state] _ in Self.finish(state, confirmed: true) }
    }

    /// Only a spontaneous exit can succeed. A process handling TERM by exiting
    /// with status zero still missed its deadline.
    func wait(timeout: Duration) async -> Bool {
        let timer = Task.detached { [self] in
            do { try await Task.sleep(for: timeout, clock: .suspending) }
            catch { return }
            stop()
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let earlyExit = state.withLock { state in
                    if state.result == nil { state.waiter = continuation }
                    return state.result
                }
                if let earlyExit { continuation.resume(returning: earlyExit) }
            }
        } onCancel: {
            self.stop()
        }
    }

    /// Cancellation, an I/O error and a timeout may all request the same shutdown.
    func stop() {
        let first = state.withLock { state in
            guard !state.stopping, state.result == nil else { return false }
            state.stopping = true
            return true
        }
        guard first else { return }
        Task.detached { [self] in
            if process.isRunning { process.terminate() }
            try? await Task.sleep(for: .milliseconds(500), clock: .suspending)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            guard state.withLock({ $0.result == nil }) else { return }
            try? await Task.sleep(for: .seconds(2), clock: .suspending)
            Self.finish(state, confirmed: false)
        }
    }

    /// The deadline and the handler can race. A late handler may still clean
    /// the private directory, but it must never resume the caller twice.
    private static func finish(_ lock: OSAllocatedUnfairLock<State>, confirmed: Bool) {
        let (waiter, success, directory) = lock.withLock { state in
            let success = confirmed && !state.stopping
            if state.result == nil { state.result = success }
            let waiter = state.waiter
            state.waiter = nil
            let directory = confirmed ? state.deferredDirectory : nil
            if confirmed {
                state.confirmed = true
                state.deferredDirectory = nil
            }
            return (waiter, success, directory)
        }
        waiter?.resume(returning: success)
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    /// Even if SIGKILL hasn't been confirmed, never race a live writer.
    func removeAfterExit(_ directory: URL) {
        let deferred = process.isRunning && state.withLock { state in
            guard !state.confirmed else { return false }
            state.deferredDirectory = directory
            return true
        }
        if !deferred { try? FileManager.default.removeItem(at: directory) }
    }
}
