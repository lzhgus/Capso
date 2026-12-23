import AppKit
import Foundation
import Testing
@testable import EffectsKit

@Suite("CursorShapeDetector")
@MainActor
struct CursorShapeDetectorTests {
    init() { _ = NSApplication.shared }

    private static let standard: [(CursorShape, NSCursor)] = [
        (.arrow, .arrow), (.iBeam, .iBeam), (.pointingHand, .pointingHand), (.openHand, .openHand),
        (.closedHand, .closedHand), (.crosshair, .crosshair), (.resizeLeftRight, .resizeLeftRight),
        (.resizeUpDown, .resizeUpDown), (.operationNotAllowed, .operationNotAllowed),
    ]

    @Test("Standard cursors are recognised at every resolution they come in")
    func standardCursors() throws {
        #expect(Set(Self.standard.map(\.0)) == Set(CursorShape.allCases))
        for (shape, cursor) in Self.standard {
            #expect(CursorShapeDetector.classify(cursor) == shape)
            #expect(!cursor.image.representations.isEmpty)
            for representation in cursor.image.representations {
                var rect = CGRect(origin: .zero, size: cursor.image.size)
                let image = try #require(representation.cgImage(forProposedRect: &rect, context: nil, hints: nil))
                let result = CursorShapeDetector.classify(
                    cgImage: image, hotSpot: cursor.hotSpot, size: cursor.image.size
                )
                #expect(result == shape, "\(shape) at \(image.width)px")
            }
        }
    }

    @Test("An enlarged pointer is still recognised")
    func enlargedPointer() throws {
        for (shape, cursor) in Self.standard {
            let image = try #require(cursor.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let size = cursor.image.size
            let result = CursorShapeDetector.classify(
                cgImage: image, hotSpot: CGPoint(x: cursor.hotSpot.x * 3, y: cursor.hotSpot.y * 3),
                size: CGSize(width: size.width * 3, height: size.height * 3)
            )
            #expect(result == shape)
        }
    }

    @Test("Divider and window edge cursors count as resizing; badged arrows stay arrows")
    func relatedCursors() {
        #expect(CursorShapeDetector.classify(.columnResize) == .resizeLeftRight)
        #expect(CursorShapeDetector.classify(.rowResize) == .resizeUpDown)
        #expect(CursorShapeDetector.classify(.frameResize(position: .left, directions: .all)) == .resizeLeftRight)
        #expect(CursorShapeDetector.classify(.frameResize(position: .top, directions: .all)) == .resizeUpDown)
        #expect(CursorShapeDetector.classify(.dragCopy) == .arrow)
        #expect(CursorShapeDetector.classify(.contextualMenu) == .arrow)
    }

    @Test("An unknown cursor falls back to the arrow")
    func unknownCursor() {
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        #expect(CursorShapeDetector.classify(NSCursor(image: image, hotSpot: NSPoint(x: 16, y: 16))) == .arrow)
        #expect(CursorShapeDetector.classify(.zoomIn) == .arrow)
    }

    @Test("downsampleDirectToScratch rejects unnamed calibrated/ICC color spaces while allowing DeviceRGB and sRGB")
    func downsampleDirectRejectsUnnamedNonDeviceRGBProfiles() throws {
        func make32x32Image(colorSpace: CGColorSpace) throws -> CGImage {
            let pixels = [UInt8](repeating: 128, count: 32 * 32 * 4)
            let data = try #require(CFDataCreate(nil, pixels, pixels.count))
            let provider = try #require(CGDataProvider(data: data))
            return try #require(CGImage(
                width: 32,
                height: 32,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: 32 * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ))
        }

        let deviceRGB = CGColorSpaceCreateDeviceRGB()
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let whitePoint: [CGFloat] = [0.9505, 1.0, 1.0890]
        let gamma: [CGFloat] = [1.8, 1.8, 1.8]
        let matrix: [CGFloat] = [
            0.60974, 0.31111, 0.01947,
            0.20528, 0.62567, 0.06087,
            0.14919, 0.06322, 0.74457,
        ]
        let unnamedCalibrated = try #require(CGColorSpace(
            calibratedRGBWhitePoint: whitePoint,
            blackPoint: nil,
            gamma: gamma,
            matrix: matrix
        ))
        #expect(unnamedCalibrated.name == nil)

        #expect(CursorShapeDetector.downsampleDirectToScratch(try make32x32Image(colorSpace: deviceRGB)))
        #expect(CursorShapeDetector.downsampleDirectToScratch(try make32x32Image(colorSpace: sRGB)))
        #expect(!CursorShapeDetector.downsampleDirectToScratch(try make32x32Image(colorSpace: displayP3)))
        #expect(!CursorShapeDetector.downsampleDirectToScratch(try make32x32Image(colorSpace: unnamedCalibrated)))
    }
}

@Suite("Cursor shape recording")
struct CursorShapeRecordingTests {
    private let center = CGPoint(x: 50, y: 50)

    private func makeTelemetry() -> CursorTelemetry {
        CursorTelemetry(recordingRect: CGRect(x: 0, y: 0, width: 100, height: 100))
    }

    private func shapes(_ telemetry: CursorTelemetry) -> [CursorShape?] {
        telemetry.exportData().events.map(\.shape)
    }

    @Test("Events round-trip with and without a shape, and older files still load")
    func coding() throws {
        for shape in CursorShape.allCases.map(Optional.some) + [nil] {
            let data = try JSONEncoder().encode(CursorEvent(timestamp: 1, x: 0.5, y: 0.5, type: .move, shape: shape))
            #expect(String(decoding: data, as: UTF8.self).contains("shape") == (shape != nil))
            #expect(try JSONDecoder().decode(CursorEvent.self, from: data).shape == shape)
        }
        let old = Data(#"{"recordingAreaWidth":1,"recordingAreaHeight":1,"events":[{"timestamp":1,"x":0,"y":0,"type":"move"}]}"#.utf8)
        let events = try JSONDecoder().decode(CursorTelemetryData.self, from: old).events
        #expect(events.count == 1 && events[0].shape == nil)
    }

    @Test("A shape is written only on the first event and when it changes")
    func deduplication() {
        let telemetry = makeTelemetry()
        telemetry.addEvent(timestamp: 1, globalPoint: center, type: .move)
        telemetry.addEvent(timestamp: 2, globalPoint: center, type: .move)
        telemetry.updateShape(.arrow, at: 2.5, globalPoint: center)
        telemetry.updateShape(.iBeam, at: 3, globalPoint: center)
        telemetry.updateShape(.iBeam, at: 3.1, globalPoint: center)
        telemetry.addEvent(timestamp: 4, globalPoint: center, type: .leftClick)
        telemetry.updateShape(.arrow, at: 5, globalPoint: nil)
        telemetry.addEvent(timestamp: 5.5, globalPoint: center, type: .keyDown)
        telemetry.addEvent(timestamp: 6, globalPoint: center, type: .mouseUp)

        let events = telemetry.exportData().events
        #expect(events.map(\.shape) == [.arrow, nil, .iBeam, nil, nil, .arrow])
        #expect(events[2].type == .move && events[2].timestamp == 3 && events[2].x == 0.5)
    }

    @Test("A change outside the recording area waits for the cursor to return")
    func outside() {
        let telemetry = makeTelemetry()
        telemetry.addEvent(timestamp: 1, globalPoint: center, type: .move)
        telemetry.updateShape(.pointingHand, at: 2, globalPoint: CGPoint(x: 500, y: 500))
        #expect(shapes(telemetry) == [.arrow])
        telemetry.addEvent(timestamp: 3, globalPoint: center, type: .move)
        #expect(shapes(telemetry) == [.arrow, .pointingHand])
    }

    @Test("A duplicate that is dropped doesn't take the shape with it")
    func droppedDuplicate() {
        let telemetry = makeTelemetry()
        telemetry.addEvent(timestamp: 1, globalPoint: center, type: .leftClick, source: .tap)
        telemetry.updateShape(.closedHand, at: 1.005, globalPoint: nil)
        telemetry.addEvent(timestamp: 1.01, globalPoint: center, type: .leftClick, source: .ns)
        telemetry.addEvent(timestamp: 1.02, globalPoint: center, type: .move, source: .tap)
        #expect(shapes(telemetry) == [.arrow, .closedHand])
    }

    @Test("A change during a pause shows up after it")
    func pause() {
        let telemetry = makeTelemetry()
        telemetry.addEvent(timestamp: 1, globalPoint: center, type: .move)
        telemetry.pause(at: 2)
        telemetry.updateShape(.iBeam, at: 3, globalPoint: center)
        telemetry.resume(at: 4)
        #expect(shapes(telemetry) == [.arrow])
        telemetry.updateShape(.iBeam, at: 5, globalPoint: center)
        #expect(shapes(telemetry) == [.arrow, .iBeam])
    }

    @Test("Shapes on events cut from the export move to the next one")
    func cutEvents() {
        let telemetry = makeTelemetry()
        telemetry.updateShape(.iBeam, at: 1, globalPoint: center)
        telemetry.addEvent(timestamp: 2, globalPoint: center, type: .move)
        telemetry.alignOrigin(toHostTime: 3)
        telemetry.addEvent(timestamp: 4, globalPoint: center, type: .move)
        #expect(shapes(telemetry) == [.iBeam])

        // Recorded just before the pause that covers it was reported.
        telemetry.updateShape(.crosshair, at: 5.1, globalPoint: center)
        telemetry.pause(at: 5)
        telemetry.resume(at: 6)
        telemetry.addEvent(timestamp: 7, globalPoint: center, type: .move)
        #expect(shapes(telemetry) == [.iBeam, .crosshair])

        let started = makeTelemetry()
        started.updateShape(.openHand, at: 1, globalPoint: nil)
        started.recordStartSample(at: 1, globalPoint: center)
        started.addEvent(timestamp: 2, globalPoint: center, type: .move)
        started.alignOrigin(toHostTime: 3)
        #expect(shapes(started) == [.openHand])
    }

    @Test("Sampling runs only between start() and stop()")
    @MainActor
    func sampling() {
        let telemetry = makeTelemetry()
        telemetry.makeEventTap = { _, _ in nil }
        #expect(!telemetry.isSamplingShape)
        telemetry.start()
        #expect(telemetry.isSamplingShape)
        telemetry.stop()
        #expect(!telemetry.isSamplingShape)
    }
}
