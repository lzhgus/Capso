import Foundation
import Testing
@testable import SharedKit

@Suite("DiagnosticLogger")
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
}
