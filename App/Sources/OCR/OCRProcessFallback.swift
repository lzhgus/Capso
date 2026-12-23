import CoreGraphics
import Darwin
import Foundation
import ImageIO
import OCRKit
import UniformTypeIdentifiers

/// Retries Vision OCR in a clean Capso process when the OS's in-process
/// TextRecognition service has entered its broken Neural Engine state.
///
/// Some macOS preview builds return `TextRecognition.CRImageReaderError` for
/// every recognition after the first one in a process. A new process uses the
/// model's initial-load path and succeeds, so this is deliberately a fallback
/// rather than Capso's normal OCR path.
enum OCRProcessFallback {
    private static let helperArgument = "--capso-ocr-helper"
    private static let router = OCRFallbackRouter()
    private static let helperLimiter = OCRHelperLimiter(maxConcurrent: 1)
    private static let helperIOQueue = DispatchQueue(
        label: "com.awesomemacapps.capso.ocr-helper-io",
        qos: .userInitiated
    )
    static let defaultHelperTimeout: TimeInterval = 30.0
    static let defaultKillEscalationGracePeriod: TimeInterval = 0.5

    static var shouldSkipPrewarm: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27
    }

    static func isUsingFreshProcessFallback() async -> Bool {
        await router.isUsingFreshProcess
    }

    static func recoverTextAfterPrimaryFailure(
        image: CGImage,
        languages: [String]? = nil,
        level: RecognitionLevel = .accurate,
        detectURLs: Bool = true,
        primaryError: any Error
    ) async throws -> [TextRegion] {
        try await router.recover(
            automaticLanguages: languages == nil,
            primaryError: primaryError,
            fallback: { try await recognizeInFreshProcess(image: image, languages: languages, level: level, detectURLs: detectURLs) }
        )
    }

    static func recognize(
        image: CGImage,
        languages: [String]? = nil,
        level: RecognitionLevel = .accurate,
        detectURLs: Bool = true
    ) async throws -> [TextRegion] {
        try await recognize(
            image: image,
            languages: languages,
            level: level,
            detectURLs: detectURLs,
            run: TextRecognizer.recognize,
            retry: recognizeInFreshProcess,
            router: router
        )
    }

    /// Injectable runners use an isolated router unless one is explicitly shared.
    static func recognize(
        image: CGImage,
        languages: [String]?,
        level: RecognitionLevel,
        detectURLs: Bool,
        run: @Sendable (CGImage, [String]?, RecognitionLevel, Bool) async throws -> [TextRegion],
        retry: @escaping @Sendable (CGImage, [String]?, RecognitionLevel, Bool) async throws -> [TextRegion] = recognizeInFreshProcess,
        router: OCRFallbackRouter = OCRFallbackRouter()
    ) async throws -> [TextRegion] {
        try await router.recognize(
            automaticLanguages: languages == nil,
            primary: { try await run(image, languages, level, detectURLs) },
            fallback: { try await retry(image, languages, level, detectURLs) }
        )
    }

    /// Runs before normal Capso startup when this executable was launched by
    /// `recognizeInFreshProcess`. It intentionally performs only one direct
    /// Vision request, then exits without creating windows or registering
    /// shortcuts.
    static func runHelperIfRequested() -> Bool {
        let arguments = CommandLine.arguments
        guard arguments.count == 6, arguments[1] == helperArgument,
              let inputURL = URL(string: arguments[2]),
              let outputURL = URL(string: arguments[3]),
              let level = recognitionLevel(for: arguments[4]) else {
            return false
        }

        let detectURLs = arguments[5] == "1"
        let semaphore = DispatchSemaphore(value: 0)
        let exitCode = ExitCodeBox()

        Task.detached(priority: .userInitiated) {
            defer { semaphore.signal() }
            do {
                let regions = try await recognizeImageFile(
                    at: inputURL,
                    languages: nil,
                    level: level,
                    detectURLs: detectURLs
                )
                let data = try JSONEncoder().encode(regions.map(EncodedRegion.init))
                try data.write(to: outputURL, options: .atomic)
                exitCode.value = 0
            } catch {
                fputs("Capso OCR helper failed: \(error.localizedDescription)\n", stderr)
            }
        }
        semaphore.wait()
        exit(exitCode.value)
    }

    private static func recognizeInFreshProcess(
        image: CGImage,
        languages: [String]?,
        level: RecognitionLevel,
        detectURLs: Bool
    ) async throws -> [TextRegion] {
        // The helper intentionally mirrors automatic language detection. The
        // current app callers do not supply an explicit language list; fail
        // closed rather than silently producing a different recognition mode.
        guard languages == nil else { throw OCRProcessFallbackError.explicitLanguagesUnsupported }
        guard let executableURL = Bundle.main.executableURL else {
            throw OCRProcessFallbackError.executableNotFound
        }

        return try await helperLimiter.withPermit {
            try Task.checkCancellation()

            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("CapsoOCR-\(UUID().uuidString)", isDirectory: true)
            let inputURL = directory.appendingPathComponent("input.tiff")
            let outputURL = directory.appendingPathComponent("regions.json")

            do {
                try await runOnHelperIOQueue {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try writeHelperImage(image, to: inputURL)
                }

                let status = try await runProcess(
                    executableURL: executableURL,
                    arguments: [
                        helperArgument,
                        inputURL.absoluteString,
                        outputURL.absoluteString,
                        level == .fast ? "fast" : "accurate",
                        detectURLs ? "1" : "0",
                    ],
                    timeout: defaultHelperTimeout,
                    escalationGracePeriod: defaultKillEscalationGracePeriod
                )

                guard status == 0 else {
                    throw OCRProcessFallbackError.helperFailed(status)
                }

                let regions = try await runOnHelperIOQueue {
                    let data = try Data(contentsOf: outputURL)
                    let encoded = try JSONDecoder().decode([EncodedRegion].self, from: data)
                    return encoded.map(TextRegion.init)
                }
                await cleanupTemporaryDirectory(directory)
                return regions
            } catch {
                // `runProcess` only resolves after the child process terminates (or fails to launch),
                // so deleting the temporary directory here never races with a live helper process.
                await cleanupTemporaryDirectory(directory)
                throw error
            }
        }
    }

    /// Asynchronously launches and awaits a subprocess without blocking any Swift
    /// concurrency thread. Cancels or times out via SIGTERM followed by SIGKILL
    /// escalation, resolving only after the process actually terminates.
    static func runProcess(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval = defaultHelperTimeout,
        escalationGracePeriod: TimeInterval = defaultKillEscalationGracePeriod
    ) async throws -> Int32 {
        try Task.checkCancellation()
        let state = ProcessWaiterState(ioQueue: helperIOQueue)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = executableURL
                process.arguments = arguments
                process.terminationHandler = { finished in
                    state.didTerminate(status: finished.terminationStatus)
                }

                guard state.prepareLaunch(process: process, continuation: continuation) else {
                    process.terminationHandler = nil
                    continuation.resume(throwing: CancellationError())
                    return
                }

                state.scheduleTimeout(after: timeout, escalationGracePeriod: escalationGracePeriod)

                do {
                    try process.run()
                    state.markLaunched(escalationGracePeriod: escalationGracePeriod)
                } catch {
                    process.terminationHandler = nil
                    state.didFailToLaunch(error: error)
                }
            }
        } onCancel: {
            state.requestStop(reason: .cancelled, escalationGracePeriod: escalationGracePeriod)
        }
    }

    private static func runOnHelperIOQueue<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            helperIOQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func cleanupTemporaryDirectory(_ directory: URL) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            helperIOQueue.async {
                try? FileManager.default.removeItem(at: directory)
                continuation.resume()
            }
        }
    }

    private static func recognizeImageFile(
        at url: URL,
        languages: [String]?,
        level: RecognitionLevel,
        detectURLs: Bool
    ) async throws -> [TextRegion] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OCRProcessFallbackError.invalidInputImage
        }
        return try await TextRecognizer.recognize(
            image: image,
            languages: languages,
            level: level,
            detectURLs: detectURLs
        )
    }

    /// Writes lossless uncompressed TIFF for local temporary IPC with the helper
    /// subprocess (~10x–20x faster encode/decode than zlib PNG with zero quality loss).
    private static func writeHelperImage(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.tiff.identifier as CFString,
            1,
            nil
        ) else {
            throw OCRProcessFallbackError.cannotEncodeImage
        }
        let properties: CFDictionary = [
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFCompression: 1 // TIFF compression none (lossless, zero CPU deflate)
            ]
        ] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            throw OCRProcessFallbackError.cannotEncodeImage
        }
    }

    private static func recognitionLevel(for value: String) -> RecognitionLevel? {
        switch value {
        case "fast": .fast
        case "accurate": .accurate
        default: nil
        }
    }
}

private struct EncodedRegion: Codable {
    let text: String
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let height: CGFloat
    let confidence: Float
    let isURL: Bool

    init(_ region: TextRegion) {
        text = region.text
        x = region.boundingBox.origin.x
        y = region.boundingBox.origin.y
        width = region.boundingBox.width
        height = region.boundingBox.height
        confidence = region.confidence
        isURL = region.isURL
    }

    func makeTextRegion() -> TextRegion {
        TextRegion(
            text: text,
            boundingBox: CGRect(x: x, y: y, width: width, height: height),
            confidence: confidence,
            isURL: isURL
        )
    }
}

private extension TextRegion {
    init(_ encoded: EncodedRegion) {
        self = encoded.makeTextRegion()
    }
}

enum OCRProcessFallbackError: LocalizedError, Equatable {
    case executableNotFound
    case explicitLanguagesUnsupported
    case invalidInputImage
    case cannotEncodeImage
    case helperFailed(Int32)
    case helperTimedOut

    var errorDescription: String? {
        switch self {
        case .executableNotFound: String(localized: "Could not find Capso's executable.")
        case .explicitLanguagesUnsupported: String(localized: "OCR fallback does not support explicit languages.")
        case .invalidInputImage: String(localized: "Could not read the temporary OCR image.")
        case .cannotEncodeImage: String(localized: "Could not prepare the image for OCR retry.")
        case .helperFailed(let status): String(localized: "OCR retry process exited with status \(String(status)).")
        case .helperTimedOut: String(localized: "OCR retry process timed out.")
        }
    }
}

actor OCRHelperLimiter {
    private let maxConcurrent: Int
    private var activeCount = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(maxConcurrent: Int = 1) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        do {
            let value = try await operation()
            release()
            return value
        } catch {
            release()
            throw error
        }
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activeCount < maxConcurrent {
                    activeCount += 1
                    continuation.resume()
                    return
                }
                waiters.append((waiterID, continuation))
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

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }
}

private final class ProcessWaiterState: @unchecked Sendable {
    enum StopReason {
        case cancelled
        case timedOut
    }

    private let lock = NSLock()
    private let ioQueue: DispatchQueue
    private var process: Process?
    private var continuation: CheckedContinuation<Int32, Error>?
    private var launched = false
    private var terminated = false
    private var stopReason: StopReason?
    private var timeoutItem: DispatchWorkItem?
    private var killEscalationItem: DispatchWorkItem?

    init(ioQueue: DispatchQueue) {
        self.ioQueue = ioQueue
    }

    func prepareLaunch(process: Process, continuation: CheckedContinuation<Int32, Error>) -> Bool {
        lock.withLock {
            guard stopReason == nil, !terminated else {
                terminated = true
                return false
            }
            self.process = process
            self.continuation = continuation
            return true
        }
    }

    func scheduleTimeout(after timeout: TimeInterval, escalationGracePeriod: TimeInterval) {
        guard timeout > 0 else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.requestStop(reason: .timedOut, escalationGracePeriod: escalationGracePeriod)
        }
        let shouldSchedule = lock.withLock { () -> Bool in
            guard !terminated, stopReason == nil else { return false }
            timeoutItem = item
            return true
        }
        if shouldSchedule {
            ioQueue.asyncAfter(deadline: .now() + timeout, execute: item)
        }
    }

    func markLaunched(escalationGracePeriod: TimeInterval) {
        let hasPendingStop: Bool = lock.withLock {
            launched = true
            return stopReason != nil
        }
        if hasPendingStop {
            terminateProcess(escalationGracePeriod: escalationGracePeriod)
        }
    }

    func requestStop(reason: StopReason, escalationGracePeriod: TimeInterval) {
        let shouldTerminateNow: Bool = lock.withLock {
            guard !terminated else { return false }
            if stopReason == nil {
                stopReason = reason
            }
            timeoutItem?.cancel()
            timeoutItem = nil
            return launched
        }
        if shouldTerminateNow {
            terminateProcess(escalationGracePeriod: escalationGracePeriod)
        }
    }

    func didFailToLaunch(error: Error) {
        let (pendingContinuation, _) = lock.withLock {
            finishLocked()
        }
        pendingContinuation?.resume(throwing: error)
    }

    func didTerminate(status: Int32) {
        let (pendingContinuation, reason) = lock.withLock {
            finishLocked()
        }
        guard let pendingContinuation else { return }
        switch reason {
        case .cancelled:
            pendingContinuation.resume(throwing: CancellationError())
        case .timedOut:
            pendingContinuation.resume(throwing: OCRProcessFallbackError.helperTimedOut)
        case nil:
            pendingContinuation.resume(returning: status)
        }
    }

    private func finishLocked() -> (CheckedContinuation<Int32, Error>?, StopReason?) {
        terminated = true
        timeoutItem?.cancel()
        timeoutItem = nil
        killEscalationItem?.cancel()
        killEscalationItem = nil
        let pendingContinuation = continuation
        continuation = nil
        process = nil
        return (pendingContinuation, stopReason)
    }

    private func terminateProcess(escalationGracePeriod: TimeInterval) {
        let runningProcess: Process? = lock.withLock {
            guard !terminated, let proc = process else { return nil }
            if killEscalationItem == nil {
                let escalation = DispatchWorkItem { [weak self] in
                    self?.forceKillIfStillRunning()
                }
                killEscalationItem = escalation
                ioQueue.asyncAfter(deadline: .now() + max(0.05, escalationGracePeriod), execute: escalation)
            }
            return proc
        }
        if let runningProcess, runningProcess.isRunning {
            runningProcess.terminate()
        }
    }

    private func forceKillIfStillRunning() {
        let pidToKill: pid_t? = lock.withLock {
            guard !terminated, let proc = process, proc.isRunning else { return nil }
            return proc.processIdentifier
        }
        if let pidToKill, pidToKill > 0 {
            _ = Darwin.kill(pidToKill, SIGKILL)
        }
    }
}

private final class ExitCodeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Int32 = 1

    var value: Int32 {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storedValue = newValue
        }
    }
}

/// Remembers a confirmed process-local Vision failure for this app lifetime.
/// Explicit language requests still try Vision because the helper cannot honor them.
actor OCRFallbackRouter {
    private var prefersFreshProcess = false

    var isUsingFreshProcess: Bool {
        prefersFreshProcess
    }

    func recover(
        automaticLanguages: Bool,
        primaryError: any Error,
        fallback: @Sendable () async throws -> [TextRegion]
    ) async throws -> [TextRegion] {
        try Task.checkCancellation()
        guard primaryError.localizedDescription.contains("TextRecognition.CRImageReaderError")
                || String(describing: primaryError).contains("CRImageReaderError") else {
            throw primaryError
        }
        let regions = try await fallback()
        try Task.checkCancellation()
        if automaticLanguages {
            prefersFreshProcess = true
        }
        return regions
    }

    func recognize(
        automaticLanguages: Bool,
        primary: @Sendable () async throws -> [TextRegion],
        fallback: @Sendable () async throws -> [TextRegion]
    ) async throws -> [TextRegion] {
        try Task.checkCancellation()
        if prefersFreshProcess && automaticLanguages {
            let regions = try await fallback()
            try Task.checkCancellation()
            return regions
        }
        do {
            return try await primary()
        } catch {
            return try await recover(
                automaticLanguages: automaticLanguages,
                primaryError: error,
                fallback: fallback
            )
        }
    }
}
