// Packages/EffectsKit/Tests/EffectsKitTests/CursorTelemetryTests.swift

import AppKit
import Testing
import Foundation
import CoreGraphics
@testable import EffectsKit

@Suite("CursorEvent model")
struct CursorEventModelTests {

    @Test("CursorEvent encodes and decodes correctly")
    func cursorEventRoundTrip() throws {
        let original = CursorEvent(timestamp: 1.5, x: 0.25, y: 0.75, type: .leftClick)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(CursorEvent.self, from: data)

        #expect(decoded.timestamp == original.timestamp)
        #expect(decoded.x == original.x)
        #expect(decoded.y == original.y)
        #expect(decoded.type == original.type)
    }

    @Test("CursorEventType raw values are stable")
    func cursorEventTypeRawValues() {
        #expect(CursorEventType.move.rawValue == "move")
        #expect(CursorEventType.leftClick.rawValue == "leftClick")
        #expect(CursorEventType.rightClick.rawValue == "rightClick")
    }

    @Test("CursorTelemetryData encodes and decodes with multiple events")
    func telemetryDataRoundTrip() throws {
        let events: [CursorEvent] = [
            CursorEvent(timestamp: 0.0, x: 0.0, y: 0.0, type: .move),
            CursorEvent(timestamp: 1.0, x: 0.5, y: 0.5, type: .leftClick),
            CursorEvent(timestamp: 2.0, x: 1.0, y: 1.0, type: .rightClick),
        ]
        let original = CursorTelemetryData(
            recordingAreaWidth: 1920,
            recordingAreaHeight: 1080,
            events: events
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(CursorTelemetryData.self, from: data)

        #expect(decoded.recordingAreaWidth == 1920)
        #expect(decoded.recordingAreaHeight == 1080)
        #expect(decoded.events.count == 3)
        #expect(decoded.events[1].type == .leftClick)
        #expect(decoded.events[2].x == 1.0)
    }
}

@Suite("CursorTelemetry normalization")
struct CursorTelemetryNormalizationTests {

    /// Recording area: 100×200 pt at origin (0, 0) in display coords.
    private func makeTelemetry(rect: CGRect = CGRect(x: 0, y: 0, width: 100, height: 200)) -> CursorTelemetry {
        CursorTelemetry(recordingRect: rect)
    }

    @Test("Normalizes a point at the top-left corner")
    func normalizeTopLeft() {
        let telemetry = makeTelemetry()
        let result = telemetry.normalize(globalPoint: CGPoint(x: 0, y: 0))
        #expect(result.x == 0.0)
        #expect(result.y == 0.0)
    }

    @Test("Normalizes a point at the bottom-right corner")
    func normalizeBottomRight() {
        let telemetry = makeTelemetry()
        let result = telemetry.normalize(globalPoint: CGPoint(x: 100, y: 200))
        #expect(result.x == 1.0)
        #expect(result.y == 1.0)
    }

    @Test("Normalizes a centered point")
    func normalizeCenter() {
        let telemetry = makeTelemetry()
        let result = telemetry.normalize(globalPoint: CGPoint(x: 50, y: 100))
        #expect(abs(result.x - 0.5) < 1e-10)
        #expect(abs(result.y - 0.5) < 1e-10)
    }

    @Test("Normalizes relative to non-zero rect origin")
    func normalizeWithOffset() {
        let rect = CGRect(x: 200, y: 300, width: 400, height: 600)
        let telemetry = CursorTelemetry(recordingRect: rect)
        // Global point at center of the rect
        let result = telemetry.normalize(globalPoint: CGPoint(x: 400, y: 600))
        #expect(abs(result.x - 0.5) < 1e-10)
        #expect(abs(result.y - 0.5) < 1e-10)
    }

    @Test("Clamps a point to the left of the recording area")
    func clampLeft() {
        let telemetry = makeTelemetry()
        let result = telemetry.normalize(globalPoint: CGPoint(x: -50, y: 100))
        #expect(result.x == 0.0)
        #expect(abs(result.y - 0.5) < 1e-10)
    }

    @Test("Clamps a point to the right of the recording area")
    func clampRight() {
        let telemetry = makeTelemetry()
        let result = telemetry.normalize(globalPoint: CGPoint(x: 200, y: 100))
        #expect(result.x == 1.0)
    }

    @Test("Clamps a point above the recording area")
    func clampTop() {
        let telemetry = makeTelemetry()
        let result = telemetry.normalize(globalPoint: CGPoint(x: 50, y: -100))
        #expect(result.y == 0.0)
    }

    @Test("Clamps a point below the recording area")
    func clampBottom() {
        let telemetry = makeTelemetry()
        let result = telemetry.normalize(globalPoint: CGPoint(x: 50, y: 400))
        #expect(result.y == 1.0)
    }
}

@Suite("CursorTelemetry data collection and export")
struct CursorTelemetryExportTests {

    @Test("exportData returns correct event count and normalized coords")
    func exportData() {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 100)
        let telemetry = CursorTelemetry(
            recordingRect: rect,
            moveThrottleInterval: 0,
            fallbackHooks: nil,
            initialStartTime: 10.0
        )
        telemetry.applyTapHealthUpdate(isHealthy: true)

        telemetry.recordCapturedEvent(uptime: 10.0, globalPoint: CGPoint(x: 100, y: 50), type: .move, throttleMove: false, source: .eventTap)
        telemetry.recordCapturedEvent(uptime: 10.5, globalPoint: CGPoint(x: 0, y: 0), type: .leftClick, throttleMove: false, source: .eventTap)
        telemetry.recordCapturedEvent(uptime: 11.0, globalPoint: CGPoint(x: 200, y: 100), type: .rightClick, throttleMove: false, source: .eventTap)

        let data = telemetry.exportData()

        #expect(data.events.count == 3)
        #expect(data.recordingAreaWidth == 200)
        #expect(data.recordingAreaHeight == 100)

        // Center point should normalize to 0.5, 0.5
        #expect(abs(data.events[0].x - 0.5) < 1e-10)
        #expect(abs(data.events[0].y - 0.5) < 1e-10)

        // Top-left corner
        #expect(data.events[1].x == 0.0)
        #expect(data.events[1].y == 0.0)

        // Bottom-right corner
        #expect(data.events[2].x == 1.0)
        #expect(data.events[2].y == 1.0)
    }

    @Test("exportData preserves timestamps")
    func exportDataTimestamps() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let telemetry = CursorTelemetry(
            recordingRect: rect,
            moveThrottleInterval: 0,
            fallbackHooks: nil,
            initialStartTime: 0.0
        )
        telemetry.applyTapHealthUpdate(isHealthy: true)

        telemetry.recordCapturedEvent(uptime: 0.123, globalPoint: CGPoint(x: 50, y: 50), type: .move, throttleMove: false, source: .eventTap)
        telemetry.recordCapturedEvent(uptime: 4.567, globalPoint: CGPoint(x: 50, y: 50), type: .leftClick, throttleMove: false, source: .eventTap)

        let data = telemetry.exportData()
        #expect(abs(data.events[0].timestamp - 0.123) < 1e-9)
        #expect(abs(data.events[1].timestamp - 4.567) < 1e-9)
    }

    @Test("exportData is empty when no events were added")
    func exportDataEmpty() {
        let telemetry = CursorTelemetry(recordingRect: CGRect(x: 0, y: 0, width: 100, height: 100))
        let data = telemetry.exportData()
        #expect(data.events.isEmpty)
    }

    @Test("save and load round-trips telemetry data via JSON")
    func saveAndLoad() throws {
        let rect = CGRect(x: 0, y: 0, width: 640, height: 480)
        let telemetry = CursorTelemetry(
            recordingRect: rect,
            moveThrottleInterval: 0,
            fallbackHooks: nil,
            initialStartTime: 0.0
        )
        telemetry.applyTapHealthUpdate(isHealthy: true)
        telemetry.recordCapturedEvent(uptime: 0.1, globalPoint: CGPoint(x: 320, y: 240), type: .move, throttleMove: false, source: .eventTap)
        telemetry.recordCapturedEvent(uptime: 0.2, globalPoint: CGPoint(x: 100, y: 100), type: .leftClick, throttleMove: false, source: .eventTap)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("json")

        try CursorTelemetry.save(telemetry.exportData(), to: url)
        let loaded = try CursorTelemetry.load(from: url)

        #expect(loaded.recordingAreaWidth == 640)
        #expect(loaded.recordingAreaHeight == 480)
        #expect(loaded.events.count == 2)
        #expect(loaded.events[0].type == .move)
        #expect(loaded.events[1].type == .leftClick)

        try? FileManager.default.removeItem(at: url)
    }
}

@Suite("CursorTelemetry throttling, fallback, and concurrency")
struct CursorTelemetryHotpathTests {

    private final class HookCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _installs = 0
        private var _removals = 0

        var installs: Int { lock.withLock { _installs } }
        var removals: Int { lock.withLock { _removals } }

        func recordInstall() { lock.withLock { _installs += 1 } }
        func recordRemoval() { lock.withLock { _removals += 1 } }
    }

    private func makeHookedTelemetry(
        throttleInterval: TimeInterval = 0.008
    ) -> (CursorTelemetry, HookCounter) {
        let counter = HookCounter()
        let hooks = CursorTelemetry.FallbackMonitorHooks(
            install: {
                counter.recordInstall()
                return (
                    CursorTelemetry.MonitorHandle("global"),
                    CursorTelemetry.MonitorHandle("local")
                )
            },
            remove: { g, l in
                if g != nil || l != nil {
                    counter.recordRemoval()
                }
            }
        )
        let telemetry = CursorTelemetry(
            recordingRect: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            moveThrottleInterval: throttleInterval,
            fallbackHooks: hooks,
            initialStartTime: 100.0
        )
        return (telemetry, counter)
    }

    @Test("High-frequency move events are throttled while preserving click, scroll, mouseUp, and keyDown")
    func moveThrottlingPreservesNonMoveEvents() {
        let (telemetry, _) = makeHookedTelemetry(throttleInterval: 0.008)
        telemetry.applyTapHealthUpdate(isHealthy: true)

        // Feed 1000Hz move events across 40ms (41 samples).
        for step in 0...40 {
            let uptime = 100.0 + Double(step) * 0.001
            telemetry.recordCapturedEvent(
                uptime: uptime,
                globalPoint: CGPoint(x: Double(step * 10), y: 200),
                type: .move,
                throttleMove: true,
                source: .eventTap
            )
        }

        // Inject non-throttled click, mouseUp, scrollWheel (throttleMove: false), and keyDown
        // immediately after a recorded move (only 1ms later).
        #expect(telemetry.recordCapturedEvent(
            uptime: 100.041,
            globalPoint: CGPoint(x: 500, y: 500),
            type: .leftClick,
            throttleMove: false,
            source: .eventTap
        ))
        #expect(telemetry.recordCapturedEvent(
            uptime: 100.042,
            globalPoint: CGPoint(x: 500, y: 500),
            type: .rightClick,
            throttleMove: false,
            source: .eventTap
        ))
        #expect(telemetry.recordCapturedEvent(
            uptime: 100.043,
            globalPoint: CGPoint(x: 500, y: 500),
            type: .mouseUp,
            throttleMove: false,
            source: .eventTap
        ))
        #expect(telemetry.recordCapturedEvent(
            uptime: 100.044,
            globalPoint: CGPoint(x: 500, y: 500),
            type: .move, // scrollWheel maps to .move with throttleMove: false
            throttleMove: false,
            source: .eventTap
        ))
        #expect(telemetry.recordCapturedEvent(
            uptime: 100.045,
            globalPoint: CGPoint(x: 500, y: 500),
            type: .keyDown,
            throttleMove: false,
            source: .eventTap
        ))

        let events = telemetry.exportData().events
        let throttledMoves = events.filter { $0.type == .move && $0.timestamp <= 0.0405 }
        // 41 1kHz move samples over 40ms are throttled to <= 6 samples spaced >= 8ms apart.
        #expect(throttledMoves.count >= 5 && throttledMoves.count <= 6)
        for pair in zip(throttledMoves, throttledMoves.dropFirst()) {
            #expect(pair.1.timestamp - pair.0.timestamp >= 0.008 - 1e-12)
        }
        #expect(events.filter { $0.type == .leftClick }.count == 1)
        #expect(events.filter { $0.type == .rightClick }.count == 1)
        #expect(events.filter { $0.type == .mouseUp }.count == 1)
        #expect(events.filter { $0.type == .keyDown }.count == 1)
        // Scroll event at t=0.044 must be present.
        #expect(events.contains { $0.type == .move && abs($0.timestamp - 0.044) < 1e-6 })
    }

    @Test("On-demand NSEvent fallback installs only when tap is unhealthy and uninstalls on recovery")
    func fallbackLifecycleTransitions() {
        let (telemetry, counter) = makeHookedTelemetry()

        // 1. Healthy tap: no fallback monitors installed; NSEvent fallback events ignored.
        telemetry.applyTapHealthUpdate(isHealthy: true)
        #expect(telemetry.debugIsTapActive)
        #expect(!telemetry.debugIsNSEventFallbackInstalled)
        #expect(counter.installs == 0)
        #expect(counter.removals == 0)

        let droppedWhileHealthy = telemetry.recordCapturedEvent(
            uptime: 100.1,
            globalPoint: CGPoint(x: 200, y: 200),
            type: .leftClick,
            throttleMove: false,
            source: .nsEventFallback
        )
        #expect(!droppedWhileHealthy)
        #expect(telemetry.exportData().events.isEmpty)

        // 2. Tap disabled and re-enable failed: fallback installs once and captures events.
        telemetry.applyTapHealthUpdate(isHealthy: false)
        telemetry.applyTapHealthUpdate(isHealthy: false) // idempotent
        #expect(!telemetry.debugIsTapActive)
        #expect(telemetry.debugIsNSEventFallbackInstalled)
        #expect(counter.installs == 1)
        #expect(counter.removals == 0)

        let capturedByFallback = telemetry.recordCapturedEvent(
            uptime: 100.2,
            globalPoint: CGPoint(x: 300, y: 400),
            type: .leftClick,
            throttleMove: false,
            source: .nsEventFallback
        )
        #expect(capturedByFallback)
        #expect(telemetry.debugNSEventCount == 1)
        #expect(telemetry.exportData().events.count == 1)

        // 3. Tap recovers via an incoming tap event: fallback uninstalls automatically.
        let recoveredTapEvent = telemetry.recordCapturedEvent(
            uptime: 100.3,
            globalPoint: CGPoint(x: 400, y: 500),
            type: .rightClick,
            throttleMove: false,
            source: .eventTap
        )
        #expect(recoveredTapEvent)
        #expect(telemetry.debugIsTapActive)
        #expect(!telemetry.debugIsNSEventFallbackInstalled)
        #expect(counter.removals == 1)

        // Subsequent fallback events are rejected again without IPC.
        let rejectedAfterRecovery = telemetry.recordCapturedEvent(
            uptime: 100.4,
            globalPoint: CGPoint(x: 500, y: 500),
            type: .leftClick,
            throttleMove: false,
            source: .nsEventFallback
        )
        #expect(!rejectedAfterRecovery)

        // 4. Disable again then stop() -> stop() removes fallback monitors cleanly.
        telemetry.applyTapHealthUpdate(isHealthy: false)
        #expect(counter.installs == 2)
        #expect(telemetry.debugIsNSEventFallbackInstalled)

        telemetry.stop()
        #expect(!telemetry.debugIsNSEventFallbackInstalled)
        #expect(counter.removals == 2)
    }

    @Test("Single-lock capture path is thread-safe under concurrent tap, fallback, and export calls")
    func concurrentCaptureAndExportSafety() async {
        let (telemetry, _) = makeHookedTelemetry(throttleInterval: 0.004)
        telemetry.applyTapHealthUpdate(isHealthy: true)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 0..<200 {
                    telemetry.recordCapturedEvent(
                        uptime: 100.0 + Double(i) * 0.002,
                        globalPoint: CGPoint(x: Double(i % 1000), y: Double((i * 3) % 1000)),
                        type: i % 10 == 0 ? .leftClick : .move,
                        throttleMove: i % 10 != 0,
                        source: .eventTap
                    )
                }
            }
            group.addTask {
                for i in 0..<100 {
                    telemetry.applyTapHealthUpdate(isHealthy: i % 2 == 0)
                    telemetry.recordCapturedEvent(
                        uptime: 100.0 + Double(i) * 0.005,
                        globalPoint: CGPoint(x: 250, y: 250),
                        type: .move,
                        throttleMove: true,
                        source: .nsEventFallback
                    )
                }
            }
            group.addTask {
                for _ in 0..<50 {
                    let snapshot = telemetry.exportData()
                    for event in snapshot.events {
                        #expect(event.x >= 0 && event.x <= 1)
                        #expect(event.y >= 0 && event.y <= 1)
                        #expect(event.timestamp >= 0)
                    }
                }
            }
        }

        let finalData = telemetry.exportData()
        // All 20 click events from the tap must have been preserved.
        #expect(finalData.events.filter { $0.type == .leftClick }.count == 20)
        telemetry.stop()
    }

    @Test("pause drops mid-pause events and resume shifts subsequent timestamps backward by pause duration")
    func pauseDropsEventsAndShiftsPostResumeTimestamps() {
        let (telemetry, _) = makeHookedTelemetry(throttleInterval: 0.0)
        telemetry.applyTapHealthUpdate(isHealthy: true)

        // Pre-pause events at relative t = 0.5s and t = 2.0s (startTime = 100.0)
        #expect(telemetry.recordCapturedEvent(
            uptime: 100.5,
            globalPoint: CGPoint(x: 100, y: 100),
            type: .move,
            throttleMove: true,
            source: .eventTap
        ))
        #expect(telemetry.recordCapturedEvent(
            uptime: 102.0,
            globalPoint: CGPoint(x: 200, y: 200),
            type: .leftClick,
            throttleMove: false,
            source: .eventTap
        ))

        // Pause at t = 2.0s for 3.0s (until t = 5.0s). Calling pause twice is idempotent.
        #expect(!telemetry.debugIsPaused)
        telemetry.pause(at: 102.0)
        #expect(telemetry.debugIsPaused)
        telemetry.pause(at: 103.5)
        #expect(telemetry.debugIsPaused)

        // Events during pause (mouse moves, clicks, mouseUp, keyDown) must all be dropped.
        #expect(!telemetry.recordCapturedEvent(
            uptime: 102.5,
            globalPoint: CGPoint(x: 300, y: 300),
            type: .move,
            throttleMove: true,
            source: .eventTap
        ))
        #expect(!telemetry.recordCapturedEvent(
            uptime: 103.5,
            globalPoint: CGPoint(x: 400, y: 400),
            type: .leftClick,
            throttleMove: false,
            source: .eventTap
        ))
        #expect(!telemetry.recordCapturedEvent(
            uptime: 104.0,
            globalPoint: CGPoint(x: 400, y: 400),
            type: .rightClick,
            throttleMove: false,
            source: .eventTap
        ))
        #expect(!telemetry.recordCapturedEvent(
            uptime: 104.5,
            globalPoint: CGPoint(x: 400, y: 400),
            type: .keyDown,
            throttleMove: false,
            source: .eventTap
        ))

        // Resume at t = 5.0s (accumulatedPauseDuration = 3.0s). Extra resume is a no-op.
        telemetry.resume(at: 105.0)
        #expect(!telemetry.debugIsPaused)
        telemetry.resume(at: 105.5)
        #expect(!telemetry.debugIsPaused)
        #expect(abs(telemetry.debugAccumulatedPauseDuration - 3.0) < 1e-9)

        // Post-resume event at uptime 105.5 should be recorded at relative t = 2.5s (within 1 frame).
        #expect(telemetry.recordCapturedEvent(
            uptime: 105.5,
            globalPoint: CGPoint(x: 600, y: 600),
            type: .leftClick,
            throttleMove: false,
            source: .eventTap
        ))

        // Second pause cycle: pause 1.5s from 106.0 to 107.5 (total pause = 4.5s).
        telemetry.pause(at: 106.0)
        #expect(!telemetry.recordCapturedEvent(
            uptime: 106.8,
            globalPoint: CGPoint(x: 700, y: 700),
            type: .leftClick,
            throttleMove: false,
            source: .eventTap
        ))
        telemetry.resume(at: 107.5)
        #expect(abs(telemetry.debugAccumulatedPauseDuration - 4.5) < 1e-9)

        // Post-second-resume event at uptime 108.0 -> relative t = 108.0 - 100.0 - 4.5 = 3.5s.
        #expect(telemetry.recordCapturedEvent(
            uptime: 108.0,
            globalPoint: CGPoint(x: 800, y: 800),
            type: .rightClick,
            throttleMove: false,
            source: .eventTap
        ))

        let events = telemetry.exportData().events
        #expect(events.count == 4)
        #expect(abs(events[0].timestamp - 0.5) < 1e-6)
        #expect(abs(events[1].timestamp - 2.0) < 1e-6)
        #expect(abs(events[2].timestamp - 2.5) < 1.0 / 60.0)
        #expect(abs(events[3].timestamp - 3.5) < 1.0 / 60.0)
        #expect(events[2].type == .leftClick)
        #expect(events[3].type == .rightClick)
    }

    @Test("Public pause() and resume() compensate real-clock timestamps within 1 frame")
    func publicPauseAndResumeRealClock() async throws {
        let startUptime = ProcessInfo.processInfo.systemUptime
        let telemetry = CursorTelemetry(
            recordingRect: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            moveThrottleInterval: 0,
            fallbackHooks: nil,
            initialStartTime: startUptime
        )
        telemetry.applyTapHealthUpdate(isHealthy: true)

        let beforePauseUptime = ProcessInfo.processInfo.systemUptime
        #expect(telemetry.recordCapturedEvent(
            uptime: beforePauseUptime,
            globalPoint: CGPoint(x: 100, y: 100),
            type: .leftClick,
            throttleMove: false,
            source: .eventTap
        ))

        let pauseAt = ProcessInfo.processInfo.systemUptime
        telemetry.pause()
        try await Task.sleep(for: .milliseconds(80))
        // Mid-pause event must be dropped
        #expect(!telemetry.recordCapturedEvent(
            uptime: ProcessInfo.processInfo.systemUptime,
            globalPoint: CGPoint(x: 200, y: 200),
            type: .leftClick,
            throttleMove: false,
            source: .eventTap
        ))
        let resumeAt = ProcessInfo.processInfo.systemUptime
        telemetry.resume()
        let measuredPause = resumeAt - pauseAt

        let afterResumeUptime = ProcessInfo.processInfo.systemUptime
        #expect(telemetry.recordCapturedEvent(
            uptime: afterResumeUptime,
            globalPoint: CGPoint(x: 300, y: 300),
            type: .rightClick,
            throttleMove: false,
            source: .eventTap
        ))

        let events = telemetry.exportData().events
        #expect(events.count == 2)
        let expectedPostResume = max(0, afterResumeUptime - startUptime - measuredPause)
        // Within 1 frame at 60fps (~16.7ms)
        #expect(abs(events[1].timestamp - expectedPostResume) < 1.0 / 60.0)
        #expect(telemetry.debugAccumulatedPauseDuration >= 0.05)
    }

    @Test("stopAndExportData and saveAsync persist immutable snapshot on background I/O queue")
    func stopAndExportDataAndSaveAsync() async throws {
        let telemetry = CursorTelemetry(
            recordingRect: CGRect(x: 0, y: 0, width: 1280, height: 720),
            moveThrottleInterval: 0,
            fallbackHooks: nil,
            initialStartTime: 0.0
        )
        telemetry.applyTapHealthUpdate(isHealthy: true)
        telemetry.recordCapturedEvent(uptime: 0.25, globalPoint: CGPoint(x: 640, y: 360), type: .move, throttleMove: false, source: .eventTap)
        telemetry.recordCapturedEvent(uptime: 0.50, globalPoint: CGPoint(x: 320, y: 180), type: .leftClick, throttleMove: false, source: .eventTap)

        let snapshot = telemetry.stopAndExportData()
        #expect(snapshot.recordingAreaWidth == 1280)
        #expect(snapshot.recordingAreaHeight == 720)
        #expect(snapshot.events.count == 2)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-telemetry-async-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent("nested/track.cursor.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        try await CursorTelemetry.saveAsync(snapshot, to: url)
        let loaded = try CursorTelemetry.load(from: url)
        #expect(loaded.recordingAreaWidth == 1280)
        #expect(loaded.recordingAreaHeight == 720)
        #expect(loaded.events.count == 2)
        #expect(loaded.events[1].type == .leftClick)
    }

    @Test("start followed immediately by stop completes cleanly without deadlocking")
    func startAndImmediateStopRaceSafe() {
        let (telemetry, _) = makeHookedTelemetry()
        telemetry.start()
        telemetry.stop()
        // If the live cursor happens to lie inside the 1000×1000 recording rect, start() records
        // at most a single initial start sample before stop() tears down capture.
        #expect(telemetry.exportData().events.count <= 1)
    }
}

@Suite("KeyPressMonitor generation guard")
struct KeyPressMonitorTests {
    @Test("drops stale generation key events and ignores events after stop")
    @MainActor
    func generationGuardFiltersStaleEvents() throws {
        final class Box: @unchecked Sendable {
            var values: [String] = []
        }
        let monitor = KeyPressMonitor()
        let emitted = Box()
        monitor.onKeyDisplayDetailed = { label, _ in
            emitted.values.append(label)
        }

        monitor.start()
        let firstGen: UInt64 = 1
        defer { monitor.stop() }

        let keyEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ))

        // Stale generation is dropped.
        monitor.emit(from: keyEvent, generation: firstGen &- 1)
        #expect(emitted.values.isEmpty)

        // Matching generation is delivered.
        monitor.emit(from: keyEvent, generation: firstGen)
        #expect(emitted.values.count == 1)

        // After stop, previous generation is dropped.
        monitor.stop()
        monitor.emit(from: keyEvent, generation: firstGen)
        #expect(emitted.values.count == 1)
    }

    @Test("drops non-keyDown events and key-repeat events")
    @MainActor
    func filtersNonKeyDownAndKeyRepeatEvents() throws {
        final class Box: @unchecked Sendable {
            var values: [String] = []
        }
        let monitor = KeyPressMonitor()
        let emitted = Box()
        monitor.onKeyDisplayDetailed = { label, _ in
            emitted.values.append(label)
        }

        monitor.start()
        let activeGen: UInt64 = 1
        defer { monitor.stop() }

        let flagsChangedEvent = try #require(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 55
        ))
        let keyUpEvent = try #require(NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ))
        let repeatKeyDownEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: true,
            keyCode: 0
        ))

        monitor.emit(from: flagsChangedEvent, generation: activeGen)
        monitor.emit(from: keyUpEvent, generation: activeGen)
        monitor.emit(from: repeatKeyDownEvent, generation: activeGen)
        #expect(emitted.values.isEmpty)

        // Confirm a normal non-repeat .keyDown still emits on the same generation.
        let normalKeyDown = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ))
        monitor.emit(from: normalKeyDown, generation: activeGen)
        #expect(emitted.values.count == 1)
    }
}

@Suite("CursorTelemetry duplicate channels")
struct CursorTelemetryDuplicateTests {
    private let telemetry = CursorTelemetry(recordingRect: CGRect(x: 0, y: 0, width: 100, height: 100))
    private let center = CGPoint(x: 50, y: 50)

    private func add(_ time: TimeInterval, _ type: CursorEventType, _ source: CursorTelemetry.EventSource) {
        telemetry.addEvent(timestamp: time, globalPoint: center, type: type, source: source)
    }

    private func count(_ type: CursorEventType) -> Int {
        telemetry.exportData().events.filter { $0.type == type }.count
    }

    @Test("Ten clicks seen by both channels are ten clicks, whichever channel is first", arguments: [true, false])
    func bothChannels(tapFirst: Bool) {
        let first: CursorTelemetry.EventSource = tapFirst ? .tap : .ns
        let second: CursorTelemetry.EventSource = tapFirst ? .ns : .tap
        for i in 0..<10 {
            let down = 1 + Double(i) * 0.3
            let lag = 0.0005 + Double(i) * (0.0115 / 9)
            add(down, .leftClick, first)
            add(down + lag, .leftClick, second)
            add(down + 0.06, .mouseUp, first)
            add(down + 0.06 + lag, .mouseUp, second)
        }
        #expect(count(.leftClick) == 10)
        #expect(count(.mouseUp) == 10)
    }

    @Test("Without the tap, NSEvent keeps every click and move")
    func nsOnly() {
        for i in 0..<10 {
            let time = 1 + Double(i) * 0.3
            add(time - 0.01, .move, .ns)
            add(time, .leftClick, .ns)
            add(time + 0.06, .mouseUp, .ns)
        }
        #expect(count(.move) == 10)
        #expect(count(.leftClick) == 10)
        #expect(count(.mouseUp) == 10)
    }

    @Test("A fast double-click keeps both clicks", arguments: [false, true])
    func doubleClick(mirrored: Bool) {
        for time in [1, 1.1] {
            add(time, .leftClick, .tap)
            if mirrored { add(time + 0.005, .leftClick, .ns) }
        }
        #expect(count(.leftClick) == 2)
    }

    @Test("NSEvent moves are dropped while the tap is active and return once it goes quiet")
    func moves() {
        add(1, .move, .tap)
        add(1.005, .move, .ns)
        add(1.2, .move, .ns)
        #expect(count(.move) == 1)
        add(1.3, .move, .ns)
        #expect(count(.move) == 2)
    }

    @Test("An NSEvent click somewhere else is not a duplicate")
    func differentPosition() {
        add(1, .leftClick, .tap)
        telemetry.addEvent(timestamp: 1.005, globalPoint: CGPoint(x: 60, y: 50), type: .leftClick, source: .ns)
        #expect(count(.leftClick) == 2)
    }
}

@Suite("CursorTelemetry recording clock")
struct CursorTelemetryClockTests {
    private let center = CGPoint(x: 50, y: 50)

    private func makeTelemetry(eventsAt times: [TimeInterval] = []) -> CursorTelemetry {
        let telemetry = CursorTelemetry(recordingRect: CGRect(x: 0, y: 0, width: 100, height: 100))
        times.forEach { telemetry.addEvent(timestamp: $0, globalPoint: center, type: .move) }
        return telemetry
    }

    private func times(_ telemetry: CursorTelemetry) -> [TimeInterval] {
        telemetry.exportData().events.map(\.timestamp)
    }

    @Test("Aligning to the first frame shifts events already collected and drops earlier ones")
    func alignment() {
        let telemetry = makeTelemetry(eventsAt: [99, 100, 101])
        telemetry.alignOrigin(toHostTime: 100)
        telemetry.addEvent(timestamp: 102.5, globalPoint: center, type: .move)
        #expect(times(telemetry) == [0, 1, 2.5])
    }

    @Test("Paused events are dropped and later ones move up, over several pauses")
    func pauses() {
        let telemetry = makeTelemetry()
        telemetry.alignOrigin(toHostTime: 100)
        func add(_ time: TimeInterval) { telemetry.addEvent(timestamp: time, globalPoint: center, type: .move) }

        add(101)
        telemetry.pause(at: 102)
        telemetry.pause(at: 103)
        add(104)
        telemetry.resume(at: 105)
        telemetry.resume(at: 106)
        add(105)
        add(107)
        telemetry.pause(at: 108)
        add(109)
        telemetry.resume(at: 110)
        add(111)
        #expect(times(telemetry) == [1, 2, 4, 6])
    }

    @Test("An event recorded just before the pause arrives is still cut at the pause")
    func lateEvents() {
        let telemetry = makeTelemetry(eventsAt: [1, 3])
        telemetry.pause(at: 2)
        telemetry.addEvent(timestamp: 1.5, globalPoint: center, type: .move)
        #expect(times(telemetry) == [1, 1.5])
        telemetry.resume(at: 4)
        #expect(times(telemetry) == [1, 1.5])
    }

    @Test("A pause before the first frame doesn't shift the recording")
    func pauseBeforeOrigin() {
        let telemetry = makeTelemetry()
        telemetry.pause(at: 10)
        telemetry.resume(at: 20)
        telemetry.alignOrigin(toHostTime: 25)
        telemetry.addEvent(timestamp: 26, globalPoint: center, type: .move)
        #expect(times(telemetry) == [1])
    }

    @Test("The start sample opens the recording at the last position before the first frame")
    func startSample() {
        let telemetry = makeTelemetry()
        telemetry.recordStartSample(at: 99, globalPoint: CGPoint(x: 20, y: 20))
        telemetry.alignOrigin(toHostTime: 100)
        #expect(times(telemetry) == [0])
        #expect(telemetry.exportData().events.first?.x == 0.2)

        let moved = makeTelemetry()
        moved.recordStartSample(at: 98, globalPoint: CGPoint(x: 20, y: 20))
        moved.addEvent(timestamp: 99, globalPoint: center, type: .leftClick)
        moved.addEvent(timestamp: 101, globalPoint: center, type: .move)
        moved.alignOrigin(toHostTime: 100)
        #expect(times(moved) == [0, 1])
        #expect(moved.exportData().events.first?.x == 0.5)
        #expect(moved.exportData().events.first?.type == .move)
    }

    @Test("A cursor outside the recording area leaves no start sample")
    func startSampleOutside() {
        let telemetry = makeTelemetry()
        telemetry.recordStartSample(at: 99, globalPoint: CGPoint(x: 500, y: 500))
        telemetry.alignOrigin(toHostTime: 100)
        #expect(times(telemetry).isEmpty)
    }

    @Test("Without an event tap, saving and NSEvent monitoring still run, and stop() is final")
    @MainActor
    func noEventTap() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let telemetry = makeTelemetry()
        var tapAttempts = 0
        telemetry.makeEventTap = { _, _ in
            tapAttempts += 1
            return nil
        }

        telemetry.start(incrementalSaveURL: url)
        telemetry.start(incrementalSaveURL: url)
        #expect(tapAttempts == 1)
        #expect(telemetry.isMonitoringNSEvents)
        #expect(telemetry.reenableTap())
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: url.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try CursorTelemetry.load(from: url).recordingAreaWidth == 100)

        telemetry.stop()
        #expect(!telemetry.isMonitoringNSEvents)
        #expect(!telemetry.reenableTap())

        telemetry.start()
        #expect(tapAttempts == 2)
        #expect(telemetry.reenableTap())
        telemetry.stop()
    }

    @Test("Incremental saves start with an empty file, then write only when something changed")
    func saveIfChanged() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let telemetry = makeTelemetry()
        #expect(telemetry.saveIfChanged(to: url))
        #expect(try CursorTelemetry.load(from: url).events.isEmpty)
        #expect(!telemetry.saveIfChanged(to: url))

        telemetry.addEvent(timestamp: 11, globalPoint: center, type: .leftClick)
        telemetry.alignOrigin(toHostTime: 10)
        #expect(telemetry.saveIfChanged(to: url))
        #expect(!telemetry.saveIfChanged(to: url))
        #expect(try CursorTelemetry.load(from: url).events.map(\.timestamp) == [1])
    }

    @Test("The timer saves on its own and never after stop()")
    func timer() async throws {
        #expect(CursorTelemetry.incrementalSaveInterval == 5)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let telemetry = makeTelemetry(eventsAt: [1])
        telemetry.startIncrementalSave(to: url, interval: 0.02)
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: url.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: url.path))

        telemetry.stop()
        try FileManager.default.removeItem(at: url)
        telemetry.addEvent(timestamp: 2, globalPoint: center, type: .move)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    #if !DEBUG
    @Test("Release builds write no debug log")
    func noDebugLog() {
        let marker = UUID().uuidString
        CursorTelemetry.debugLog(marker)
        let log = (try? String(contentsOf: CursorTelemetry.debugLogURL, encoding: .utf8)) ?? ""
        #expect(!log.contains(marker))
    }
    #endif
}

@Suite("CursorTelemetry keystrokes")
struct CursorTelemetryKeystrokeTests {
    private func makeTelemetry() -> CursorTelemetry {
        let telemetry = CursorTelemetry(recordingRect: CGRect(x: 0, y: 0, width: 100, height: 100))
        telemetry.makeEventTap = { _, _ in nil }
        return telemetry
    }

    private func keystrokes(_ telemetry: CursorTelemetry) -> [KeystrokeEvent] {
        telemetry.exportData().keystrokes ?? []
    }

    @Test("Keystrokes survive encoding, and files without them still open")
    func codable() throws {
        let key = KeystrokeEvent(timestamp: 1.5, label: "⌘S", isCommand: true)
        let full = CursorTelemetryData(
            recordingAreaWidth: 10, recordingAreaHeight: 20, events: [], keystrokes: [key]
        )
        #expect(try JSONDecoder().decode(CursorTelemetryData.self, from: JSONEncoder().encode(full)).keystrokes == [key])

        let legacy = #"{"recordingAreaWidth":10,"recordingAreaHeight":20,"events":[]}"#
        #expect(try JSONDecoder().decode(CursorTelemetryData.self, from: Data(legacy.utf8)).keystrokes == nil)

        let empty = try JSONEncoder().encode(makeTelemetry().exportData())
        #expect(!String(decoding: empty, as: UTF8.self).contains("keystrokes"))
    }

    @Test("Aligning to the first frame shifts keystrokes and drops earlier ones")
    func alignment() {
        let telemetry = makeTelemetry()
        for (time, label) in [(99.0, "a"), (100.5, "b"), (102, "c")] {
            telemetry.addKeystroke(timestamp: time, label: label, isCommand: false)
        }
        telemetry.alignOrigin(toHostTime: 100)
        telemetry.addKeystroke(timestamp: 103, label: "⌘S", isCommand: true)
        #expect(keystrokes(telemetry) == [
            KeystrokeEvent(timestamp: 0.5, label: "b", isCommand: false),
            KeystrokeEvent(timestamp: 2, label: "c", isCommand: false),
            KeystrokeEvent(timestamp: 3, label: "⌘S", isCommand: true),
        ])
    }

    @Test("Keys pressed during a pause are dropped and later ones move up")
    func pauses() {
        let telemetry = makeTelemetry()
        telemetry.alignOrigin(toHostTime: 100)
        telemetry.addKeystroke(timestamp: 101, label: "a", isCommand: false)
        telemetry.pause(at: 102)
        telemetry.addKeystroke(timestamp: 103, label: "b", isCommand: false)
        telemetry.resume(at: 105)
        telemetry.addKeystroke(timestamp: 106, label: "c", isCommand: false)
        #expect(keystrokes(telemetry).map(\.label) == ["a", "c"])
        #expect(keystrokes(telemetry).map(\.timestamp) == [1, 3])
    }

    @Test("Keys are only recorded while telemetry runs, and never without a label")
    @MainActor
    func lifecycle() {
        let telemetry = makeTelemetry()
        telemetry.recordKeystroke(label: "before", isCommand: false)
        telemetry.start()
        telemetry.recordKeystroke(label: "a", isCommand: false)
        telemetry.recordKeystroke(label: "", isCommand: false)
        telemetry.pause()
        telemetry.recordKeystroke(label: "paused", isCommand: false)
        telemetry.resume()
        telemetry.recordKeystroke(label: "⌘S", isCommand: true)
        telemetry.stop()
        telemetry.recordKeystroke(label: "after", isCommand: false)
        #expect(keystrokes(telemetry).map(\.label) == ["a", "⌘S"])
        #expect(keystrokes(telemetry).map(\.isCommand) == [false, true])
        #expect(keystrokes(telemetry).allSatisfy { (0..<5).contains($0.timestamp) })
    }

    @Test("A keystroke alone triggers the next incremental save")
    func incrementalSave() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        let jURL = CursorTelemetry.journalURL(for: url)
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: jURL)
        }
        let telemetry = makeTelemetry()
        #expect(telemetry.saveIfChanged(to: url))
        #expect(!telemetry.saveIfChanged(to: url))
        telemetry.addKeystroke(timestamp: 1, label: "a", isCommand: false)
        #expect(telemetry.saveIfChanged(to: url))
        #expect(!telemetry.saveIfChanged(to: url))
        #expect(try CursorTelemetry.load(from: url).keystrokes?.map(\.label) == ["a"])
    }
}

@Suite("CursorTelemetry append-only journal & crash recovery")
struct CursorTelemetryJournalTests {
    private let rect = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    @Test("Periodic saves append strictly O(delta) to .journal without rewriting base .cursor.json")
    func incrementalAppendWithoutRewritingBase() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-journal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("session.cursor.json")
        let jURL = CursorTelemetry.journalURL(for: url)

        let telemetry = CursorTelemetry(recordingRect: rect, moveThrottleInterval: 0, fallbackHooks: nil, initialStartTime: 100.0)
        telemetry.applyTapHealthUpdate(isHealthy: true)

        // Initial tick creates base .cursor.json, no journal sidecar yet.
        #expect(telemetry.saveIfChanged(to: url))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: jURL.path))
        let baseDataInitial = try Data(contentsOf: url)

        // Tick 1: append 3 cursor events + 2 keystrokes (including escaped JSON characters & Unicode).
        telemetry.updateShape(.iBeam, at: 101.0, globalPoint: CGPoint(x: 192, y: 108))
        telemetry.addEvent(timestamp: 101.5, globalPoint: CGPoint(x: 960, y: 540), type: .leftClick)
        telemetry.addEvent(timestamp: 102.0, globalPoint: CGPoint(x: 1920, y: 1080), type: .mouseUp)
        telemetry.addKeystroke(timestamp: 101.6, label: "⌘⇧\"\\\n\tS", isCommand: true)
        telemetry.addKeystroke(timestamp: 101.8, label: "英数", isCommand: false)

        #expect(telemetry.saveIfChanged(to: url))
        #expect(FileManager.default.fileExists(atPath: jURL.path))
        // Base file must NOT have been rewritten!
        #expect(try Data(contentsOf: url) == baseDataInitial)
        let journalSizeTick1 = try Data(contentsOf: jURL).count
        #expect(journalSizeTick1 > 0)

        // Pause & resume AFTER already-flushed events must NOT force a base rewrite.
        telemetry.pause(at: 103.0)
        telemetry.addEvent(timestamp: 104.0, globalPoint: CGPoint(x: 100, y: 100), type: .move) // dropped during pause
        telemetry.resume(at: 108.0) // 5.0s pause
        telemetry.addEvent(timestamp: 109.0, globalPoint: CGPoint(x: 480, y: 270), type: .rightClick) // video t = 4.0s

        #expect(telemetry.saveIfChanged(to: url))
        #expect(try Data(contentsOf: url) == baseDataInitial)
        #expect(try Data(contentsOf: jURL).count > journalSizeTick1)

        // Crash recovery load BEFORE stop() transparently replays .journal onto base.
        let recovered = try CursorTelemetry.load(from: url)
        let expected = telemetry.exportData()
        #expect(recovered.recordingAreaWidth == expected.recordingAreaWidth)
        #expect(recovered.recordingAreaHeight == expected.recordingAreaHeight)
        #expect(recovered.events.count == expected.events.count)
        for i in expected.events.indices {
            #expect(abs(recovered.events[i].timestamp - expected.events[i].timestamp) < 1e-9)
            #expect(abs(recovered.events[i].x - expected.events[i].x) < 1e-9)
            #expect(abs(recovered.events[i].y - expected.events[i].y) < 1e-9)
            #expect(recovered.events[i].type == expected.events[i].type)
            #expect(recovered.events[i].shape == expected.events[i].shape)
        }
        #expect(recovered.keystrokes == expected.keystrokes)

        // stop() compacts base + .journal into canonical .cursor.json and deletes .journal.
        telemetry.stop()
        #expect(!FileManager.default.fileExists(atPath: jURL.path))
        let compacted = try CursorTelemetry.load(from: url)
        #expect(compacted.events.count == expected.events.count)
        #expect(compacted.keystrokes == expected.keystrokes)
        // Verify canonical file is valid standalone JSON decodable by Foundation JSONDecoder.
        let viaFoundation = try JSONDecoder().decode(CursorTelemetryData.self, from: Data(contentsOf: url))
        #expect(viaFoundation.events.count == expected.events.count)
        #expect(viaFoundation.keystrokes == expected.keystrokes)
    }

    @Test("Crash recovery tolerates truncated trailing journal lines after SIGKILL / power loss")
    func crashRecoveryToleratesTruncatedTrailingLine() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-journal-crash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("crashed.cursor.json")
        let jURL = CursorTelemetry.journalURL(for: url)

        let telemetry = CursorTelemetry(recordingRect: rect, moveThrottleInterval: 0, fallbackHooks: nil, initialStartTime: 10.0)
        #expect(telemetry.saveIfChanged(to: url))

        for i in 1...10 {
            telemetry.addEvent(
                timestamp: 10.0 + Double(i) * 0.25,
                globalPoint: CGPoint(x: Double(i * 100), y: Double(i * 50)),
                type: i % 3 == 0 ? .leftClick : .move
            )
        }
        #expect(telemetry.saveIfChanged(to: url))

        // Simulate SIGKILL / power loss mid-write by appending a partial unterminated JSON line.
        var journalBytes = try Data(contentsOf: jURL)
        journalBytes.append(Data(#"["e",99.123,0.45,0.67,"leftCl"#.utf8))
        try journalBytes.write(to: jURL)

        let recovered = try CursorTelemetry.load(from: url)
        #expect(recovered.events.count == 10)
        #expect(abs(recovered.events.last!.timestamp - 2.5) < 1e-9)

        // Also simulate truncation mid-line WITH a trailing garbage newline after corruption.
        var corrupted = try Data(contentsOf: jURL)
        corrupted.append(Data("\n{\"broken\":true\n".utf8))
        try corrupted.write(to: jURL)

        let recovered2 = try CursorTelemetry.load(from: url)
        #expect(recovered2.events.count == 10)

        // compactJournal(at:) heals the files into a clean canonical .cursor.json and deletes .journal.
        try CursorTelemetry.compactJournal(at: url)
        #expect(!FileManager.default.fileExists(atPath: jURL.path))
        let afterCompact = try CursorTelemetry.load(from: url)
        #expect(afterCompact.events.count == 10)
    }

    @Test("save() removes any stale .journal sidecar and retroactive pause rewrites cleanly")
    func saveRemovesJournalAndRetroactivePauseRewritesBase() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-journal-retro-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("retro.cursor.json")
        let jURL = CursorTelemetry.journalURL(for: url)

        let telemetry = CursorTelemetry(recordingRect: rect, moveThrottleInterval: 0, fallbackHooks: nil, initialStartTime: 0.0)
        #expect(telemetry.saveIfChanged(to: url))
        telemetry.addEvent(timestamp: 1.0, globalPoint: CGPoint(x: 100, y: 100), type: .move)
        telemetry.addEvent(timestamp: 3.0, globalPoint: CGPoint(x: 200, y: 200), type: .leftClick)
        #expect(telemetry.saveIfChanged(to: url))
        #expect(FileManager.default.fileExists(atPath: jURL.path))

        // Retroactive pause at t=2.0 cuts the already-flushed event at t=3.0.
        telemetry.pause(at: 2.0)
        #expect(telemetry.saveIfChanged(to: url))
        #expect(!FileManager.default.fileExists(atPath: jURL.path))
        let loaded = try CursorTelemetry.load(from: url)
        #expect(loaded.events.map(\.timestamp) == [1.0])

        // Explicit save() always clears any leftover .journal sidecar.
        try Data("[\"e\",5,0.5,0.5,\"move\"]\n".utf8).write(to: jURL)
        try CursorTelemetry.save(loaded, to: url)
        #expect(!FileManager.default.fileExists(atPath: jURL.path))
        #expect(try CursorTelemetry.load(from: url).events.map(\.timestamp) == [1.0])
    }

    @Test("stopAndExportData performs zero disk I/O while stop compacts active journal")
    func stopAndExportDataIsZeroIO() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-journal-zeroio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("zeroio.cursor.json")
        let jURL = CursorTelemetry.journalURL(for: url)

        let telemetry = CursorTelemetry(recordingRect: rect, moveThrottleInterval: 0, fallbackHooks: nil, initialStartTime: 0.0)
        #expect(telemetry.saveIfChanged(to: url))
        let baseSnapshot = try Data(contentsOf: url)

        telemetry.addEvent(timestamp: 1.0, globalPoint: CGPoint(x: 100, y: 100), type: .move)
        #expect(telemetry.saveIfChanged(to: url))
        #expect(FileManager.default.fileExists(atPath: jURL.path))
        let journalBefore = try Data(contentsOf: jURL)

        telemetry.addEvent(timestamp: 2.0, globalPoint: CGPoint(x: 200, y: 200), type: .leftClick)
        let exported = telemetry.stopAndExportData()
        #expect(exported.events.count == 2)
        // stopAndExportData() must NOT rewrite base or compact/modify .journal synchronously.
        #expect(try Data(contentsOf: url) == baseSnapshot)
        #expect(try Data(contentsOf: jURL) == journalBefore)
    }

    @Test("Concurrent pause/resume and incremental saves stay consistent with exportData()")
    func concurrentPauseResumeJournalParity() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-journal-concurrent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("concurrent.cursor.json")

        let telemetry = CursorTelemetry(recordingRect: rect, moveThrottleInterval: 0, fallbackHooks: nil, initialStartTime: 100.0)
        telemetry.applyTapHealthUpdate(isHealthy: true)
        #expect(telemetry.saveIfChanged(to: url))

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for cycle in 0..<20 {
                    let base = 100.0 + Double(cycle) * 10.0
                    for i in 0..<25 {
                        telemetry.addEvent(
                            timestamp: base + Double(i) * 0.1,
                            globalPoint: CGPoint(x: Double(i * 40), y: Double(cycle * 20)),
                            type: i % 5 == 0 ? .leftClick : .move
                        )
                    }
                    telemetry.pause(at: base + 3.0)
                    telemetry.addEvent(timestamp: base + 4.0, globalPoint: CGPoint(x: 50, y: 50), type: .move)
                    telemetry.resume(at: base + 6.0)
                    telemetry.addEvent(timestamp: base + 7.0, globalPoint: CGPoint(x: 500, y: 500), type: .rightClick)
                }
            }
            group.addTask {
                for _ in 0..<40 {
                    _ = telemetry.saveIfChanged(to: url)
                    try? await Task.sleep(for: .milliseconds(1))
                }
            }
        }

        _ = telemetry.saveIfChanged(to: url)
        let recovered = try CursorTelemetry.load(from: url)
        let expected = telemetry.exportData()
        #expect(recovered.events.count == expected.events.count)
        for i in expected.events.indices {
            #expect(abs(recovered.events[i].timestamp - expected.events[i].timestamp) < 1e-9)
            #expect(recovered.events[i].type == expected.events[i].type)
        }
    }

    @Test("Journal compaction is crash-idempotent if old .journal survives after atomic base rewrite")
    func crashIdempotentCompactionWithSurvivingJournal() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-journal-idempotent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("idempotent.cursor.json")
        let jURL = CursorTelemetry.journalURL(for: url)

        let telemetry = CursorTelemetry(recordingRect: rect, moveThrottleInterval: 0, fallbackHooks: nil, initialStartTime: 10.0)
        telemetry.applyTapHealthUpdate(isHealthy: true)

        // Base file written with 1 initial event + 1 keystroke.
        telemetry.addEvent(timestamp: 10.5, globalPoint: CGPoint(x: 100, y: 100), type: .move)
        telemetry.addKeystroke(timestamp: 10.6, label: "a", isCommand: false)
        #expect(telemetry.saveIfChanged(to: url))

        // Delta batch 1
        telemetry.addEvent(timestamp: 11.0, globalPoint: CGPoint(x: 200, y: 200), type: .leftClick)
        telemetry.addKeystroke(timestamp: 11.1, label: "⌘S", isCommand: true)
        #expect(telemetry.saveIfChanged(to: url))

        // Delta batch 2
        telemetry.addEvent(timestamp: 12.0, globalPoint: CGPoint(x: 300, y: 300), type: .mouseUp)
        telemetry.addKeystroke(timestamp: 12.1, label: "b", isCommand: false)
        #expect(telemetry.saveIfChanged(to: url))

        let savedJournal = try Data(contentsOf: jURL)
        let expected = telemetry.exportData()
        #expect(expected.events.count == 3)
        #expect(expected.keystrokes?.count == 3)

        // Compact base + journal into canonical base file.
        try CursorTelemetry.compactJournal(at: url)
        #expect(!FileManager.default.fileExists(atPath: jURL.path))

        // Simulate crash / removeItem failure right after atomic base write: restore old .journal intact!
        try savedJournal.write(to: jURL)

        let loadedAfterCrash = try CursorTelemetry.load(from: url)
        #expect(loadedAfterCrash.events.count == expected.events.count)
        #expect(loadedAfterCrash.keystrokes == expected.keystrokes)
        for i in expected.events.indices {
            #expect(abs(loadedAfterCrash.events[i].timestamp - expected.events[i].timestamp) < 1e-9)
            #expect(loadedAfterCrash.events[i].type == expected.events[i].type)
        }

        // Repeating compactJournal again with the surviving journal also remains idempotent.
        try CursorTelemetry.compactJournal(at: url)
        #expect(!FileManager.default.fileExists(atPath: jURL.path))
        let loadedFinal = try CursorTelemetry.load(from: url)
        #expect(loadedFinal.events.count == expected.events.count)
        #expect(loadedFinal.keystrokes == expected.keystrokes)
    }

    @Test("removeTelemetryFiles removes both canonical .cursor.json and .journal sidecar")
    func removeTelemetryFilesDeletesPair() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-journal-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("session.cursor.json")
        let jURL = CursorTelemetry.journalURL(for: url)

        let telemetry = CursorTelemetry(recordingRect: rect, moveThrottleInterval: 0, fallbackHooks: nil, initialStartTime: 0.0)
        #expect(telemetry.saveIfChanged(to: url))
        telemetry.addKeystroke(timestamp: 1.0, label: "secret", isCommand: false)
        #expect(telemetry.saveIfChanged(to: url))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: jURL.path))

        CursorTelemetry.removeTelemetryFiles(at: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: jURL.path))

        // Calling again when neither file exists is a safe no-op.
        CursorTelemetry.removeTelemetryFiles(at: url)
    }

    @Test("ASTRA2-PKG-8: retroactive pause + failed journal unlink never resurrects excluded events")
    func retroactivePauseFailedUnlinkDoesNotResurrectExcludedEvent() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-journal-gen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("retro-gen.cursor.json")
        let jURL = CursorTelemetry.journalURL(for: url)

        let telemetry = CursorTelemetry(recordingRect: rect, moveThrottleInterval: 0, fallbackHooks: nil, initialStartTime: 0.0)
        // Base snapshot written with 0 events at generation G1.
        #expect(telemetry.saveIfChanged(to: url))

        // Flush events at t=1.0 and t=3.0 (plus keystroke at t=3.0) to .journal under G1.
        telemetry.addEvent(timestamp: 1.0, globalPoint: CGPoint(x: 100, y: 100), type: .move)
        telemetry.addEvent(timestamp: 3.0, globalPoint: CGPoint(x: 200, y: 200), type: .leftClick)
        telemetry.addKeystroke(timestamp: 3.0, label: "secret", isCommand: false)
        #expect(telemetry.saveIfChanged(to: url))
        let staleJournalFromG1 = try Data(contentsOf: jURL)
        #expect(!staleJournalFromG1.isEmpty)

        // Retroactive pause at t=2.0 excludes t=3.0 event & keystroke; rewriteBase writes G2.
        telemetry.pause(at: 2.0)
        #expect(telemetry.saveIfChanged(to: url))
        #expect(!FileManager.default.fileExists(atPath: jURL.path))

        // Simulate crash / failed unlink leaving the old G1 .journal intact on disk alongside G2 base!
        try staleJournalFromG1.write(to: jURL)

        let loaded = try CursorTelemetry.load(from: url)
        #expect(loaded.events.map(\.timestamp) == [1.0])
        #expect(loaded.keystrokes == nil)

        // Also test alignOrigin dropping earlier events + failed unlink leaving stale journal on disk.
        let url2 = dir.appendingPathComponent("align-gen.cursor.json")
        let jURL2 = CursorTelemetry.journalURL(for: url2)
        let t2 = CursorTelemetry(recordingRect: rect, moveThrottleInterval: 0, fallbackHooks: nil, initialStartTime: 0.0)
        #expect(t2.saveIfChanged(to: url2))
        t2.addEvent(timestamp: 1.0, globalPoint: CGPoint(x: 100, y: 100), type: .move)
        t2.addEvent(timestamp: 5.0, globalPoint: CGPoint(x: 300, y: 300), type: .leftClick)
        #expect(t2.saveIfChanged(to: url2))
        let staleAlignJournal = try Data(contentsOf: jURL2)

        t2.alignOrigin(toHostTime: 4.0)
        #expect(t2.saveIfChanged(to: url2))
        try staleAlignJournal.write(to: jURL2)

        let loadedAligned = try CursorTelemetry.load(from: url2)
        #expect(loadedAligned.events.map(\.timestamp) == [1.0])
        #expect(loadedAligned.events.map(\.type) == [.leftClick])
    }

    @Test("ASTRA2-PKG-8: replayJournal rejects impossible forward gaps while preserving legacy compatibility")
    func replayJournalRejectsForwardGapsAndKeepsLegacyCompatibility() throws {
        let baseWithOneEvent = CursorTelemetryData(
            recordingAreaWidth: 1920,
            recordingAreaHeight: 1080,
            events: [CursorEvent(timestamp: 1.0, x: 0.1, y: 0.1, type: .move)],
            keystrokes: nil,
            journalGeneration: nil
        )

        // 1. Legacy watermark-free journal replays onto legacy base.
        let legacyNoWatermark = Data("[\"e\",2.0,0.2,0.2,\"leftClick\"]\n[\"k\",2.5,\"a\",false]\n".utf8)
        let replayedNoWatermark = CursorTelemetryCodec.replayJournal(legacyNoWatermark, onto: baseWithOneEvent)
        #expect(replayedNoWatermark.events.map(\.timestamp) == [1.0, 2.0])
        #expect(replayedNoWatermark.keystrokes?.map(\.label) == ["a"])

        // 2. Legacy 2-field watermark journal replays and deduplicates overlapping prefix.
        let legacyTwoField = Data("[\"w\",0,0]\n[\"e\",1.0,0.1,0.1,\"move\"]\n[\"e\",3.0,0.3,0.3,\"rightClick\"]\n".utf8)
        let replayedTwoField = CursorTelemetryCodec.replayJournal(legacyTwoField, onto: baseWithOneEvent)
        #expect(replayedTwoField.events.map(\.timestamp) == [1.0, 3.0])

        // 3. Impossible forward gap (evStart=5 > events.count=1) must be rejected.
        let forwardGapEvent = Data("[\"w\",5,0]\n[\"e\",9.0,0.9,0.9,\"leftClick\"]\n".utf8)
        let afterEvGap = CursorTelemetryCodec.replayJournal(forwardGapEvent, onto: baseWithOneEvent)
        #expect(afterEvGap.events.map(\.timestamp) == [1.0])

        let forwardGapKeystroke = Data("[\"w\",1,2]\n[\"k\",9.0,\"leak\",false]\n".utf8)
        let afterKsGap = CursorTelemetryCodec.replayJournal(forwardGapKeystroke, onto: baseWithOneEvent)
        #expect(afterKsGap.keystrokes == nil)
    }

    @Test("NEON2-PKG-5: restarting CursorTelemetry resets flushed exported counts so new session watermarks start at 0")
    @MainActor
    func restartResetsFlushedExportedCounts() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-journal-restart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url1 = dir.appendingPathComponent("session1.cursor.json")
        let url2 = dir.appendingPathComponent("session2.cursor.json")
        let jURL2 = CursorTelemetry.journalURL(for: url2)

        // Use an off-screen recording rect so `start()`'s live cursor sample is outside the rect.
        let offscreenRect = CGRect(x: -50_000, y: -50_000, width: 100, height: 100)
        let insidePoint = CGPoint(x: -49_950, y: -49_950)
        let noOpHooks = CursorTelemetry.FallbackMonitorHooks(install: { (nil, nil) }, remove: { _, _ in })
        let telemetry = CursorTelemetry(recordingRect: offscreenRect, moveThrottleInterval: 0, fallbackHooks: noOpHooks, initialStartTime: 0.0)
        telemetry.makeEventTap = { _, _ in nil }
        telemetry.addEvent(timestamp: 1.0, globalPoint: insidePoint, type: .move)
        telemetry.addKeystroke(timestamp: 1.0, label: "a", isCommand: false)
        #expect(telemetry.saveIfChanged(to: url1))
        telemetry.stop()

        // Starting a fresh session resets flushed exported counts; aligning origin past session 1
        // ensures base starts with 0 exported events/keystrokes so the delta journal watermark MUST
        // start at `["w",0,0,...]`.
        telemetry.start()
        let futureOrigin = ProcessInfo.processInfo.systemUptime + 1000.0
        telemetry.alignOrigin(toHostTime: futureOrigin)
        #expect(telemetry.saveIfChanged(to: url2))
        telemetry.addEvent(timestamp: futureOrigin + 1.0, globalPoint: insidePoint, type: .leftClick)
        telemetry.addKeystroke(timestamp: futureOrigin + 1.5, label: "b", isCommand: false)
        #expect(telemetry.saveIfChanged(to: url2))

        let journalText = try String(contentsOf: jURL2, encoding: .utf8)
        #expect(journalText.hasPrefix("[\"w\",0,0,"))
        let loaded2 = try CursorTelemetry.load(from: url2)
        #expect(loaded2.events.count == 1)
        #expect(loaded2.events.first?.type == .leftClick)
        #expect(loaded2.keystrokes?.map(\.label) == ["b"])
        telemetry.stop()
    }

    @Test("ASTRA3-4: gen-1 batch followed by gen-2 batch in same journal recovers ONLY gen-2 onto gen-2 base")
    func mixedGenerationJournalRecoversMatchingBatchOnly() throws {
        let baseGen2 = CursorTelemetryData(
            recordingAreaWidth: 1920,
            recordingAreaHeight: 1080,
            events: [CursorEvent(timestamp: 1.0, x: 0.1, y: 0.1, type: .move)],
            keystrokes: nil,
            journalGeneration: 2
        )
        let mixedJournal = Data(
            """
            ["w",0,0,1]
            ["e",1.5,0.2,0.2,"leftClick"]
            ["k",1.5,"stale-gen1",false]
            ["w",1,0,2]
            ["e",2.5,0.4,0.4,"rightClick"]
            ["k",2.5,"fresh-gen2",false]

            """.utf8
        )
        let recovered = CursorTelemetryCodec.replayJournal(mixedJournal, onto: baseGen2)
        #expect(recovered.events.map(\.timestamp) == [1.0, 2.5])
        #expect(recovered.events.map(\.type) == [.move, .rightClick])
        #expect(recovered.keystrokes?.map(\.label) == ["fresh-gen2"])
        #expect(recovered.journalGeneration == 2)
    }

    @Test("ASTRA3-5: watermark-free and 2-field watermark stale journals do NOT replay onto generation-stamped base")
    func unversionedJournalsDoNotReplayOntoGenerationStampedBase() throws {
        let stampedBase = CursorTelemetryData(
            recordingAreaWidth: 1920,
            recordingAreaHeight: 1080,
            events: [CursorEvent(timestamp: 1.0, x: 0.1, y: 0.1, type: .move)],
            keystrokes: nil,
            journalGeneration: 7
        )

        // 1. Watermark-free stale journal must be ignored completely.
        let watermarkFree = Data(
            """
            ["e",2.0,0.2,0.2,"leftClick"]
            ["k",2.0,"stale-unversioned",false]

            """.utf8
        )
        let afterWatermarkFree = CursorTelemetryCodec.replayJournal(watermarkFree, onto: stampedBase)
        #expect(afterWatermarkFree.events.map(\.timestamp) == [1.0])
        #expect(afterWatermarkFree.keystrokes == nil)

        // 2. Legacy 2-field watermark (no generation) must be ignored on a generation-stamped base.
        let twoFieldWatermark = Data(
            """
            ["w",1,0]
            ["e",3.0,0.3,0.3,"rightClick"]
            ["k",3.0,"stale-2field",false]

            """.utf8
        )
        let afterTwoField = CursorTelemetryCodec.replayJournal(twoFieldWatermark, onto: stampedBase)
        #expect(afterTwoField.events.map(\.timestamp) == [1.0])
        #expect(afterTwoField.keystrokes == nil)

        // 3. Unversioned prefix followed by a matching gen-7 batch ignores prefix and recovers gen-7.
        let unversionedThenGen7 = Data(
            """
            ["e",2.0,0.2,0.2,"leftClick"]
            ["w",1,0]
            ["e",3.0,0.3,0.3,"leftClick"]
            ["w",1,0,7]
            ["e",4.0,0.4,0.4,"rightClick"]
            ["k",4.0,"valid-gen7",true]

            """.utf8
        )
        let afterMixed = CursorTelemetryCodec.replayJournal(unversionedThenGen7, onto: stampedBase)
        #expect(afterMixed.events.map(\.timestamp) == [1.0, 4.0])
        #expect(afterMixed.keystrokes?.map(\.label) == ["valid-gen7"])
    }
}
