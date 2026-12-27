// Packages/EffectsKit/Tests/EffectsKitTests/CursorTelemetryTests.swift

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
    @Test func monitoredMovesKeepTheirOriginalTimingAndEncoding() throws {
        let telemetry = makeTelemetry()
        for type in [CursorEventType.move, .leftClick] {
            telemetry.addEvent(timestamp: 2, globalPoint: CGPoint(x: 50, y: 150), type: type)
        }
        let data = telemetry.exportData()
        #expect(data.events.map(\.timestamp) == [2, 2])
        #expect(data.events.map(\.type) == [.move, .leftClick])
        #expect(data.events.allSatisfy { $0.x == 0.5 && $0.y == 0.75 && $0.reportedMoveStart == nil })
        let json = String(decoding: try JSONEncoder().encode(data), as: UTF8.self)
        #expect(!json.contains("reportedMoveStart"))
    }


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
        let telemetry = CursorTelemetry(recordingRect: rect)

        telemetry.addEvent(timestamp: 0.0, globalPoint: CGPoint(x: 100, y: 50), type: .move)
        telemetry.addEvent(timestamp: 0.5, globalPoint: CGPoint(x: 0, y: 0), type: .leftClick)
        telemetry.addEvent(timestamp: 1.0, globalPoint: CGPoint(x: 200, y: 100), type: .rightClick)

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
        let telemetry = CursorTelemetry(recordingRect: rect)

        telemetry.addEvent(timestamp: 0.123, globalPoint: CGPoint(x: 50, y: 50), type: .move)
        telemetry.addEvent(timestamp: 4.567, globalPoint: CGPoint(x: 50, y: 50), type: .leftClick)

        let data = telemetry.exportData()
        #expect(data.events[0].timestamp == 0.123)
        #expect(data.events[1].timestamp == 4.567)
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
        let telemetry = CursorTelemetry(recordingRect: rect)
        telemetry.addEvent(timestamp: 0.1, globalPoint: CGPoint(x: 320, y: 240), type: .move)
        telemetry.addEvent(timestamp: 0.2, globalPoint: CGPoint(x: 100, y: 100), type: .leftClick)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("json")

        try telemetry.save(to: url)
        let loaded = try CursorTelemetry.load(from: url)

        #expect(loaded.recordingAreaWidth == 640)
        #expect(loaded.recordingAreaHeight == 480)
        #expect(loaded.events.count == 2)
        #expect(loaded.events[0].type == .move)
        #expect(loaded.events[1].type == .leftClick)

        try? FileManager.default.removeItem(at: url)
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

@Suite("Reported cursor positions")
struct ReportedCursorTests {
    private let telemetry = CursorTelemetry(recordingRect: CGRect(x: -500, y: 80, width: 480, height: 270), reportsOnly: true)

    @Test func reportsOnly() throws {
        telemetry.makeEventTap = { _, _ in
            Issue.record("Unexpected event tap")
            return nil
        }
        telemetry.start()
        #expect(!telemetry.isSamplingShape)
        telemetry.addEvent(timestamp: 12, globalPoint: .zero, type: .leftClick)
        telemetry.recordKeystroke(label: "a", isCommand: false)
        #expect(telemetry.exportData().events.isEmpty)
        #expect(telemetry.report(x: 0, y: 1, type: .leftClick, at: 10) == 0)
        telemetry.alignOrigin(toHostTime: 12)
        #expect(telemetry.report(x: 1, y: 0, type: .rightClick, at: 12.25) == 0.25)
        #expect(telemetry.report(x: 0.25, y: 0.75, type: .keyDown, at: 14) == 2)
        telemetry.stop()
        #expect(telemetry.report(x: 0, y: 0, type: .leftClick) == nil)
        let data = telemetry.exportData()
        #expect(data.keystrokes == nil)
        #expect(data.events.map(\.type) == [.move, .leftClick, .move, .rightClick, .move, .keyDown])
        #expect(data.events.map(\.timestamp) == [0, 0, 0.25, 0.25, 2, 2])
        #expect(data.events.map(\.x) == [0, 0, 1, 1, 0.25, 0.25])
        #expect(data.events.map(\.y) == [1, 1, 0, 0, 0.75, 0.75])
    }

    @Test func incrementalReportsMatchTheFinalTimeline() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        telemetry.start()
        defer { telemetry.stop() }
        telemetry.report(x: 0.5, y: 0.2, type: .leftClick, at: 20)
        telemetry.alignOrigin(toHostTime: 21)
        telemetry.report(x: 0.2, y: 0.9, type: .rightClick, at: 22)
        telemetry.saveIfChanged(to: url)
        let restored = try CursorTelemetry.load(from: url)
        #expect(restored.events.map(\.timestamp) == [0, 0, 1, 1])
    }

    @Test func rejectsInvalidReports() {
        #expect(telemetry.report(x: 0, y: 0, type: .leftClick) == nil)
        telemetry.start()
        defer { telemetry.stop() }
        for x in [-0.1, 1.1, Double.nan, .infinity] {
            #expect(telemetry.report(x: x, y: 0, type: .leftClick) == nil)
            #expect(telemetry.report(x: 0, y: x, type: .leftClick) == nil)
        }
        #expect(telemetry.report(x: 0, y: 0, type: .move) == nil)
        #expect(telemetry.exportData().events.isEmpty)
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
        defer { try? FileManager.default.removeItem(at: url) }
        let telemetry = makeTelemetry()
        #expect(telemetry.saveIfChanged(to: url))
        #expect(!telemetry.saveIfChanged(to: url))
        telemetry.addKeystroke(timestamp: 1, label: "a", isCommand: false)
        #expect(telemetry.saveIfChanged(to: url))
        #expect(!telemetry.saveIfChanged(to: url))
        #expect(try CursorTelemetry.load(from: url).keystrokes?.map(\.label) == ["a"])
    }
}
