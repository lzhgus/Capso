import Foundation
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
    private nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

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
        let recordedAt = Date()
        queue.async {
            let line = "\(timestamp(recordedAt)) [\(category)] \(message)\n"
            write(line, to: fileURL, maxBytes: maxLogBytes)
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
        queue.sync {}
    }

    /// Synchronously writes a diagnostic record on crash/exception paths while
    /// guarding against deadlock if the exception originated on the logger queue.
    static func appendSynchronouslyForCrash(
        _ message: String,
        category: String = "Crash",
        fileURL: URL = DiagnosticLogger.logFileURL,
        maxBytes: Int = DiagnosticLogger.maxLogBytes
    ) {
        let recordedAt = Date()
        let performWrite = {
            let line = "\(timestamp(recordedAt)) [\(category)] \(message)\n"
            write(line, to: fileURL, maxBytes: maxBytes)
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

    public static func recentCrashReportURLs(limit: Int = 10) -> [URL] {
        let fm = FileManager.default
        let matches = diagnosticReportDirectories.flatMap { directory -> [URL] in
            guard let urls = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }

            return urls.filter { url in
                let name = url.lastPathComponent.lowercased()
                let ext = url.pathExtension.lowercased()
                return (name.contains("capso") || name.contains("com.awesomemacapps.capso"))
                    && ["crash", "ips", "diag"].contains(ext)
            }
        }

        return matches
            .map { (url: $0, date: modificationDate($0)) }
            .sorted { $0.date > $1.date }
            .prefix(limit)
            .map(\.url)
    }

    private static var isOnLoggerQueue: Bool {
        DispatchQueue.getSpecific(key: queueKey) != nil
    }

    private static func write(_ line: String, to fileURL: URL, maxBytes: Int) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            rotateIfNeeded(fileURL: fileURL, maxBytes: maxBytes)
            let data = Data(line.utf8)
            if fm.fileExists(atPath: fileURL.path),
               let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: fileURL, options: [.atomic])
            }
        } catch {
            // Diagnostic logging must never affect app behavior.
        }
    }

    private static func timestamp(_ date: Date) -> String {
        isoFormatter.string(from: date)
    }

    private static func rotateIfNeeded(fileURL: URL, maxBytes: Int) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? NSNumber,
              size.intValue > maxBytes else {
            return
        }

        let rotated = fileURL.deletingPathExtension()
            .appendingPathExtension("old")
            .appendingPathExtension(fileURL.pathExtension)
        try? fm.removeItem(at: rotated)
        try? fm.moveItem(at: fileURL, to: rotated)
    }

    private static func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantPast
    }
}
