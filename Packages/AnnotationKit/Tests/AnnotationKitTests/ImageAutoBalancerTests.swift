import Testing
import CoreGraphics
@testable import AnnotationKit

@Suite("ImageAutoBalancer")
struct ImageAutoBalancerTests {
    private static let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
    private static let blue = CGColor(red: 0.1, green: 0.2, blue: 0.8, alpha: 1)

    private func context(_ width: Int, _ height: Int) throws -> CGContext {
        try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
    }

    /// A 100×80 blue block with white borders of the given widths.
    private func makeImage(top: Int, bottom: Int, left: Int, right: Int) throws -> CGImage {
        let width = left + 100 + right
        let height = top + 80 + bottom
        let ctx = try context(width, height)
        ctx.setFillColor(Self.white)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(Self.blue)
        ctx.fill(CGRect(x: left, y: bottom, width: 100, height: 80))
        return try #require(ctx.makeImage())
    }

    @Test("Uneven borders on all sides trim to the narrowest one")
    func unevenBorders() throws {
        let image = try makeImage(top: 60, bottom: 20, left: 40, right: 10)
        let rect = try #require(ImageAutoBalancer.balancedCropRect(in: image))
        #expect(rect == CGRect(x: 30, y: 50, width: 120, height: 100))

        let cropped = try #require(image.cropping(to: rect))
        #expect(cropped.width == 120)
        #expect(cropped.height == 100)
        #expect(ImageAutoBalancer.balancedCropRect(in: cropped) == nil)
    }

    @Test("Borders on two sides are removed when the content touches the others")
    func twoSidedBorders() throws {
        // The bottom-right corner must match the border color, so give the content a white notch there.
        let ctx = try context(130, 130)
        ctx.setFillColor(Self.white)
        ctx.fill(CGRect(x: 0, y: 0, width: 130, height: 130))
        ctx.setFillColor(Self.blue)
        ctx.fill(CGRect(x: 30, y: 0, width: 100, height: 80))
        ctx.setFillColor(Self.white)
        for corner in [CGPoint(x: 120, y: 0), CGPoint(x: 120, y: 70), CGPoint(x: 30, y: 0)] {
            ctx.fill(CGRect(origin: corner, size: CGSize(width: 10, height: 10)))
        }
        let image = try #require(ctx.makeImage())
        #expect(ImageAutoBalancer.balancedCropRect(in: image) == CGRect(x: 30, y: 50, width: 100, height: 80))
    }

    @Test("Even borders need no crop")
    func evenBorders() throws {
        #expect(ImageAutoBalancer.balancedCropRect(in: try makeImage(top: 20, bottom: 20, left: 20, right: 20)) == nil)
    }

    @Test("A border on one side only is left alone")
    func singleBorder() throws {
        let ctx = try context(100, 140)
        ctx.setFillColor(Self.white)
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 140))
        ctx.setFillColor(Self.blue)
        ctx.fill(CGRect(x: 0, y: 50, width: 100, height: 80))
        ctx.fill(CGRect(x: 10, y: 130, width: 80, height: 10))
        #expect(ImageAutoBalancer.balancedCropRect(in: try #require(ctx.makeImage())) == nil)
    }

    @Test("Corners of different colors mean there is no flat border")
    func mismatchedCorners() throws {
        let ctx = try context(200, 200)
        let gradient = try #require(CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [Self.white, Self.blue] as CFArray, locations: nil
        ))
        ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 200, y: 200), options: [])
        #expect(ImageAutoBalancer.balancedCropRect(in: try #require(ctx.makeImage())) == nil)
    }

    @Test("Solid and tiny images are left alone")
    func degenerateImages() throws {
        for size in [200, 39, 1] {
            let ctx = try context(size, size)
            ctx.setFillColor(Self.white)
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            #expect(ImageAutoBalancer.balancedCropRect(in: try #require(ctx.makeImage())) == nil)
        }
    }

    @Test("The crop grows to keep annotations, but not past the limit")
    func annotationsStayVisible() {
        let limit = CGRect(x: 0, y: 0, width: 300, height: 300)
        let crop = CGRect(x: 100, y: 100, width: 100, height: 100)

        let inside = RectangleObject(rect: CGRect(x: 120, y: 120, width: 20, height: 20))
        #expect(ImageAutoBalancer.expand(crop, toInclude: [inside], within: limit) == crop)

        let inBorder = RectangleObject(rect: CGRect(x: 2, y: 140, width: 20, height: 20))
        #expect(ImageAutoBalancer.expand(crop, toInclude: [inBorder], within: limit)
            == CGRect(x: 0, y: 100, width: 200, height: 100))

        let outsideLimit = RectangleObject(rect: CGRect(x: 400, y: 400, width: 20, height: 20))
        #expect(ImageAutoBalancer.expand(crop, toInclude: [outsideLimit], within: limit) == crop)
    }

    @Test("A stroke overhanging the crop edge is kept")
    func strokeOverhangStaysVisible() {
        let crop = CGRect(x: 100, y: 100, width: 100, height: 100)
        let flush = RectangleObject(rect: crop, style: StrokeStyle(lineWidth: 10))
        let grown = ImageAutoBalancer.expand(crop, toInclude: [flush], within: CGRect(x: 0, y: 0, width: 300, height: 300))
        #expect(grown.contains(crop.insetBy(dx: -5, dy: -5)))
    }
}
