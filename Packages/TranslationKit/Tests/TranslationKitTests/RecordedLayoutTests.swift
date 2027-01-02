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
            for span in result.spans {
                #expect((result.text as NSString).substring(with: span.range) == lines[span.source].text, "\(sample.name)")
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
