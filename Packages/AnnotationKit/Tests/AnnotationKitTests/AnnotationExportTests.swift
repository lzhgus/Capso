import CoreGraphics
import Foundation
import Testing
import SharedKit
@testable import AnnotationKit

@Suite struct AnnotationExportTests {
    private func image() throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try #require(context.makeImage())
    }

    @Test func expandedCanvasAndImmutableSnapshot() throws {
        let arrow = ArrowObject(start: CGPoint(x: -20, y: -15), end: CGPoint(x: 70, y: 60))
        let counter = CounterObject(center: CGPoint(x: 100, y: 70), number: 3)
        let source = try image()
        let export = try #require(AnnotationRenderer.export(
            sourceImage: source, objects: [arrow, counter], expandsCanvas: true,
            includeAnnotations: true, finish: { _ in source }
        ))
        let snapshot = try #require(export.snapshot)
        let origin = snapshot.canvasOffset
        #expect(origin.x > 20 && origin.y > 15)
        #expect(snapshot.annotatedImage.width == 200 + Int(origin.x))
        #expect(snapshot.annotatedImage.height == 120 + Int(origin.y))
        #expect(export.renderedImage.width == 200)
        arrow.start = .zero
        #expect(snapshot.annotations[0].start == CGPoint(x: origin.x - 20, y: origin.y - 15))
        #expect(snapshot.annotations[0].end == CGPoint(x: origin.x + 70, y: origin.y + 60))
        #expect(snapshot.annotations[1].number == 3)
    }

    @Test func cropAndRedactionSuppressHiddenText() throws {
        let secret = TextObject(text: "hidden", origin: CGPoint(x: 30, y: 30), fontSize: 10)
        let outside = TextObject(text: "cropped", origin: CGPoint(x: 170, y: 40), fontSize: 10)
        let visible = TextObject(text: "visible", origin: CGPoint(x: 80, y: 30), fontSize: 10)
        let mask = PixelateObject(rect: CGRect(x: 25, y: 20, width: 48, height: 50))
        let source = try image()
        let export = try #require(AnnotationRenderer.export(
            sourceImage: source, objects: [secret, outside, visible, mask],
            cropRect: CGRect(x: 10.2, y: 5.3, width: 140, height: 100),
            expandsCanvas: true, includeAnnotations: true
        )?.snapshot)
        #expect(export.annotatedImage.width == 140)
        #expect(export.canvasOffset == .zero)
        #expect(export.hiddenRegions.count == 5)
        #expect(export.annotations.compactMap(\.text) == ["visible"])
        #expect(export.annotations.last?.bounds == mask.rect.offsetBy(dx: -10, dy: -5))
        #expect(export.annotations.last?.color == nil)
        #expect(export.annotations.last?.kind == .redaction)
        #expect(AnnotationRenderer.export(sourceImage: source, objects: [mask], includeAnnotations: false)?.snapshot == nil)
    }

    @Test func flippedCropTracksOriginalPixels() throws {
        let source = try image()
        let snapshot = try #require(AnnotationRenderer.export(
            sourceImage: source, objects: [], cropRect: CGRect(x: 20, y: 0, width: 180, height: 120),
            sourceTransform: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 200, ty: 0),
            includeAnnotations: true
        )?.snapshot)
        #expect(snapshot.hiddenRegions == [CGRect(x: 180, y: 0, width: 20, height: 120)])
    }
}
