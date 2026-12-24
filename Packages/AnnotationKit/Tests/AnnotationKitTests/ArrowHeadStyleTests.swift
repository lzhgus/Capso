import CapsoTestSupport
import Testing
import CoreGraphics
@testable import AnnotationKit

@Suite("Arrow head styles")
struct ArrowHeadStyleTests {
    private let width = 200, height = 60

    /// Renders an arrow from (20, 30) to (180, 30) and returns the inked pixels' alpha.
    private func render(_ style: ArrowHeadStyle, lineWidth: CGFloat = 6, pattern: StrokePattern = .solid) throws -> [UInt8] {
        let ctx = try makeBitmapContext(width: width, height: height)
        ArrowObject(start: CGPoint(x: 20, y: 30), end: CGPoint(x: 180, y: 30),
                    style: StrokeStyle(color: .black, lineWidth: lineWidth, pattern: pattern, arrowHead: style)).render(in: ctx)
        let bytes = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        return (0..<(width * height)).map { bytes[$0 * 4 + 3] }
    }

    /// Inked pixels in the columns `range`.
    private func ink(_ alpha: [UInt8], columns range: Range<Int>) -> Int {
        (0..<height).reduce(0) { sum, row in sum + range.filter { alpha[row * width + $0] > 128 }.count }
    }

    @Test("A filled head puts more ink near the tip than an open one")
    func filledHead() throws {
        #expect(try ink(render(.filled, lineWidth: 2), columns: 150..<180) > ink(render(.standard, lineWidth: 2), columns: 150..<180) + 25)
    }

    @Test("Double arrows have a head at the tail too")
    func doubleHead() throws {
        #expect(try ink(render(.double, lineWidth: 2), columns: 20..<50) > ink(render(.filled, lineWidth: 2), columns: 20..<50) + 50)
    }

    @Test("Dotted arrows keep their shaft between solid heads", arguments: [ArrowHeadStyle.filled, .double])
    func dottedShaft(style: ArrowHeadStyle) throws {
        let middle = 80..<120
        let dotted = try ink(render(style, pattern: .dotted), columns: middle)
        #expect(dotted > 50)
        #expect(try dotted < ink(render(style), columns: middle))
    }

    @Test("A tapered shaft is thin at the tail and full near the head")
    func taperedShaft() throws {
        let tapered = try render(.tapered)
        #expect(try ink(tapered, columns: 25..<35) < ink(render(.standard), columns: 25..<35) / 2)
        #expect(try ink(tapered, columns: 130..<140) >= ink(render(.standard), columns: 130..<140) - 10)
    }
}
