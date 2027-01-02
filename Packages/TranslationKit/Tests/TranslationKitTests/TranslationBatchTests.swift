import Foundation
import SharedKit
import Testing
@testable import TranslationKit

private actor FakeBatchSession: TranslationBatchSession {
    var calls: [[TranslationItem]] = []
    let reply: @Sendable ([TranslationItem]) -> [TranslationItem]

    init(reply: @escaping @Sendable ([TranslationItem]) -> [TranslationItem]) {
        self.reply = reply
    }

    func translate(_ items: [TranslationItem], target: String) -> [TranslationItem] {
        calls.append(items)
        return reply(items)
    }
}

struct TranslationBatchTests {
    // Transport tests have no image geometry.
    private func blocks(_ texts: [String]) -> [TranslationBlock] {
        TranslationTextLayout.blocks(texts.map { .init(text: $0, frame: .zero) })
    }

    @Test func skipAndDeduplicate() async throws {
        let input = blocks(["保存", "123.50%", "https://example.org", "a@example.org", "docs/file.txt",
                            "Hello world", "保存", "打开", "let x = 42", "www.example.org", "✧"])
        let fake = FakeBatchSession { $0.reversed().map { .init(id: $0.id, text: "word \($0.id)") } }
        let result = try await TranslationBatch.translate(input, target: "en", using: fake)
        #expect(await fake.calls.map { $0.map(\.text) } == [["保存", "打开"]])
        #expect(result.map(\.translation) == ["word 0", nil, nil, nil, nil, nil, "word 0", "word 7", nil, nil, nil])
    }

    @Test func retryOnlyAffectedIDs() async throws {
        let fake = FakeBatchSession { items in
            if items.count == 1 { return [.init(id: items[0].id, text: "fixed")] }
            return [.init(id: 1, text: "one"), .init(id: 2, text: "two"), .init(id: 1, text: "other")]
        }
        let result = try await TranslationBatch.translate(blocks(["打包", "解压", "离开"]), target: "en", using: fake)
        #expect(result.map(\.translation) == ["fixed", "fixed", "two"])
        #expect(await fake.calls.map { $0.map(\.id) } == [[0, 1, 2], [0], [1]])
    }

    @Test(arguments: [[], [9], [0, 0], [0]])
    func invalidReplyFailsAfterOneRetry(ids: [Int]) async {
        let fake = FakeBatchSession { _ in ids.map { .init(id: $0, text: ids == [0] ? " \n" : "wrong") } }
        await #expect(throws: ProviderTranslationError.badResponse) {
            try await TranslationBatch.translate(blocks(["离开"]), target: "en", using: fake)
        }
        #expect(await fake.calls.count == 2)
    }

    private let config = TranslationProviderConfiguration(apiKey: "fake", endpoint: "https://example.org", model: "test")

    @Test(arguments: [TranslationProviderKind.custom, .deepSeek, .openAICompatible, .openRouter])
    func fencedJSON(provider: TranslationProviderKind) async throws {
        let session = ProviderBatchSession(provider: provider, config: config) { request in
            let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            let messages = try #require(body["messages"] as? [[String: String]])
            #expect(messages[0]["content"]!.contains("never"))
            let items = try JSONDecoder().decode([TranslationItem].self, from: Data(messages[1]["content"]!.utf8))
            #expect(items.map(\.id) == [0, 1])
            let answer = "Sure!\n```json\n[{\"id\":1,\"text\":\"[OK]\"},{\"id\":0,\"text\":\"Exit\"}]\n```\nDone"
            return try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": answer]]]])
        }
        let result = try await TranslationBatch.translate(blocks(["退出", "好"]), target: "en", using: session)
        #expect(result.map(\.translation) == ["Exit", "[OK]"])
    }

    @Test(arguments: [TranslationProviderKind.deepL, .googleCloud])
    func orderedArrays(provider: TranslationProviderKind) async throws {
        let limit = provider == .deepL ? 50 : 128
        let session = ProviderBatchSession(provider: provider, config: config) { request in
            let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            let key = provider == .deepL ? "text" : "q"
            let array = try #require(body[key] as? [String])
            #expect(array.count <= limit)
            #expect(request.httpBody!.count <= (provider == .deepL ? 131072 : 100000))
            let field = provider == .deepL ? "text" : "translatedText"
            let results = array.map { [field: "ok" + $0] }
            let payload: [String: Any] = ["translations": results]
            let response: [String: Any] = provider == .deepL ? payload : ["data": payload]
            return try JSONSerialization.data(withJSONObject: response)
        }
        let items = (0...limit).map { TranslationItem(id: $0, text: "行\($0)") }
        let long = (0..<3).map { TranslationItem(id: $0, text: String(repeating: "文\"", count: 14000)) }
        for batch in [items, long] {
            let output = try await session.translate(batch, target: "en")
            #expect(output.map(\.id) == batch.map(\.id))
            #expect(output.map(\.text) == batch.map { "ok" + $0.text })
        }
    }

    @Test func neverZipPartialResponses() async {
        let session = ProviderBatchSession(provider: .deepL, config: config) { _ in
            Data(#"{"translations":[{"text":"second"}]}"#.utf8)
        }
        await #expect(throws: ProviderTranslationError.badResponse) {
            try await TranslationBatch.translate(blocks(["打包", "解压"]), target: "en", using: session)
        }
    }

    @Test func shiftedIDsCannotReuseApparentlyValidResults() async {
        let session = FakeBatchSession { items in
            if items.count == 1 { return [.init(id: items[0].id, text: "fixed")] }
            return [.init(id: 1, text: "first"), .init(id: 2, text: "second")]
        }
        await #expect(throws: ProviderTranslationError.badResponse) {
            try await TranslationBatch.translate(blocks(["打包", "解压"]), target: "en", using: session)
        }
    }

    @Test func missingFieldIsRetriedInIsolation() async throws {
        let session = ProviderBatchSession(provider: .custom, config: config) { request in
            let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            let messages = try #require(body["messages"] as? [[String: String]])
            let items = try JSONDecoder().decode([TranslationItem].self, from: Data(messages[1]["content"]!.utf8))
            let answer: String
            if items.count == 2 {
                answer = #"[{"text":"missing"},{"id":1,"text":"Open"}]"#
            } else {
                #expect(items.map(\.id) == [0])
                answer = #"[{"id":0,"text":"Exit"}]"#
            }
            return try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": answer]]]])
        }
        let result = try await TranslationBatch.translate(blocks(["退出", "打开"]), target: "en", using: session)
        #expect(result.map(\.translation) == ["Exit", "Open"])
    }

    @Test func sameScriptPathsAndCodeNeverLeaveDevice() async throws {
        let session = FakeBatchSession { $0 }
        let input = blocks(["正在加载", "~/notes.txt", "a@b.org", "漢字轉換", "123", "print(value)"])
        let result = try await TranslationBatch.translate(input, target: "zh-Hans", using: session)
        #expect(result.compactMap(\.translation) == ["漢字轉換"])
        #expect(await session.calls.flatMap { $0.map(\.text) } == ["漢字轉換"])
    }

    @Test func rejectsAmbiguousArrays() {
        #expect(throws: ProviderTranslationError.badResponse) {
            try ProviderBatchSession.numberedItems(#"[{"id":1,"text":"A"}] [{"id":1,"text":"B"}]"#)
        }
    }
}
