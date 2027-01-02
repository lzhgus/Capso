import Foundation
import SharedKit

struct ProviderBatchSession: TranslationBatchSession {
    private let provider: TranslationProviderKind
    private let config: TranslationProviderConfiguration
    private let send: @Sendable (URLRequest) async throws -> Data

    init(
        provider: TranslationProviderKind, config: TranslationProviderConfiguration,
        send: @escaping @Sendable (URLRequest) async throws -> Data = ProviderTranslationService.send
    ) {
        self.provider = provider
        self.config = config
        self.send = send
    }

    func translate(_ items: [TranslationItem], target: String) async throws -> [TranslationItem] {
        try Task.checkCancellation()
        switch provider.transport {
        case .apple:
            throw ProviderTranslationError.badEndpoint
        case .chatCompletions:
            return try await translateChat(items, target: target)
        case .deepL, .googleCloud:
            return try await translateOrdered(items, target: target)
        }
    }

    private func translateChat(_ items: [TranslationItem], target: String) async throws -> [TranslationItem] {
        // Keep a long paragraph intact, even if it needs its own request.
        var batches: [[TranslationItem]] = []
        var length = 0
        for item in items {
            let count = item.text.count
            if batches.isEmpty || batches.last?.count == 40 || length + count > 4_000 {
                batches.append([])
                length = 0
            }
            batches[batches.count - 1].append(item)
            length += count
        }
        return try await withThrowingTaskGroup(of: [TranslationItem].self) { group in
            var result: [TranslationItem] = []
            for (index, batch) in batches.enumerated() {
                // A thrown child error leaves the group and cancels its sibling.
                if index >= 2, let response = try await group.next() { result += response }
                try Task.checkCancellation()
                group.addTask { try await chatRequest(batch, target: target) }
            }
            for try await response in group { result += response }
            return result
        }
    }

    private func chatRequest(_ items: [TranslationItem], target: String) async throws -> [TranslationItem] {
        try Task.checkCancellation()
        let json = try JSONEncoder().encode(items)
        let request = try ProviderTranslationService.makeChatCompletionRequest(
            text: String(decoding: json, as: UTF8.self), target: target, provider: provider,
            config: config, stream: false, batch: true
        )
        let response = try ProviderTranslationService.parseResponse(await send(request), provider: provider)
        let replies = try Self.numberedItems(response.text)
        // Validate against this request before merging out-of-order batches.
        let expected = Set(items.map(\.id))
        guard replies.allSatisfy({ expected.contains($0.id) }) else { throw ProviderTranslationError.badResponse }
        return replies
    }

    private func translateOrdered(_ items: [TranslationItem], target: String) async throws -> [TranslationItem] {
        let deepL = provider == .deepL
        // DeepL v2 allows 128 KiB and 50 strings per call.
        // Cloud Translation Basic v2 allows 128 strings and 100K bytes.
        let count = deepL ? 50 : 128
        let bytes = deepL ? 128 * 1024 : 100_000
        var pending = items[...]
        var result: [TranslationItem] = []
        while !pending.isEmpty {
            try Task.checkCancellation()
            var batch = pending.prefix(count)
            var request: URLRequest
            // Measure the actual escaped JSON including target and formatting flags.
            while true {
                let texts = batch.map(\.text)
                request = try deepL
                    ? ProviderTranslationService.makeDeepLRequest(texts: texts, target: target, config: config)
                    : ProviderTranslationService.makeGoogleCloudRequest(texts: texts, target: target, config: config)
                if let body = request.httpBody, body.count <= bytes { break }
                guard batch.count > 1 else { throw ProviderTranslationError.badResponse }
                batch = batch.prefix(batch.count / 2)
            }

            let data = try await send(request)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let payload = deepL ? json : json?["data"] as? [String: Any]
            // Neither service echoes ids. A partial array cannot be recovered by zipping.
            guard let entries = payload?["translations"] as? [[String: Any]], entries.count == batch.count else {
                throw ProviderTranslationError.badResponse
            }
            for (item, entry) in zip(batch, entries) {
                let text = entry[deepL ? "text" : "translatedText"] as? String
                result.append(TranslationItem(id: item.id, text: text ?? ""))
            }
            pending = pending.dropFirst(batch.count)
        }
        return result
    }

    // Locate a single JSON array in prose or a code fence. Brackets inside
    // quoted translations and escaped quotes must not affect its boundaries.
    static func numberedItems(_ text: String) throws -> [TranslationItem] {
        struct Reply: Decodable {
            let id: Int?
            let text: String?
        }
        var start = text.startIndex
        var depth = 0
        var quoted = false
        var escaped = false
        var result: [TranslationItem]?
        for i in text.indices {
            let character = text[i]
            if depth == 0 {
                if character == "[" { start = i; depth = 1 }
            } else if escaped {
                escaped = false
            } else if quoted && character == "\\" {
                escaped = true
            } else if character == "\"" {
                quoted.toggle()
            } else if !quoted && character == "[" {
                depth += 1
            } else if !quoted && character == "]" {
                depth -= 1
                if depth == 0, let items = try? JSONDecoder().decode([Reply].self, from: Data(text[start...i].utf8)) {
                    guard result == nil else { throw ProviderTranslationError.badResponse }
                    result = items.compactMap { reply in
                        guard let id = reply.id else { return nil }
                        return TranslationItem(id: id, text: reply.text ?? "")
                    }
                }
            }
        }
        guard let result else { throw ProviderTranslationError.badResponse }
        return result
    }
}
