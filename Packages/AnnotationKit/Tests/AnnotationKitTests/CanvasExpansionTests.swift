import CapsoTestSupport
import Testing
import CoreGraphics
@testable import AnnotationKit

@Suite("Canvas expansion")
struct CanvasExpansionTests {
    private let outside = RectangleObject(rect: CGRect(x: -40, y: 20, width: 30, height: 30))

    @Test("Annotations inside the image leave the canvas alone")
    func insideKeepsImageRect() {
        let inside = RectangleObject(rect: CGRect(x: 10, y: 10, width: 20, height: 20))
        #expect(AnnotationRenderer.canvasRect(imageSize: CGSize(width: 100, height: 100), objects: [inside])
            == CGRect(x: 0, y: 0, width: 100, height: 100))
    }

    @Test("An annotation past the left edge grows the canvas to hold it plus a margin")
    func outsideGrowsCanvas() {
        let rect = AnnotationRenderer.canvasRect(imageSize: CGSize(width: 100, height: 100), objects: [outside])
        #expect(rect == CGRect(x: -52, y: 0, width: 152, height: 100))
    }

    @Test("Expanded output is bigger, transparent outside the image, and keeps the image in place")
    func rendersExpanded() throws {
        let source = try makeSolidImage(width: 100, height: 100, rgba: .red)
        let output = try #require(AnnotationRenderer.render(sourceImage: source, objects: [outside], expandsCanvas: true))
        #expect(output.width == 152 && output.height == 100)
        #expect(samplePixel(output, x: 2, y: 2).a == 0)
        let first = samplePixel(output, x: 52, y: 80)
        #expect(first.r > 240 && first.b < 20 && first.a == 255)
        #expect(samplePixel(output, x: 51, y: 80).a == 0)
        #expect(samplePixel(output, x: 52 - 40, y: 35).a == 255)
    }

    @Test("A fractional edge still puts the image on whole pixels")
    func fractionalEdge() throws {
        let source = try makeSolidImage(width: 100, height: 100, rgba: .red)
        let object = RectangleObject(rect: CGRect(x: -40.4, y: 20, width: 30, height: 30))
        let output = try #require(AnnotationRenderer.render(sourceImage: source, objects: [object], expandsCanvas: true))
        #expect(output.width == 153)
        #expect(samplePixel(output, x: 52, y: 80).a == 0)
        #expect(samplePixel(output, x: 53, y: 80).a == 255)
        #expect(samplePixel(output, x: 152, y: 80).a == 255)
    }

    @Test("Growing to the left never adds a column on the right")
    func noRoundingSliver() {
        for x in stride(from: -400.0, to: -20.0, by: 0.1) {
            let object = RectangleObject(rect: CGRect(x: x, y: 20, width: 10, height: 10))
            let rect = AnnotationRenderer.canvasRect(imageSize: CGSize(width: 800, height: 500), objects: [object])
            #expect(rect.maxX == 800, "x = \(x)")
        }
    }

    @Test("Without expansion, or with a crop, output stays the image size")
    func noExpansionByDefault() throws {
        let source = try makeSolidImage(width: 100, height: 100, rgba: .red)
        let plain = try #require(AnnotationRenderer.render(sourceImage: source, objects: [outside]))
        #expect(plain.width == 100)
        let cropped = try #require(AnnotationRenderer.render(
            sourceImage: source, objects: [outside],
            cropRect: CGRect(x: 10, y: 10, width: 50, height: 50), expandsCanvas: true))
        #expect(cropped.width == 50)
    }
}
