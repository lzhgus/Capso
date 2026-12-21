// Packages/ExportKit/Sources/ExportKit/ExportBlockingExecutor.swift

import Foundation
import os

/// Thread-safe cancellation token passed into synchronous blocking worker closures executing on
/// a dedicated GCD queue so Swift `Task` cancellation interrupts `AVAssetReader`, CoreImage,
/// and `CGImageDestinationFinalize` work promptly without relying on `Task.isCancelled` off-task.
final class ExportCancellationFlag: @unchecked Sendable {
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

/// Process-wide bounded background executor for synchronous blocking `AVAssetReader`,
/// CoreImage, and ImageIO (`CGImageDestinationFinalize`) work in `ExportKit`.
///
/// Mirrors `SpeechPCMExecutor`: prevents blocking C/Obj-C loops from starving Swift's
/// fixed-size cooperative thread pool while bounding concurrent memory/CPU usage and
/// propagating Swift `Task` cancellation to both queued and active operations.
actor ExportBlockingExecutor {
    struct Stats: Sendable, Equatable {
        let activeOperations: Int
        let peakConcurrentOperations: Int
        let totalExecutedOperations: Int
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    /// Dedicated executor for synchronous audio PCM analysis (`AudioAnalysisStore`, `AudioMixHelper`)
    /// so live editor ducking/loudness previews never queue behind long GIF/MP4 exports.
    static let audio = ExportBlockingExecutor(
        maxConcurrentOperations: 2,
        queueLabel: "com.capso.exportkit.audio.executor"
    )

    /// Dedicated executor for synchronous video/GIF decode, CoreImage rendering, and ImageIO finalize.
    static let media = ExportBlockingExecutor(
        maxConcurrentOperations: 2,
        queueLabel: "com.capso.exportkit.media.executor"
    )

    private let maxConcurrentOperations: Int
    private let workerQueue: DispatchQueue
    private var activeOperations: Int = 0
    private var peakConcurrentOperations: Int = 0
    private var totalExecutedOperations: Int = 0
    private var waiters: [Waiter] = []

    init(
        maxConcurrentOperations: Int = 2,
        queueLabel: String = "com.capso.exportkit.blocking.executor"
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
        _ operation: @escaping @Sendable (ExportCancellationFlag) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        try await acquirePermit()

        let flag = ExportCancellationFlag()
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
