import Foundation
import Vision

/// A rectangular table suitable for a single spreadsheet paste.
public struct OCRTable: Sendable {
    private let rows: [[String]]

    public init?(rows: [[String]]) {
        guard rows.count >= 2, let width = rows.first?.count, width >= 2,
              rows.allSatisfy({ $0.count == width }) else { return nil }
        let cleaned = rows.map { row in
            row.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: .newlines.union(.init(charactersIn: "\t")))
                    .joined(separator: " ")
            }
        }
        let populated = cleaned.joined().count(where: { !$0.isEmpty })
        guard populated > rows.count * width / 2 else { return nil }

        // Menus can look like a two-column table of labels and shortcuts.
        let trailing = cleaned.compactMap(\.last).filter { !$0.isEmpty }
        let shortcuts = trailing.filter { value in
            value.contains(where: { "⌘⌥⇧⌃▶▸›".contains($0) })
                || value.hasPrefix("Ctrl+") || value.hasPrefix("Alt+")
        }
        guard shortcuts.count * 2 <= trailing.count else { return nil }
        // OCR may drop the modifier glyphs and leave just a few short fragments
        // opposite an otherwise complete column of menu labels.
        if width == 2, trailing.count * 2 < rows.count,
           trailing.allSatisfy({ $0.count <= 4 }),
           cleaned.allSatisfy({ !$0[0].isEmpty && $0[0].count <= 24 && $0[0].contains(where: \.isLetter) }) {
            return nil
        }
        self.rows = cleaned
    }

    public var tsv: String {
        rows.map { $0.joined(separator: "\t") }.joined(separator: "\n")
    }

    public var html: String {
        let body = rows.map { row in
            let cells = row.map { value in
                let escaped = value.replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
                return "<td>\(escaped)</td>"
            }.joined()
            return "<tr>\(cells)</tr>"
        }.joined()
        return "<meta charset=\"utf-8\"><table>\(body)</table>"
    }

    /// This optional pass never replaces the ordinary OCR result.
    @available(macOS 26, *)
    public static func recognize(in image: CGImage) async throws -> OCRTable? {
        try Task.checkCancellation()
        let documents = try await RecognizeDocumentsRequest().perform(on: image)
        for document in documents {
            for table in document.document.tables {
                try Task.checkCancellation()
                let rows = table.rows
                guard rows.joined().allSatisfy({ $0.rowRange.count == 1 && $0.columnRange.count == 1 }) else { continue }
                let values = rows.map { row in row.map { $0.content.text.transcript } }
                if let result = OCRTable(rows: values) { return result }
            }
        }
        return nil
    }
}
