import Foundation
import OCRKit
import XCTest
@testable import Capso

final class OCRFallbackRoutingTests: XCTestCase {
    private static let visionFailure = NSError(
        domain: "TextRecognition.CRImageReaderError", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "TextRecognition.CRImageReaderError"]
    )

    func testConfirmedFailureSkipsPrimaryOnSubsequentCaptures() async throws {
        let router = OCRFallbackRouter()
        let calls = OCRRoutingCalls()
        for _ in 0..<3 {
            _ = try await router.recognize(automaticLanguages: true) { @Sendable in
                await calls.recordPrimary()
                throw Self.visionFailure
            } fallback: { @Sendable in
                await calls.recordFallback()
                return []
            }
        }
        let counts = await calls.counts
        XCTAssertEqual(counts.primary, 1)
        XCTAssertEqual(counts.fallback, 3)
    }

    func testSuccessfulPrimaryDoesNotLatchFallback() async throws {
        let router = OCRFallbackRouter()
        let calls = OCRRoutingCalls()
        for _ in 0..<3 {
            _ = try await router.recognize(automaticLanguages: true) { @Sendable in
                await calls.recordPrimary()
                return []
            } fallback: { @Sendable in
                await calls.recordFallback()
                return []
            }
        }
        let counts = await calls.counts
        XCTAssertEqual(counts.primary, 3)
        XCTAssertEqual(counts.fallback, 0)
    }

    func testCancelledHelperDoesNotLatchFallback() async throws {
        let router = OCRFallbackRouter()
        let task = Task { @Sendable in
            try await router.recognize(automaticLanguages: true) { @Sendable in
                throw Self.visionFailure
            } fallback: { @Sendable in
                withUnsafeCurrentTask { $0?.cancel() }
                return []
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let calls = OCRRoutingCalls()
        _ = try await router.recognize(automaticLanguages: true) { @Sendable in
            await calls.recordPrimary()
            return []
        } fallback: { @Sendable in
            await calls.recordFallback()
            return []
        }
        let counts = await calls.counts
        XCTAssertEqual(counts.primary, 1)
        XCTAssertEqual(counts.fallback, 0)
    }

    func testCancellationInLatchedHelperStillPropagates() async throws {
        let router = OCRFallbackRouter()
        _ = try await router.recognize(automaticLanguages: true) { @Sendable in
            throw Self.visionFailure
        } fallback: { @Sendable in [] }
        let task = Task { @Sendable in
            try await router.recognize(automaticLanguages: true) { @Sendable in
                XCTFail("A confirmed failure must bypass the primary")
                return []
            } fallback: { @Sendable in
                withUnsafeCurrentTask { $0?.cancel() }
                return []
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testFailedHelperDoesNotLatchFallback() async throws {
        let router = OCRFallbackRouter()
        do {
            _ = try await router.recognize(automaticLanguages: true) { @Sendable in
                throw Self.visionFailure
            } fallback: { @Sendable in
                throw URLError(.cannotDecodeContentData)
            }
            XCTFail("Expected helper error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cannotDecodeContentData)
        }
        let calls = OCRRoutingCalls()
        _ = try await router.recognize(automaticLanguages: true) { @Sendable in
            await calls.recordPrimary()
            return []
        } fallback: { @Sendable in
            await calls.recordFallback()
            return []
        }
        let counts = await calls.counts
        XCTAssertEqual(counts.primary, 1)
        XCTAssertEqual(counts.fallback, 0)
    }

    func testExplicitLanguagesStillUsePrimaryAfterConfirmedFailure() async throws {
        let router = OCRFallbackRouter()
        _ = try await router.recognize(automaticLanguages: true) { @Sendable in
            throw Self.visionFailure
        } fallback: { @Sendable in [] }
        let calls = OCRRoutingCalls()
        _ = try await router.recognize(automaticLanguages: false) { @Sendable in
            await calls.recordPrimary()
            return []
        } fallback: { @Sendable in
            await calls.recordFallback()
            return []
        }
        let counts = await calls.counts
        XCTAssertEqual(counts.primary, 1)
        XCTAssertEqual(counts.fallback, 0)
    }

    func testUnrelatedErrorsDoNotInvokeHelper() async {
        let router = OCRFallbackRouter()
        let calls = OCRRoutingCalls()
        do {
            _ = try await router.recognize(automaticLanguages: true) { @Sendable in
                throw URLError(.unknown)
            } fallback: { @Sendable in
                await calls.recordFallback()
                return []
            }
            XCTFail("Expected original error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .unknown)
        }
        let counts = await calls.counts
        XCTAssertEqual(counts.fallback, 0)
    }

    func testCancellationDuringPrimaryDoesNotLaunchHelper() async {
        let router = OCRFallbackRouter()
        let calls = OCRRoutingCalls()
        let task = Task { @Sendable in
            try await router.recognize(automaticLanguages: true) { @Sendable in
                withUnsafeCurrentTask { $0?.cancel() }
                throw Self.visionFailure
            } fallback: { @Sendable in
                await calls.recordFallback()
                return []
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let counts = await calls.counts
        XCTAssertEqual(counts.fallback, 0)
    }

    func testRunProcessReturnsExitStatusForFastProcess() async throws {
        let status = try await OCRProcessFallback.runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            arguments: [],
            timeout: 5
        )
        XCTAssertEqual(status, 0)
    }

    func testRunProcessTimesOutAndTerminatesHangingProcess() async {
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await OCRProcessFallback.runProcess(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"],
                timeout: 0.15,
                escalationGracePeriod: 0.1
            )
            XCTFail("Expected helperTimedOut")
        } catch let error as OCRProcessFallbackError {
            XCTAssertEqual(error, .helperTimedOut)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertLessThan(clock.now - start, .seconds(3))
    }

    func testRunProcessCancelsAndTerminatesRunningProcess() async {
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task {
            try await OCRProcessFallback.runProcess(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"],
                timeout: 10,
                escalationGracePeriod: 0.1
            )
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertLessThan(clock.now - start, .seconds(3))
    }

    func testRunProcessEscalatesToSIGKILLWhenProcessIgnoresSIGTERM() async {
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await OCRProcessFallback.runProcess(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "trap '' TERM; sleep 30"],
                timeout: 0.15,
                escalationGracePeriod: 0.1
            )
            XCTFail("Expected helperTimedOut")
        } catch let error as OCRProcessFallbackError {
            XCTAssertEqual(error, .helperTimedOut)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertLessThan(clock.now - start, .seconds(3))
    }

    func testHelperLimiterEnforcesSingleConcurrencyAndCancelsQueuedWaiter() async throws {
        let limiter = OCRHelperLimiter(maxConcurrent: 1)
        let tracker = ConcurrencyTracker()

        let first = Task {
            try await limiter.withPermit {
                await tracker.enter()
                try await Task.sleep(for: .milliseconds(120))
                await tracker.leave()
                return "first"
            }
        }
        try await Task.sleep(for: .milliseconds(25))

        let cancelledWaiter = Task {
            try await limiter.withPermit {
                await tracker.enter()
                await tracker.leave()
                return "cancelled"
            }
        }
        let third = Task {
            try await limiter.withPermit {
                await tracker.enter()
                await tracker.leave()
                return "third"
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        cancelledWaiter.cancel()

        do {
            _ = try await cancelledWaiter.value
            XCTFail("Expected cancelled waiter to throw CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        let firstResult = try await first.value
        let thirdResult = try await third.value
        XCTAssertEqual(firstResult, "first")
        XCTAssertEqual(thirdResult, "third")
        let maxObserved = await tracker.maxConcurrent
        XCTAssertEqual(maxObserved, 1)
    }

    func testHelperTimedOutUsesDedicatedLocalizedErrorDescription() {
        let description = OCRProcessFallbackError.helperTimedOut.errorDescription
        XCTAssertEqual(description, String(localized: "OCR retry process timed out."))
        XCTAssertNotEqual(
            description,
            OCRProcessFallbackError.helperFailed(1).errorDescription
        )
    }
}

private actor ConcurrencyTracker {
    private var current = 0
    private(set) var maxConcurrent = 0

    func enter() {
        current += 1
        maxConcurrent = max(maxConcurrent, current)
    }

    func leave() {
        current -= 1
    }
}

private actor OCRRoutingCalls {
    private(set) var counts = (primary: 0, fallback: 0)
    func recordPrimary() { counts.primary += 1 }
    func recordFallback() { counts.fallback += 1 }
}
