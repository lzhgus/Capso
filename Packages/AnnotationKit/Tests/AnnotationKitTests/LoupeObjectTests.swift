import CoreGraphics
import Testing
@testable import AnnotationKit

@Suite("Loupe object")
struct LoupeObjectTests {
    private struct Pixel: Equatable { var r, g, b, a: UInt8 }

    private let white = CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [1, 1, 1, 1])!
    private let red = CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [1, 0, 0, 1])!
    private let green = CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [0, 1, 0, 1])!

    /// An image with filled rects given in top-left coordinates.
    private func image(_ width: Int, _ height: Int, _ rects: [(CGRect, CGColor)]) throws -> CGImage {
        let ctx = try #require(context(width, height))
        ctx.setFillColor(white)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (rect, color) in rects {
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height))
        }
        return try #require(ctx.makeImage())
    }

    private func context(_ width: Int, _ height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// Rows from the top.
    private func pixels(_ image: CGImage) throws -> [[Pixel]] {
        let ctx = try #require(context(image.width, image.height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        return (0..<image.height).map { y in
            (0..<image.width).map { x in
                let i = (y * image.width + x) * 4
                return Pixel(r: bytes[i], g: bytes[i + 1], b: bytes[i + 2], a: bytes[i + 3])
            }
        }
    }

    private func render(_ source: CGImage, _ objects: [any AnnotationObject], expands: Bool = false) throws -> [[Pixel]] {
        try pixels(#require(AnnotationRenderer.render(sourceImage: source, objects: objects, expandsCanvas: expands)))
    }

    private func isReddish(_ pixel: Pixel) -> Bool { Int(pixel.r) > Int(pixel.g) + 8 }

    private func loupe(_ x: CGFloat, _ y: CGFloat, radius: CGFloat = 60, magnification: CGFloat = 2) -> LoupeObject {
        LoupeObject(center: CGPoint(x: x, y: y), radius: radius, magnification: magnification,
                    style: StrokeStyle(color: .blue, lineWidth: 3))
    }

    // MARK: - Model

    @Test("Radius and magnification stay within their limits")
    func limits() {
        let object = loupe(0, 0, radius: 1, magnification: 9)
        #expect(object.radius == 24)
        #expect(object.magnification == 4)
        object.radius = -5
        object.magnification = 0
        #expect(object.radius == 24)
        #expect(object.magnification == 1.5)
        #expect(LoupeObject(center: .zero, radius: 50).magnification == 2)
    }

    @Test("Bounds hold the circle and half its border")
    func bounds() {
        #expect(loupe(100, 80).bounds == CGRect(x: 38.5, y: 18.5, width: 123, height: 123))
    }

    @Test("Hit testing follows the circle, not its bounding box")
    func hitTest() {
        let object = loupe(100, 100)
        #expect(object.hitTest(point: CGPoint(x: 100, y: 100), threshold: 0))
        #expect(object.hitTest(point: CGPoint(x: 165, y: 100), threshold: 5))
        #expect(!object.hitTest(point: CGPoint(x: 166, y: 100), threshold: 5))
        #expect(!object.hitTest(point: CGPoint(x: 150, y: 150), threshold: 5))
    }

    @Test("A copy keeps every property and is independent")
    func copyAndMove() throws {
        let original = loupe(100, 80, radius: 45, magnification: 3)
        let copy = try #require(original.copy() as? LoupeObject)
        copy.move(by: CGSize(width: 10, height: -20))
        #expect(copy.id != original.id)
        #expect(copy.center == CGPoint(x: 110, y: 60))
        #expect(original.center == CGPoint(x: 100, y: 80))
        #expect(copy.radius == 45)
        #expect(copy.magnification == 3)
        #expect(copy.style.color == .blue)
        #expect(copy.style.lineWidth == 3)
    }

    @Test("M picks the loupe, and Shift doesn't constrain it")
    func tool() {
        #expect(AnnotationToolShortcut.tool(for: "m") == .loupe)
        #expect(AnnotationToolShortcut.displayKey(for: .loupe) == "M")
        #expect(AnnotationDragConstraint.kind(for: .loupe) == .none)
    }

    // MARK: - Sampling

    @Test("Content grows around the center by the magnification", arguments: LoupeObject.magnifications)
    func magnifiesAroundTheCenter(magnification: CGFloat) throws {
        let source = try image(200, 200, [(CGRect(x: 94, y: 96, width: 12, height: 8), red)])
        let rows = try render(source, [loupe(100, 100, magnification: magnification)])
        let red = Pixel(r: 255, g: 0, b: 0, a: 255)
        let halfWidth = Int(6 * magnification), halfHeight = Int(4 * magnification)
        for (x, y) in [(100 - halfWidth + 2, 100), (99 + halfWidth - 2, 100), (100, 100 - halfHeight + 2), (100, 99 + halfHeight - 2)] {
            #expect(rows[y][x] == red, "\(x), \(y)")
        }
        for (x, y) in [(100 - halfWidth - 3, 100), (99 + halfWidth + 3, 100), (100, 100 - halfHeight - 3), (100, 99 + halfHeight + 3)] {
            #expect(!isReddish(rows[y][x]), "\(x), \(y)")
        }
    }

    @Test("Enlarged content is neither upside down nor mirrored")
    func orientation() throws {
        let source = try image(200, 200, [
            (CGRect(x: 90, y: 85, width: 20, height: 10), red),
            (CGRect(x: 80, y: 95, width: 10, height: 10), green),
        ])
        let rows = try render(source, [loupe(100, 100)])
        #expect(rows[80][100] == Pixel(r: 255, g: 0, b: 0, a: 255))
        #expect(rows[120][100] == Pixel(r: 255, g: 255, b: 255, a: 255))
        #expect(rows[100][70] == Pixel(r: 0, g: 255, b: 0, a: 255))
        #expect(rows[100][130] == Pixel(r: 255, g: 255, b: 255, a: 255))
    }

    @Test("At the image edge content keeps its scale and the rest of the glass is dark", arguments: [false, true])
    func edges(expands: Bool) throws {
        let source = try image(200, 200, [(CGRect(x: 10, y: 10, width: 10, height: 10), red)])
        // The top-left corner of the image lands 10 px up and left of the center.
        let object = loupe(5, 5)
        let rows = try render(source, [object], expands: expands)
        let origin = expands ? AnnotationRenderer.canvasRect(
            imageSize: CGSize(width: 200, height: 200), objects: [object]
        ).origin : .zero
        func pixel(_ x: Int, _ y: Int) -> Pixel { rows[y - Int(origin.y)][x - Int(origin.x)] }

        // The red square spans 10..<20, so it is drawn at 15..<35.
        #expect(pixel(17, 17) == Pixel(r: 255, g: 0, b: 0, a: 255))
        #expect(pixel(32, 32) == Pixel(r: 255, g: 0, b: 0, a: 255))
        #expect(!isReddish(pixel(12, 25)))
        #expect(!isReddish(pixel(38, 25)))
        if expands {
            let glass = pixel(-20, -20)
            #expect(glass.a == 255)
            #expect(glass.r < 60 && glass.g < 60 && glass.b < 60)
        }
    }

    @Test("The ring uses the style, and pixels away from the loupe don't change")
    func ring() throws {
        let rows = try render(image(300, 300, []), [loupe(150, 150)])
        let ring = rows[150][90]
        #expect(ring.b > 200 && ring.r < 40)
        #expect(rows[150][60] == Pixel(r: 255, g: 255, b: 255, a: 255))
    }

    // MARK: - Privacy

    /// Compares with a loupe over an image that never contained the secret in the first place.
    @Test("Redacted content never shows up in a loupe, whatever the order", arguments: RedactionMode.allCases, [false, true])
    func redactionsStayHidden(mode: RedactionMode, redactedFirst: Bool) throws {
        let secret = CGRect(x: 126, y: 126, width: 48, height: 48)
        let source = try image(300, 300, stride(from: secret.minX, to: secret.maxX, by: 4).map {
            (CGRect(x: $0, y: secret.minY, width: 2, height: secret.height), red)
        })
        let redaction = PixelateObject(rect: secret, blockSize: 12, mode: mode)
        redaction.style = StrokeStyle(color: .black)
        let redacted = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
        let redactedRows = try pixels(redacted)

        for magnification in LoupeObject.magnifications {
            for x in [CGFloat(125), 150, 180] {
                let object = loupe(x, 150, radius: 70, magnification: magnification)
                var expected = try render(redacted, [object])
                if !redactedFirst {
                    // The later redaction also covers the loupe itself.
                    for y in 126..<174 { expected[y].replaceSubrange(126..<174, with: redactedRows[y][126..<174]) }
                }
                func difference(_ rows: [[Pixel]]) -> Int {
                    zip(rows.joined(), expected.joined()).map {
                        max(abs(Int($0.r) - Int($1.r)), abs(Int($0.g) - Int($1.g)), abs(Int($0.b) - Int($1.b)))
                    }.max() ?? 0
                }
                // Proves that a leak would be noticed.
                #expect(try difference(render(source, [object])) > 100)
                let leak = try difference(render(source, redactedFirst ? [redaction, object] : [object, redaction]))
                #expect(leak <= 1, "\(mode) \(magnification) \(x)")
            }
        }
    }

    @Test("A shape covering content keeps it covered in a loupe above")
    func filledShapesStayOpaque() throws {
        let secret = CGRect(x: 130, y: 130, width: 40, height: 40)
        let cover = RectangleObject(rect: secret.insetBy(dx: -2, dy: -2), style: StrokeStyle(color: .black, filled: true))
        let rows = try render(image(300, 300, [(secret, red)]), [cover, loupe(150, 150)])
        #expect(!rows.joined().contains(where: isReddish))
    }

    @Test("A moved, resized or restyled redaction is applied again")
    func redactionCacheFollowsChanges() throws {
        let source = try image(300, 300, [(CGRect(x: 140, y: 140, width: 20, height: 20), red)])
        let redaction = PixelateObject(rect: CGRect(x: 0, y: 0, width: 60, height: 60), blockSize: 12)
        let objects: [any AnnotationObject] = [redaction, loupe(150, 150)]
        let before = try render(source, objects)
        #expect(before[150][150] == Pixel(r: 255, g: 0, b: 0, a: 255))

        redaction.rect = CGRect(x: 90, y: 90, width: 120, height: 120)
        let pixelated = try render(source, objects)
        #expect(pixelated != before)
        redaction.mode = .blur
        let blurred = try render(source, objects)
        #expect(blurred != pixelated)
        redaction.blockSize = 40
        let fresh: [any AnnotationObject] = objects.map { $0.copy() }
        #expect(try render(source, objects) == render(source, fresh))
        // Another image, e.g. after the selection moved.
        #expect(try render(image(300, 300, []), objects) == render(image(300, 300, []), fresh))
    }
}
