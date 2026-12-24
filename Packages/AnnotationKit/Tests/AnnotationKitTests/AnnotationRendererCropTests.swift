import CapsoTestSupport
import Testing
import CoreGraphics
@testable import AnnotationKit

@Suite("AnnotationRenderer crop")
struct AnnotationRendererCropTests {
    /// 10×10 image whose top half is red and bottom half is blue.
    private func makeSplitImage() throws -> CGImage {
        let ctx = try makeBitmapContext(width: 10, height: 10)
        // CGContext origin is bottom-left: rows 0..<5 are the bottom half.
        ctx.setFillColor(TestRGBA.blue.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 10, height: 5))
        ctx.setFillColor(TestRGBA.red.cgColor)
        ctx.fill(CGRect(x: 0, y: 5, width: 10, height: 5))
        return try #require(ctx.makeImage())
    }

    @Test("Crop rect in top-left coordinates keeps the top of the image")
    func cropTopStripKeepsTopPixels() throws {
        let source = try makeSplitImage()
        let output = try #require(AnnotationRenderer.render(
            sourceImage: source,
            objects: [],
            cropRect: CGRect(x: 0, y: 0, width: 10, height: 3)
        ))
        #expect(output.width == 10)
        #expect(output.height == 3)
        let color = sampleCenterRGBA(output)
        #expect(color.r > 200, "expected red (top strip), got \(color)")
        #expect(color.b < 50)
    }

    @Test("Crop rect at the bottom keeps the bottom of the image")
    func cropBottomStripKeepsBottomPixels() throws {
        let source = try makeSplitImage()
        let output = try #require(AnnotationRenderer.render(
            sourceImage: source,
            objects: [],
            cropRect: CGRect(x: 0, y: 7, width: 10, height: 3)
        ))
        #expect(output.height == 3)
        let color = sampleCenterRGBA(output)
        #expect(color.b > 200, "expected blue (bottom strip), got \(color)")
        #expect(color.r < 50)
    }

    @Test("Crop rect is clipped to the image bounds")
    func cropIsClippedToImage() throws {
        let source = try makeSplitImage()
        let output = try #require(AnnotationRenderer.render(
            sourceImage: source,
            objects: [],
            cropRect: CGRect(x: 6, y: -4, width: 20, height: 8)
        ))
        #expect(output.width == 4)
        #expect(output.height == 4)
    }

    @Test("Fractional crop rects round to the nearest pixel")
    func fractionalCropRounds() throws {
        let output = try #require(AnnotationRenderer.render(
            sourceImage: try makeSplitImage(),
            objects: [],
            cropRect: CGRect(x: 1.4, y: 0.6, width: 5.2, height: 3.8)
        ))
        #expect(output.width == 6)
        #expect(output.height == 3)
    }
}
