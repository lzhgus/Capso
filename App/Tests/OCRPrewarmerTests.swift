import CoreGraphics
import Foundation
import OCRKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class OCRPrewarmerTests: XCTestCase {
    private func makeSettings() -> AppSettings {
        let suite = "OCRPrewarmerTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return AppSettings(defaults: UserDefaults(suiteName: suite)!)
    }

    func testAgentOnlyLaunchWarmsLocallyEvenOnPreviouslyWarmedBuild() async {
        for cold in [false, true] {
            let settings = makeSettings()
            settings.aiAgentsEnabled = true
            if !cold { settings.ocrPrewarmSystemBuild = "current" }
            var calls: [String] = []
            let warmer = OCRPrewarmer(settings: settings, systemBuild: "current", helper: {
                calls.append("helper")
                return true
            }, otherScriptsHelper: {}, prewarm: {
                XCTFail("Expected the agent OCR configuration")
                return false
            }, agentPrewarm: {
                calls.append("agent")
                return true
            })
            await warmer.prewarmAtLaunch()?.value
            XCTAssertEqual(calls, cold ? ["helper", "agent"] : ["agent"])
            XCTAssertNil(warmer.prewarmForInteraction(forAgents: true))
        }
    }

    func testEnableDuringHelperReusesItAndHonorsDisable() async throws {
        for keepEnabled in [false, true] {
            let settings = makeSettings()
            settings.ocrOnboardingShown = true
            var helpers = 0
            var runs = 0
            let warmer = OCRPrewarmer(settings: settings, systemBuild: "current", helper: {
                helpers += 1
                return true
            }, otherScriptsHelper: {}, agentPrewarm: {
                runs += 1
                return true
            })
            let launch = try XCTUnwrap(warmer.prewarmAtLaunch())
            settings.aiAgentsEnabled = true
            XCTAssertNil(warmer.prewarmForInteraction(forAgents: true))
            settings.aiAgentsEnabled = keepEnabled
            await launch.value
            XCTAssertEqual(helpers, 1)
            XCTAssertEqual(runs, keepEnabled ? 1 : 0)
        }
    }

    func testLaunchRequiresPriorUseAndNewBuildAndOnlyRunsHelper() async {
        let settings = makeSettings()
        var calls = 0
        let warmer = OCRPrewarmer(settings: settings, systemBuild: "current", helper: {
            calls += 1
            return true
        }, otherScriptsHelper: {}, prewarm: { XCTFail("Launch must not load Vision in the app"); return false })
        XCTAssertNil(warmer.prewarmAtLaunch())

        settings.ocrOnboardingShown = true
        settings.ocrPrewarmSystemBuild = "current"
        XCTAssertNil(warmer.prewarmAtLaunch())

        settings.ocrPrewarmSystemBuild = "previous"
        await warmer.prewarmAtLaunch()?.value
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(settings.ocrPrewarmSystemBuild, "current")
    }

    func testColdInteractionRunsHelperThenLocalAndThrottlesFromCompletion() async throws {
        let settings = makeSettings()
        var now = ContinuousClock.now
        var calls: [String] = []
        let warmer = OCRPrewarmer(settings: settings, systemBuild: "current", now: { now }, helper: {
            calls.append("helper")
            return true
        }, otherScriptsHelper: {}, prewarm: {
            XCTAssertEqual(settings.ocrPrewarmSystemBuild, "current")
            calls.append("local")
            return true
        })
        let task = try XCTUnwrap(warmer.prewarmForInteraction())
        XCTAssertNil(warmer.prewarmForInteraction())
        now += .seconds(25)
        await task.value
        XCTAssertEqual(calls, ["helper", "local"])
        now += .seconds(59)
        XCTAssertNil(warmer.prewarmForInteraction())
        now += .seconds(1)
        await warmer.prewarmForInteraction()?.value
        XCTAssertEqual(calls, ["helper", "local", "local"])
    }

    func testOtherScriptsStartAfterTheHelperAndBlockNothing() async throws {
        let settings = makeSettings()
        let (pause, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let started = expectation(description: "other scripts started")
        var calls: [String] = []
        let warmer = OCRPrewarmer(settings: settings, systemBuild: "current", helper: {
            calls.append("helper")
            return true
        }, otherScriptsHelper: {
            XCTAssertEqual(calls.first, "helper")
            started.fulfill()
            for await _ in pause {}
        }, prewarm: {
            calls.append("local")
            return true
        })
        await warmer.prewarmForInteraction()?.value
        await fulfillment(of: [started], timeout: 2)
        try await warmer.waitForHelper()
        XCTAssertEqual(calls, ["helper", "local"])
    }

    func testFailedInteractionNeverLoadsLocallyAndStopsAfterThreeFailures() async throws {
        let settings = makeSettings()
        settings.ocrPrewarmSystemBuild = "previous"
        var attempts = 0
        let warmer = OCRPrewarmer(settings: settings, systemBuild: "current", helper: {
            attempts += 1
            return false
        }, otherScriptsHelper: {
            XCTFail("Failed helper must not start another one")
        }, prewarm: { XCTFail("Failed helper must not trigger local prewarm"); return false })
        await warmer.prewarmForInteraction()?.value
        XCTAssertEqual(settings.ocrPrewarmSystemBuild, "previous")
        XCTAssertEqual(attempts, 1)
        await warmer.prewarmForInteraction()?.value
        XCTAssertEqual(attempts, 2)
        await warmer.prewarmForInteraction()?.value
        XCTAssertEqual(attempts, 3)
        XCTAssertNil(warmer.prewarmForInteraction())
        try await warmer.waitForHelper()
        XCTAssertEqual(attempts, 3)
    }

    func testLaunchStopsAfterThreeFailures() async throws {
        let settings = makeSettings()
        settings.translationOnboardingShown = true
        var attempts = 0
        var delays: [Duration] = []
        let warmer = OCRPrewarmer(settings: settings, helper: {
            attempts += 1
            return false
        }, sleep: { delay in
            delays.append(delay)
        })
        let launch = try XCTUnwrap(warmer.prewarmAtLaunch())
        XCTAssertNil(warmer.prewarmForInteraction())
        await launch.value
        XCTAssertNil(settings.ocrPrewarmSystemBuild)
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(delays, [.seconds(60), .seconds(60)])
        XCTAssertNil(warmer.prewarmForInteraction())
    }

    func testAccurateWaitsForFailedHelperWhileFastAndCancellationProceed() async throws {
        let (pause, resume) = AsyncStream<Void>.makeStream()
        let warmer = OCRPrewarmer(settings: makeSettings(), helper: {
            for await _ in pause {}
            return false
        })
        let helper = try XCTUnwrap(warmer.prewarmForInteraction())
        let image = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage())
        let waiting = expectation(description: "both accurate requests waiting")
        waiting.expectedFulfillmentCount = 2
        let released = expectation(description: "helper released")
        let recognized = expectation(description: "one accurate request after release")
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            XCTFail("Fast recognition or cancellation blocked on the helper")
            resume.finish()
        }
        defer {
            timeout.cancel()
            resume.finish()
        }

        @Sendable func recognize(_ level: RecognitionLevel) async throws {
            _ = try await OCRProcessFallback.recognize(
                image: image, languages: nil, level: level, detectURLs: false,
                run: { _, _, level, _, _ in
                    if level == .accurate { recognized.fulfill() }
                    return []
                },
                waitForHelper: {
                    waiting.fulfill()
                    try await warmer.waitForHelper()
                }
            )
        }
        let accurate = Task { try await recognize(.accurate) }
        let cancelled = Task { try await recognize(.accurate) }
        await fulfillment(of: [waiting], timeout: 1)
        try await recognize(.fast)
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        released.fulfill()
        resume.finish()
        await helper.value
        try await accurate.value
        await fulfillment(of: [released, recognized], timeout: 1, enforceOrder: true)
    }

    func testInteractionDuringLaunchBackoffSupersedesRetry() async throws {
        let settings = makeSettings()
        settings.ocrOnboardingShown = true
        let (pause, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let sleeping = expectation(description: "retry sleeping")
        var attempts = 0
        var local = 0
        let warmer = OCRPrewarmer(settings: settings, systemBuild: "current", helper: {
            attempts += 1
            return attempts == 2
        }, otherScriptsHelper: {}, prewarm: {
            local += 1
            return true
        }, sleep: { _ in
            sleeping.fulfill()
            for await _ in pause {}
        })
        let launch = try XCTUnwrap(warmer.prewarmAtLaunch())
        await fulfillment(of: [sleeping], timeout: 2)
        try await warmer.waitForHelper()
        await warmer.prewarmForInteraction()?.value
        resume.finish()
        await launch.value
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(local, 1)
        XCTAssertEqual(settings.ocrPrewarmSystemBuild, "current")
    }
}
