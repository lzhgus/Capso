import Foundation
import os

/// Runs blocking AVFoundation reads on a dedicated queue. `copyNextSampleBuffer`
/// must not block a Swift concurrency thread, of which there are only a few.
enum BlockingWork {
    /// - Parameter work: Receives a check that throws once the calling task is cancelled.
    static func run(_ work: @escaping (_ checkCancelled: () throws -> Void) throws -> Void) async throws {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        // The caller is suspended until `work` returns, so nothing it captured is used concurrently.
        nonisolated(unsafe) let work = work
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue(label: "com.capso.export.work", qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try work {
                            if cancelled.withLock({ $0 }) { throw ExportError.cancelled }
                        }
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}
