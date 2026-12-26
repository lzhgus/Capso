import CoreMedia
import EffectsKit
import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class AgentWindowRecordingTests: XCTestCase {
    private final class Driver: WindowRecordingDriver {
        var onFirstVideoFrame: (@Sendable (TimeInterval) -> Void)?
        var onDiskSpaceLow: (@MainActor () -> Void)?
        var onStreamInterrupted: (@MainActor (Error) -> Void)?
        var config: RecordingConfig?
        var failStart = false
        var failStop = false
        var stops = 0
        var exists = true
        var hasPermission = true
        var availableBytes: Int64? = .max
        let directory = FileManager.default.temporaryDirectory

        func windowExists(_ id: CGWindowID) -> Bool { exists && id == 42 }

        func startRecording(config: RecordingConfig, excludeWindowIDs: [CGWindowID]) async throws {
            self.config = config
            if failStart { throw RecordingError.writerFailedToStart }
        }

        func stopRecording() async throws -> RecordingResult {
            stops += 1
            if failStop { throw RecordingError.noFramesCaptured }
            let url = try XCTUnwrap(config?.cursorTelemetryURL).appendingPathExtension("mov")
            return RecordingResult(fileURL: url, duration: 1, format: .video, size: CGSize(width: 400, height: 300))
        }
    }

    private let source = AgentRecordingSource(agentName: "Atlas", appName: "Canvas",
                                              bundleID: "test.canvas", windowTitle: "Drawing")
    private let driver = Driver()
    private var outcomes: [AgentWindowRecording.Outcome] = []

    private func coordinator() throws -> RecordingCoordinator {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return RecordingCoordinator(settings: AppSettings(defaults: defaults))
    }

    private func start(_ coordinator: RecordingCoordinator) async throws -> AgentWindowRecording {
        try await coordinator.startAgentRecording(
            windowID: 42, size: CGSize(width: 400, height: 300), source: source, driver: driver
        ) { [weak self] outcome in
            self?.outcomes.append(outcome)
            if let url = outcome.cursorURL {
                self?.addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    private func finished() async throws -> AgentWindowRecording.Outcome {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while outcomes.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(driver.stops, 1)
        XCTAssertEqual(outcomes.count, 1)
        return try XCTUnwrap(outcomes.first)
    }

    func testSilentWindowCaptureAndReportedClicks() async throws {
        let owner = try coordinator()
        let session = try await start(owner)
        XCTAssertTrue(owner.blocksAgentCapture)
        let config = try XCTUnwrap(driver.config)
        XCTAssertEqual(config.target, .window(windowID: 42))
        XCTAssertEqual(config.agentSource, source)
        XCTAssertFalse(config.showCursor)
        XCTAssertTrue(config.showsCursorInEditor == true)
        XCTAssertFalse(config.captureMicrophone)
        XCTAssertFalse(config.captureSystemAudio)
        XCTAssertNil(config.cameraVideoURL)
        do {
            _ = try await start(owner)
            XCTFail("Allowed a second recording")
        } catch RecordingError.alreadyRecording {}
        XCTAssertEqual(session.report(x: 0.1, y: 0.8, type: .leftClick), 0)
        driver.onFirstVideoFrame?(CMClockGetTime(CMClockGetHostTimeClock()).seconds - 0.5)
        let time = try XCTUnwrap(session.report(x: 0.75, y: 0.2, type: .keyDown))
        XCTAssertGreaterThanOrEqual(time, 0.5)
        session.stop()
        XCTAssertNil(session.report(x: 0, y: 0, type: .leftClick))
        let outcome = try await finished()
        guard case .stopped = outcome.reason else { return XCTFail("Expected explicit stop") }
        XCTAssertEqual(try outcome.recording.get().fileURL, config.cursorTelemetryURL?.appendingPathExtension("mov"))
        let data = try CursorTelemetry.load(from: XCTUnwrap(outcome.cursorURL))
        XCTAssertEqual(data.events.map(\.timestamp), [0, 0, time, time])
        XCTAssertEqual(data.events.map(\.type), [.move, .leftClick, .move, .keyDown])
        XCTAssertEqual(data.recordingAreaWidth, 400)
        XCTAssertFalse(owner.isRecording)
    }

    func testStartupErrorsReleaseTheSlot() async throws {
        let owner = try coordinator()
        do {
            driver.availableBytes = DiskSpace.recommendedToStartRecording - 1
            _ = try await start(owner)
            XCTFail("Started with low space")
        } catch AgentWindowRecording.StartError.lowDiskSpace {}
        do {
            driver.availableBytes = .max
            driver.hasPermission = false
            _ = try await start(owner)
            XCTFail("Started without permission")
        } catch AgentWindowRecording.StartError.noPermission {}
        driver.hasPermission = true
        driver.exists = false
        do {
            _ = try await start(owner)
            XCTFail("Started without a window")
        } catch RecordingError.windowNotFound(42) {}
        XCTAssertNil(driver.config)
        driver.exists = true
        driver.failStart = true
        do {
            _ = try await start(owner)
            XCTFail("Ignored a start error")
        } catch RecordingError.writerFailedToStart {}
        XCTAssertFalse(owner.blocksAgentCapture)
        XCTAssertTrue(outcomes.isEmpty)
    }

    func testLowSpaceKeepsVideoAndWinsConcurrentStop() async throws {
        let owner = try coordinator()
        let session = try await start(owner)
        driver.onDiskSpaceLow?()
        driver.onStreamInterrupted?(RecordingError.notRecording)
        session.stop()
        let outcome = try await finished()
        guard case .lowDiskSpace = outcome.reason else { return XCTFail("Expected low space") }
        _ = try outcome.recording.get()
        XCTAssertFalse(owner.isRecording)
    }

    func testWindowDisappearsWithoutStreamError() async throws {
        let owner = try coordinator()
        _ = try await start(owner)
        driver.exists = false
        let outcome = try await finished()
        guard case .windowClosed = outcome.reason else { return XCTFail("Expected closed window") }
        _ = try outcome.recording.get()
        XCTAssertFalse(owner.isRecording)
    }

    func testStreamInterruptionWithExistingWindow() async throws {
        let owner = try coordinator()
        _ = try await start(owner)
        driver.onStreamInterrupted?(RecordingError.cancelled)
        let outcome = try await finished()
        guard case .interrupted(RecordingError.cancelled) = outcome.reason else {
            return XCTFail("Expected the stream error")
        }
        _ = try outcome.recording.get()
        XCTAssertFalse(owner.isRecording)
    }

    func testWindowClosedBeforeFirstFrame() async throws {
        let owner = try coordinator()
        _ = try await start(owner)
        driver.failStop = true
        driver.exists = false
        driver.onStreamInterrupted?(RecordingError.notRecording)
        let outcome = try await finished()
        guard case .windowClosed = outcome.reason,
              case .failure(RecordingError.noFramesCaptured) = outcome.recording else {
            return XCTFail("Expected closed window with no frames")
        }
        XCTAssertNil(outcome.cursorURL)
        XCTAssertFalse(owner.isRecording)
    }
}
