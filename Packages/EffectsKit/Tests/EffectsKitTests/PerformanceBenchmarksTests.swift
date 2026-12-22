import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import EffectsKit

@inline(never)
private func blackhole<T>(_ value: T) {
    withUnsafePointer(to: value) { ptr in
        _ = ptr.pointee
    }
}

private func measureBench(
    _ name: String,
    iterations: Int,
    warmup: Int = 2,
    _ body: () throws -> Int
) rethrows {
    var sink = 0
    for _ in 0..<warmup {
        sink &+= try body()
    }
    let clock = ContinuousClock()
    let start = clock.now
    for _ in 0..<iterations {
        sink &+= try body()
    }
    let elapsed = clock.now - start
    blackhole(sink)

    let totalSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
    let totalMs = totalSeconds * 1_000.0
    let perOpUs = (totalSeconds * 1_000_000.0) / Double(iterations)
    let opsPerSec = Double(iterations) / max(totalSeconds, 1e-12)
    print(String(
        format: "BENCH|%-42s|iters=%6d|total=%8.3f ms|per_op=%9.3f us|throughput=%12.1f ops/s",
        (name as NSString).utf8String!,
        iterations,
        totalMs,
        perOpUs,
        opsPerSec
    ))
}

@Suite("EffectsKit PerformanceBenchmarks", .serialized)
struct EffectsKitPerformanceBenchmarks {
    @Test("Benchmark CursorShapeDetector uncached and cached classification")
    @MainActor
    func benchmarkCursorShapeDetector() throws {
        _ = NSApplication.shared
        let cursors: [NSCursor] = [
            .arrow, .iBeam, .pointingHand, .openHand, .closedHand,
            .crosshair, .resizeLeftRight, .resizeUpDown, .operationNotAllowed,
        ]

        // Create fresh distinct CGImage copies (to measure uncached path honestly).
        var freshImages: [(CGImage, CGPoint, CGSize)] = []
        freshImages.reserveCapacity(cursors.count * 20)
        for _ in 0..<20 {
            for cursor in cursors {
                let img = try #require(cursor.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
                let ctx = try #require(CGContext(
                    data: nil,
                    width: img.width,
                    height: img.height,
                    bitsPerComponent: 8,
                    bytesPerRow: img.width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
                let copy = try #require(ctx.makeImage())
                freshImages.append((copy, cursor.hotSpot, cursor.image.size))
            }
        }

        // Prime references
        _ = CursorShapeDetector.classify(.arrow)

        // 1. Uncached: every call passes a distinct CGImage instance
        var idx = 0
        measureBench("CursorShapeDetector.classify(uncached)", iterations: 1800, warmup: 9) {
            let entry = freshImages[idx % freshImages.count]
            idx &+= 1
            let shape = CursorShapeDetector.classify(cgImage: entry.0, hotSpot: entry.1, size: entry.2)
            return shape.hashValue
        }

        // 2. Repeated same CGImage (steady-state cursor polling)
        let arrowImg = freshImages[0]
        measureBench("CursorShapeDetector.classify(steady)", iterations: 10_000, warmup: 10) {
            let shape = CursorShapeDetector.classify(cgImage: arrowImg.0, hotSpot: arrowImg.1, size: arrowImg.2)
            return shape.hashValue
        }

        // 3. NSCursor classification (repeated)
        measureBench("CursorShapeDetector.classify(NSCursor)", iterations: 5_000, warmup: 10) {
            let shape = CursorShapeDetector.classify(cursors[idx % cursors.count])
            idx &+= 1
            return shape.hashValue
        }
    }

    @Test("Benchmark CursorTelemetry capture, export with pauses, and JSON save/load")
    func benchmarkCursorTelemetry() throws {
        // 1. High-frequency capture path (1000Hz stream with 8ms move throttle)
        measureBench("CursorTelemetry.recordCapturedEvent(100k)", iterations: 1, warmup: 0) {
            let telemetry = CursorTelemetry(
                recordingRect: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                moveThrottleInterval: 0.008,
                fallbackHooks: nil,
                initialStartTime: 100.0
            )
            telemetry.applyTapHealthUpdate(isHealthy: true)
            var accepted = 0
            for i in 0..<100_000 {
                let uptime = 100.0 + Double(i) * 0.001
                let isClick = (i % 500 == 0)
                let ok = telemetry.recordCapturedEvent(
                    uptime: uptime,
                    globalPoint: CGPoint(x: Double((i * 7) % 1920), y: Double((i * 11) % 1080)),
                    type: isClick ? .leftClick : .move,
                    throttleMove: !isClick,
                    source: .eventTap
                )
                if ok { accepted &+= 1 }
            }
            return accepted
        }

        // 2. exportData() with 50,000 events, 2,000 keystrokes, and 100 pauses
        let exportTelemetry = CursorTelemetry(
            recordingRect: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            moveThrottleInterval: 0,
            fallbackHooks: nil,
            initialStartTime: 100.0
        )
        exportTelemetry.applyTapHealthUpdate(isHealthy: true)
        var t = 100.0
        for p in 0..<100 {
            for e in 0..<500 {
                t += 0.008
                exportTelemetry.addEvent(
                    timestamp: t,
                    globalPoint: CGPoint(x: Double((e * 3) % 1920), y: Double((e * 5) % 1080)),
                    type: e % 50 == 0 ? .leftClick : .move,
                    source: .tap
                )
            }
            for k in 0..<20 {
                exportTelemetry.addKeystroke(timestamp: t - Double(k) * 0.05, label: k % 2 == 0 ? "a" : "⌘S", isCommand: k % 2 != 0)
            }
            if p < 99 {
                exportTelemetry.pause(at: t + 0.01)
                t += 2.0
                exportTelemetry.resume(at: t)
            }
        }

        measureBench("CursorTelemetry.exportData(50k,100p)", iterations: 20, warmup: 2) {
            let exported = exportTelemetry.exportData()
            return exported.events.count &+ (exported.keystrokes?.count ?? 0)
        }

        // 3. save() and load() on 25,000 events + 1,000 keystrokes
        let fullData = exportTelemetry.exportData()
        let saveData = CursorTelemetryData(
            recordingAreaWidth: fullData.recordingAreaWidth,
            recordingAreaHeight: fullData.recordingAreaHeight,
            events: Array(fullData.events.prefix(25_000)),
            keystrokes: fullData.keystrokes.map { Array($0.prefix(1_000)) }
        )
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-bench-telemetry-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        try measureBench("CursorTelemetry.save(25k events)", iterations: 10, warmup: 1) {
            try CursorTelemetry.save(saveData, to: tmpURL)
            return saveData.events.count
        }

        try measureBench("CursorTelemetry.load(25k events)", iterations: 10, warmup: 1) {
            let loaded = try CursorTelemetry.load(from: tmpURL)
            return loaded.events.count
        }
    }

    @Test("Benchmark KeystrokeFormatter displayString")
    func benchmarkKeystrokeFormatter() {
        let samples: [KeystrokeFormatter.Keystroke] = [
            .init(keyCode: UInt16(kVK_ANSI_A), characters: "a", charactersIgnoringModifiers: "a", modifierFlags: []),
            .init(keyCode: UInt16(kVK_ANSI_S), characters: "s", charactersIgnoringModifiers: "s", modifierFlags: [.command]),
            .init(keyCode: UInt16(kVK_ANSI_C), characters: "C", charactersIgnoringModifiers: "c", modifierFlags: [.command, .shift]),
            .init(keyCode: UInt16(kVK_Space), characters: " ", charactersIgnoringModifiers: " ", modifierFlags: []),
            .init(keyCode: UInt16(kVK_Return), characters: "\r", charactersIgnoringModifiers: "\r", modifierFlags: [.command]),
            .init(keyCode: UInt16(kVK_ANSI_Semicolon), characters: ":", charactersIgnoringModifiers: ";", modifierFlags: [.shift]),
            .init(keyCode: UInt16(kVK_Tab), characters: "\t", charactersIgnoringModifiers: "\t", modifierFlags: [.shift]),
            .init(keyCode: UInt16(kVK_ANSI_Z), characters: "z", charactersIgnoringModifiers: "z", modifierFlags: [.control, .option, .command]),
        ]

        var idx = 0
        measureBench("KeystrokeFormatter.displayString", iterations: 20_000, warmup: 100) {
            let s = KeystrokeFormatter.displayString(for: samples[idx & 7])
            idx &+= 1
            return s?.utf8.count ?? 0
        }
    }

    @Test("CursorTelemetryCodec parity with JSONEncoder/JSONDecoder including escapes and legacy files")
    func codecParityAndEdgeCases() throws {
        let sample = CursorTelemetryData(
            recordingAreaWidth: 1920,
            recordingAreaHeight: 1080,
            events: [
                CursorEvent(timestamp: 0, x: 0, y: 1, type: .move, shape: .arrow),
                CursorEvent(timestamp: 0.123456789012345, x: 0.3333333333333333, y: 0.6666666666666666, type: .leftClick, shape: nil),
                CursorEvent(timestamp: 1.5, x: 0.5, y: 0.25, type: .rightClick, shape: .iBeam),
                CursorEvent(timestamp: 2.0, x: 0.75, y: 0.125, type: .mouseUp, shape: .operationNotAllowed),
                CursorEvent(timestamp: 2.5, x: 0.9, y: 0.1, type: .keyDown, shape: nil),
            ],
            keystrokes: [
                KeystrokeEvent(timestamp: 0.5, label: "⌘⇧\"\\\n\t\u{0007}S", isCommand: true),
                KeystrokeEvent(timestamp: 1.25, label: "英数", isCommand: false),
            ]
        )

        let fastBytes = try CursorTelemetryCodec.encode(sample)
        // Must decode identically via Foundation JSONDecoder AND via fast decoder.
        let viaFoundation = try JSONDecoder().decode(CursorTelemetryData.self, from: fastBytes)
        let viaFast = try CursorTelemetryCodec.decode(from: fastBytes)
        #expect(viaFoundation.recordingAreaWidth == sample.recordingAreaWidth)
        #expect(viaFoundation.recordingAreaHeight == sample.recordingAreaHeight)
        #expect(viaFoundation.events.count == sample.events.count)
        #expect(viaFast.events.count == sample.events.count)
        for i in sample.events.indices {
            #expect(abs(viaFoundation.events[i].timestamp - sample.events[i].timestamp) < 1e-12)
            #expect(abs(viaFast.events[i].timestamp - sample.events[i].timestamp) < 1e-12)
            #expect(abs(viaFast.events[i].x - sample.events[i].x) < 1e-12)
            #expect(abs(viaFast.events[i].y - sample.events[i].y) < 1e-12)
            #expect(viaFast.events[i].type == sample.events[i].type)
            #expect(viaFast.events[i].shape == sample.events[i].shape)
        }
        #expect(viaFoundation.keystrokes == sample.keystrokes)
        #expect(viaFast.keystrokes == sample.keystrokes)

        // Pretty-printed JSON with unknown keys and unicode escapes falls back cleanly to JSONDecoder.
        let exoticJSON = Data("""
        {
          "recordingAreaWidth": 800,
          "recordingAreaHeight": 600,
          "extraField": true,
          "events": [{"timestamp": 1.0, "x": 0.5, "y": 0.5, "type": "move"}],
          "keystrokes": [{"timestamp": 1.1, "label": "\\u2318S", "isCommand": true}]
        }
        """.utf8)
        let decodedExotic = try CursorTelemetryCodec.decode(from: exoticJSON)
        #expect(decodedExotic.events.count == 1)
        #expect(decodedExotic.keystrokes == [KeystrokeEvent(timestamp: 1.1, label: "⌘S", isCommand: true)])

        // RFC 8259-invalid numeric forms must fail decoding (not silently succeed).
        for badNumber in [".5", "-.5", "1.", "01"] {
            let badJSON = Data("""
            {"recordingAreaWidth":100,"recordingAreaHeight":100,"events":[{"timestamp":\(badNumber),"x":0.5,"y":0.5,"type":"move"}]}
            """.utf8)
            #expect(throws: Error.self) {
                _ = try CursorTelemetryCodec.decode(from: badJSON)
            }
        }
    }
}
