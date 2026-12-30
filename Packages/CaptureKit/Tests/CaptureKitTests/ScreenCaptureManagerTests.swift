import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("ScreenCaptureManager")
struct ScreenCaptureManagerTests {
    @Test("Area pixels and metadata use the target display scale", arguments: [Float(1), 1.5, 2])
    func areaCaptureDimensions(scale: Float) {
        let dimensions = ScreenCaptureManager.areaCaptureDimensions(
            for: CGSize(width: 500, height: 300),
            pointPixelScale: scale
        )

        #expect(dimensions.width == Int(500 * scale))
        #expect(dimensions.height == Int(300 * scale))
        #expect(dimensions.pixelScale == CGFloat(scale))
    }

    @Test("Fractional point sizes are truncated before scaling, including on Retina")
    func fractionalAreaCaptureDimensions() {
        let size = CGSize(width: 500.75, height: 300.5)
        let standard = ScreenCaptureManager.areaCaptureDimensions(for: size, pointPixelScale: 1)
        let retina = ScreenCaptureManager.areaCaptureDimensions(for: size, pointPixelScale: 2)

        #expect(standard.width == 500)
        #expect(standard.height == 300)
        #expect(retina.width == 1000)
        #expect(retina.height == 600)
    }
}
