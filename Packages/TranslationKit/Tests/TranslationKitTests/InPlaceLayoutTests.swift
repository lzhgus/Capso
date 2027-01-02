import CoreGraphics
import Foundation
import Testing
@testable import TranslationKit

struct InPlaceLayoutTests {
    // Raw OCRKit output from synthetic screenshots. Keep the icon misreads.
    private struct Entry: Decodable {
        let text: String
        let rect: CGRect
    }

    private func blocks(_ name: String) throws -> [TranslationBlock] {
        let url = try #require(Bundle.module.url(forResource: "InPlaceOCR", withExtension: "json"))
        let samples = try JSONDecoder().decode([String: [Entry]].self, from: Data(contentsOf: url))
        return try TranslationTextLayout.blocks(#require(samples[name]).map { .init(text: $0.text, frame: $0.rect) })
    }

    @Test func separatesControlsAndWrappedColumns() throws {
        #expect(try blocks("settings-zh-en-1x").count == 4)
        #expect(try blocks("buttons-zh-en-2x").count == 4)
        #expect(try blocks("web-en-zh-1x").map(\.lineFrames.count) == [1, 2, 1])
        #expect(try blocks("columns-zh-en-1x").map(\.lineFrames.count) == [1, 3, 1, 3])
    }

    private func image(_ width: Int, _ height: Int, draw: (CGContext) -> Void = { _ in }) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        draw(context)
        return try #require(context.makeImage())
    }

    @Test(arguments: ["长长的河岸", "長い川沿いの道", "강을 따라 걷기", "A long journey", "رحلة طويلة", "טיול לאורך הנהר"])
    func wrappedTextAndEllipsis(text: String) throws {
        let original = try image(548, 232)
        let input = try blocks("web-en-zh-1x").map {
            TranslatedBlock(source: $0, translation: String(repeating: text + " ", count: 60))
        }
        let plan = try InPlaceLayout.make(image: original, blocks: input, scale: 1)
        #expect(plan.placements.count == input.count)
        for (i, item) in plan.placements.enumerated() {
            #expect(item.isTruncated)
            #expect(item.lines.last?.text.hasSuffix("…") == true)
            #expect(item.block.text == input[i].text)
            #expect(item.fontSize >= max(9, 0.7 * item.originalFontSize))
            #expect(plan.bounds.contains(item.frame))
            for other in plan.placements.dropFirst(i + 1) {
                #expect(!item.frame.intersects(other.frame))
            }
        }
        let image = try InPlaceRenderer.render(original, layout: plan)
        #expect(image.width == original.width && image.height == original.height)
    }

    @Test func originalBlocksAreObstacles() throws {
        let original = try image(548, 232)
        let input = try blocks("table-en-zh-1x").map {
            TranslatedBlock(source: $0, translation: $0.id == 0 ? String(repeating: "long ", count: 20) : nil)
        }
        let plan = try InPlaceLayout.make(image: original, blocks: input, scale: 1)
        #expect(plan.placements.count == 1)
        let item = try #require(plan.placements.first)
        for other in input.dropFirst() { #expect(!item.frame.intersects(other.source.frame)) }
    }

    @Test func buttonUsesSymmetricSpaceBeforeShrinking() throws {
        let source = try #require(blocks("buttons-zh-en-2x").first)
        let button = source.frame.integral.insetBy(dx: -source.frame.width, dy: -source.frame.height / 2).integral
        let original = try image(1096, 464) { context in
            context.setFillColor(.black)
            context.fill(button)
        }
        let item = TranslatedBlock(source: source, translation: "Save the draft")
        let plan = try InPlaceLayout.make(image: original, blocks: [item], scale: 2)
        let placement = try #require(plan.placements.first)
        #expect(placement.alignment == .center)
        #expect(placement.fontSize == placement.originalFontSize)
        #expect(placement.frame.width > source.frame.width)
        #expect(button.contains(placement.frame))
        #expect(placement.foreground.red == 255)
        #expect(!placement.isTruncated)
    }

    @Test func protectIconInsideOCRBoxAndStopAtRule() throws {
        let source = try #require(blocks("menu-en-zh-2x").first)
        let frame = source.frame.integral
        let icon = frame.divided(atDistance: frame.height, from: .minXEdge).slice
        let label = frame.divided(atDistance: frame.height * 1.75, from: .minXEdge).remainder
        let rule = frame.offsetBy(dx: frame.width + frame.height, dy: 0)
            .divided(atDistance: 1, from: .minXEdge).slice
        let original = try image(1096, 464) { context in
            context.setFillColor(.black)
            context.fill([icon, label, rule])
        }
        let item = TranslatedBlock(source: source, translation: String(repeating: "文字", count: 50))
        let plan = try InPlaceLayout.make(image: original, blocks: [item], scale: 2)
        let placement = try #require(plan.placements.first)
        #expect(placement.frame.minX > icon.maxX)
        #expect(placement.frame.maxX < rule.minX)
        #expect(placement.fontSize >= 18)
        #expect(placement.masks.allSatisfy { !$0.intersects(icon) })
        let result = try InPlaceRenderer.render(original, layout: plan)
        // A crop may retain its parent's stride. Compare only the icon pixels.
        func crop(_ image: CGImage) throws -> Data {
            let cropped = try #require(image.cropping(to: icon))
            let canvas = try InPlacePixels.canvas(cropped)
            return Data(bytes: try #require(canvas.data), count: canvas.bytesPerRow * canvas.height)
        }
        #expect(try crop(original) == crop(result))
    }

    @Test func contrastFallbackAndColorRetention() {
        let dark = Pixel(30, 35, 40), light = Pixel(230, 235, 240)
        #expect(dark.readable(on: dark).green == 255)
        #expect(light.readable(on: light).blue == 0)
        #expect(dark.readable(on: light).red == dark.red)
    }
}
