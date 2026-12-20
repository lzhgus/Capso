import Foundation
import Testing
@testable import SharedKit

@Suite("DiagnosticLogger", .serialized)
struct DiagnosticLoggerTests {
    @Test("append writes timestamped diagnostic lines after flush")
    func appendWritesLine() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-diagnostic-tests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("capso.log")
        defer { try? FileManager.default.removeItem(at: directory) }

        DiagnosticLogger.append("hello diagnostics", category: "Test", fileURL: fileURL)
        DiagnosticLogger.flush()

        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(contents.contains("[Test] hello diagnostics"))
    }

    @Test("async appends preserve FIFO ordering after flush")
    func asyncAppendsPreserveOrder() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-diagnostic-tests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("capso.log")
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0..<25 {
            DiagnosticLogger.append("event-\(index)", category: "Order", fileURL: fileURL)
        }
        DiagnosticLogger.flush()

        let lines = try String(contentsOf: fileURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(lines.count == 25)
        for index in 0..<25 {
            #expect(lines[index].contains("[Order] event-\(index)"))
        }
    }

    @Test("crash append writes synchronously and avoids deadlock when re-entering logger queue")
    func crashAppendIsReentrantSafe() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-diagnostic-tests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("capso.log")
        defer { try? FileManager.default.removeItem(at: directory) }

        DiagnosticLogger.performOnLoggerQueueForTesting {
            DiagnosticLogger.appendSynchronouslyForCrash("reentrant crash", category: "Crash", fileURL: fileURL)
            DiagnosticLogger.flush()
        }

        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(contents.contains("[Crash] reentrant crash"))
    }

    @Test("rotation moves oversized log file to .old without losing new entry")
    func rotatesOversizedLogFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-diagnostic-tests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("capso.log")
        defer { try? FileManager.default.removeItem(at: directory) }

        DiagnosticLogger.appendSynchronouslyForCrash(
            String(repeating: "x", count: 200),
            category: "Rotate",
            fileURL: fileURL,
            maxBytes: 100
        )
        DiagnosticLogger.appendSynchronouslyForCrash(
            "after-rotation",
            category: "Rotate",
            fileURL: fileURL,
            maxBytes: 100
        )

        let rotatedURL = directory.appendingPathComponent("capso.old.log")
        #expect(FileManager.default.fileExists(atPath: rotatedURL.path))
        let currentContents = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(currentContents.contains("after-rotation"))
    }

    @Test("prepare log file creates an empty selectable file")
    func prepareLogFileCreatesFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-diagnostic-tests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("capso.log")
        defer { try? FileManager.default.removeItem(at: directory) }

        let preparedURL = DiagnosticLogger.prepareLogFile(at: fileURL)

        #expect(preparedURL == fileURL)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(contents.isEmpty)
    }

    @Test("uncaught exception handler suppresses nested re-entrant exceptions and writes at most once")
    func uncaughtExceptionGuardSuppressesNestedReentrancy() throws {
        DiagnosticLogger.resetUncaughtExceptionGuardForTesting()
        defer { DiagnosticLogger.resetUncaughtExceptionGuardForTesting() }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-diagnostic-reentry-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("capso.log")
        defer { try? FileManager.default.removeItem(at: directory) }

        let outer = NSException(name: .genericException, reason: "outer-crash", userInfo: nil)
        let nested = NSException(name: .genericException, reason: "nested-crash", userInfo: nil)
        var writeCount = 0

        DiagnosticLogger.handleUncaughtException(
            outer,
            isLoggingEnabled: { true },
            writeCrash: { message in
                writeCount += 1
                DiagnosticLogger.appendSynchronouslyForCrash(message, category: "Crash", fileURL: fileURL)
                // Simulate a nested exception re-entering the handler during log writing.
                DiagnosticLogger.handleUncaughtException(
                    nested,
                    isLoggingEnabled: { true },
                    writeCrash: { nestedMessage in
                        writeCount += 1
                        DiagnosticLogger.appendSynchronouslyForCrash(nestedMessage, category: "Crash", fileURL: fileURL)
                    }
                )
            }
        )

        #expect(writeCount == 1)
        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(contents.contains("outer-crash"))
        #expect(!contents.contains("nested-crash"))
    }

    @Test("uncaught exception handler running on logger queue handles nested re-entry without deadlocking flush")
    func uncaughtExceptionOnLoggerQueueWithNestedReentryDoesNotDeadlock() throws {
        DiagnosticLogger.resetUncaughtExceptionGuardForTesting()
        defer { DiagnosticLogger.resetUncaughtExceptionGuardForTesting() }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-diagnostic-queue-reentry-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("capso.log")
        defer { try? FileManager.default.removeItem(at: directory) }

        DiagnosticLogger.performOnLoggerQueueForTesting {
            let exception = NSException(name: .internalInconsistencyException, reason: "queue-crash", userInfo: nil)
            DiagnosticLogger.handleUncaughtException(
                exception,
                isLoggingEnabled: { true },
                writeCrash: { message in
                    DiagnosticLogger.appendSynchronouslyForCrash(message, category: "Crash", fileURL: fileURL)
                    DiagnosticLogger.handleUncaughtException(exception, isLoggingEnabled: { true }) { _ in
                        Issue.record("Nested uncaught exception handler call must be ignored")
                    }
                }
            )
        }

        // Normal async logging and flush continue working after the guard triggers.
        DiagnosticLogger.append("after-guard", category: "Test", fileURL: fileURL)
        DiagnosticLogger.flush()

        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(contents.contains("queue-crash"))
        #expect(contents.contains("after-guard"))
    }
}
