import Translation

/// Used only for the lifetime of the view's translationTask. The configuration
/// already specifies both languages. Never pair responses by array index.
@MainActor
public final class AppleTranslationBatchSession: TranslationBatchSession {
    private let session: TranslationSession

    public init(_ session: TranslationSession) {
        self.session = session
    }

    public func translate(_ items: [TranslationItem], target: String) async throws -> [TranslationItem] {
        // The SDK session isn't Sendable. Only this task uses it, serially,
        // including the single retry for missing identifiers.
        nonisolated(unsafe) let current = session
        let responses = try await current.translations(from: Self.requests(items))
        return try Self.match(responses, to: items)
    }

    nonisolated static func requests(_ items: [TranslationItem]) -> [TranslationSession.Request] {
        items.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.id)) }
    }

    static func match(_ responses: [TranslationSession.Response], to items: [TranslationItem]) throws -> [TranslationItem] {
        let expected = Dictionary(uniqueKeysWithValues: items.map { (String($0.id), $0) })
        return try responses.compactMap { response in
            guard let key = response.clientIdentifier else { return nil }
            guard let item = expected[key], item.text == response.sourceText else {
                throw ProviderTranslationError.badResponse
            }
            return TranslationItem(id: item.id, text: response.targetText)
        }
    }
}
