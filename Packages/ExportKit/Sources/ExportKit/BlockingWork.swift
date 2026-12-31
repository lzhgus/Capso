import AVFoundation
import Foundation
import os

/// One outstanding pull per output. A slow synchronous read must not stop
/// the other input from feeding the writer, or prevent cancellation.
final class SamplePull: @unchecked Sendable {
    enum State {
        case idle, reading, ready(CMSampleBuffer?)
    }

    private let output: AVAssetReaderOutput
    private let queue = DispatchQueue(label: "com.capso.export.read", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock<State>(uncheckedState: .idle)

    init(_ output: AVAssetReaderOutput) {
        self.output = output
    }

    /// Called only by the consuming queue. The sample changes owners under the lock.
    func poll(group: DispatchGroup, wake: DispatchSemaphore) -> State {
        let previous = state.withLockUnchecked { slot in
            let previous = slot
            switch previous {
            case .idle: slot = .reading
            case .reading: break
            case .ready: slot = .idle
            }
            return previous
        }
        if case .idle = previous {
            queue.async(group: group) { [self] in
                let sample = output.copyNextSampleBuffer()
                state.withLockUnchecked { $0 = .ready(sample) }
                wake.signal()
            }
        }
        return previous
    }
}

/// Runs blocking AVFoundation reads on a dedicated queue. `copyNextSampleBuffer`
/// must not block a Swift concurrency thread, of which there are only a few.
enum BlockingWork {
    /// Only the consumer waits. Cancellation wakes it even if the current pull never returns.
    static func run(
        reader: AVAssetReader, output: AVAssetReaderOutput,
        _ work: @escaping (_ next: () throws -> CMSampleBuffer?, _ checkCancelled: () throws -> Void) throws -> Void
    ) async throws {
        let ready = DispatchSemaphore(value: 0)
        let reads = DispatchGroup()
        let pull = SamplePull(output)
        nonisolated(unsafe) let retiringReader = reader
        defer {
            // AVAssetReader forbids cancellation during an outstanding synchronous read.
            reads.notify(queue: .global(qos: .userInitiated)) {
                if retiringReader.status == .reading { retiringReader.cancelReading() }
            }
        }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        // The caller is suspended until `work` returns, so nothing it captured is used concurrently.
        nonisolated(unsafe) let work = work
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue(label: "com.capso.export.work", qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        func checkCancelled() throws {
                            if cancelled.withLock({ $0 }) { throw ExportError.cancelled }
                        }
                        try checkCancelled()
                        try work({
                            while true {
                                try checkCancelled()
                                if case let .ready(sample) = pull.poll(group: reads, wake: ready) {
                                    return sample
                                }
                                ready.wait()
                            }
                        }, checkCancelled)
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            ready.signal()
        }
    }
}
