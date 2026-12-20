// Packages/SpeechKit/Sources/SpeechKit/SpeechPCMExecutor.swift

import Foundation
import os

/// Thread-safe cancellation token passed into synchronous PCM worker closures executing on
/// a dedicated GCD queue so Swift `Task` cancellation interrupts `AVAssetReader` loops promptly.
final class SpeechCancellationFlag: @unchecked Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    var isCancelled: Bool {
        cancelled.withLock { $0 }
    }

    func cancel() {
        cancelled.withLock { $0 = true }
    }

    func checkCancellation() throws {
        if isCancelled {
            throw CancellationError()
        }
    }
}

/// Process-wide bounded background executor for synchronous `AVAssetReader` PCM loops in `SpeechKit`.
///
/// Prevents long synchronous PCM decoding loops from blocking Swift's cooperative thread pool
/// and caps concurrent readers across multiple editor windows (default limit: 2) with full
/// cancellation propagation for both queued and active operations.
actor SpeechPCMExecutor {
    struct Stats: Sendable, Equatable {
        let activeOperations: Int
        let peakConcurrentOperations: Int
        let totalExecutedOperations: Int
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    static let shared = SpeechPCMExecutor(maxConcurrentOperations: 2)

    private let maxConcurrentOperations: Int
    private let workerQueue: DispatchQueue
    private var activeOperations: Int = 0
    private var peakConcurrentOperations: Int = 0
    private var totalExecutedOperations: Int = 0
    private var waiters: [Waiter] = []

    init(
        maxConcurrentOperations: Int = 2,
        queueLabel: String = "com.capso.speechkit.pcm.executor"
    ) {
        self.maxConcurrentOperations = max(1, maxConcurrentOperations)
        self.workerQueue = DispatchQueue(
            label: queueLabel,
            qos: .userInitiated,
            attributes: .concurrent
        )
    }

    func stats() -> Stats {
        Stats(
            activeOperations: activeOperations,
            peakConcurrentOperations: peakConcurrentOperations,
            totalExecutedOperations: totalExecutedOperations
        )
    }

    func run<T: Sendable>(
        _ operation: @escaping @Sendable (SpeechCancellationFlag) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        try await acquirePermit()

        let flag = SpeechCancellationFlag()
        let queue = workerQueue
        do {
            let value = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                    if flag.isCancelled || Task.isCancelled {
                        flag.cancel()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    queue.async {
                        do {
                            try flag.checkCancellation()
                            let result = try operation(flag)
                            try flag.checkCancellation()
                            continuation.resume(returning: result)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                flag.cancel()
            }
            releasePermit()
            return value
        } catch {
            releasePermit()
            throw error
        }
    }

    private func acquirePermit() async throws {
        try Task.checkCancellation()
        if activeOperations < maxConcurrentOperations {
            activeOperations += 1
            totalExecutedOperations += 1
            if activeOperations > peakConcurrentOperations {
                peakConcurrentOperations = activeOperations
            }
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activeOperations < maxConcurrentOperations {
                    activeOperations += 1
                    totalExecutedOperations += 1
                    if activeOperations > peakConcurrentOperations {
                        peakConcurrentOperations = activeOperations
                    }
                    continuation.resume()
                    return
                }
                waiters.append(Waiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releasePermit() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            totalExecutedOperations += 1
            next.continuation.resume()
            return
        }
        activeOperations = max(0, activeOperations - 1)
    }
}
