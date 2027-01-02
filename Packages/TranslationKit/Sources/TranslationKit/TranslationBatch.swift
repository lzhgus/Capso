import Foundation

/// Use String(id) as the session's clientIdentifier in both directions.
public struct TranslationItem: Codable, Sendable, Equatable {
    public let id: Int
    public let text: String

    public init(id: Int, text: String) {
        self.id = id
        self.text = text
    }
}

/// The caller supplies a session for the card's current language pair.
public protocol TranslationBatchSession: Sendable {
    func translate(_ items: [TranslationItem], target: String) async throws -> [TranslationItem]
}

public struct TranslatedBlock: Sendable, Identifiable {
    public var id: Int { source.id }
    public let source: TranslationBlock
    /// Nil leaves the original pixels intact. Keep the full string even when clipped.
    public let translation: String?
    public var text: String { translation ?? source.text }
}

public enum TranslationBatch {
    static func isLiteral(_ text: String) -> Bool {
        !text.contains(where: \.isLetter)
            || text.wholeMatch(of: #/(?i)(?:[a-z][\w+.-]*://|www\.|mailto:|[\w.+-]+@)\S+/#) != nil
            || text.wholeMatch(of: #/(?i)(?:[\w-]+\.)+[a-z]{2,}(?:[/:?#]\S*)?/#) != nil
            || text.wholeMatch(of: #/(?:[A-Za-z]:[\\\/]|[~.]?\.?\/|\\\\|\S+[\\\/]).*/#) != nil
    }

    public static func translate(
        _ blocks: [TranslationBlock], target: String, using session: any TranslationBatchSession
    ) async throws -> [TranslatedBlock] {
        var items: [TranslationItem] = []
        var ids: [String: Int] = [:]
        var references: [Int: Int] = [:]
        guard Set(blocks.map(\.id)).count == blocks.count else { throw ProviderTranslationError.badResponse }
        for block in blocks where !block.isCode {
            try Task.checkCancellation()
            let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = ids[text] {
                references[block.id] = existing
            } else if !isLiteral(text), TranslationDirection.detectLanguage(in: text, target: target) != target {
                items.append(TranslationItem(id: block.id, text: text))
                ids[text] = block.id
                references[block.id] = block.id
            }
        }

        var translations: [Int: String] = [:]
        if !items.isEmpty {
            let response = try await session.translate(items, target: target)
            let grouped = Dictionary(grouping: response, by: \.id)
            // A shifted sequence (1, 2 instead of 0, 1) makes even the
            // overlapping ids ambiguous. Never keep any of those entries.
            let expected = Set(items.map(\.id))
            let received = Set(grouped.keys)
            guard received.isSubset(of: expected) || received.isDisjoint(with: expected) else {
                throw ProviderTranslationError.badResponse
            }
            for item in items {
                try Task.checkCancellation()
                if let matches = grouped[item.id], matches.count == 1, let text = valid(matches[0]) {
                    translations[item.id] = text
                    continue
                }
                // A retry must still acknowledge the original id, even for a singleton.
                let retry = try await session.translate([item], target: target)
                guard retry.count == 1, retry[0].id == item.id, let text = valid(retry[0]) else {
                    throw ProviderTranslationError.badResponse
                }
                translations[item.id] = text
            }
        }
        try Task.checkCancellation()
        return blocks.map { block in
            TranslatedBlock(source: block, translation: references[block.id].flatMap { translations[$0] })
        }
    }

    private static func valid(_ item: TranslationItem) -> String? {
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
