// Packages/CameraKit/Tests/CameraKitTests/CameraManagerTests.swift
import CoreGraphics
import Testing
@testable import CameraKit

@Suite("CameraManager")
struct CameraManagerTests {
    @Test("CameraClipShape has expected cases")
    func shapes() {
        let shapes: [CameraClipShape] = [.circle, .roundedRect]
        #expect(shapes.count == 2)
    }

    @Test("CameraPosition has expected cases")
    func positions() {
        let positions: [CameraPosition] = [.bottomLeft, .bottomRight, .topLeft, .topRight]
        #expect(positions.count == 4)
    }

    @Test("CameraFrameCoalescer drops superseded frames and delivers the latest")
    @MainActor
    func coalescerDeliversLatestFrame() async {
        var deliveredWidths: [Int] = []
        let coalescer = CameraFrameCoalescer { image in
            deliveredWidths.append(image.width)
        }

        // Submit multiple frames synchronously before MainActor drains them.
        coalescer.submit(makeTestImage(width: 10))
        coalescer.submit(makeTestImage(width: 20))
        coalescer.submit(makeTestImage(width: 30))

        await Task.yield()
        await Task.yield()

        #expect(deliveredWidths == [30])
    }

    @Test("CameraFrameCoalescer drops queued and subsequent frames after cancel")
    @MainActor
    func coalescerCancelDropsPendingAndSubsequentFrames() async {
        var deliveredWidths: [Int] = []
        let coalescer = CameraFrameCoalescer { image in
            deliveredWidths.append(image.width)
        }

        // Queue a frame, then cancel before MainActor drains it.
        coalescer.submit(makeTestImage(width: 10))
        coalescer.cancel()

        await Task.yield()
        await Task.yield()

        #expect(deliveredWidths.isEmpty)

        // Frames submitted after cancel must also be dropped.
        coalescer.submit(makeTestImage(width: 20))

        await Task.yield()
        await Task.yield()

        #expect(deliveredWidths.isEmpty)
    }

    private func makeTestImage(width: Int) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: 10,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return context.makeImage()!
    }
}
