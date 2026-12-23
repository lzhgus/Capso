import Foundation
import Network
import os
import SharedKit
import Testing
@testable import TranslationKit

@Suite("TranslationResponseCache & ProviderTranslationService Batching")
struct TranslationCacheAndBatchTests {

    // MARK: - TranslationTextHash & Cache Key

    @Test("TranslationTextHash normalizes CRLF, CR, and outer whitespace while preserving internal differences")
    func textHashNormalization() {
        let h1 = TranslationTextHash.compute(for: "Hello\nWorld")
        let h2 = TranslationTextHash.compute(for: "  Hello\r\nWorld\n  ")
        let h3 = TranslationTextHash.compute(for: "\tHello\rWorld\r\n")
        let h4 = TranslationTextHash.compute(for: "Hello  World")
        let h5 = TranslationTextHash.compute(for: "HelloWorld")

        #expect(h1 == h2)
        #expect(h1 == h3)
        #expect(h1 != h4)
        #expect(h1 != h5)
    }

    @Test("TranslationCacheKey differentiates provider, model, targetLanguage, endpoint, and text")
    func cacheKeyDifferentiation() {
        let base = TranslationCacheKey(provider: .openAICompatible, model: "gpt-4o-mini", targetLanguage: "zh-Hans", text: "Hello", endpoint: "https://a.example.com/v1")
        let diffProvider = TranslationCacheKey(provider: .deepSeek, model: "gpt-4o-mini", targetLanguage: "zh-Hans", text: "Hello", endpoint: "https://a.example.com/v1")
        let diffModel = TranslationCacheKey(provider: .openAICompatible, model: "gpt-4o", targetLanguage: "zh-Hans", text: "Hello", endpoint: "https://a.example.com/v1")
        let diffTarget = TranslationCacheKey(provider: .openAICompatible, model: "gpt-4o-mini", targetLanguage: "ja", text: "Hello", endpoint: "https://a.example.com/v1")
        let diffText = TranslationCacheKey(provider: .openAICompatible, model: "gpt-4o-mini", targetLanguage: "zh-Hans", text: "World", endpoint: "https://a.example.com/v1")
        let diffEndpoint = TranslationCacheKey(provider: .openAICompatible, model: "gpt-4o-mini", targetLanguage: "zh-Hans", text: "Hello", endpoint: "https://b.example.com/v1")

        #expect(base != diffProvider)
        #expect(base != diffModel)
        #expect(base != diffTarget)
        #expect(base != diffText)
        #expect(base != diffEndpoint)
    }

    // MARK: - LRU Cache Semantics

    @Test("TranslationResponseCache evicts least recently used entry on capacity overflow")
    func lruEvictionOrder() {
        let cache = TranslationResponseCache(capacity: 3)
        let k1 = TranslationCacheKey(provider: .custom, model: "m", targetLanguage: "zh-Hans", text: "one")
        let k2 = TranslationCacheKey(provider: .custom, model: "m", targetLanguage: "zh-Hans", text: "two")
        let k3 = TranslationCacheKey(provider: .custom, model: "m", targetLanguage: "zh-Hans", text: "three")
        let k4 = TranslationCacheKey(provider: .custom, model: "m", targetLanguage: "zh-Hans", text: "four")

        cache.set(ProviderTranslationResult(text: "一", detectedSource: "en"), for: k1)
        cache.set(ProviderTranslationResult(text: "二", detectedSource: "en"), for: k2)
        cache.set(ProviderTranslationResult(text: "三", detectedSource: "en"), for: k3)

        // Promote k1 to MRU; now LRU order is k2 (oldest), k3, k1 (newest).
        #expect(cache.get(k1)?.text == "一")

        // Inserting k4 must evict k2.
        cache.set(ProviderTranslationResult(text: "四", detectedSource: "en"), for: k4)

        #expect(cache.count == 3)
        #expect(cache.get(k2) == nil)
        #expect(cache.get(k1)?.text == "一")
        #expect(cache.get(k3)?.text == "三")
        #expect(cache.get(k4)?.text == "四")

        let stats = cache.stats
        #expect(stats.hits == 4)
        #expect(stats.misses == 1)
        #expect(stats.evictions == 1)
        #expect(abs(stats.hitRate - 0.8) < 1e-6)
    }

    @Test("TranslationResponseCache enforces byte budget and skips oversized entries without flushing")
    func byteBudgetAndOversizedItem() {
        let cache = TranslationResponseCache(capacity: 10, maxTotalUTF8Bytes: 12)
        let k1 = TranslationCacheKey(provider: .custom, model: "m", targetLanguage: "en", text: "a")
        let k2 = TranslationCacheKey(provider: .custom, model: "m", targetLanguage: "en", text: "b")
        let k3 = TranslationCacheKey(provider: .custom, model: "m", targetLanguage: "en", text: "c")
        let kBig = TranslationCacheKey(provider: .custom, model: "m", targetLanguage: "en", text: "big")

        cache.set(ProviderTranslationResult(text: "123456", detectedSource: nil), for: k1) // 6 bytes
        cache.set(ProviderTranslationResult(text: "abcdef", detectedSource: nil), for: k2) // 6 bytes -> total 12
        #expect(cache.count == 2)
        #expect(cache.stats.totalUTF8Bytes == 12)

        // Oversized (20 bytes > 12) must not flush k1/k2.
        cache.set(ProviderTranslationResult(text: String(repeating: "x", count: 20), detectedSource: nil), for: kBig)
        #expect(cache.count == 2)
        #expect(cache.get(kBig) == nil)
        #expect(cache.get(k1)?.text == "123456") // promotes k1, so k2 is now LRU

        // Adding k3 (6 bytes) evicts k2 (LRU) to stay within 12 bytes.
        cache.set(ProviderTranslationResult(text: "zzzzzz", detectedSource: nil), for: k3)
        #expect(cache.count == 2)
        #expect(cache.get(k2) == nil)
        #expect(cache.get(k1)?.text == "123456")
        #expect(cache.get(k3)?.text == "zzzzzz")
    }

    @Test("TranslationResponseCache handles updates, removal, clear, and zero capacity")
    func updatesRemovalAndZeroCapacity() {
        let cache = TranslationResponseCache(capacity: 2)
        let k1 = TranslationCacheKey(provider: .custom, model: "m", targetLanguage: "en", text: "hi")
        cache.set(ProviderTranslationResult(text: "v1", detectedSource: "zh"), for: k1)
        cache.set(ProviderTranslationResult(text: "v2", detectedSource: "zh"), for: k1)
        #expect(cache.count == 1)
        #expect(cache.get(k1)?.text == "v2")

        cache.remove(k1)
        #expect(cache.count == 0)
        #expect(cache.get(k1) == nil)

        cache.set(ProviderTranslationResult(text: "v3", detectedSource: nil), for: k1)
        cache.removeAll()
        #expect(cache.count == 0)
        #expect(cache.stats.totalUTF8Bytes == 0)

        let zero = TranslationResponseCache(capacity: 0)
        zero.set(ProviderTranslationResult(text: "v", detectedSource: nil), for: k1)
        #expect(zero.count == 0)
        #expect(zero.get(k1) == nil)
    }

    @Test("TranslationResponseCache is thread-safe under high concurrent contention")
    func concurrentAccessSafety() async {
        let cache = TranslationResponseCache(capacity: 32)
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for i in 0..<400 {
                        let text = "key-\((worker * 7 + i) % 64)"
                        let key = TranslationCacheKey(provider: .custom, model: "m", targetLanguage: "zh-Hans", text: text)
                        if i % 3 == 0 {
                            cache.set(ProviderTranslationResult(text: "val-\(text)", detectedSource: "en"), for: key)
                        } else {
                            if let hit = cache.get(key) {
                                #expect(hit.text == "val-\(text)")
                            }
                        }
                    }
                }
            }
        }
        #expect(cache.count <= 32)
    }

    // MARK: - Loopback HTTP Integration Tests

    private final class MockTranslationServer: @unchecked Sendable {
        struct State {
            var requestCount: Int = 0
            var activeRequests: Int = 0
            var peakActiveRequests: Int = 0
            var failOnText: String?
        }

        private let listener: NWListener
        private let queue = DispatchQueue(label: "test.translation.loopback", attributes: .concurrent)
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let responseDelayMs: Int
        let port: UInt16

        init(responseDelayMs: Int = 0, failOnText: String? = nil) async throws {
            self.responseDelayMs = responseDelayMs
            self.state.withLock { $0.failOnText = failOnText }

            let listener = try NWListener(using: .tcp, on: .any)
            self.listener = listener
            let queue = self.queue
            let state = self.state
            let delayMs = self.responseDelayMs

            self.port = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                listener.stateUpdateHandler = { listenerState in
                    switch listenerState {
                    case .ready:
                        if resumed.withLock({ let f = !$0; $0 = true; return f }) {
                            cont.resume(returning: listener.port?.rawValue ?? 0)
                        }
                    case .failed(let err):
                        if resumed.withLock({ let f = !$0; $0 = true; return f }) {
                            cont.resume(throwing: err)
                        }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { conn in
                    conn.start(queue: queue)
                    Self.handleConnection(conn, queue: queue, state: state, delayMs: delayMs)
                }
                listener.start(queue: queue)
            }
        }

        var requestCount: Int { state.withLock { $0.requestCount } }
        var peakActiveRequests: Int { state.withLock { $0.peakActiveRequests } }

        func stop() {
            listener.cancel()
        }

        private static func handleConnection(
            _ conn: NWConnection,
            queue: DispatchQueue,
            state: OSAllocatedUnfairLock<State>,
            delayMs: Int,
            buffer: Data = Data()
        ) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, _ in
                var next = buffer
                if let data { next.append(data) }
                if let headerEnd = next.range(of: Data("\r\n\r\n".utf8)) {
                    let headerStr = String(data: next[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
                    var contentLength = 0
                    for line in headerStr.split(separator: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            contentLength = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                    }
                    let bodyStart = headerEnd.upperBound
                    if next.count - bodyStart >= contentLength {
                        let bodyData = next[bodyStart..<(bodyStart + contentLength)]
                        let isStream = headerStr.contains("/stream")
                        Self.respond(
                            conn: conn,
                            bodyData: Data(bodyData),
                            isStream: isStream,
                            queue: queue,
                            state: state,
                            delayMs: delayMs
                        )
                        return
                    }
                }
                if !isComplete {
                    Self.handleConnection(conn, queue: queue, state: state, delayMs: delayMs, buffer: next)
                }
            }
        }

        private static func respond(
            conn: NWConnection,
            bodyData: Data,
            isStream: Bool,
            queue: DispatchQueue,
            state: OSAllocatedUnfairLock<State>,
            delayMs: Int
        ) {
            let userText: String = {
                guard let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                      let messages = obj["messages"] as? [[String: Any]],
                      let user = messages.last?["content"] as? String else {
                    return ""
                }
                return user
            }()

            let shouldFail: Bool = state.withLock { s in
                s.requestCount += 1
                s.activeRequests += 1
                if s.activeRequests > s.peakActiveRequests {
                    s.peakActiveRequests = s.activeRequests
                }
                return s.failOnText == userText
            }

            let sendReply: @Sendable () -> Void = {
                state.withLock { $0.activeRequests -= 1 }
                if shouldFail {
                    let errBody = Data("injected failure".utf8)
                    let header = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\nContent-Length: \(errBody.count)\r\nConnection: close\r\n\r\n"
                    var response = Data(header.utf8)
                    response.append(errBody)
                    conn.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                    return
                }

                let translated = "TR[\(userText.trimmingCharacters(in: .whitespacesAndNewlines))]"
                let escaped = translated
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                    .replacingOccurrences(of: "\n", with: "\\n")

                let payload: Data
                let contentType: String
                if isStream {
                    contentType = "text/event-stream"
                    let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"\(escaped)\"}}]}\n\ndata: [DONE]\n\n"
                    payload = Data(sse.utf8)
                } else {
                    contentType = "application/json"
                    let json = "{\"choices\":[{\"message\":{\"content\":\"\(escaped)\"}}]}"
                    payload = Data(json.utf8)
                }

                let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
                var response = Data(header.utf8)
                response.append(payload)
                conn.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            }

            if delayMs > 0 {
                queue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: sendReply)
            } else {
                sendReply()
            }
        }
    }

    @Test("translate uses cache when opted in and bypasses cache by default")
    func optInTranslateCaching() async throws {
        let server = try await MockTranslationServer()
        defer { server.stop() }

        let config = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(server.port)/chat",
            model: "local-test"
        )

        // Default (cache: nil) hits server every time.
        let r1 = try await ProviderTranslationService.translate(text: "Hello", target: "zh-Hans", provider: .custom, config: config)
        let r2 = try await ProviderTranslationService.translate(text: "Hello", target: "zh-Hans", provider: .custom, config: config)
        #expect(r1.text == "TR[Hello]")
        #expect(r2.text == "TR[Hello]")
        #expect(server.requestCount == 2)

        // Opt-in cache hits server once, then serves normalized duplicate from cache.
        let cache = TranslationResponseCache(capacity: 16)
        let c1 = try await ProviderTranslationService.translate(text: "Hello\nWorld", target: "zh-Hans", provider: .custom, config: config, cache: cache)
        let c2 = try await ProviderTranslationService.translate(text: "  Hello\r\nWorld  ", target: "zh-Hans", provider: .custom, config: config, cache: cache)
        #expect(c1.text == "TR[Hello\nWorld]")
        #expect(c2 == c1)
        #expect(server.requestCount == 3)
        #expect(cache.stats.hits == 1)
        #expect(cache.stats.misses == 1)
    }

    @Test("translationUpdates caches results when opted in")
    func optInStreamingCache() async throws {
        let server = try await MockTranslationServer()
        defer { server.stop() }

        let config = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(server.port)/chat",
            model: "local-test"
        )
        let cache = TranslationResponseCache(capacity: 16)

        var firstUpdates: [ProviderTranslationResult] = []
        for try await update in ProviderTranslationService.translationUpdates(
            text: "Stream me",
            target: "zh-Hans",
            provider: .custom,
            config: config,
            cache: cache
        ) {
            firstUpdates.append(update)
        }
        #expect(firstUpdates.last?.text == "TR[Stream me]")
        #expect(server.requestCount == 1)

        var secondUpdates: [ProviderTranslationResult] = []
        for try await update in ProviderTranslationService.translationUpdates(
            text: "Stream me",
            target: "zh-Hans",
            provider: .custom,
            config: config,
            cache: cache
        ) {
            secondUpdates.append(update)
        }
        #expect(secondUpdates.count == 1)
        #expect(secondUpdates.first?.text == "TR[Stream me]")
        #expect(server.requestCount == 1)
        #expect(cache.stats.hits == 1)
    }

    @Test("translateBatch coalesces duplicates, bounds concurrency, integrates cache, and preserves exact order")
    func translateBatchDedupConcurrencyAndCache() async throws {
        let server = try await MockTranslationServer(responseDelayMs: 35)
        defer { server.stop() }

        let config = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(server.port)/chat",
            model: "local-test"
        )
        let cache = TranslationResponseCache(capacity: 64)

        // 16 regions with only 6 unique normalized strings.
        let inputs = [
            "Alpha", "Beta", "Alpha", "Gamma",
            "Delta", "Beta\r\n", "Epsilon", "Zeta",
            "  Alpha ", "Gamma", "Delta", "Epsilon",
            "Beta", "Zeta", "Alpha", "Gamma",
        ]

        let results = try await ProviderTranslationService.translateBatch(
            inputs,
            target: "zh-Hans",
            provider: .custom,
            config: config,
            maxConcurrency: 3,
            cache: cache
        )

        #expect(results.count == inputs.count)
        for (input, result) in zip(inputs, results) {
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(result.text == "TR[\(trimmed)]")
        }
        // Only 6 unique network calls fired despite 16 input regions.
        #expect(server.requestCount == 6)
        // Bounded concurrency observed: > 1 and never exceeding maxConcurrency (3).
        #expect(server.peakActiveRequests >= 2)
        #expect(server.peakActiveRequests <= 3)

        // Second batch: 4 cached + 2 brand-new unique strings -> only 2 new requests.
        let secondInputs = ["Alpha", "NewOne", "Beta", "NewTwo", "NewOne", "Zeta"]
        let secondResults = try await ProviderTranslationService.translateBatch(
            secondInputs,
            target: "zh-Hans",
            provider: .custom,
            config: config,
            maxConcurrency: 3,
            cache: cache
        )
        #expect(secondResults.map(\.text) == [
            "TR[Alpha]", "TR[NewOne]", "TR[Beta]", "TR[NewTwo]", "TR[NewOne]", "TR[Zeta]",
        ])
        #expect(server.requestCount == 8)
    }

    @Test("translateBatch propagates errors and respects offline policy")
    func translateBatchErrorsAndOffline() async throws {
        let server = try await MockTranslationServer(responseDelayMs: 10, failOnText: "BOOM")
        defer { server.stop() }

        let config = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(server.port)/chat",
            model: "local-test"
        )

        await #expect(throws: ProviderTranslationError.offline) {
            _ = try await ProviderTranslationService.translateBatch(
                ["Hello"],
                target: "zh-Hans",
                provider: .custom,
                config: config,
                networkPolicy: NetworkPolicy(isOffline: true)
            )
        }

        do {
            _ = try await ProviderTranslationService.translateBatch(
                ["One", "BOOM", "Three"],
                target: "zh-Hans",
                provider: .custom,
                config: config,
                maxConcurrency: 2
            )
            Issue.record("Expected HTTP 500 error")
        } catch let error as ProviderTranslationError {
            if case .httpStatus(let code, _) = error {
                #expect(code == 500)
            } else {
                Issue.record("Unexpected ProviderTranslationError: \(error)")
            }
        }
    }

    @Test("distinct custom endpoints sharing a cache and model do not collide")
    func distinctCustomEndpointsDoNotCollideInSharedCache() async throws {
        let serverA = try await MockTranslationServer()
        defer { serverA.stop() }
        let serverB = try await MockTranslationServer()
        defer { serverB.stop() }

        let configA = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(serverA.port)/chat",
            model: "shared-model"
        )
        let configB = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(serverB.port)/chat",
            model: "shared-model"
        )

        let sharedCache = TranslationResponseCache(capacity: 16)
        _ = try await ProviderTranslationService.translate(
            text: "Hello",
            target: "zh-Hans",
            provider: .custom,
            config: configA,
            cache: sharedCache
        )
        #expect(serverA.requestCount == 1)
        #expect(serverB.requestCount == 0)

        // Same text/model/provider/target on a different custom endpoint must miss cache and hit serverB.
        _ = try await ProviderTranslationService.translate(
            text: "Hello",
            target: "zh-Hans",
            provider: .custom,
            config: configB,
            cache: sharedCache
        )
        #expect(serverA.requestCount == 1)
        #expect(serverB.requestCount == 1)
        #expect(sharedCache.count == 2)

        // Batch translation on configA must hit serverA's entry without touching serverB.
        let batchA = try await ProviderTranslationService.translateBatch(
            ["Hello"],
            target: "zh-Hans",
            provider: .custom,
            config: configA,
            cache: sharedCache
        )
        #expect(batchA.map(\.text) == ["TR[Hello]"])
        #expect(serverA.requestCount == 1)
        #expect(serverB.requestCount == 1)
    }

    @Test("cancelling streaming translationUpdates mid-stream does not cache truncated partial text")
    func cancelledStreamingDoesNotPoisonCache() async throws {
        let cache = TranslationResponseCache(capacity: 16)
        let key = TranslationCacheKey(
            provider: .openAICompatible,
            model: "gpt-4o-mini",
            targetLanguage: "zh-Hans",
            text: "Hello world",
            endpoint: "https://api.openai.com/v1/chat/completions"
        )

        // Simulate a streaming delta producer that yields a partial chunk then pauses until cancelled.
        let stream = AsyncThrowingStream<ProviderTranslationResult, Error> { outerCont in
            let deltaStream = AsyncThrowingStream<String, Error> { deltaCont in
                deltaCont.yield("你")
                // Leave stream open until terminated (simulating mid-stream cancellation).
                deltaCont.onTermination = { _ in
                    deltaCont.finish()
                }
            }
            let task = Task {
                do {
                    try await ProviderTranslationService.collectStreamingTranslationUpdates(
                        text: "Hello world",
                        deltaStream: deltaStream,
                        cache: cache,
                        cacheKey: key,
                        continuation: outerCont
                    )
                    outerCont.finish()
                } catch {
                    outerCont.finish(throwing: error)
                }
            }
            outerCont.onTermination = { _ in
                task.cancel()
            }
        }

        var receivedPartial: String?
        for try await update in stream {
            receivedPartial = update.text
            // Break immediately after first partial delta (triggers onTermination -> task.cancel()).
            break
        }
        // Allow onTermination cancellation to settle.
        try await Task.sleep(nanoseconds: 20_000_000)

        #expect(receivedPartial == "你")
        #expect(cache.get(key) == nil)
        #expect(cache.count == 0)
    }
}
