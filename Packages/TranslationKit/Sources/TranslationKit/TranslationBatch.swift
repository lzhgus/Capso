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
    public var text: String { translation.map { source.listPrefix + $0 } ?? source.text }
}

public enum TranslationBatch {
    static func isLiteral(_ text: String) -> Bool {
        !text.contains(where: \.isLetter)
            || text.wholeMatch(of: #/(?i)\d{1,2}:\d{2}(?::\d{2})?\s*(?:[ap]\.?m\.?)?/#) != nil
            || text.wholeMatch(of: #/\d{2,4}年\d{1,2}月(?:\d{1,2}日)?|\d{1,2}月\d{1,2}日/#) != nil
            || text.wholeMatch(of: #/[A-Za-z]{1,8}[-_]\d+(?:[-_]\d+)*|[A-Z]{1,6}\d{3,}/#) != nil
            || text.wholeMatch(of: #/(?i)(?:[⌘⇧⌥⌃⇪⎋↩⇥⌫⏎]\s*)+\S+|[a-z]|F(?:[1-9]|1\d|2[0-4])/#) != nil
            || text.wholeMatch(of: #/(?i)(?:(?:ctrl|control|alt|opt|option|cmd|command|shift|fn)\s*[+-]\s*)+\S+/#) != nil
            || text.wholeMatch(of: #/\p{Sc}\s*[\dOoIl]+(?:[.,][\dOoIl]+)*/#) != nil
            || text.wholeMatch(of: #/(?i)\p{Sc}?\s*[+-]?\d+(?:[.,]\d+)*\s*(?:[kmgtpe]?i?b(?:ps|\/s)?|[μµmn]?s|min|hr?|[kmg]?hz|px|pt|dpi|[kmc]?m|kg|g|ml|l|°[cf]|\/(?:mo|month|yr|year|day))/#) != nil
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
        let literals = inferredLiterals(in: blocks)
        for block in blocks where !block.isCode && !literals.contains(block.id) {
            try Task.checkCancellation()
            let text = block.body
            if let existing = ids[text] {
                references[block.id] = existing
            } else if !isLiteral(text), TranslationDirection.detectLanguage(in: text, target: target) != target {
                items.append(TranslationItem(id: block.id, text: text))
                ids[text] = block.id
                references[block.id] = block.id
            }
        }

        var translations: [Int: String] = [:]
        var pending = items
        for attempt in 0...1 where !pending.isEmpty {
            try Task.checkCancellation()
            let response = try await session.translate(pending, target: target)
            let grouped = Dictionary(grouping: response, by: \.id)
            let expected = Set(pending.map(\.id))
            let received = Set(grouped.keys)
            // An offset sequence makes even the intersecting ids ambiguous.
            guard received.isSubset(of: expected) || (attempt == 0 && received.isDisjoint(with: expected)) else {
                throw ProviderTranslationError.badResponse
            }
            pending = pending.filter { item in
                guard let matches = grouped[item.id], matches.count == 1, let text = valid(matches[0]) else {
                    return true
                }
                translations[item.id] = text
                return false
            }
        }
        guard pending.isEmpty else { throw ProviderTranslationError.badResponse }
        try Task.checkCancellation()
        return blocks.map { block in
            TranslatedBlock(source: block, translation: references[block.id].flatMap { translations[$0] })
        }
    }

    // Only infer ambiguous OCR substitutions with evidence from other rows.
    private static func inferredLiterals(in blocks: [TranslationBlock]) -> Set<Int> {
        let prices = blocks.filter { $0.text.wholeMatch(of: #/\p{Sc}\s*\d+(?:[.,]\d+)*/#) != nil }
        var inferred = Set<Int>()
        if prices.count >= 2 {
            for block in blocks where block.text.wholeMatch(of: #/[A-Z][\dOoIl]+/#) != nil {
                if prices.count(where: { abs($0.frame.minX - block.frame.minX) < block.frame.height * 0.5 }) >= 2 {
                    inferred.insert(block.id)
                }
            }
        }
        // A repeated, compact, trailing menu column may contain misread modifiers.
        let candidates = blocks.filter { block in
            let box = block.frame
            guard box.height > 0, box.width <= box.height * 3,
                  block.text.wholeMatch(of: #/[A-Z0-9 ]{2,4}/#) != nil else { return false }
            return blocks.contains { other in
                abs(other.frame.midY - box.midY) < box.height * 0.5
                    && box.minX - other.frame.maxX > box.height * 3
            }
        }
        inferred.formUnion(candidates.filter { block in
            candidates.contains { $0.id != block.id && abs($0.frame.maxX - block.frame.maxX) < block.frame.height }
        }.map(\.id))
        return inferred
    }

    private static func valid(_ item: TranslationItem) -> String? {
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
