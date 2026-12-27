import CoreGraphics
import CoreMedia
import EffectsKit
import Foundation
import RecordingKit

@MainActor
protocol WindowRecordingDriver: AnyObject {
    var directory: URL { get }
    var availableBytes: Int64? { get }
    var hasPermission: Bool { get }
    func windowExists(_ id: CGWindowID) -> Bool
    var onFirstVideoFrame: (@Sendable (TimeInterval) -> Void)? { get set }
    var onDiskSpaceLow: (@MainActor () -> Void)? { get set }
    var onStreamInterrupted: (@MainActor (Error) -> Void)? { get set }
    func startRecording(config: RecordingConfig, excludeWindowIDs: [CGWindowID]) async throws
    func stopRecording() async throws -> RecordingResult
}

extension ScreenRecorder: WindowRecordingDriver {
    var directory: URL { Self.recordingDirectory }
    var availableBytes: Int64? { DiskSpace.availableBytes(at: directory) }
    var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    func windowExists(_ id: CGWindowID) -> Bool {
        Self.windowDescription(id) != nil
    }

    nonisolated static func windowDescription(_ id: CGWindowID) -> [String: Any]? {
        // The description API takes raw window IDs, including those off screen.
        guard id != kCGNullWindowID else { return nil }
        var value = UnsafeRawPointer(bitPattern: Int(id))
        guard let ids = CFArrayCreate(nil, &value, 1, nil),
              let info = (CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]])?.first,
              info[kCGWindowNumber as String] as? CGWindowID == id else { return nil }
        return info
    }
}

/// A single window capture with no interactive recording UI or automatic export.
@MainActor
final class AgentWindowRecording {
    enum StartError: Error { case lowDiskSpace, noPermission }
    enum EndReason { case stopped, lowDiskSpace, windowClosed, interrupted(Error) }

    struct Outcome {
        let reason: EndReason
        let recording: Result<RecordingResult, Error>
        let cursorURL: URL?
    }

    private let driver: any WindowRecordingDriver
    private let telemetry: CursorTelemetry
    private let cursorURL: URL
    private var completion: ((Outcome) -> Void)?
    private var windowCheck: Task<Void, Never>?

    init(size: CGSize, driver: any WindowRecordingDriver) {
        self.driver = driver
        telemetry = CursorTelemetry(recordingRect: CGRect(origin: .zero, size: size), reportsOnly: true)
        cursorURL = driver.directory.appendingPathComponent("capso_recording_\(UUID()).cursor.json")
    }

    func start(windowID: CGWindowID, source: AgentRecordingSource, onFinish: @escaping (Outcome) -> Void) async throws {
        guard completion == nil, windowCheck == nil else { throw RecordingError.alreadyRecording }
        guard driver.hasPermission else { throw StartError.noPermission }
        guard driver.windowExists(windowID) else { throw RecordingError.windowNotFound(windowID) }
        if let bytes = driver.availableBytes, bytes < DiskSpace.recommendedToStartRecording {
            throw StartError.lowDiskSpace
        }
        var config = RecordingConfig(windowID: windowID, captureSystemAudio: false,
                                     captureMicrophone: false, showCursor: false)
        config.agentSource = source
        config.showsCursorInEditor = true
        config.cursorTelemetryURL = cursorURL
        telemetry.start(incrementalSaveURL: cursorURL)
        driver.onFirstVideoFrame = { [weak telemetry] time in telemetry?.alignOrigin(toHostTime: time) }
        driver.onDiskSpaceLow = { [weak self] in self?.finish(.lowDiskSpace) }
        driver.onStreamInterrupted = { [weak self] error in
            guard let self else { return }
            finish(driver.windowExists(windowID) ? .interrupted(error) : .windowClosed)
        }
        completion = onFinish
        do {
            try await driver.startRecording(config: config, excludeWindowIDs: [])
        } catch {
            completion = nil
            telemetry.stop()
            try? FileManager.default.removeItem(at: cursorURL)
            throw error
        }
        // A single-window stream can go silent without reporting an interruption.
        // Check existence, not visibility: an obscured or minimized window still exists.
        guard completion != nil else { return }
        windowCheck = Task { [weak self, driver] in
            while self != nil && !Task.isCancelled {
                if !driver.windowExists(windowID) {
                    self?.finish(.windowClosed)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }

    func report(x: Double, y: Double, type: CursorEventType) -> TimeInterval? {
        guard completion != nil else { return nil }
        return telemetry.report(x: x, y: y, type: type, at: CMClockGetTime(CMClockGetHostTimeClock()).seconds)
    }

    func stop() { finish(.stopped) }

    private func finish(_ reason: EndReason) {
        guard let completion else { return }
        self.completion = nil
        windowCheck?.cancel()
        Task {
            let recording: Result<RecordingResult, Error>
            var end = reason
            do {
                let result = try await driver.stopRecording()
                if result.stopInterrupted { end = .interrupted(POSIXError(.ETIMEDOUT)) }
                recording = .success(result)
            } catch let error as UnfinishedAgentRecording {
                // Save the final cursor data alongside the recoverable movie fragments.
                end = .interrupted(error)
                recording = .failure(error)
            } catch {
                telemetry.stop()
                try? FileManager.default.removeItem(at: cursorURL)
                completion(Outcome(reason: reason, recording: .failure(error), cursorURL: nil))
                return
            }
            telemetry.stop()
            let saved = await Task.detached(priority: .utility) { [telemetry, cursorURL] in
                (try? telemetry.save(to: cursorURL)) != nil
            }.value
            let cursor = saved || FileManager.default.fileExists(atPath: cursorURL.path) ? cursorURL : nil
            completion(Outcome(reason: end, recording: recording, cursorURL: cursor))
        }
    }
}
