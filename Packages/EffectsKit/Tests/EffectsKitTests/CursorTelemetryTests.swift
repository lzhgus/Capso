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
        #expect(telemetry.exportData().events.isEmpty)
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
