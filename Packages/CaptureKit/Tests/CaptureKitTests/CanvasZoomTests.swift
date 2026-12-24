import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("CanvasZoom")
struct CanvasZoomTests {
    private let tolerance: CGFloat = 1e-6

    private func expectClose(_ a: CGPoint, _ b: CGPoint) {
        #expect(abs(a.x - b.x) < tolerance)
        #expect(abs(a.y - b.y) < tolerance)
    }

    // MARK: - clampScale

    @Test(
        "clampScale clamps to lower/upper bounds and passes in-range values",
        arguments: [
            (CGFloat(5.0), CGFloat(0.1), CGFloat(4.0), CGFloat(4.0)),
            (CGFloat(0.05), CGFloat(0.1), CGFloat(4.0), CGFloat(0.1)),
            (CGFloat(1.3), CGFloat(0.1), CGFloat(4.0), CGFloat(1.3)),
            (CGFloat(0.5), CGFloat(1.0), CGFloat(8.0), CGFloat(1.0)),
            (CGFloat(20.0), CGFloat(1.0), CGFloat(8.0), CGFloat(8.0)),
        ]
    )
    func clampScale(value: CGFloat, min: CGFloat, max: CGFloat, expected: CGFloat) {
        #expect(CanvasZoom.clampScale(value, min: min, max: max) == expected)
    }

    // MARK: - focalOffset (content-origin convention)

    @Test(
        "focalOffset preserves focal point across scale changes and guards zero oldScale",
        arguments: [
            (CGFloat(2), CGFloat(2), CGPoint(x: 100, y: 100), CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 0)),
            (CGFloat(1), CGFloat(2), CGPoint(x: 100, y: 100), CGPoint(x: 0, y: 0), CGPoint(x: -100, y: -100)),
            (CGFloat(2), CGFloat(1), CGPoint(x: 100, y: 100), CGPoint(x: 0, y: 0), CGPoint(x: 50, y: 50)),
            (CGFloat(1), CGFloat(2), CGPoint(x: 50, y: 50), CGPoint(x: 20, y: 10), CGPoint(x: -10, y: -30)),
            (CGFloat(0), CGFloat(2), CGPoint(x: 50, y: 50), CGPoint(x: 7, y: 9), CGPoint(x: 7, y: 9)),
        ]
    )
    func focalOffset(
        oldScale: CGFloat,
        newScale: CGFloat,
        focalPoint: CGPoint,
        currentOffset: CGPoint,
        expected: CGPoint
    ) {
        let result = CanvasZoom.focalOffset(
            oldScale: oldScale,
            newScale: newScale,
            focalPoint: focalPoint,
            currentOffset: currentOffset
        )
        expectClose(result, expected)
    }

    // MARK: - clampOffset

    @Test(
        "clampOffset leaves in-range offsets, clamps overscroll, and centers small content",
        arguments: [
            (CGPoint(x: -50, y: -50), CGSize(width: 400, height: 400), CGSize(width: 200, height: 200), CGPoint(x: -50, y: -50)),
            (CGPoint(x: 300, y: 300), CGSize(width: 400, height: 400), CGSize(width: 200, height: 200), CGPoint(x: 0, y: 0)),
            (CGPoint(x: -300, y: -300), CGSize(width: 400, height: 400), CGSize(width: 200, height: 200), CGPoint(x: -200, y: -200)),
            (CGPoint(x: 999, y: -999), CGSize(width: 100, height: 100), CGSize(width: 200, height: 200), CGPoint(x: 50, y: 50)),
        ]
    )
    func clampOffset(
        offset: CGPoint,
        contentSize: CGSize,
        viewportSize: CGSize,
        expected: CGPoint
    ) {
        let result = CanvasZoom.clampOffset(offset, contentSize: contentSize, viewportSize: viewportSize)
        expectClose(result, expected)
    }
}
