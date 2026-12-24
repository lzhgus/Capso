// Packages/SharedKit/Sources/SharedKit/Utilities/BoundedBlockingExecutor.swift

import Foundation
import os

/// Thread-safe cancellation token passed into synchronous blocking worker closures executing on
/// a dedicated GCD queue so Swift `Task` cancellation interrupts long C/Obj-C loops (such as
/// `AVAssetReader`, CoreImage, or ImageIO) promptly without relying on `Task.isCancelled` off-task.
public final class BlockingCancellationFlag: @unchecked Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    public init() {}

    public var isCancelled: Bool {
        cancelled.withLock { $0 }
    }

    public func cancel() {
        cancelled.withLock { $0 = true }
    }

    public func checkCancellation() throws {
        if isCancelled {
            throw CancellationError()
        }
    }
}

/// Bounded background GCD executor for synchronous blocking C/Obj-C work (such as `AVAssetReader`
/// PCM/video loops, CoreImage rendering, and ImageIO finalization).
///
/// Prevents long synchronous operations from starving Swift's fixed-size cooperative thread pool
/// while capping concurrent CPU/memory usage and propagating Swift `Task` cancellation cleanly
/// to both queued waiters (without leaking permits) and active operations.
public actor BoundedBlockingExecutor {
    public struct Stats: Sendable, Equatable {
        public let activeOperations: Int
        public let peakConcurrentOperations: Int
        public let totalExecutedOperations: Int
        public let queuedWaiters: Int

        public init(
            activeOperations: Int,
            peakConcurrentOperations: Int,
            totalExecutedOperations: Int,
            queuedWaiters: Int = 0
        ) {
            self.activeOperations = activeOperations
            self.peakConcurrentOperations = peakConcurrentOperations
            self.totalExecutedOperations = totalExecutedOperations
            self.queuedWaiters = queuedWaiters
        }
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let maxConcurrentOperations: Int
    private let workerQueue: DispatchQueue
    private var activeOperations: Int = 0
    private var peakConcurrentOperations: Int = 0
    private var totalExecutedOperations: Int = 0
    private var waiters: [Waiter] = []

    public init(
        maxConcurrentOperations: Int = 2,
        queueLabel: String = "com.capso.sharedkit.blocking.executor",
        qos: DispatchQoS = .userInitiated
    ) {
        self.maxConcurrentOperations = max(1, maxConcurrentOperations)
        self.workerQueue = DispatchQueue(
            label: queueLabel,
            qos: qos,
            attributes: .concurrent
        )
    }

    public func stats() -> Stats {
        Stats(
            activeOperations: activeOperations,
            peakConcurrentOperations: peakConcurrentOperations,
            totalExecutedOperations: totalExecutedOperations,
            queuedWaiters: waiters.count
        )
    }

    public func run<T: Sendable>(
        _ operation: @escaping @Sendable (BlockingCancellationFlag) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        try await acquirePermit()

        let flag = BlockingCancellationFlag()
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
