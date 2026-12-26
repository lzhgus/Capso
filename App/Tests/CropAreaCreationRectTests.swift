import AnnotationKit
import AppKit
import CoreGraphics
import XCTest
@testable import Capso

@MainActor
final class CropAreaCreationRectTests: XCTestCase {
    private let bounds = CGSize(width: 1000, height: 800)

    func testRotatedRedactionMapsBackToActualSourcePixels() throws {
        let size = CGSize(width: 13, height: 9)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 13, height: 9, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 1, y: 2, width: 3, height: 2))
        let source = try XCTUnwrap(context.makeImage())
        let rotated = try XCTUnwrap(ImageTransforms.rotate90CCW(source))

        func opaqueBounds(_ image: CGImage) throws -> CGRect {
            let bitmap = NSBitmapImageRep(cgImage: image)
            var bounds = CGRect.null
            for y in 0..<image.height {
                for x in 0..<image.width where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                    bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            XCTAssertFalse(bounds.isNull)
            return bounds
        }

        let mask = PixelateObject(rect: try opaqueBounds(rotated))
        let export = try XCTUnwrap(AnnotationRenderer.export(
            sourceImage: rotated, objects: [mask],
            sourceTransform: CropEditorView.rotatedSourceTransform(.identity, in: size),
            includeAnnotations: true
        ))
        XCTAssertEqual(export.snapshot?.hiddenRegions, [try opaqueBounds(source)])
    }

    func testDragDownRightProducesRectFromStart() {
        let rect = CropAreaNSView.creationRect(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 110, y: 70), aspectRatio: nil, in: bounds)
        XCTAssertEqual(rect, CGRect(x: 10, y: 20, width: 100, height: 50))
    }

    func testDragUpLeftIsNormalised() {
        let rect = CropAreaNSView.creationRect(from: CGPoint(x: 110, y: 70), to: CGPoint(x: 10, y: 20), aspectRatio: nil, in: bounds)
        XCTAssertEqual(rect, CGRect(x: 10, y: 20, width: 100, height: 50))
    }

    func testAspectRatioDerivesHeightFromWidthAndKeepsDirection() {
        let down = CropAreaNSView.creationRect(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 200, y: 5), aspectRatio: 2, in: bounds)
        XCTAssertEqual(down, CGRect(x: 0, y: 0, width: 200, height: 100))

        let up = CropAreaNSView.creationRect(from: CGPoint(x: 0, y: 300), to: CGPoint(x: 200, y: 295), aspectRatio: 2, in: bounds)
        XCTAssertEqual(up, CGRect(x: 0, y: 200, width: 200, height: 100))
    }

    func testAspectRatioSurvivesTheImageEdge() {
        let rect = CropAreaNSView.creationRect(from: CGPoint(x: 100, y: 700), to: CGPoint(x: 400, y: 750), aspectRatio: 1, in: bounds)
        XCTAssertEqual(rect, CGRect(x: 100, y: 700, width: 100, height: 100))
    }

    func testDragPastTheEdgeStopsAtTheImage() {
        let rect = CropAreaNSView.creationRect(from: CGPoint(x: 900, y: 700), to: CGPoint(x: 1200, y: 900), aspectRatio: nil, in: bounds)
        XCTAssertEqual(rect, CGRect(x: 900, y: 700, width: 100, height: 100))
    }
}
