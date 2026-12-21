import CoreGraphics
import Foundation
import os
import Testing
import Vision
@testable import OCRKit

@Suite("OCRKit")
struct OCRKitTests {
    @Test("OneShotContinuation ignores second resume")
    func oneShotContinuationIgnoresSecondResume() async throws {
        let value: String = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            let oneShot = OneShotContinuation(continuation)

            #expect(oneShot.resume(returning: "first"))
            #expect(!oneShot.resume(returning: "second"))
        }

        #expect(value == "first")
    }

    /// Prewarm must complete without throwing or crashing, even though it
    /// recognizes a blank image with no text in it.
    @Test("Prewarm completes without error")
    func prewarmCompletes() async {
        await TextRecognizer.prewarm()
    }

    // MARK: - Neural engine fallback

    private static let accurateEngineError = NSError(
        domain: "TextRecognition.CRImageReaderError",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "The operation couldn’t be completed. (TextRecognition.CRImageReaderError error 1.)"]
    )

    private func blankImage() throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try #require(context.makeImage())
    }

    /// A degraded system Neural Engine fails every `.accurate` request. The
    /// capture must still produce text by degrading to the `.fast` level
    /// instead of surfacing the error to the user.
    @Test("Accurate failure falls back to fast")
    func accurateFailureFallsBackToFast() async throws {
        let image = try blankImage()
        let fastRegion = TextRegion(text: "fast", boundingBox: .zero, confidence: 1)
        let levels = Locked<[RecognitionLevel]>([])

        let regions = try await TextRecognizer.recognize(
            image: image,
            languages: nil,
            level: .accurate,
            detectURLs: false
        ) { _, _, level, _ in
            levels.withLock { $0.append(level) }
            switch level {
            case .accurate:
                throw Self.accurateEngineError
            case .fast:
                return [fastRegion]
            }
        }

        #expect(levels.value == [.accurate, .fast])
        #expect(regions.map(\.text) == ["fast"])
    }

    /// `.fast` can't read CJK, so falling back would hand the user garbage.
    /// Without fallback support the original accurate error must surface.
    @Test("No fallback when fast cannot read user languages")
    func noFallbackWhenFastCannotReadUserLanguages() async throws {
        let image = try blankImage()
        let levels = Locked<[RecognitionLevel]>([])

        do {
            _ = try await TextRecognizer.recognize(
                image: image,
                languages: nil,
                level: .accurate,
                detectURLs: false,
                allowsFastFallback: { false }
            ) { _, _, level, _ in
                levels.withLock { $0.append(level) }
                throw Self.accurateEngineError
            }
            Issue.record("Expected the accurate failure to propagate")
        } catch {
            #expect((error as NSError).domain == "TextRecognition.CRImageReaderError")
        }

        #expect(levels.value == [.accurate])
    }

    @Test("Fast supports only Latin script languages")
    func fastSupportsOnlyLatinScriptLanguages() {
        let fast = ["en-US", "fr-FR", "it-IT", "de-DE", "es-ES", "pt-BR"]
        #expect(TextRecognizer.fastSupports(["en-GB", "de-CH"], fastLanguages: fast))
        #expect(!TextRecognizer.fastSupports(["zh-Hans-CN"], fastLanguages: fast))
        #expect(!TextRecognizer.fastSupports(["en-US", "ja-JP"], fastLanguages: fast))
        #expect(!TextRecognizer.fastSupports(["ko-KR"], fastLanguages: []))
    }

    /// A successful `.accurate` request must not pay for a second pass.
    @Test("Accurate success does not fall back")
    func accurateSuccessDoesNotFallBack() async throws {
        let image = try blankImage()
        let accurateRegion = TextRegion(text: "accurate", boundingBox: .zero, confidence: 1)
        let levels = Locked<[RecognitionLevel]>([])

        let regions = try await TextRecognizer.recognize(
            image: image,
            languages: nil,
            level: .accurate,
            detectURLs: false
        ) { _, _, level, _ in
            levels.withLock { $0.append(level) }
            return [accurateRegion]
        }

        #expect(levels.value == [.accurate])
        #expect(regions.map(\.text) == ["accurate"])
    }

    /// `.fast` is already the fallback, so its failure is the real error and
    /// must propagate rather than being retried or masked.
    @Test("Fast failure propagates without retry")
    func fastFailurePropagatesWithoutRetry() async throws {
        let image = try blankImage()
        let levels = Locked<[RecognitionLevel]>([])

        do {
            _ = try await TextRecognizer.recognize(
                image: image,
                languages: nil,
                level: .fast,
                detectURLs: false
            ) { _, _, level, _ in
                levels.withLock { $0.append(level) }
                throw Self.accurateEngineError
            }
            Issue.record("Expected the fast-level failure to propagate")
        } catch {
            #expect((error as NSError).domain == "TextRecognition.CRImageReaderError")
        }

        #expect(levels.value == [.fast])
    }

    /// When the fallback fails too, the reported error must stay the original
    /// `.accurate` failure so the user still sees the real cause.
    @Test("Fallback failure reports original error")
    func fallbackFailureReportsOriginalError() async throws {
        let image = try blankImage()
        let levels = Locked<[RecognitionLevel]>([])

        do {
            _ = try await TextRecognizer.recognize(
                image: image,
                languages: nil,
                level: .accurate,
                detectURLs: false
            ) { _, _, level, _ in
                levels.withLock { $0.append(level) }
                if level == .fast {
                    throw NSError(domain: "TextRecognition.FastFailure", code: 7)
                }
                throw Self.accurateEngineError
            }
            Issue.record("Expected recognition to fail")
        } catch {
            #expect((error as NSError).domain == "TextRecognition.CRImageReaderError")
        }

        #expect(levels.value == [.accurate, .fast])
    }

    @Test("Cancellation short-circuits before fast fallback retry")
    func cancellationShortCircuitsBeforeFastFallback() async throws {
        let image = try blankImage()
        let levels = Locked<[RecognitionLevel]>([])

        let task = Task {
            try await TextRecognizer.recognize(
                image: image,
                languages: nil,
                level: .accurate,
                detectURLs: false,
                allowsFastFallback: { true }
            ) { _, _, level, _ in
                levels.withLock { $0.append(level) }
                withUnsafeCurrentTask { $0?.cancel() }
                throw Self.accurateEngineError
            }
        }

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(levels.value == [.accurate])
    }

    @Test("Pre-cancelled recognize throws CancellationError without running Vision")
    func preCancelledRecognizeThrowsCancellationError() async throws {
        let image = try blankImage()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TextRecognizer.recognize(
                image: image,
                level: .accurate,
                detectURLs: false,
                qos: .utility
            )
        }

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch {
            #expect(error is CancellationError)
        }
    }

    @Test("Row sorting handles staircase Y positions safely and orders rows left-to-right")
    func rowSortingHandlesStaircaseYPositions() {
        let regions = [
            TextRegion(text: "row2-right", boundingBox: CGRect(x: 120, y: 18, width: 40, height: 10), confidence: 1),
            TextRegion(text: "row1-right", boundingBox: CGRect(x: 100, y: 0, width: 40, height: 10), confidence: 1),
            TextRegion(text: "row1-left", boundingBox: CGRect(x: 20, y: 6, width: 40, height: 10), confidence: 1),
            TextRegion(text: "row2-left", boundingBox: CGRect(x: 10, y: 16, width: 40, height: 10), confidence: 1),
        ]
        let sorted = TextRecognizer.sortTopToBottomLeftToRight(regions, rowTolerance: 10)
        #expect(sorted.map(\.text) == ["row1-left", "row1-right", "row2-left", "row2-right"])
    }

    @Test("Vision request and cancellation state deallocate after success without retain cycle")
    func visionRequestDeallocatesAfterSuccess() async throws {
        let image = try blankImage()
        let probe = WeakVisionProbe()

        let regions = try await TextRecognizer.recognizeWithVision(
            image: image,
            languages: nil,
            level: .fast,
            detectURLs: false,
            qos: .userInitiated,
            onRequestCreated: { request, state in
                probe.record(request: request, state: state)
            },
            performRequest: { _, request in
                request.completionHandler?(request, nil)
            }
        )

        #expect(regions.isEmpty)
        let released = await probe.waitForDeallocation()
        #expect(released, "VNRecognizeTextRequest and VisionRequestCancellationState must deallocate after success")
    }

    @Test("Vision request and cancellation state deallocate after completion error and perform error")
    func visionRequestDeallocatesAfterFailure() async throws {
        let image = try blankImage()
        let completionProbe = WeakVisionProbe()

        do {
            _ = try await TextRecognizer.recognizeWithVision(
                image: image,
                languages: nil,
                level: .accurate,
                detectURLs: false,
                qos: .userInitiated,
                onRequestCreated: { request, state in
                    completionProbe.record(request: request, state: state)
                },
                performRequest: { _, request in
                    request.completionHandler?(request, Self.accurateEngineError)
                }
            )
            Issue.record("Expected completion error")
        } catch {
            #expect((error as NSError).domain == "TextRecognition.CRImageReaderError")
        }
        #expect(await completionProbe.waitForDeallocation())

        let performProbe = WeakVisionProbe()
        do {
            _ = try await TextRecognizer.recognizeWithVision(
                image: image,
                languages: nil,
                level: .accurate,
                detectURLs: false,
                qos: .userInitiated,
                onRequestCreated: { request, state in
                    performProbe.record(request: request, state: state)
                },
                performRequest: { _, _ in
                    throw Self.accurateEngineError
                }
            )
            Issue.record("Expected perform error")
        } catch {
            #expect((error as NSError).domain == "TextRecognition.CRImageReaderError")
        }
        #expect(await performProbe.waitForDeallocation())
    }

    @Test("Vision request and cancellation state deallocate after mid-flight cancellation")
    func visionRequestDeallocatesAfterCancellation() async throws {
        let image = try blankImage()
        let probe = WeakVisionProbe()
        let enteredPerform = DispatchSemaphore(value: 0)
        let releasePerform = DispatchSemaphore(value: 0)

        let task = Task {
            try await TextRecognizer.recognizeWithVision(
                image: image,
                languages: nil,
                level: .accurate,
                detectURLs: false,
                qos: .userInitiated,
                onRequestCreated: { request, state in
                    probe.record(request: request, state: state)
                },
                performRequest: { _, _ in
                    enteredPerform.signal()
                    _ = releasePerform.wait(timeout: .now() + 5)
                }
            )
        }
        defer { releasePerform.signal() }

        let started = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredPerform.wait(timeout: .now() + 5) == .success)
            }
        }
        #expect(started)

        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch {
            #expect(error is CancellationError)
        }

        releasePerform.signal()
        #expect(await probe.waitForDeallocation())
    }

    @Test("Vision OCR concurrency limiter bounds concurrent requests and cancels queued waiters")
    func visionConcurrencyLimiterBoundsParallelRequests() async throws {
        let image = try blankImage()
        let limiter = VisionConcurrencyLimiter(maxConcurrent: 2)
        let counters = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0))
        let twoRunning = DispatchSemaphore(value: 0)
        let releaseFirstTwo = DispatchSemaphore(value: 0)

        let runner: @Sendable (CGImage, VNRecognizeTextRequest) -> Void = { _, request in
            let currentActive = counters.withLock { c -> Int in
                c.active += 1
                c.peak = max(c.peak, c.active)
                return c.active
            }
            if currentActive == 2 {
                twoRunning.signal()
            }
            _ = releaseFirstTwo.wait(timeout: .now() + 2.0)
            counters.withLock { c in
                c.active -= 1
            }
            request.completionHandler?(request, nil)
        }

        // Launch 2 active tasks to saturate both permits.
        let t1 = Task {
            try await TextRecognizer.recognizeWithVision(
                image: image, languages: nil, level: .fast, detectURLs: false,
                qos: .userInitiated, limiter: limiter, onRequestCreated: nil, performRequest: runner
            )
        }
        let t2 = Task {
            try await TextRecognizer.recognizeWithVision(
                image: image, languages: nil, level: .fast, detectURLs: false,
                qos: .userInitiated, limiter: limiter, onRequestCreated: nil, performRequest: runner
            )
        }

        let deadline = ContinuousClock.now + .seconds(2)
        while counters.withLock({ $0.active < 2 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(counters.withLock { $0.active == 2 })

        // Queue a 3rd task and cancel it while both permits are occupied.
        let queuedCancelled = Task {
            try await TextRecognizer.recognizeWithVision(
                image: image, languages: nil, level: .fast, detectURLs: false,
                qos: .userInitiated, limiter: limiter, onRequestCreated: nil, performRequest: runner
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        queuedCancelled.cancel()

        do {
            _ = try await queuedCancelled.value
            Issue.record("Expected queued waiter to fail with CancellationError")
        } catch {
            #expect(error is CancellationError)
        }

        // Release both active tasks and verify subsequent requests still acquire permits cleanly (no leak).
        releaseFirstTwo.signal()
        releaseFirstTwo.signal()
        _ = try await t1.value
        _ = try await t2.value

        let followUp = try await TextRecognizer.recognizeWithVision(
            image: image, languages: nil, level: .fast, detectURLs: false,
            qos: .userInitiated, limiter: limiter, onRequestCreated: nil,
            performRequest: { _, request in
                request.completionHandler?(request, nil)
            }
        )
        #expect(followUp.isEmpty)

        let peak = counters.withLock { $0.peak }
        #expect(peak == 2)
        #expect(limiter.peakConcurrentCount == 2)
    }
}

private final class WeakVisionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private weak var request: VNRecognizeTextRequest?
    private weak var state: VisionRequestCancellationState?

    func record(request: VNRecognizeTextRequest, state: VisionRequestCancellationState) {
        lock.withLock {
            self.request = request
            self.state = state
        }
    }

    var isDeallocated: Bool {
        lock.withLock {
            request == nil && state == nil
        }
    }

    func waitForDeallocation(timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if isDeallocated { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return isDeallocated
    }
}

/// Minimal lock box so the injected runners can record call arguments from
/// Vision's background callback without tripping strict concurrency.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func withLock(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storage)
    }
}
