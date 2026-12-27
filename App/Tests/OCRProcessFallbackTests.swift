import CoreGraphics
import Darwin
import OCRKit
import XCTest
@testable import Capso

final class OCRProcessFallbackTests: XCTestCase {
    private static let engineError = NSError(
        domain: "TextRecognition.CRImageReaderError", code: 1
    )

    func testSuccessfulRecognitionDoesNotLaunchHelper() async throws {
        let regions = try await OCRProcessFallback.recognize(
            image: makeImage(), languages: nil, level: .accurate, detectURLs: false,
            run: { _, _, _, _, _ in
                [TextRegion(text: "recognized", boundingBox: .zero, confidence: 1)]
            },
            retry: { _, _, _, _, _ in
                XCTFail("Successful OCR must not launch a helper")
                return []
            }
        )
        XCTAssertEqual(regions.map(\.text), ["recognized"])
    }

    func testEngineFailureRetriesWithTheRequestedOptionsAndPreservesRegions() async throws {
        let regions = try await OCRProcessFallback.recognize(
            image: makeImage(), languages: nil, level: .accurate, detectURLs: true,
            usesLanguageCorrection: false,
            run: { _, _, _, _, correction in
                XCTAssertFalse(correction)
                throw Self.engineError
            },
            retry: { image, languages, level, detectURLs, correction in
                XCTAssertFalse(correction)
                XCTAssertEqual(image.width, 8)
                XCTAssertNil(languages)
                XCTAssertEqual(level, .accurate)
                XCTAssertTrue(detectURLs)
                return [TextRegion(
                    text: "https://example.com", boundingBox: CGRect(x: 1, y: 2, width: 3, height: 4),
                    confidence: 0.9, isURL: true
                )]
            }
        )
        let region = try XCTUnwrap(regions.first)
        XCTAssertEqual(region.text, "https://example.com")
        XCTAssertEqual(region.boundingBox, CGRect(x: 1, y: 2, width: 3, height: 4))
        XCTAssertEqual(region.confidence, 0.9)
        XCTAssertTrue(region.isURL)
    }

    func testUnrelatedErrorDoesNotLaunchHelper() async throws {
        do {
            _ = try await OCRProcessFallback.recognize(
                image: makeImage(), languages: nil, level: .fast, detectURLs: false,
                run: { _, _, _, _, _ in throw NSError(domain: "OtherOCRFailure", code: 42) },
                retry: { _, _, _, _, _ in
                    XCTFail("Unrelated failures must not launch a helper")
                    return []
                }
            )
            XCTFail("Expected the original error")
        } catch {
            XCTAssertEqual((error as NSError).domain, "OtherOCRFailure")
            XCTAssertEqual((error as NSError).code, 42)
        }
    }

    func testHelperFailurePropagatesWithoutAnotherRetry() async throws {
        do {
            _ = try await OCRProcessFallback.recognize(
                image: makeImage(), languages: nil, level: .accurate, detectURLs: false,
                run: { _, _, _, _, _ in throw Self.engineError },
                retry: { _, _, _, _, _ in throw NSError(domain: "HelperFailure", code: 2) }
            )
            XCTFail("Expected helper failure")
        } catch {
            XCTAssertEqual((error as NSError).domain, "HelperFailure")
            XCTAssertEqual((error as NSError).code, 2)
        }
    }

    func testFreshPrewarmProcessRecognizesBothSamples() async {
        let success = await OCRProcessFallback.prewarmInFreshProcess()
        XCTAssertTrue(success)
    }

    func testPrewarmTimeoutRejectsCleanExitAfterTermination() async {
        let success = await OCRProcessFallback.prewarmInFreshProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap 'exit 0' TERM; while :; do /bin/sleep 0.05; done"],
            timeout: 1
        )
        XCTAssertFalse(success)
    }

    func testPrewarmTimeoutKillsHelperIgnoringTermination() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let start = ContinuousClock.now
        let success = await OCRProcessFallback.prewarmInFreshProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"trap '' TERM; echo $$ > "$1"; exec /bin/sleep 30"#, "helper", pidFile.path],
            timeout: 1
        )
        let elapsed = ContinuousClock.now - start
        XCTAssertFalse(success)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(1500))
        XCTAssertLessThan(elapsed, .seconds(5))
        let contents = try String(contentsOf: pidFile, encoding: .utf8)
        let pid = try XCTUnwrap(pid_t(contents.trimmingCharacters(in: .whitespacesAndNewlines)))
        let result = kill(pid, 0)
        let error = errno
        XCTAssertEqual(result, -1)
        XCTAssertEqual(error, ESRCH)
    }

    func testFreshHelperProcessReturnsRegionsForBlankImage() async throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 640, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 160))
        let regions = try await OCRProcessFallback.recognize(
            image: XCTUnwrap(context.makeImage()), languages: nil, level: .accurate, detectURLs: false,
            usesLanguageCorrection: false,
            run: { _, _, _, _, _ in throw Self.engineError }
        )
        XCTAssertTrue(regions.isEmpty)
    }

    func testRecognitionHelperHandlesRapidExitsAndRejectsNonzeroStatus() async throws {
        for _ in 0..<20 {
            let child = ChildProcessExit()
            child.process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try await OCRProcessFallback.runRecognitionHelper(child)
            XCTAssertFalse(child.process.isRunning)
        }
        let child = ChildProcessExit()
        child.process.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.process.arguments = ["-c", "exit 7"]
        do {
            try await OCRProcessFallback.runRecognitionHelper(child)
            XCTFail("Accepted a failed helper")
        } catch {
            XCTAssertEqual(child.process.terminationStatus, 7)
        }
    }

    func testRecognitionTimeoutDoesNotAcceptLateSuccessOrLeaveAHelper() async throws {
        for command in ["trap 'exit 0' TERM; while :; do :; done", "trap '' TERM; exec /bin/sleep 20"] {
            let child = ChildProcessExit()
            child.process.executableURL = URL(fileURLWithPath: "/bin/sh")
            child.process.arguments = ["-c", command]
            let start = SuspendingClock.now
            do {
                try await OCRProcessFallback.runRecognitionHelper(child, timeout: .milliseconds(200))
                XCTFail("A timeout must not return recognition results")
            } catch {
                XCTAssertFalse(error is CancellationError)
            }
            XCTAssertLessThan(SuspendingClock.now - start, .seconds(5))
            XCTAssertFalse(child.process.isRunning)
            let pid = child.process.processIdentifier
            XCTAssertGreaterThan(pid, 1)
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
    }

    func testCancellingRecognitionWaitsForTheRetryToExit() async throws {
        let child = ChildProcessExit()
        child.process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.process.arguments = ["15"]
        let image = try makeImage()
        let task = Task { @Sendable in try await Self.recognizeWithRetry(image: image, child: child) }
        let start = SuspendingClock.now
        while !child.process.isRunning && SuspendingClock.now - start < .seconds(3) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(child.process.isRunning)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled retry returned results")
        } catch is CancellationError {}
        XCTAssertLessThan(SuspendingClock.now - start, .seconds(5))
        XCTAssertFalse(child.process.isRunning)
    }

    /// Swift 6.3 cannot check `Self` inside a task closure unless the closure is `@Sendable`.
    nonisolated private static func recognizeWithRetry(image: CGImage, child: ChildProcessExit) async throws {
        _ = try await OCRProcessFallback.recognize(
            image: image, languages: nil, level: .fast, detectURLs: false,
            run: { _, _, _, _, _ in throw engineError },
            retry: { _, _, _, _, _ in
                try await OCRProcessFallback.runRecognitionHelper(child)
                return []
            }
        )
    }

    private func makeImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
