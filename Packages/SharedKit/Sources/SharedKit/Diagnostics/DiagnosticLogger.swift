import Darwin
import Foundation
import os
import Synchronization

private func capsoUncaughtExceptionHandler(_ exception: NSException) {
    DiagnosticLogger.handleUncaughtException(exception)
}

public enum DiagnosticLogger {
    public static let maxLogBytes = 1_000_000

    /// One-shot lock-free atomic guard ensuring the uncaught exception handler
    /// executes at most once even if logging itself triggers a nested NSException.
    private static let uncaughtExceptionHandlingStarted = Atomic<Bool>(false)

    private static let queueKey = DispatchSpecificKey<UInt8>()
    private static let queue: DispatchQueue = {
        let queue = DispatchQueue(label: "com.awesomemacapps.capso.diagnostic-logger", qos: .utility)
        queue.setSpecific(key: queueKey, value: 1)
        return queue
    }()

    private struct PendingEntry: Sendable {
        let recordedAt: TimeInterval
        let category: String
        let message: String
        let fileURL: URL
        let maxBytes: Int
    }

    private struct PendingQueueState: Sendable {
        var entries: [PendingEntry] = []
        var drainScheduled = false
    }

    private static let pendingState = OSAllocatedUnfairLock(initialState: PendingQueueState())

    public static var logDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("com.awesomemacapps.capso", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
    }

    public static var logFileURL: URL {
        logDirectory.appendingPathComponent("capso.log")
    }

    public static var diagnosticReportDirectories: [URL] {
        [
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true),
            URL(fileURLWithPath: "/Library/Logs/DiagnosticReports", isDirectory: true),
        ]
    }

    public static func installUncaughtExceptionHandler() {
        NSSetUncaughtExceptionHandler(capsoUncaughtExceptionHandler)
    }

    static func handleUncaughtException(
        _ exception: NSException,
        isLoggingEnabled: () -> Bool = {
            UserDefaults.standard.object(forKey: "diagnosticLoggingEnabled") as? Bool ?? false
        },
        writeCrash: (String) -> Void = { message in
            DiagnosticLogger.appendSynchronouslyForCrash(message, category: "Crash")
        }
    ) {
        let alreadyHandling = uncaughtExceptionHandlingStarted.exchange(
            true,
            ordering: .acquiringAndReleasing
        )
        guard !alreadyHandling else { return }

        guard isLoggingEnabled() else { return }

        writeCrash(
            """
            Uncaught NSException
            name=\(exception.name.rawValue)
            reason=\(exception.reason ?? "nil")
            callStack=\(exception.callStackSymbols.joined(separator: "\n"))
            """
        )
    }

    /// Resets the one-shot uncaught exception re-entrancy guard for unit tests.
    static func resetUncaughtExceptionGuardForTesting() {
        uncaughtExceptionHandlingStarted.store(false, ordering: .releasing)
    }

    public static func append(
        _ message: String,
        category: String = "App",
        fileURL: URL = DiagnosticLogger.logFileURL
    ) {
        let entry = PendingEntry(
            recordedAt: Date().timeIntervalSince1970,
            category: category,
            message: message,
            fileURL: fileURL,
            maxBytes: maxLogBytes
        )
        let shouldSchedule: Bool = pendingState.withLock { state in
            state.entries.append(entry)
            if !state.drainScheduled {
                state.drainScheduled = true
                return true
            }
            return false
        }
        if shouldSchedule {
            queue.async {
                drainPendingOnQueue()
            }
        }
    }

    public static func append(
        error: Error,
        context: String,
        category: String = "Error",
        fileURL: URL = DiagnosticLogger.logFileURL
    ) {
        append("\(context): \(error.localizedDescription)", category: category, fileURL: fileURL)
    }

    /// Waits for all previously enqueued asynchronous log writes to finish.
    /// Safe against re-entrant calls from inside the logger queue.
    public static func flush() {
        guard !isOnLoggerQueue else { return }
        queue.sync {
            drainPendingOnQueue()
        }
    }

    /// Synchronously writes a diagnostic record on crash/exception paths while
    /// guarding against deadlock if the exception originated on the logger queue.
    static func appendSynchronouslyForCrash(
        _ message: String,
        category: String = "Crash",
        fileURL: URL = DiagnosticLogger.logFileURL,
        maxBytes: Int = DiagnosticLogger.maxLogBytes
    ) {
        let entry = PendingEntry(
            recordedAt: Date().timeIntervalSince1970,
            category: category,
            message: message,
            fileURL: fileURL,
            maxBytes: maxBytes
        )
        let performWrite = {
            drainPendingOnQueue()
            writeBatch([entry])
        }
        if isOnLoggerQueue {
            performWrite()
        } else {
            queue.sync(execute: performWrite)
        }
    }

    /// Test helper allowing execution on the logger's serial queue to verify
    /// re-entrancy guards without crashing the process.
    static func performOnLoggerQueueForTesting(_ work: @escaping @Sendable () -> Void) {
        queue.sync(execute: work)
    }

    @discardableResult
    public static func prepareLogFile(at fileURL: URL = DiagnosticLogger.logFileURL) -> URL {
        let prepare = { () -> URL in
            drainPendingOnQueue()
            let fm = FileManager.default
            do {
                try fm.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if !fm.fileExists(atPath: fileURL.path) {
                    try Data().write(to: fileURL, options: [.atomic])
                }
            } catch {
                // Diagnostic helpers must never affect app behavior.
            }
            return fileURL
        }
        return isOnLoggerQueue ? prepare() : queue.sync(execute: prepare)
    }

    private static var isOnLoggerQueue: Bool {
        DispatchQueue.getSpecific(key: queueKey) != nil
    }

    private static func drainPendingOnQueue() {
        while true {
            let batch: [PendingEntry] = pendingState.withLock { state in
                if state.entries.isEmpty {
                    state.drainScheduled = false
                    return []
                }
                let taken = state.entries
                state.entries.removeAll(keepingCapacity: true)
                return taken
            }
            guard !batch.isEmpty else { return }
            writeBatch(batch)
        }
    }

    private static func writeBatch(_ batch: [PendingEntry]) {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(min(batch.count * 128, 262_144))

        var index = 0
        while index < batch.count {
            let first = batch[index]
            let targetURL = first.fileURL
            let targetPath = targetURL.path
            let maxBytes = first.maxBytes

            var groupEnd = index + 1
            while groupEnd < batch.count,
                  batch[groupEnd].fileURL == targetURL,
                  batch[groupEnd].maxBytes == maxBytes {
                groupEnd += 1
            }

            writeGroup(
                batch[index..<groupEnd],
                fileURL: targetURL,
                path: targetPath,
                maxBytes: maxBytes,
                buffer: &buffer
            )
            index = groupEnd
        }
    }

    private static func writeGroup(
        _ entries: ArraySlice<PendingEntry>,
        fileURL: URL,
        path: String,
        maxBytes: Int,
        buffer: inout [UInt8]
    ) {
        var st = stat()
        var currentSize: Int = 0
        if stat(path, &st) == 0 {
            currentSize = Int(st.st_size)
        }

        // Rotate upfront if the existing file already exceeds maxBytes.
        if currentSize > maxBytes {
            rotate(fileURL: fileURL, path: path)
            currentSize = 0
        }

        var fd = openForAppend(path: path, fileURL: fileURL)
        guard fd >= 0 else { return }
        defer { if fd >= 0 { close(fd) } }

        buffer.removeAll(keepingCapacity: true)

        for entry in entries {
            if currentSize > maxBytes {
                if !buffer.isEmpty {
                    writeAll(fd: fd, buffer: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
                close(fd)
                rotate(fileURL: fileURL, path: path)
                currentSize = 0
                fd = openForAppend(path: path, fileURL: fileURL)
                guard fd >= 0 else { return }
            }

            let lineStart = buffer.count
            FastDateFormatting.appendUTCISO8601Milliseconds(entry.recordedAt, to: &buffer)
            buffer.append(0x20) // ' '
            buffer.append(0x5B) // '['
            buffer.append(contentsOf: entry.category.utf8)
            buffer.append(0x5D) // ']'
            buffer.append(0x20) // ' '
            buffer.append(contentsOf: entry.message.utf8)
            buffer.append(0x0A) // '\n'
            currentSize += (buffer.count - lineStart)
        }

        if !buffer.isEmpty {
            writeAll(fd: fd, buffer: buffer)
        }
    }

    private static func openForAppend(path: String, fileURL: URL) -> Int32 {
        var fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        if fd >= 0 {
            return fd
        }
        if errno == ENOENT {
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                return -1
            }
            fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        }
        return fd
    }

    private static func writeAll(fd: Int32, buffer: [UInt8]) {
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            let total = raw.count
            while written < total {
                let n = Darwin.write(fd, base.advanced(by: written), total - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    private static func rotate(fileURL: URL, path: String) {
        let rotatedPath = fileURL.deletingPathExtension()
            .appendingPathExtension("old")
            .appendingPathExtension(fileURL.pathExtension)
            .path
        _ = unlink(rotatedPath)
        _ = rename(path, rotatedPath)
    }
}
