import Testing
@testable import EditorKit

@Suite("NormalizedRect zoom mapping")
struct NormalizedRectZoomTests {
    private let rect = NormalizedRect(x: 0.6, y: 0.2, width: 0.2, height: 0.1)

    private func expectEqual(_ a: NormalizedRect, _ b: NormalizedRect, sourceLocation: SourceLocation = #_sourceLocation) {
        for (x, y) in [(a.x, b.x), (a.y, b.y), (a.width, b.width), (a.height, b.height)] {
            #expect(abs(x - y) < 1e-12, "\(a) != \(b)", sourceLocation: sourceLocation)
        }
    }

    @Test("Nothing moves without zoom")
    func identity() {
        expectEqual(rect.transformed(by: .identity), rect)
        expectEqual(rect.untransformed(by: .identity), rect)
    }

    @Test("Doubled around the focus, which moves to the centre")
    func doubled() {
        let zoom = FrameTransform(scale: 2, translateX: 0.7, translateY: 0.25)
        expectEqual(rect.transformed(by: zoom), NormalizedRect(x: 0.3, y: 0.4, width: 0.4, height: 0.2))
    }

    @Test("The inverse restores the rect, also when it lies outside the zoomed frame", arguments: [
        FrameTransform(scale: 1, translateX: 0.5, translateY: 0.5),
        FrameTransform(scale: 2, translateX: 0.25, translateY: 0.75),
        FrameTransform(scale: 2.5, translateX: 0.7, translateY: 0.25),
    ])
    func roundTrip(zoom: FrameTransform) {
        expectEqual(rect.transformed(by: zoom).untransformed(by: zoom), rect)
        expectEqual(rect.untransformed(by: zoom).transformed(by: zoom), rect)
    }

    @Test("A movement in the zoomed frame is that much smaller in the source")
    func movement() {
        let zoom = FrameTransform(scale: 2.5, translateX: 0.7, translateY: 0.25)
        var moved = rect.transformed(by: zoom)
        moved.x += 0.1
        moved.y -= 0.05
        expectEqual(moved.untransformed(by: zoom), NormalizedRect(x: 0.64, y: 0.18, width: 0.2, height: 0.1))
    }
}
