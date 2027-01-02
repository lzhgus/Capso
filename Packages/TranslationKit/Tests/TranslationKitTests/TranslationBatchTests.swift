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
            if items.count == 2 { return items.reversed().map { .init(id: $0.id, text: "fixed") } }
            return [.init(id: 1, text: "one"), .init(id: 2, text: "two"), .init(id: 1, text: "other")]
        }
        let result = try await TranslationBatch.translate(blocks(["打包", "解压", "离开"]), target: "en", using: fake)
        #expect(result.map(\.translation) == ["fixed", "fixed", "two"])
        #expect(await fake.calls.map { $0.map(\.id) } == [[0, 1, 2], [0, 1]])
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

    @Test func shortcutsUnitsAndListMarkers() async throws {
        let session = FakeBatchSession { $0 }
        let input = blocks(["⌘N", "⇧⌘P", "Ctrl+C", "Ctrl+Shift+S", "A", "5 GB", "100 ms", "$8/mo", "2.5 GHz", "€1O.5O",
                            "• Water the field", "2. Water the field", "3、Pick the fruit", "5 apples"])
        let output = try await TranslationBatch.translate(input, target: "zh-Hans", using: session)
        #expect(await session.calls.map { $0.map(\.text) } == [["Water the field", "Pick the fruit", "5 apples"]])
        #expect(output.map(\.text) == input.map(\.text))
    }

    @Test func identifiersAndTimesAreLiteralButLocalUnitsTranslate() async throws {
        let session = FakeBatchSession { $0 }
        let input = blocks(["7:26 PM", "09:07", "10:03:07 am", "2030-04-18", "2030年4月18日", "5/2/30",
                            "B-8053", "AB7452", "9 度", "3 个", "5分钟", "12公里", "14 GB", "▲ New growth"])
        let result = try await TranslationBatch.translate(input, target: "en", using: session)
        #expect(await session.calls.flatMap { $0.map(\.text) } == ["9 度", "3 个", "5分钟", "12公里"])
        #expect(result.map(\.text) == input.map(\.text))
    }

    @Test func oneRepairForAllInvalidItems() async throws {
        let input = blocks((0..<53).map { "花园\($0)" })
        let fake = FakeBatchSession { items in
            if items.count == 53 {
                return [items[0], items[1], items[1], .init(id: 2, text: " ")]
            }
            return items.reversed()
        }
        let output = try await TranslationBatch.translate(input, target: "en", using: fake)
        #expect(output.map(\.text) == input.map(\.text))
        #expect(await fake.calls.map(\.count) == [53, 52])
    }

    @Test(.timeLimit(.minutes(1))) func limitsChatRequestsAndCancelsSiblings() async throws {
        let short = (0..<84).map { TranslationItem(id: $0, text: "Item \($0)") }
        let long = (84..<87).map { TranslationItem(id: $0, text: String(repeating: "文", count: 2100)) }
        let http = ChatHTTP()
        let session = ProviderBatchSession(provider: .custom, config: config, send: http.send)
        let result = try await session.translate(short + long, target: "en")
        #expect(result.map(\.id).sorted() == Array(0..<87))
        #expect(await http.maximum == 2)
        #expect(await http.counts.sorted() == [1, 1, 5, 40, 40])

        let failing = ChatHTTP(fail: true)
        let failingSession = ProviderBatchSession(provider: .custom, config: config, send: failing.send)
        await #expect(throws: ProviderTranslationError.badResponse) {
            try await failingSession.translate(short, target: "en")
        }
        #expect(await failing.cancelled == 1)
        #expect(await failing.counts.count == 2)
    }
}

private actor ChatHTTP {
    private let secondRequest = AsyncStream<Void>.makeStream()
    let fail: Bool
    var counts: [Int] = []
    var maximum = 0
    var active = 0
    var cancelled = 0

    init(fail: Bool = false) { self.fail = fail }

    func send(_ request: URLRequest) async throws -> Data {
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: String]])
        let json = try #require(messages.last?["content"])
        let items = try JSONDecoder().decode([TranslationItem].self, from: Data(json.utf8))
        counts.append(items.count)
        active += 1
        defer { active -= 1 }
        maximum = max(maximum, active)
        #expect(items.count <= 40)
        #expect(items.reduce(0) { $0 + $1.text.count } <= 4000)
        // Keep the first request in flight until the second arrives. On
        // failure only cancellation of the task group can release it.
        if counts.count == 1 {
            for await _ in secondRequest.stream {}
            if Task.isCancelled {
                cancelled += 1
                throw CancellationError()
            }
        } else if counts.count == 2 {
            if fail { throw ProviderTranslationError.badResponse }
            secondRequest.continuation.finish()
        }
        return try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": json]]]])
    }
}
