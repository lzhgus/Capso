import Foundation
import Testing
@testable import TranslationKit

/// Vision output from rendered text at 1x and 2x. Keep recognition mistakes in
/// the snapshots: layout must change separators without inventing content.
struct RecordedLayoutTests {
    private struct Sample: Decodable {
        struct Line: Decodable {
            let text: String
            let frame: [CGFloat]

            var region: TranslationTextLine {
                TranslationTextLine(text: text, frame: CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3]))
            }
        }
        let name: String
        let lines: [Line]
        let expected: String
    }

    @Test func renderedLayouts() throws {
        let url = try #require(Bundle.module.url(forResource: "RecordedLayouts", withExtension: "json"))
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: url))
        #expect(samples.count == 38)
        for sample in samples {
            let lines = sample.lines.map(\.region)
            let result = TranslationTextLayout.tidy(lines)
            #expect(result.text == sample.expected, "\(sample.name)")
            if ["code", "terminal", "menu", "menu-zh", "table"].contains(sample.name.split(separator: "@").first) {
                #expect(result.keptOriginalLines, "\(sample.name)")
            }
            let output = result.text as NSString
            #expect(result.spans.count == lines.count)
            for span in result.spans {
                #expect(output.substring(with: span.range) == lines[span.source].text, "\(sample.name)")
            }
        }
    }

    // Each pair is the same rendered UI at 1x and 2x. The expected order
    // follows the visible panels, cards and table rows, including OCR typos.
    @Test(arguments: [("PaneLayouts", 14), ("PaneReview", 22), ("NarrowLayouts", 14)])
    func paneLayouts(resource: String, count: Int) throws {
        let url = try #require(Bundle.module.url(forResource: resource, withExtension: "json"))
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: url))
        #expect(samples.count == count)
        for sample in samples {
            let lines = sample.lines.map(\.region)
            let result = TranslationTextLayout.tidy(lines)
            #expect(result.text == sample.expected, "\(sample.name)")
            #expect(TranslationTextLayout.compose(lines) == sample.expected, "\(sample.name)")
            #expect(result.spans.map(\.source).sorted() == Array(lines.indices))
            let blocks = TranslationTextLayout.blocks(lines)
            #expect(blocks.flatMap(\.lineFrames) == result.spans.map { lines[$0.source].frame }, "\(sample.name)")
            for block in blocks {
                #expect(sample.expected.contains(block.text), "\(sample.name): \(block.text)")
                // On these pane fixtures all lines in a paragraph share
                // horizontal space, including hanging and right-aligned lines.
                let left = try #require(block.lineFrames.map(\.minX).max())
                let right = try #require(block.lineFrames.map(\.maxX).min())
                #expect(left < right, "\(sample.name): \(block.text)")
            }
            for span in result.spans {
                #expect((result.text as NSString).substring(with: span.range) == lines[span.source].text, "\(sample.name)")
            }
        }
    }

    @Test func blockGeometryAndReadingOrder() throws {
        let url = try #require(Bundle.module.url(forResource: "RecordedLayouts", withExtension: "json"))
        for sample in try JSONDecoder().decode([Sample].self, from: Data(contentsOf: url)) {
            let lines = sample.lines.map(\.region)
            let blocks = TranslationTextLayout.blocks(lines)
            let tidy = TranslationTextLayout.tidy(lines)
            #expect(blocks.flatMap(\.lineFrames) == tidy.spans.map { lines[$0.source].frame })
            #expect(blocks.map(\.id) == Array(blocks.indices))
            for block in blocks {
                #expect(block.frame == block.lineFrames.reduce(CGRect.null) { $0.union($1) })
            }
            if tidy.isCode {
                #expect(blocks.allSatisfy { $0.isCode })
            } else if ["menu", "menu-zh", "table", "columns", "columns-zh", "list", "heading"]
                .contains(sample.name.split(separator: "@").first) {
                #expect(blocks.map(\.text) == sample.expected.split { $0 == "\n" || $0 == "\t" }.map(String.init),
                        "\(sample.name)")
            }
        }
    }

    // Vision captures at different pixel offsets. Indents are relative to
    // the leftmost recognized line (Vision can drop both outer braces).
    private struct DetectionSample: Decodable {
        let name: String
        let lines: [Sample.Line]
        let indents: [Int]?
    }

    @Test func codeAndProseAtDifferentPixelOffsets() throws {
        let url = try #require(Bundle.module.url(forResource: "CodeDetection", withExtension: "json"))
        let samples = try JSONDecoder().decode([DetectionSample].self, from: Data(contentsOf: url))
        for sample in samples {
            let result = TranslationTextLayout.tidy(sample.lines.map(\.region))
            #expect(result.isCode == (sample.indents != nil), "\(sample.name)")
            guard let indents = sample.indents else { continue }
            #expect(result.keptOriginalLines, "\(sample.name)")
            let expected = zip(sample.lines, indents).map { String(repeating: " ", count: $1) + $0.text }
            #expect(result.text.split(separator: "\n").map(String.init) == expected, "\(sample.name)")
        }
    }
}
