import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("Window capture backdrop geometry")
struct WindowCaptureBundleTests {
    @Test("Default frosted backdrop padding scales with shorter pixel dimension and respects minimum")
    func defaultFrostedBackdropPadding() {
        // Small window: 4% of 400 is 16 -> clamped to 30, plus 20 = 50
        #expect(ScreenCaptureManager.defaultFrostedBackdropPadding(pixelSize: CGSize(width: 400, height: 800)) == 50)
        // Large 4K window: 4% of 2000 is 80 -> 80 + 20 = 100
        #expect(ScreenCaptureManager.defaultFrostedBackdropPadding(pixelSize: CGSize(width: 3000, height: 2000)) == 100)
    }

    @Test("Desktop backdrop crop rect translates into display-local coordinates and clamps to display bounds")
    func desktopBackdropCropRectClampsAndOffsets() {
        let secondaryDisplay = CGRect(x: 1920, y: 0, width: 1440, height: 900)
        // Window near top-left edge of secondary display
        let windowFrame = CGRect(x: 1930, y: 10, width: 500, height: 400)
        let crop = ScreenCaptureManager.desktopBackdropCropRect(
            windowFrame: windowFrame,
            displayFrame: secondaryDisplay,
            padding: 50
        )

        #expect(crop.origin.x == 0)
        #expect(crop.origin.y == 0)
        #expect(crop.width == 560)
        #expect(crop.height == 460)
    }

    @Test("Desktop backdrop crop rect stays centered when window has sufficient margin")
    func desktopBackdropCropRectWithMargin() {
        let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let windowFrame = CGRect(x: 400, y: 300, width: 600, height: 400)
        let crop = ScreenCaptureManager.desktopBackdropCropRect(
            windowFrame: windowFrame,
            displayFrame: display,
            padding: 50
        )

        #expect(crop == CGRect(x: 350, y: 250, width: 700, height: 500))
    }
}
