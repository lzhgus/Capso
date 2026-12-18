import CoreGraphics
import Testing
@testable import SharedKit

@Suite("AnnotationEditorWindowGeometry")
struct AnnotationEditorWindowGeometryTests {
    @Test("Converts Retina pixels to points before fitting the viewport")
    func retinaPixelsAreConvertedToPoints() {
        let size = AnnotationEditorWindowGeometry.contentSize(
            imagePixelSize: CGSize(width: 2000, height: 1000),
            backingScaleFactor: 2,
            visibleSize: CGSize(width: 1400, height: 900),
            chromeHeight: 110,
            maxViewportFraction: 0.8
        )

        // 2000×1000 px @2x → 1000×500 pt, fits at 1.0 within 1120×610 budget.
        #expect(size.width == 1000)
        #expect(size.height == 610)
    }

    @Test("Treats 1x captures as already being in points")
    func nonRetinaPixelsStayInPoints() {
        let size = AnnotationEditorWindowGeometry.contentSize(
            imagePixelSize: CGSize(width: 800, height: 400),
            backingScaleFactor: 1,
            visibleSize: CGSize(width: 1400, height: 900),
            chromeHeight: 110,
            maxViewportFraction: 0.8
        )

        #expect(size.width == 800)
        #expect(size.height == 510)
    }

    @Test("Downscales wide captures to the viewport width budget")
    func wideCaptureIsWidthConstrained() {
        let size = AnnotationEditorWindowGeometry.contentSize(
            imagePixelSize: CGSize(width: 4000, height: 1000),
            backingScaleFactor: 2,
            visibleSize: CGSize(width: 1000, height: 800),
            chromeHeight: 100,
            maxViewportFraction: 0.8
        )

        // 2000×500 pt → scale by 800/2000 = 0.4 → 800×200 + chrome 100.
        #expect(size.width == 800)
        #expect(size.height == 300)
    }

    @Test("Downscales tall captures to the viewport height budget")
    func tallCaptureIsHeightConstrained() {
        let size = AnnotationEditorWindowGeometry.contentSize(
            imagePixelSize: CGSize(width: 1000, height: 4000),
            backingScaleFactor: 2,
            visibleSize: CGSize(width: 1000, height: 800),
            chromeHeight: 100,
            maxViewportFraction: 0.8
        )

        // 500×2000 pt → height budget 540 → scale 540/2000 = 0.27 → 135×540 + 100.
        #expect(abs(size.width - 135) < 0.001)
        #expect(abs(size.height - 640) < 0.001)
    }

    @Test("Grows to the toolbar's natural width when the image is smaller")
    func fittingWins() {
        let size = AnnotationEditorWindowGeometry.resolvedContentSize(
            preferred: CGSize(width: 300, height: 250),
            fitting: CGSize(width: 1234, height: 67),
            visibleSize: CGSize(width: 1920, height: 1050)
        )

        #expect(size.width == 1234)
        #expect(size.height == 250)
    }

    @Test("Keeps the image size when it already clears the toolbar")
    func preferredWins() {
        let size = AnnotationEditorWindowGeometry.resolvedContentSize(
            preferred: CGSize(width: 1500, height: 800),
            fitting: CGSize(width: 1234, height: 67),
            visibleSize: CGSize(width: 1920, height: 1050)
        )

        #expect(size.width == 1500)
        #expect(size.height == 800)
    }

    @Test("Never exceeds the visible display")
    func visibleSizeCaps() {
        let size = AnnotationEditorWindowGeometry.resolvedContentSize(
            preferred: CGSize(width: 4000, height: 3000),
            fitting: CGSize(width: 1234, height: 67),
            visibleSize: CGSize(width: 1920, height: 1050)
        )

        #expect(size.width == 1920)
        #expect(size.height == 1050)
    }

    @Test("Caps a toolbar wider than the display instead of overflowing it")
    func displayBeatsAnOversizedToolbar() {
        let size = AnnotationEditorWindowGeometry.resolvedContentSize(
            preferred: CGSize(width: 900, height: 500),
            fitting: CGSize(width: 1234, height: 67),
            visibleSize: CGSize(width: 1100, height: 700)
        )

        // The tool row scrolls, so 1234 is only a preference — the window has
        // to stay on the display and can still be centered there.
        #expect(size.width == 1100)
        #expect(size.height == 500)
    }

    @Test("Falls back to the toolbar size when the image budget degenerates to zero")
    func degenerateImageBudgetUsesFittingSize() {
        let size = AnnotationEditorWindowGeometry.resolvedContentSize(
            preferred: .zero,
            fitting: CGSize(width: 1234, height: 67),
            visibleSize: CGSize(width: 1920, height: 1050)
        )

        #expect(size.width == 1234)
        #expect(size.height == 67)
    }

    @Test("Centers a frame inside the visible display rect")
    func centersFrameInVisibleRect() {
        let frame = AnnotationEditorWindowGeometry.centeredFrame(
            size: CGSize(width: 400, height: 300),
            in: CGRect(x: 100, y: 50, width: 1200, height: 800)
        )

        #expect(frame == CGRect(x: 500, y: 300, width: 400, height: 300))
    }

    @Test("Pins a frame wider than the display to the visible origin")
    func oversizedFrameIsPinnedOnscreen() {
        let frame = AnnotationEditorWindowGeometry.centeredFrame(
            size: CGSize(width: 1349, height: 538),
            in: CGRect(x: 0, y: 62, width: 1024, height: 681)
        )

        // Centering would put it at x = -162.5, hanging off both edges; the
        // toolbar's left-hand tools matter more than symmetry here.
        #expect(frame.origin.x == 0)
        #expect(frame.origin.y == 133.5)
        #expect(frame.width == 1349)
    }

    @Test("Rejects invalid geometry")
    func invalidGeometry() {
        #expect(
            AnnotationEditorWindowGeometry.contentSize(
                imagePixelSize: .zero,
                backingScaleFactor: 2,
                visibleSize: CGSize(width: 1000, height: 800),
                chromeHeight: 110
            ) == .zero
        )
        #expect(
            AnnotationEditorWindowGeometry.centeredFrame(
                size: CGSize(width: 100, height: 100),
                in: .zero
            ) == .zero
        )
    }

    @Test("Computes Retina initial fit zoom scale below 1.0 to avoid 2x flash")
    func fitZoomScaleForRetinaImage() {
        let scale = AnnotationEditorWindowGeometry.fitZoomScale(
            contentPixelSize: CGSize(width: 2000, height: 1000),
            availableViewportSize: CGSize(width: 1000, height: 500),
            viewportPadding: 20
        )

        // scaleX = 980 / 2000 = 0.49, scaleY = 480 / 1000 = 0.48
        #expect(abs(scale - 0.48) < 0.0001)
    }

    @Test("Caps fit zoom scale at 1.0 and floors at minScale")
    func fitZoomScaleClampsBounds() {
        let smallImageScale = AnnotationEditorWindowGeometry.fitZoomScale(
            contentPixelSize: CGSize(width: 200, height: 100),
            availableViewportSize: CGSize(width: 800, height: 600)
        )
        #expect(smallImageScale == 1.0)

        let hugeImageScale = AnnotationEditorWindowGeometry.fitZoomScale(
            contentPixelSize: CGSize(width: 20000, height: 20000),
            availableViewportSize: CGSize(width: 500, height: 500),
            minScale: 0.1
        )
        #expect(hugeImageScale == 0.1)
    }
}
