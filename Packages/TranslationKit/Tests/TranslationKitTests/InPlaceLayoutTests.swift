import ImageIO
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

    private func entries(_ name: String) throws -> [Entry] {
        let url = try #require(Bundle.module.url(forResource: "InPlaceOCR", withExtension: "json"))
        let samples = try JSONDecoder().decode([String: [Entry]].self, from: Data(contentsOf: url))
        return try #require(samples[name])
    }

    private func blocks(_ name: String) throws -> [TranslationBlock] {
        try TranslationTextLayout.blocks(entries(name).map { .init(text: $0.text, frame: $0.rect) })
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

    private func bytes(_ image: CGImage, in rect: CGRect) throws -> Data {
        let canvas = try InPlacePixels.canvas(#require(image.cropping(to: rect.integral)))
        return Data(bytes: try #require(canvas.data), count: canvas.bytesPerRow * canvas.height)
    }

    @Test func skippedAndUnplaceableLinesArePixelIdentical() throws {
        let rows = try blocks("table-en-zh-1x")
        let a = rows[0], b = rows[5]
        let disconnected = TranslationBlock(id: rows.count, text: a.text + " " + b.text,
            lineFrames: a.lineFrames + b.lineFrames, frame: a.frame.union(b.frame), isCode: false)
        let all = [disconnected, rows[1], rows[2], rows[3], rows[4]]
        let items = all.map { TranslatedBlock(source: $0, translation: $0.id == rows[3].id ? nil : "新") }
        let original = try image(548, 232) { c in
            for row in rows {
                c.setFillColor(Pixel(70 + row.id, 120, 145).color())
                c.fill(row.frame.insetBy(dx: 2, dy: 2))
            }
        }
        let plan = try InPlaceLayout.make(image: original, blocks: items, scale: 1)
        let result = try InPlaceRenderer.render(original, layout: plan)
        #expect(plan.unplaced.map(\.id) == [disconnected.id])
        #expect(plan.placements.count == 3)
        for frame in disconnected.lineFrames + rows[3].lineFrames {
            #expect(try bytes(original, in: frame) == bytes(result, in: frame))
        }
        #expect(try bytes(original, in: rows[1].frame) != bytes(result, in: rows[1].frame))
    }

    @Test func backgroundsAreSampledAndErasedPerLine() throws {
        let row = try #require(blocks("gaps").first)
        let lower = row.lineFrames[1].integral
        func draw(_ text: Bool) throws -> CGImage {
            try image(520, 230) { c in
                c.setFillColor(Pixel(28, 76, 105).color())
                c.fill(lower.insetBy(dx: -4, dy: -4))
                if text {
                    c.setFillColor(.black)
                    c.fill(row.lineFrames[0].insetBy(dx: 4, dy: 4))
                    c.setFillColor(.white)
                    c.fill(lower.insetBy(dx: 4, dy: 4))
                }
            }
        }
        let original = try draw(true)
        let item = TranslatedBlock(source: row, translation: "New")
        let plan = try InPlaceLayout.make(image: original, blocks: [item], scale: 1)
        let result = try InPlaceRenderer.render(original, layout: plan)
        #expect(plan.placements.first?.lines.count == 1)
        #expect(try bytes(draw(false), in: lower) == bytes(result, in: lower))
    }

    @Test func preservesLightInkAndAdjustsWeakColorsWithoutLosingHue() throws {
        let gray = Pixel(136, 136, 136)
        #expect(gray.readable(on: Pixel(255, 255, 255)).red == 136)
        let faint = Pixel(220, 180, 160).readable(on: Pixel(255, 255, 255))
        #expect(faint.red > faint.green && faint.green > faint.blue && faint.blue > 0)
        let blue = Pixel(10, 108, 255)
        let rows = try blocks("headers")
        let original = try image(520, 230) { c in
            c.setFillColor(blue.color())
            c.fill(CGRect(x: 0, y: 0, width: 520, height: 230))
            c.setFillColor(.white)
            c.scaleBy(x: 1, y: -1)
            for row in rows {
                c.textPosition = CGPoint(x: 40, y: -40 - row.id * 38)
                let line = InPlaceLayout.Typesetting.attributed(row.text, 14, false)
                CTLineDraw(CTLineCreateWithAttributedString(line), c)
            }
        }
        let plan = try InPlaceLayout.make(image: original, blocks: rows.map {
            TranslatedBlock(source: $0, translation: "花园")
        }, scale: 1)
        #expect(plan.placements.count == rows.count)
        #expect(plan.placements.allSatisfy { $0.foreground.red > 240 && $0.foreground.green > 240 })
    }

    @Test func adjacentLabelsShareSizeAndBaseline() throws {
        let rows = try blocks("navigation")
        let input = rows.map { TranslatedBlock(source: $0, translation: "花园") }
        let original = try image(520, 230) { c in
            c.setFillColor(.black)
            c.scaleBy(x: 1, y: -1)
            for row in rows {
                c.textPosition = CGPoint(x: 36 + 90 * row.id, y: -40)
                let attr = InPlaceLayout.Typesetting.attributed(row.text, 15, false)
                CTLineDraw(CTLineCreateWithAttributedString(attr), c)
            }
        }
        let plan = try InPlaceLayout.make(image: original, blocks: input, scale: 1)
        #expect(plan.placements.count == 4)
        #expect(Set(plan.placements.map(\.fontSize)).count == 1)
        #expect(Set(plan.placements.compactMap { $0.lines.first?.baseline.y }).count == 1)
    }

    @Test func preserveLeadingGraphics() throws {
        let rows = try blocks("pointers")
        let labels = ["▲ Early bloom", "▼ Less water", "◆ Needs shade"]
        let original = try image(520, 230) { c in
            c.setFillColor(.black)
            c.scaleBy(x: 1, y: -1)
            for (index, label) in labels.enumerated() {
                c.textPosition = CGPoint(x: 40, y: -40 - 35 * index)
                let line = InPlaceLayout.Typesetting.attributed(label, 18, false)
                CTLineDraw(CTLineCreateWithAttributedString(line), c)
            }
        }
        let items = rows.map { TranslatedBlock(source: $0, translation: "花园") }
        let plan = try InPlaceLayout.make(image: original, blocks: items, scale: 1)
        let result = try InPlaceRenderer.render(original, layout: plan)
        #expect(plan.placements.count == labels.count)
        for row in rows {
            let marker = String(labels[row.id].prefix(1))
            let line = CTLineCreateWithAttributedString(InPlaceLayout.Typesetting.attributed(marker, 18, false))
            let end = 40 + CTLineGetBoundsWithOptions(line, .useGlyphPathBounds).maxX
            let area = row.frame.divided(atDistance: end - row.frame.minX, from: .minXEdge).slice
            #expect(try bytes(original, in: area) == bytes(result, in: area))
        }
    }

    @Test func chipTextUsesEnclosingSurfaceCenter() throws {
        let rows = try blocks("headers")
        let chips = rows.map { $0.frame.integral.insetBy(dx: -12, dy: -4).offsetBy(dx: 2, dy: 0) }
        let original = try image(520, 230) { c in
            c.setFillColor(Pixel(22, 87, 73).color())
            c.fill(chips)
        }
        let items = rows.map { TranslatedBlock(source: $0, translation: "新") }
        let plan = try InPlaceLayout.make(image: original, blocks: items, scale: 1)
        #expect(plan.placements.count == chips.count)
        for placement in plan.placements {
            let chip = chips[placement.block.id]
            #expect(placement.alignment == .center)
            let ink = try #require(placement.lines.first?.ink)
            #expect(chip.contains(ink))
            #expect(abs(ink.midX - chip.midX) <= 1)
        }
    }

    @Test func paragraphGrowsDownBeforeUsingTheGutter() throws {
        let paragraph = try #require(blocks("gaps").first)
        let item = TranslatedBlock(source: paragraph, translation: String(repeating: "Plant a garden. ", count: 6))
        let plan = try InPlaceLayout.make(image: image(720, 300), blocks: [item], scale: 1)
        let placement = try #require(plan.placements.first)
        #expect(placement.lines.count >= 3)
        #expect(placement.frame.maxX <= paragraph.frame.integral.maxX)
        #expect(placement.frame.maxY > paragraph.frame.maxY)
        #expect(!placement.isTruncated)
    }

    @Test func centeredBannerExpandsSymmetrically() throws {
        let original = try image(520, 160) { context in
            for x in 0..<520 {
                context.setFillColor(red: CGFloat(x) / 520, green: 0.4, blue: 0.7, alpha: 1)
                context.fill(CGRect(x: x, y: 0, width: 1, height: 160))
            }
        }
        let input = try blocks("banner").map {
            TranslatedBlock(source: $0, translation: "An afternoon along the coast")
        }
        let plan = try InPlaceLayout.make(image: original, blocks: input, scale: 1)
        #expect(plan.placements.count == 2)
        for item in plan.placements {
            #expect(item.alignment == .center)
            #expect(abs(item.frame.midX - item.block.source.frame.midX) <= 1)
            #expect(item.frame.width > item.block.source.frame.width)
        }
    }

    // Recreate the ink on the recorded OCR boxes so that both the width
    // estimate and the stroke measurements take part in grouping.
    private func headingLayout(
        _ input: [TranslationBlock], scale: CGFloat, typography: (Int) -> (CGFloat, Bool)
    ) throws -> [InPlaceLayout.Placement] {
        let bounds = input.reduce(CGRect.null) { $0.union($1.frame) }
        let original = try image(Int(bounds.maxX + 40 * scale), Int(bounds.maxY + 32 * scale)) { c in
            c.scaleBy(x: 1, y: -1)
            c.setFillColor(.black)
            for block in input {
                let (size, bold) = typography(block.id)
                // Only the first line contributes to ink height and stroke width.
                let frame = block.lineFrames[0]
                let text = InPlaceLayout.Typesetting.attributed(block.text, size * scale, bold)
                let line = CTLineCreateWithAttributedString(text)
                let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                c.saveGState()
                c.clip(to: CGRect(x: frame.minX, y: -frame.maxY, width: frame.width, height: frame.height))
                c.textPosition = CGPoint(x: frame.minX, y: -frame.midY - ink.midY)
                CTLineDraw(line, c)
                c.restoreGState()
            }
        }
        let items = input.map { TranslatedBlock(source: $0, translation: "安装工具") }
        let plan = try InPlaceLayout.make(image: original, blocks: items, scale: scale)
        try #require(plan.placements.count == input.count)
        return plan.placements
    }

    @Test func documentTitleKeepsItsSizeAtBothScales() throws {
        let url = try #require(Bundle.module.url(forResource: "PaneReview", withExtension: "json"))
        let samples = try JSONDecoder().decode([RecordedLayoutTests.Sample].self, from: Data(contentsOf: url))
        var sizes: [CGFloat] = []
        for scale in [1, 2] {
            let sample = try #require(samples.first { $0.name == "docs@\(scale).png" })
            let blocks = TranslationTextLayout.blocks(sample.lines.map(\.region))
            let title = try #require(blocks.last { $0.text == "Install the tool" })
            let subheading = try #require(blocks.first { $0.text == "Update an older copy" })
            let rows = try headingLayout(blocks, scale: CGFloat(scale)) { id in
                if id == title.id { return (22, true) }
                if id == subheading.id { return (15, true) }
                return (13, false)
            }
            let heading = rows[title.id]
            let points = heading.fontSize / CGFloat(scale)
            sizes.append(points)
            #expect(abs(points - 22) <= 1.5)
            #expect(heading.fontSize > rows[subheading.id].fontSize)
            #expect(heading.semibold)
            #expect(Set(rows.prefix(title.id).map(\.fontSize)).count == 1)
            let body = rows.filter { $0.block.source.lineFrames.count > 1 }
            #expect(body.count == 3)
            #expect(Set(body.map(\.fontSize)).count == 1)
        }
        #expect(abs(sizes[0] - sizes[1]) <= 1)
    }

    @Test(arguments: [18, 21])
    func distinctHeadingAboveUniformBody(size: Int) throws {
        var points: [CGFloat] = []
        for scale in [1, 2] {
            let input = try entries("title-\(size)-\(scale)x").enumerated().map { id, row in
                TranslationBlock(id: id, text: row.text, lineFrames: [row.rect], frame: row.rect, isCode: false)
            }
            let rows = try headingLayout(input, scale: CGFloat(scale)) { id in
                id == 0 ? (CGFloat(size), true) : (14, false)
            }
            try #require(rows.count == 5)
            let body = rows.dropFirst()
            #expect(Set(body.map(\.fontSize)).count == 1)
            points.append(rows[0].fontSize / CGFloat(scale))
            // Compare against the same OCR box on its own. The regular
            // advance estimate can slightly overestimate bold text.
            let alone = try headingLayout([input[0]], scale: CGFloat(scale)) { _ in (CGFloat(size), true) }
            #expect(rows[0].fontSize == alone[0].fontSize)
            #expect(points.last! >= CGFloat(size))
            #expect(rows[0].fontSize >= rows[1].fontSize * 1.18)
        }
        #expect(abs(points[0] - points[1]) <= 1)
    }

    // Synthetic interface pixels paired with their recorded OCR output.
    private func recordedWeights(_ name: String, resource: String, sample: String) throws -> [InPlaceLayout.Placement] {
        let file = try #require(Bundle.module.url(forResource: resource, withExtension: "json"))
        let records = try JSONDecoder().decode([RecordedLayoutTests.Sample].self, from: Data(contentsOf: file))
        let lines = try #require(records.first { $0.name == sample }).lines.map(\.region)
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "png"))
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let original = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let items = TranslationTextLayout.blocks(lines).map { TranslatedBlock(source: $0, translation: "Text") }
        return try InPlaceLayout.make(image: original, blocks: items, scale: 1).placements
    }

    @Test func repeatedHeadingRowsStayBoldWithoutChangingBodyText() throws {
        let items = try recordedWeights("shop", resource: "PaneLayouts", sample: "shop@1.png")
        let titles = items.filter { ["防水外套", "轻便背包", "登山杖", "配送说明", "会员专享", "门店自提"].contains($0.block.source.text) }
        let paragraphs = items.filter { $0.block.source.lineFrames.count > 1 }
        #expect(titles.count == 6)
        #expect(titles.allSatisfy { $0.semibold })
        #expect(paragraphs.count == 6)
        #expect(paragraphs.allSatisfy { !$0.semibold && $0.fontSize <= 14 })
    }

    @Test func regularLightBubblesStayRegularBesideDarkText() throws {
        let items = try recordedWeights("chat", resource: "PaneReview", sample: "img2/chat@1.png")
        let bubbles = items.filter { $0.block.source.lineFrames.count > 1 }
        #expect(bubbles.count == 3)
        #expect(bubbles.allSatisfy { !$0.semibold })
    }

    @Test func boldLightTextHasRegularLightPeers() throws {
        let rows = try entries("title-18-1x").enumerated().map { id, row in
            TranslationBlock(id: id, text: row.text, lineFrames: [row.rect], frame: row.rect, isCode: false)
        }
        let original = try image(470, 208) { c in
            c.setFillColor(Pixel(12, 31, 63).color())
            c.fill(CGRect(x: 0, y: 0, width: 470, height: 208))
            c.scaleBy(x: 1, y: -1)
            c.setFillColor(.white)
            for row in rows {
                let attr = InPlaceLayout.Typesetting.attributed(row.text, 14, row.id == 0)
                c.textPosition = CGPoint(x: row.frame.minX, y: -row.frame.midY - 5)
                CTLineDraw(CTLineCreateWithAttributedString(attr), c)
            }
        }
        let items = rows.map { TranslatedBlock(source: $0, translation: "Text") }
        let plan = try InPlaceLayout.make(image: original, blocks: items, scale: 1)
        #expect(plan.placements.count == 5)
        #expect(plan.placements.filter(\.semibold).map(\.block.id) == [0])
    }

    @Test(arguments: ["bullet", "edge"])
    func overlappingSecondLineDoesNotHideBulletGap(name: String) throws {
        let rows = try blocks("list-" + name)
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "png"))
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let original = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        try #require(rows.count == 1)
        let frames = rows[0].lineFrames
        try #require(frames.count == 2 && frames[0].intersects(frames[1]))
        let item = TranslatedBlock(source: rows[0], translation: "Bring water for the weekend walk. Meet at the park at nine.")
        let plan = try InPlaceLayout.make(image: original, blocks: [item], scale: 1)
        let placed = try #require(plan.placements.first)
        let output = try InPlaceRenderer.render(original, layout: plan)
        // The overlap contains ink from the next line, which must be erased.
        let first = frames[0].integral
        let marker = CGRect(x: first.minX, y: first.minY, width: frames[0].height * 0.45,
                            height: frames[1].integral.minY - first.minY)
        #expect(try bytes(original, in: marker) == bytes(output, in: marker))
        #expect(placed.masks[0].minX > marker.maxX)
        #expect(placed.masks[0].minX < frames[0].minX + frames[0].height)
        #expect(placed.lines.count > 1)
        #expect(placed.lines.allSatisfy { abs($0.ink.minX - placed.masks[0].minX) <= 1 })
    }

    @Test(arguments: ["period", "comma", "dash"])
    func tightListMarkerSurvivesWithoutSpace(name: String) throws {
        let row = try #require(blocks("list-" + name).first)
        let prefix = row.listPrefix
        try #require(!prefix.isEmpty)
        #expect(row.body.hasPrefix("周末"))
        let text = InPlaceLayout.Typesetting.attributed(row.text, 21, false)
        let line = CTLineCreateWithAttributedString(text)
        let original = try image(516, 160) { c in
            c.scaleBy(x: 1, y: -1)
            c.setFillColor(.black)
            c.textPosition = CGPoint(x: 24, y: -55)
            CTLineDraw(line, c)
        }
        let plan = try InPlaceLayout.make(image: original, blocks: [.init(source: row, translation: "Weekend")], scale: 1)
        let placed = try #require(plan.placements.first)
        let start = 24 + CTLineGetOffsetForStringIndex(line, prefix.utf16.count, nil)
        #expect(abs(placed.masks[0].minX - start) <= 3)
        let marker = row.frame.integral.divided(atDistance: floor(start) - row.frame.integral.minX, from: .minXEdge).slice
        let output = try InPlaceRenderer.render(original, layout: plan)
        #expect(try bytes(original, in: marker) == bytes(output, in: marker))
    }

    @Test func mergedNumberingNeverPreservesTheFirstBodyGlyph() throws {
        // Real 1x OCR and pixels at 11–12 pt. In row seven the two digits touch.
        let rows = try blocks("list-numbering")
        let url = try #require(Bundle.module.url(forResource: "numbering", withExtension: "png"))
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let original = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let markers = ["1)", "2)", "10.", "12)", "1.", "1）", "10.", "1)", "1."]
        try #require(rows.count == markers.count)
        for (i, row) in rows.enumerated() {
            let marker = markers[i]
            #expect(row.listPrefix.trimmingCharacters(in: .whitespaces) == marker)
            let item = TranslatedBlock(source: row, translation: "译文")
            let plan = try InPlaceLayout.make(image: original, blocks: [item], scale: 1)
            let placed = try #require(plan.placements.first)
            let mask = placed.masks[0]
            if [4, 7, 8].contains(i) {
                // Clear gaps still preserve the original marker, pixel for pixel.
                let left = row.frame.integral.minX
                let prefix = row.frame.integral.divided(atDistance: mask.minX - left, from: .minXEdge).slice
                try #require(prefix.width > 0)
                let output = try InPlaceRenderer.render(original, layout: plan)
                #expect(try bytes(original, in: prefix) == bytes(output, in: prefix))
                #expect(placed.lines.first?.text == "译文")
            } else {
                #expect(mask.minX == row.frame.integral.minX)
                #expect(placed.lines.first?.text == marker + " 译文")
            }
        }
    }

    @Test func redrawsInseparableMarkerWithoutSendingItToTranslation() throws {
        let row = try #require(blocks("list-bullet").first)
        #expect(row.body.hasPrefix("周末"))
        let original = try image(516, 215)
        let plan = try InPlaceLayout.make(image: original, blocks: [.init(source: row, translation: "Weekend")], scale: 1)
        let placed = try #require(plan.placements.first)
        #expect(placed.lines.first?.text.hasPrefix("•") == true)
        #expect(placed.lines.first?.text.hasSuffix("Weekend") == true)
    }
}
