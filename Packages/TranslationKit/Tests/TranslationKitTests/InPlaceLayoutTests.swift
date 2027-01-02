import CoreText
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

    @Test func pixelsMatchUnclippedCoreTextOnAllSides() throws {
        let original = try image(548, 232)
        let values = ["Follow", "Quiet", "Ágyp", "hear", "jiffy", "Été", "û", "J", "⌘"]
        for text in values {
            let items = try blocks("web-en-zh-1x").map { TranslatedBlock(source: $0, translation: text) }
            let plan = try InPlaceLayout.make(image: original, blocks: items, scale: 1)
            let actual = try InPlaceRenderer.render(original, layout: plan)
            try #require(plan.placements.count == items.count)
            let reference = try InPlacePixels.canvas(original)
            for item in plan.placements {
                reference.setFillColor(item.foreground.color())
                for line in item.lines {
                    reference.textPosition = CGPoint(x: line.baseline.x, y: plan.bounds.height - line.baseline.y)
                    let attr = InPlaceLayout.Typesetting.attributed(line.text, item.fontSize, item.semibold)
                    CTLineDraw(CTLineCreateWithAttributedString(attr), reference)
                }
            }
            let pixels = try #require(actual.dataProvider?.data)
            let expected = Data(bytes: try #require(reference.data), count: reference.bytesPerRow * reference.height)
            #expect((pixels as Data).elementsEqual(expected), "clipped glyph in \(text)")
            let bytes = try #require(CFDataGetBytePtr(pixels))
            let outside = (0..<(actual.width * actual.height)).first { index in
                guard bytes[index * 4] < 255 else { return false }
                let pixel = CGPoint(x: index % actual.width, y: index / actual.width)
                return !plan.placements.contains { $0.frame.contains(pixel) }
            }
            #expect(outside == nil, "ink escaped its reserved rectangle in \(text)")
        }
    }

    @Test func denseLabelsCanShareSpace() throws {
        let rows = try blocks("dense")
        let items = rows.map { TranslatedBlock(source: $0, translation: "测试") }
        let plan = try InPlaceLayout.make(image: image(520, 230), blocks: items, scale: 1)
        #expect(plan.placements.count == 5)
        #expect(Set(plan.placements.map(\.fontSize)).count == 1)
        #expect(Set(plan.placements.map(\.frame.minX)).count == 1)
        for (a, b) in zip(plan.placements, plan.placements.dropFirst()) {
            #expect(!a.frame.intersects(b.frame))
        }
    }

    @Test func preservesGenerousLeading() throws {
        let rows = try blocks("gaps")
        #expect(rows.count == 1)
        let source = try #require(rows.first)
        let input = TranslatedBlock(source: source, translation: "These new flowers need lots of water to grow well.")
        let plan = try InPlaceLayout.make(image: image(520, 230), blocks: [input], scale: 1)
        let lines = try #require(plan.placements.first?.lines)
        try #require(lines.count == 2 && source.lineFrames.count == 2)
        let pitch = source.lineFrames[1].midY - source.lineFrames[0].midY
        #expect(abs(lines[1].baseline.y - lines[0].baseline.y - pitch) <= 1)
    }

    @Test func overlappingDuplicateDoesNotBlockOtherRows() throws {
        let rows = try blocks("dense")
        let first = try #require(rows.first)
        let duplicate = TranslationBlock(id: rows.count, text: first.text, lineFrames: first.lineFrames,
                                         frame: first.frame, isCode: false)
        let input = (rows + [duplicate]).map { TranslatedBlock(source: $0, translation: "Plant") }
        let original = try image(520, 230)
        let plan = try InPlaceLayout.make(image: original, blocks: input, scale: 1)
        #expect(plan.unplaced.map(\.id) == [first.id, duplicate.id])
        #expect(plan.placements.map(\.block.id) == rows.dropFirst().map(\.id))
        #expect(throws: InPlaceLayout.Failure.invalidGeometry) {
            try InPlaceLayout.make(image: original, blocks: input, scale: 0)
        }
    }

    @Test func markersStayIntactAndWrappedLinesUseTheBodyIndent() throws {
        let rows = try blocks("bullets")
        let text = ["• Select the tallest plant in the row", "and check the roots.",
                    "• Water the plants.", "1. Find a clean pot.", "2. Add fresh soil."]
        let original = try image(520, 230) { c in
            c.scaleBy(x: 1, y: -1)
            c.setFillColor(.black)
            for (index, value) in text.enumerated() {
                c.textPosition = CGPoint(x: index == 1 ? 56 : 40, y: -40 - 30 * index)
                CTLineDraw(CTLineCreateWithAttributedString(InPlaceLayout.Typesetting.attributed(value, 21, false)), c)
            }
        }
        let items = rows.map { TranslatedBlock(source: $0, translation: $0.id == 0
            ? "Check the roots before you choose the tallest plant." : "Grow") }
        let plan = try InPlaceLayout.make(image: original, blocks: items, scale: 1)
        let result = try InPlaceRenderer.render(original, layout: plan)
        #expect(plan.placements.count == 4)
        #expect(plan.placements.first?.lines.count == 2)
        for item in plan.placements {
            let marker = item.block.source.listPrefix
            let line = CTLineCreateWithAttributedString(InPlaceLayout.Typesetting.attributed(marker, 21, false))
            let inkEnd = 40 + CTLineGetBoundsWithOptions(line, .useGlyphPathBounds).maxX
            let start = 40 + CTLineGetTypographicBounds(line, nil, nil, nil)
            let box = item.block.source.lineFrames[0].integral
            let crop = box.divided(atDistance: ceil(inkEnd) - box.minX, from: .minXEdge).slice
            func data(_ image: CGImage) throws -> Data {
                let canvas = try InPlacePixels.canvas(#require(image.cropping(to: crop)))
                return Data(bytes: try #require(canvas.data), count: canvas.bytesPerRow * canvas.height)
            }
            #expect(try data(original) == data(result))
            #expect(item.masks[0].minX >= inkEnd)
            #expect(item.lines.allSatisfy { abs($0.ink.minX - start) <= 4 })
        }
    }

    @Test func texturedBackgroundCanGrowButStopsAtEdges() throws {
        let source = try #require(blocks("web-en-zh-1x").first)
        let rect = source.frame.integral
        let rule = rect.maxX + rect.height
        let original = try image(548, 232) { c in
            let gradient = CGGradient(colorsSpace: InPlacePixels.space,
                                      colors: [CGColor.black, CGColor.white] as CFArray, locations: nil)!
            c.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 548, y: 0), options: [])
            c.setFillColor(.black)
            c.fill(CGRect(x: rule, y: 0, width: 2, height: 232))
        }
        func placed(_ text: String) throws -> InPlaceLayout.Placement {
            let item = TranslatedBlock(source: source, translation: text)
            let plan = try InPlaceLayout.make(image: original, blocks: [item], scale: 1)
            return try #require(plan.placements.first)
        }
        let long = try placed("Take a walk along the coast and enjoy the afternoon light.")
        #expect(long.rounded && !long.isTruncated)
        #expect(long.frame.maxX < rule && long.frame.maxY > rect.maxY)
        #expect((2...3).contains(long.lines.count))
        let short = try placed("Walk")
        #expect(short.lines[0].ink.width < rect.width)
    }

    @Test func alignedRowsOverrideAnApparentButton() throws {
        let rows = try blocks("headers")
        let first = try #require(rows.first).frame.integral
        let original = try image(520, 230) { c in
            c.setFillColor(.black)
            c.fill(first.insetBy(dx: -first.height, dy: -first.height / 3))
        }
        let items = rows.map { TranslatedBlock(source: $0, translation: "New") }
        let plan = try InPlaceLayout.make(image: original, blocks: items, scale: 1)
        #expect(plan.placements.count == rows.count)
        #expect(plan.placements.allSatisfy { $0.alignment == .left && !$0.semibold })
    }

    @Test(arguments: [false, true]) func requireHeavierStrokesAcrossTableHeader(bold: Bool) throws {
        let rows = try blocks("table-en-zh-1x")
        let original = try image(548, 232) { c in
            c.scaleBy(x: 1, y: -1)
            c.setFillColor(.black)
            for row in rows {
                let attr = InPlaceLayout.Typesetting.attributed(row.text, 18, bold && row.id < 3)
                c.textPosition = CGPoint(x: row.frame.minX + 1, y: -row.frame.midY - 6)
                CTLineDraw(CTLineCreateWithAttributedString(attr), c)
            }
        }
        let items = rows.map { TranslatedBlock(source: $0, translation: "标题") }
        let plan = try InPlaceLayout.make(image: original, blocks: items, scale: 1)
        #expect(plan.placements.filter(\.semibold).map(\.block.id) == (bold ? [0, 1, 2] : []))
    }
}
