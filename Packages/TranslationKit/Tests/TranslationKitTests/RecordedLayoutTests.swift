import Foundation
import Testing
import TranslationKit

/// Vision output from rendered text at 1x and 2x. Keep recognition mistakes in
/// the snapshots: layout must change separators without inventing content.
struct RecordedLayoutTests {
    private struct Sample: Decodable {
        struct Line: Decodable {
            let text: String
            let frame: [CGFloat]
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
            let lines = sample.lines.map {
                let f = $0.frame
                return TranslationTextLine(text: $0.text, frame: CGRect(x: f[0], y: f[1], width: f[2], height: f[3]))
            }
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
}
