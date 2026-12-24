import CapsoTestSupport
import Testing
import CoreGraphics
@testable import AnnotationKit

@Suite("Spotlight")
struct SpotlightObjectTests {
    private let size = 200

    /// A plain white image rendered with `objects`; returns the red channel of the pixel at (x, y), top-left origin.
    private func brightness(_ objects: [any AnnotationObject]) throws -> (Int, Int) -> UInt8 {
        let white = try makeSolidImage(width: size, height: size, rgba: .white)
        let output = try #require(AnnotationRenderer.render(sourceImage: white, objects: objects))
        return { x, y in samplePixel(output, x: x, y: y).r }
    }

    @Test("Inside the spotlight stays bright, outside is dimmed")
    func dimsOutside() throws {
        let pixel = try brightness([SpotlightObject(rect: CGRect(x: 50, y: 50, width: 60, height: 60))])
        #expect(pixel(80, 80) == 255)
        #expect(abs(Int(pixel(10, 10)) - Int(255 * (1 - SpotlightObject.dimOpacity))) <= 2)
    }

    @Test("Several spotlights share one shade, and overlaps stay bright")
    func sharedShade() throws {
        let pixel = try brightness([
            SpotlightObject(rect: CGRect(x: 20, y: 20, width: 80, height: 80)),
            SpotlightObject(rect: CGRect(x: 60, y: 60, width: 80, height: 80)),
        ])
        #expect(pixel(40, 40) == 255)
        #expect(pixel(120, 120) == 255)
        #expect(pixel(80, 80) == 255)
        #expect(abs(Int(pixel(180, 10)) - Int(255 * (1 - SpotlightObject.dimOpacity))) <= 2)
    }

    @Test("Without spotlights nothing is dimmed")
    func noSpotlight() throws {
        #expect(try brightness([])(10, 10) == 255)
    }

    @Test("G picks the spotlight tool")
    func shortcut() {
        #expect(AnnotationToolShortcut.tool(for: "g") == .spotlight)
    }

    @Test("Clipped dirty-rect renderDim matches full-canvas render pixel-for-pixel for disjoint and overlapping holes")
    func clippedRenderDimMatchesFullCanvasPixelForPixel() throws {
        let canvas = CGRect(x: 0, y: 0, width: size, height: size)
        let scenarios: [[any AnnotationObject]] = [
            // Disjoint holes
            [
                SpotlightObject(rect: CGRect(x: 20, y: 20, width: 60, height: 60)),
                SpotlightObject(rect: CGRect(x: 120, y: 110, width: 55, height: 65)),
            ],
            // Overlapping holes (requires transparency layer + .clear)
            [
                SpotlightObject(rect: CGRect(x: 25, y: 25, width: 90, height: 90)),
                SpotlightObject(rect: CGRect(x: 75, y: 65, width: 90, height: 90)),
            ],
            // Mixed: two overlapping + one disjoint
            [
                SpotlightObject(rect: CGRect(x: 15, y: 15, width: 70, height: 70)),
                SpotlightObject(rect: CGRect(x: 50, y: 45, width: 70, height: 70)),
                SpotlightObject(rect: CGRect(x: 140, y: 140, width: 45, height: 45)),
            ],
        ]

        let tiles: [CGRect] = [
            CGRect(x: 0, y: 0, width: 100, height: 100),
            CGRect(x: 100, y: 0, width: 100, height: 100),
            CGRect(x: 0, y: 100, width: 100, height: 100),
            CGRect(x: 100, y: 100, width: 100, height: 100),
        ]

        for objects in scenarios {
            // Render full canvas in one pass (flipped top-left origin, matching AnnotationRenderer).
            let fullCtx = try makeFlippedWhiteCanvas(width: size, height: size)
            SpotlightObject.renderDim(for: objects, canvas: canvas, in: fullCtx)

            // Render in 4 separate clipped tiles.
            let tiledCtx = try makeFlippedWhiteCanvas(width: size, height: size)
            for tile in tiles {
                tiledCtx.saveGState()
                tiledCtx.clip(to: tile)
                SpotlightObject.renderDim(for: objects, canvas: canvas, in: tiledCtx)
                tiledCtx.restoreGState()
            }

            let maxDiff = maxChannelDifference(try #require(fullCtx.makeImage()), try #require(tiledCtx.makeImage()))
            #expect(maxDiff <= 1, "Clipped Spotlight renderDim diverged from full render by \(maxDiff)")
        }
    }
}
