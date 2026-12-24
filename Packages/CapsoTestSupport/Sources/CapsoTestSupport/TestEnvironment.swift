import Foundation
import os

// MARK: - Shared Error Type

/// Errors thrown by `CapsoTestSupport` fixture builders and environment helpers.
public enum CapsoTestSupportError: Error, LocalizedError, Sendable {
    case invalidDimensions(width: Int, height: Int)
    case invalidParameter(String)
    case bitmapContextCreationFailed(width: Int, height: Int)
    case imageCreationFailed
    case pixelBufferCreationFailed(status: Int32)
    case assetWriterSetupFailed(String)
    case assetWriterFailed((any Error)?)
    case audioBufferCreationFailed(String)
    case userDefaultsSuiteCreationFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidDimensions(width, height):
            return "Invalid dimensions: \(width)x\(height)"
        case let .invalidParameter(message):
            return "Invalid test fixture parameter: \(message)"
        case let .bitmapContextCreationFailed(width, height):
            return "Failed to create bitmap CGContext (\(width)x\(height))"
        case .imageCreationFailed:
            return "Failed to create CGImage from bitmap context"
        case let .pixelBufferCreationFailed(status):
            return "Failed to create CVPixelBuffer (status=\(status))"
        case let .assetWriterSetupFailed(reason):
            return "AVAssetWriter setup failed: \(reason)"
        case let .assetWriterFailed(underlying):
            return "AVAssetWriter failed: \(underlying?.localizedDescription ?? "unknown error")"
        case let .audioBufferCreationFailed(reason):
            return "Audio buffer creation failed: \(reason)"
        case let .userDefaultsSuiteCreationFailed(suite):
            return "Failed to create isolated UserDefaults suite: \(suite)"
        }
    }
}

// MARK: - Temporary Directory

/// Manages an isolated temporary directory under `FileManager.default.temporaryDirectory`.
///
/// Call `cleanup()` explicitly for deterministic teardown, or let `deinit` remove it automatically.
public final class TemporaryTestDirectory: Sendable {
    public let url: URL
    private let cleanedUp = OSAllocatedUnfairLock(initialState: false)

    public init(prefix: String = "capso-test") throws {
        let dirURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        self.url = dirURL
    }

    /// Returns a child URL directly inside this temporary directory.
    public func url(named name: String) -> URL {
        url.appendingPathComponent(name)
    }

    /// Creates a nested subdirectory inside this temporary directory and returns its URL.
    public func makeSubdirectory(named name: String) throws -> URL {
        let subURL = url.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: subURL, withIntermediateDirectories: true)
        return subURL
    }

    /// Removes the temporary directory and all of its contents. Safe to call multiple times.
    public func cleanup() {
        let shouldRemove = cleanedUp.withLock { alreadyCleaned -> Bool in
            if alreadyCleaned { return false }
            alreadyCleaned = true
            return true
        }
        guard shouldRemove else { return }
        try? FileManager.default.removeItem(at: url)
    }

    deinit {
        cleanup()
    }
}

/// Runs `body` with a fresh `TemporaryTestDirectory` and cleans it up immediately on exit.
public func withTemporaryDirectory<T>(
    prefix: String = "capso-test",
    _ body: (TemporaryTestDirectory) throws -> T
) throws -> T {
    let dir = try TemporaryTestDirectory(prefix: prefix)
    defer { dir.cleanup() }
    return try body(dir)
}

/// Async variant of `withTemporaryDirectory`, inheriting the caller's actor isolation.
public func withTemporaryDirectory<T>(
    isolation: isolated (any Actor)? = #isolation,
    prefix: String = "capso-test",
    _ body: (TemporaryTestDirectory) async throws -> T
) async throws -> T {
    let dir = try TemporaryTestDirectory(prefix: prefix)
    defer { dir.cleanup() }
    return try await body(dir)
}

// MARK: - Isolated UserDefaults

/// Manages a unique `UserDefaults` suite that removes its persistent domain on `cleanup()` / `deinit`.
public final class IsolatedUserDefaults: @unchecked Sendable {
    public let suiteName: String
    public let defaults: UserDefaults
    private let cleanedUp = OSAllocatedUnfairLock(initialState: false)

    public init(prefix: String = "capso-test-defaults") throws {
        let suite = "\(prefix).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CapsoTestSupportError.userDefaultsSuiteCreationFailed(suite)
        }
        defaults.removePersistentDomain(forName: suite)
        self.suiteName = suite
        self.defaults = defaults
    }

    /// Removes the persistent domain for `suiteName`. Safe to call multiple times.
    public func cleanup() {
        let shouldRemove = cleanedUp.withLock { alreadyCleaned -> Bool in
            if alreadyCleaned { return false }
            alreadyCleaned = true
            return true
        }
        guard shouldRemove else { return }
        defaults.removePersistentDomain(forName: suiteName)
    }

    deinit {
        cleanup()
    }
}

/// Runs `body` with an isolated `UserDefaults` suite and cleans up its persistent domain on exit.
public func withIsolatedUserDefaults<T>(
    prefix: String = "capso-test-defaults",
    _ body: (UserDefaults) throws -> T
) throws -> T {
    let isolated = try IsolatedUserDefaults(prefix: prefix)
    defer { isolated.cleanup() }
    return try body(isolated.defaults)
}

/// Async variant of `withIsolatedUserDefaults`, inheriting the caller's actor isolation.
public func withIsolatedUserDefaults<T>(
    isolation: isolated (any Actor)? = #isolation,
    prefix: String = "capso-test-defaults",
    _ body: (UserDefaults) async throws -> T
) async throws -> T {
    let isolated = try IsolatedUserDefaults(prefix: prefix)
    defer { isolated.cleanup() }
    return try await body(isolated.defaults)
}

// MARK: - Deterministic Async Synchronization

/// Polls `condition` until it returns `true` or `timeout` elapses, inheriting the caller's actor isolation.
///
/// Checks `condition` once immediately at `t = 0` before sleeping so already-satisfied conditions return without delay.
/// `condition` must return promptly: `waitUntil` awaits it cooperatively and enforces `timeout` strictly against
/// `ContinuousClock`, returning `false` if the deadline has elapsed.
@discardableResult
public func waitUntil(
    isolation: isolated (any Actor)? = #isolation,
    timeout: Duration = .seconds(2),
    pollInterval: Duration = .milliseconds(10),
    condition: () async throws -> Bool
) async throws -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout

    try Task.checkCancellation()
    if try await condition() {
        return timeout <= .zero || clock.now <= deadline
    }

    while true {
        try Task.checkCancellation()
        let now = clock.now
        if now >= deadline {
            return false
        }
        let remaining = now.duration(to: deadline)
        let sleepDuration = remaining < pollInterval ? remaining : pollInterval
        try await Task.sleep(for: sleepDuration)
        try Task.checkCancellation()
        if clock.now >= deadline {
            return false
        }
        if try await condition() {
            return clock.now <= deadline
        }
    }
}

/// A deterministic, `Sendable`, cancellation-safe signal primitive for tests.
///
/// `signal()` can be called synchronously from any thread or callback (no `Task` wrapper required).
/// Once signaled, all current and subsequent `wait()` calls return immediately until `reset()` is called.
public final class AsyncSignal: Sendable {
    private struct State {
        var signaled: Bool
        var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(initiallySignaled: Bool = false) {
        self.state = OSAllocatedUnfairLock(initialState: State(signaled: initiallySignaled))
    }

    public var isSignaled: Bool {
        state.withLock { $0.signaled }
    }

    /// Marks the signal as fired and resumes all currently suspended waiters.
    public func signal() {
        let waitersToResume: [CheckedContinuation<Void, any Error>] = state.withLock { state in
            state.signaled = true
            let pending = Array(state.waiters.values)
            state.waiters.removeAll()
            return pending
        }
        for continuation in waitersToResume {
            continuation.resume(returning: ())
        }
    }

    /// Resets the signal back to the unsignaled state.
    public func reset() {
        state.withLock { state in
            state.signaled = false
        }
    }

    /// Suspends until `signal()` is called, throwing `CancellationError` if the awaiting task is cancelled.
    public func wait() async throws {
        if Task.isCancelled {
            throw CancellationError()
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resumeAction: Result<Void, any Error>? = state.withLock { state in
                    if state.signaled {
                        return .success(())
                    }
                    if Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    state.waiters[waiterID] = continuation
                    return nil
                }
                if let resumeAction {
                    continuation.resume(with: resumeAction)
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = state.withLock { state in
                state.waiters.removeValue(forKey: waiterID)
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    /// Suspends until `signal()` is called or `timeout` elapses.
    ///
    /// Returns `true` if signaled before `timeout`, or `false` if `timeout` expired first.
    @discardableResult
    public func wait(timeout: Duration) async throws -> Bool {
        if isSignaled { return true }
        try Task.checkCancellation()

        return try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await self.wait()
                return true
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return false
            }
            guard let first = try await group.next() else {
                return isSignaled
            }
            group.cancelAll()
            return first
        }
    }
}

/// A deterministic, `Sendable`, cancellation-safe gate for coordinating concurrent test tasks.
///
/// While closed, `wait()` suspends callers in FIFO order. Call `open()` to let all current and future callers
/// pass, `releaseOne()` to admit one waiter, and `waitUntilWaiting(count:timeout:)` to synchronize a test driver
/// with workers reaching the gate without fixed wall-clock sleeps.
public final class AsyncGate: Sendable {
    private enum WaiterOutcome: Sendable {
        case admitted
        case timedOut
        case cancelled
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<WaiterOutcome, Never>
    }

    private struct ThresholdWaiter {
        let id: UUID
        let minCount: Int
        let continuation: CheckedContinuation<WaiterOutcome, Never>
    }

    private struct State {
        var isOpen: Bool
        var waiters: [Waiter] = []
        var thresholdWaiters: [ThresholdWaiter] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(isOpen: Bool = false) {
        self.state = OSAllocatedUnfairLock(initialState: State(isOpen: isOpen))
    }

    public var isOpen: Bool {
        state.withLock { $0.isOpen }
    }

    public var waitingCount: Int {
        state.withLock { $0.waiters.count }
    }

    /// Opens the gate and resumes all currently waiting callers.
    public func open() {
        let waitersToResume: [CheckedContinuation<WaiterOutcome, Never>] = state.withLock { state in
            state.isOpen = true
            let pending = state.waiters.map(\.continuation)
            state.waiters.removeAll()
            return pending
        }
        for continuation in waitersToResume {
            continuation.resume(returning: .admitted)
        }
    }

    /// Closes the gate so subsequent `wait()` calls suspend until `open()` or `releaseOne()`.
    public func close() {
        state.withLock { state in
            state.isOpen = false
        }
    }

    /// Admits the oldest suspended waiter in FIFO order while keeping the gate closed for others.
    ///
    /// Returns `true` if a waiter was resumed, or `false` if no waiter was queued.
    @discardableResult
    public func releaseOne() -> Bool {
        let waiter: CheckedContinuation<WaiterOutcome, Never>? = state.withLock { state in
            guard !state.waiters.isEmpty else { return nil }
            return state.waiters.removeFirst().continuation
        }
        waiter?.resume(returning: .admitted)
        return waiter != nil
    }

    /// Suspends while the gate is closed, throwing `CancellationError` if the awaiting task is cancelled.
    public func wait() async throws {
        if Task.isCancelled {
            throw CancellationError()
        }
        let outcome = await enqueueWaiter(respectCancellation: true, timeout: nil)
        switch outcome {
        case .admitted:
            return
        case .cancelled:
            throw CancellationError()
        case .timedOut:
            return
        }
    }

    /// Suspends while the gate is closed without throwing `CancellationError`, even if the calling task
    /// is already cancelled. Preserves `Task.isCancelled` so tests can exercise pre-cancelled entry paths.
    public func waitIgnoringCancellation() async {
        _ = await enqueueWaiter(respectCancellation: false, timeout: nil)
    }

    /// Suspends while the gate is closed, returning `true` if admitted before `timeout`, or `false` on timeout.
    ///
    /// Resolves `releaseOne()`, `open()`, timeout, and cancellation atomically through a single locked waiter
    /// transition so a FIFO permit from `releaseOne()` is never lost to a simultaneous timeout.
    @discardableResult
    public func wait(timeout: Duration) async throws -> Bool {
        if Task.isCancelled {
            throw CancellationError()
        }
        if isOpen { return true }
        if timeout <= .zero { return false }

        let outcome = await enqueueWaiter(respectCancellation: true, timeout: timeout)
        switch outcome {
        case .admitted:
            return true
        case .timedOut:
            return false
        case .cancelled:
            throw CancellationError()
        }
    }

    private func enqueueWaiter(
        respectCancellation: Bool,
        timeout: Duration?
    ) async -> WaiterOutcome {
        let waiterID = UUID()
        let timeoutTaskBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

        defer {
            let task = timeoutTaskBox.withLock { t -> Task<Void, Never>? in
                let existing = t
                t = nil
                return existing
            }
            task?.cancel()
        }

        let body: @Sendable () async -> WaiterOutcome = { [self] in
            await withCheckedContinuation { (continuation: CheckedContinuation<WaiterOutcome, Never>) in
                let outcome: (immediate: WaiterOutcome?, thresholdsToResume: [CheckedContinuation<WaiterOutcome, Never>]) = state.withLock { state in
                    if state.isOpen {
                        return (.admitted, [])
                    }
                    if respectCancellation, Task.isCancelled {
                        return (.cancelled, [])
                    }
                    state.waiters.append(Waiter(id: waiterID, continuation: continuation))
                    let currentCount = state.waiters.count
                    var ready: [CheckedContinuation<WaiterOutcome, Never>] = []
                    state.thresholdWaiters.removeAll { entry in
                        if currentCount >= entry.minCount {
                            ready.append(entry.continuation)
                            return true
                        }
                        return false
                    }
                    return (nil, ready)
                }

                for thresholdCont in outcome.thresholdsToResume {
                    thresholdCont.resume(returning: .admitted)
                }

                if let immediate = outcome.immediate {
                    continuation.resume(returning: immediate)
                    return
                }

                if let timeout {
                    let timer = Task { [weak self] in
                        do {
                            try await Task.sleep(for: timeout)
                        } catch {
                            return
                        }
                        guard let self else { return }
                        let expired: CheckedContinuation<WaiterOutcome, Never>? = self.state.withLock { state in
                            guard let idx = state.waiters.firstIndex(where: { $0.id == waiterID }) else {
                                return nil
                            }
                            return state.waiters.remove(at: idx).continuation
                        }
                        expired?.resume(returning: .timedOut)
                    }
                    timeoutTaskBox.withLock { $0 = timer }
                }
            }
        }

        if respectCancellation {
            return await withTaskCancellationHandler {
                await body()
            } onCancel: {
                let timer = timeoutTaskBox.withLock { t -> Task<Void, Never>? in
                    let existing = t
                    t = nil
                    return existing
                }
                timer?.cancel()
                let cancelled: CheckedContinuation<WaiterOutcome, Never>? = state.withLock { state in
                    guard let idx = state.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                    return state.waiters.remove(at: idx).continuation
                }
                cancelled?.resume(returning: .cancelled)
            }
        } else {
            return await body()
        }
    }

    /// Deterministically waits until at least `count` callers are currently suspended in `wait()`, or `timeout` elapses.
    @discardableResult
    public func waitUntilWaiting(
        count: Int = 1,
        timeout: Duration = .seconds(2)
    ) async throws -> Bool {
        precondition(count > 0, "count must be > 0")
        if Task.isCancelled {
            throw CancellationError()
        }
        if waitingCount >= count { return true }
        if timeout <= .zero { return false }

        let waiterID = UUID()
        let timeoutTaskBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        defer {
            let task = timeoutTaskBox.withLock { t -> Task<Void, Never>? in
                let existing = t
                t = nil
                return existing
            }
            task?.cancel()
        }

        let outcome: WaiterOutcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<WaiterOutcome, Never>) in
                let immediate: WaiterOutcome? = state.withLock { state in
                    if state.waiters.count >= count {
                        return .admitted
                    }
                    if Task.isCancelled {
                        return .cancelled
                    }
                    state.thresholdWaiters.append(
                        ThresholdWaiter(id: waiterID, minCount: count, continuation: continuation)
                    )
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                    return
                }
                let timer = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    guard let self else { return }
                    let expired: CheckedContinuation<WaiterOutcome, Never>? = self.state.withLock { state in
                        guard let idx = state.thresholdWaiters.firstIndex(where: { $0.id == waiterID }) else {
                            return nil
                        }
                        return state.thresholdWaiters.remove(at: idx).continuation
                    }
                    expired?.resume(returning: .timedOut)
                }
                timeoutTaskBox.withLock { $0 = timer }
            }
        } onCancel: {
            let timer = timeoutTaskBox.withLock { t -> Task<Void, Never>? in
                let existing = t
                t = nil
                return existing
            }
            timer?.cancel()
            let cancelled: CheckedContinuation<WaiterOutcome, Never>? = state.withLock { state in
                guard let idx = state.thresholdWaiters.firstIndex(where: { $0.id == waiterID }) else {
                    return nil
                }
                return state.thresholdWaiters.remove(at: idx).continuation
            }
            cancelled?.resume(returning: .cancelled)
        }

        switch outcome {
        case .admitted:
            return true
        case .timedOut:
            return false
        case .cancelled:
            throw CancellationError()
        }
    }
}

// MARK: - Benchmarking Helpers

/// Prevents the optimizer from eliminating dead benchmark computations.
@inline(never)
public func blackBox<T>(_ value: T) {
    withExtendedLifetime(value) {}
}

/// Runs `warmup` untimed iterations followed by `iterations` timed iterations using `ContinuousClock`,
/// returning the median duration in microseconds.
public func measureMedianMicroseconds(
    warmup: Int = 2,
    iterations: Int,
    _ body: () throws -> Void
) rethrows -> Double {
    precondition(warmup >= 0, "warmup must be >= 0")
    precondition(iterations > 0, "iterations must be > 0")

    for _ in 0..<warmup {
        try body()
    }

    let clock = ContinuousClock()
    var samples: [Double] = []
    samples.reserveCapacity(iterations)
    for _ in 0..<iterations {
        let elapsed = try clock.measure {
            try body()
        }
        let microseconds = Double(elapsed.components.seconds) * 1_000_000.0
            + Double(elapsed.components.attoseconds) / 1e12
        samples.append(microseconds)
    }

    samples.sort()
    let mid = samples.count / 2
    if samples.count.isMultiple(of: 2) {
        return (samples[mid - 1] + samples[mid]) / 2.0
    }
    return samples[mid]
}

/// Async variant of `measureMedianMicroseconds(warmup:iterations:_:)`.
public func measureMedianMicroseconds(
    isolation: isolated (any Actor)? = #isolation,
    warmup: Int = 2,
    iterations: Int,
    _ body: () async throws -> Void
) async rethrows -> Double {
    precondition(warmup >= 0, "warmup must be >= 0")
    precondition(iterations > 0, "iterations must be > 0")

    for _ in 0..<warmup {
        try await body()
    }

    let clock = ContinuousClock()
    var samples: [Double] = []
    samples.reserveCapacity(iterations)
    for _ in 0..<iterations {
        let elapsed = try await clock.measure {
            try await body()
        }
        let microseconds = Double(elapsed.components.seconds) * 1_000_000.0
            + Double(elapsed.components.attoseconds) / 1e12
        samples.append(microseconds)
    }

    samples.sort()
    let mid = samples.count / 2
    if samples.count.isMultiple(of: 2) {
        return (samples[mid - 1] + samples[mid]) / 2.0
    }
    return samples[mid]
}
