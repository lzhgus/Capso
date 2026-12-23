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

    @Test("DeepL cache keys differentiate Free (:fx) and Pro endpoints without storing credentials")
    func deepLCacheKeyDifferentiatesFreeAndProWithoutStoringCredentials() {
        let freeDefault = ProviderTranslationService.cacheKey(
            text: "Hello",
            target: "zh-Hans",
            provider: .deepL,
            config: TranslationProviderConfiguration(apiKey: "secret-free-key:fx", endpoint: "", model: "")
        )
        let proDefault = ProviderTranslationService.cacheKey(
            text: "Hello",
            target: "zh-Hans",
            provider: .deepL,
            config: TranslationProviderConfiguration(apiKey: "secret-pro-key", endpoint: "", model: "")
        )
        let freeExplicit = ProviderTranslationService.cacheKey(
            text: "Hello",
            target: "zh-Hans",
            provider: .deepL,
            config: TranslationProviderConfiguration(
                apiKey: "other-key:fx",
                endpoint: "https://api-free.deepl.com/v2/translate",
                model: ""
            )
        )
        let proExplicit = ProviderTranslationService.cacheKey(
            text: "Hello",
            target: "zh-Hans",
            provider: .deepL,
            config: TranslationProviderConfiguration(
                apiKey: "other-pro-key",
                endpoint: "https://api.deepl.com/v2/translate",
                model: ""
            )
        )

        #expect(freeDefault != proDefault)
        #expect(freeDefault == freeExplicit)
        #expect(proDefault == proExplicit)
        #expect(freeDefault.endpoint == "https://api-free.deepl.com/v2/translate")
        #expect(proDefault.endpoint == "https://api.deepl.com/v2/translate")
        #expect(!freeDefault.endpoint.contains("secret-free-key"))
        #expect(!proDefault.endpoint.contains("secret-pro-key"))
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
        let taskFinished = AsyncStream<Void>.makeStream()

        var receivedPartial: String?
        do {
            // Simulate a streaming delta producer that yields a partial chunk then pauses until cancelled.
            // Scoped so breaking out of the loop immediately releases the stream and invokes onTermination.
            let stream = AsyncThrowingStream<ProviderTranslationResult, Error> { outerCont in
                let deltaStream = AsyncThrowingStream<String, Error> { deltaCont in
                    deltaCont.yield("你")
                }
                let task = Task {
                    defer { taskFinished.continuation.finish() }
                    do {
                        try await ProviderTranslationService.collectStreamingTranslationUpdates(
                            text: "Hello world",
                            deltaStream: deltaStream,
                            didCompleteCleanly: { false },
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

            for try await update in stream {
                receivedPartial = update.text
                // Break immediately after first partial delta (triggers onTermination -> task.cancel()).
                break
            }
        }
        // Deterministically await inner collector task exit without wall-clock sleeps.
        for await _ in taskFinished.stream {}

        #expect(receivedPartial == "你")
        #expect(cache.get(key) == nil)
        #expect(cache.count == 0)
    }

    // MARK: - Loopback StreamingSSEDelegate End-to-End Tests

    private final class MockSSELoopbackServer: @unchecked Sendable {
        enum Mode: Sendable {
            case completeWithDone([String])
            case completeWithAnthropicMessageStop([String])
            case prematureEOFWithoutDone([String])
            case httpError(statusCode: Int, body: String)
            case hangAfterFirstDelta(String)
        }

        private let listener: NWListener
        private let queue = DispatchQueue(label: "test.translation.sse.loopback", attributes: .concurrent)
        private let state: OSAllocatedUnfairLock<(mode: Mode, requests: Int, openConnections: [NWConnection])>
        let port: UInt16

        init(mode: Mode) async throws {
            let listener = try NWListener(using: .tcp, on: .any)
            self.listener = listener
            let state = OSAllocatedUnfairLock(initialState: (mode: mode, requests: 0, openConnections: [NWConnection]()))
            self.state = state
            let queue = self.queue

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
                    Self.readRequest(conn: conn, state: state, buffer: Data())
                }
                listener.start(queue: queue)
            }
        }

        var requestCount: Int { state.withLock { $0.requests } }

        func stop() {
            let conns = state.withLock { s -> [NWConnection] in
                let open = s.openConnections
                s.openConnections.removeAll()
                return open
            }
            for c in conns { c.cancel() }
            listener.cancel()
        }

        private static func readRequest(
            conn: NWConnection,
            state: OSAllocatedUnfairLock<(mode: Mode, requests: Int, openConnections: [NWConnection])>,
            buffer: Data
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
                        Self.sendResponse(conn: conn, state: state)
                        return
                    }
                }
                if !isComplete {
                    Self.readRequest(conn: conn, state: state, buffer: next)
                }
            }
        }

        private static func sseDeltaLine(_ delta: String) -> String {
            let escaped = delta
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            return "data: {\"choices\":[{\"delta\":{\"content\":\"\(escaped)\"}}]}\n\n"
        }

        private static func sendResponse(
            conn: NWConnection,
            state: OSAllocatedUnfairLock<(mode: Mode, requests: Int, openConnections: [NWConnection])>
        ) {
            let mode = state.withLock { s -> Mode in
                s.requests += 1
                return s.mode
            }

            switch mode {
            case .completeWithDone(let deltas):
                let body = deltas.map(sseDeltaLine).joined() + "data: [DONE]\n\n"
                let bodyData = Data(body.utf8)
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(bodyData)
                conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })

            case .completeWithAnthropicMessageStop(let deltas):
                let body = deltas.map(sseDeltaLine).joined() + "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
                let bodyData = Data(body.utf8)
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(bodyData)
                conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })

            case .prematureEOFWithoutDone(let deltas):
                let body = deltas.map(sseDeltaLine).joined()
                let bodyData = Data(body.utf8)
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(bodyData)
                conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })

            case .httpError(let statusCode, let body):
                let bodyData = Data(body.utf8)
                let header = "HTTP/1.1 \(statusCode) Error\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(bodyData)
                conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })

            case .hangAfterFirstDelta(let firstDelta):
                state.withLock { $0.openConnections.append(conn) }
                let chunk = sseDeltaLine(firstDelta)
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"
                let hexLen = String(chunk.utf8.count, radix: 16)
                let framed = "\(header)\(hexLen)\r\n\(chunk)\r\n"
                conn.send(content: Data(framed.utf8), isComplete: false, completion: .contentProcessed { _ in })
            }
        }
    }

    private static func makeLoopbackSSERequest(port: UInt16) -> URLRequest {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"stream":true}"#.utf8)
        return req
    }

    @Test("StreamingSSEDelegate caches complete [DONE] and Anthropic message_stop streams end-to-end")
    func streamingSSELoopbackCachesCompletedStreams() async throws {
        // 1. OpenAI-style [DONE]
        let doneServer = try await MockSSELoopbackServer(mode: .completeWithDone(["你", "好", "世界"]))
        defer { doneServer.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let cache = TranslationResponseCache(capacity: 16)
        let doneKey = TranslationCacheKey(
            provider: .openAICompatible,
            model: "gpt-4o-mini",
            targetLanguage: "zh-Hans",
            text: "Hello world",
            endpoint: "http://127.0.0.1:\(doneServer.port)/v1/chat/completions"
        )

        var results: [ProviderTranslationResult] = []
        for try await update in ProviderTranslationService.streamingTranslationUpdates(
            text: "Hello world",
            request: Self.makeLoopbackSSERequest(port: doneServer.port),
            cache: cache,
            cacheKey: doneKey,
            session: session
        ) {
            results.append(update)
        }
        #expect(results.last?.text == "你好世界")
        #expect(cache.get(doneKey)?.text == "你好世界")
        #expect(doneServer.requestCount == 1)

        // Second call serves directly from cache without hitting the loopback server.
        var cachedResults: [ProviderTranslationResult] = []
        for try await update in ProviderTranslationService.streamingTranslationUpdates(
            text: "Hello world",
            request: Self.makeLoopbackSSERequest(port: doneServer.port),
            cache: cache,
            cacheKey: doneKey,
            session: session
        ) {
            cachedResults.append(update)
        }
        #expect(cachedResults.map(\.text) == ["你好世界"])
        #expect(doneServer.requestCount == 1)

        // 2. Anthropic message_stop
        let stopServer = try await MockSSELoopbackServer(mode: .completeWithAnthropicMessageStop(["こ", "んにちは"]))
        defer { stopServer.stop() }
        let stopKey = TranslationCacheKey(
            provider: .openRouter,
            model: "claude",
            targetLanguage: "ja",
            text: "Hello",
            endpoint: "http://127.0.0.1:\(stopServer.port)/v1/chat/completions"
        )

        var stopResults: [ProviderTranslationResult] = []
        for try await update in ProviderTranslationService.streamingTranslationUpdates(
            text: "Hello",
            request: Self.makeLoopbackSSERequest(port: stopServer.port),
            cache: cache,
            cacheKey: stopKey,
            session: session
        ) {
            stopResults.append(update)
        }
        #expect(stopResults.last?.text == "こんにちは")
        #expect(cache.get(stopKey)?.text == "こんにちは")
    }

    @Test("StreamingSSEDelegate does NOT cache premature clean HTTP EOF without terminal [DONE] signal")
    func streamingSSELoopbackPrematureEOFNotCached() async throws {
        let server = try await MockSSELoopbackServer(mode: .prematureEOFWithoutDone(["Truncated ", "part"]))
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let cache = TranslationResponseCache(capacity: 16)
        let key = TranslationCacheKey(
            provider: .openAICompatible,
            model: "gpt-4o-mini",
            targetLanguage: "zh-Hans",
            text: "Full paragraph",
            endpoint: "http://127.0.0.1:\(server.port)/v1/chat/completions"
        )

        var updates: [ProviderTranslationResult] = []
        for try await update in ProviderTranslationService.streamingTranslationUpdates(
            text: "Full paragraph",
            request: Self.makeLoopbackSSERequest(port: server.port),
            cache: cache,
            cacheKey: key,
            session: session
        ) {
            updates.append(update)
        }

        #expect(updates.last?.text == "Truncated part")
        #expect(cache.get(key) == nil)
        #expect(cache.count == 0)
    }

    @Test("StreamingSSEDelegate preserves verbatim non-2xx HTTP error bodies and bounds oversized bodies to 4 KiB")
    func streamingSSELoopbackPreservesBoundedHTTPErrorBody() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. Verbatim error body with format tokens (% / %@) and newlines
        let verbatimBody = "Rate limit 100% %@ exceeded\nRetry after 5s"
        let errServer = try await MockSSELoopbackServer(mode: .httpError(statusCode: 429, body: verbatimBody))
        defer { errServer.stop() }

        let cache = TranslationResponseCache(capacity: 16)
        let key = TranslationCacheKey(
            provider: .openAICompatible,
            model: "gpt-4o-mini",
            targetLanguage: "zh-Hans",
            text: "Hello",
            endpoint: "http://127.0.0.1:\(errServer.port)/v1/chat/completions"
        )

        do {
            for try await _ in ProviderTranslationService.streamingTranslationUpdates(
                text: "Hello",
                request: Self.makeLoopbackSSERequest(port: errServer.port),
                cache: cache,
                cacheKey: key,
                session: session
            ) {}
            Issue.record("Expected HTTP 429 error")
        } catch let error as ProviderTranslationError {
            #expect(error == .httpStatus(429, verbatimBody))
        }
        #expect(cache.count == 0)

        // 2. Oversized error body is capped at 4 KiB
        let oversizedBody = String(repeating: "E", count: 10_000)
        let bigServer = try await MockSSELoopbackServer(mode: .httpError(statusCode: 502, body: oversizedBody))
        defer { bigServer.stop() }

        do {
            for try await _ in ProviderTranslationService.streamingTranslationUpdates(
                text: "Hello",
                request: Self.makeLoopbackSSERequest(port: bigServer.port),
                cache: cache,
                cacheKey: key,
                session: session
            ) {}
            Issue.record("Expected HTTP 502 error")
        } catch let error as ProviderTranslationError {
            if case .httpStatus(let code, let body) = error {
                #expect(code == 502)
                #expect(body.utf8.count == 4 * 1024)
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("StreamingSSEDelegate mid-stream cancellation over loopback does not poison cache")
    func streamingSSELoopbackCancellationDoesNotPoisonCache() async throws {
        let server = try await MockSSELoopbackServer(mode: .hangAfterFirstDelta("部分"))
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let cache = TranslationResponseCache(capacity: 16)
        let key = TranslationCacheKey(
            provider: .openAICompatible,
            model: "gpt-4o-mini",
            targetLanguage: "zh-Hans",
            text: "Cancel me",
            endpoint: "http://127.0.0.1:\(server.port)/v1/chat/completions"
        )
        let finished = AsyncStream<Void>.makeStream()

        var partial: String?
        for try await update in ProviderTranslationService.streamingTranslationUpdates(
            text: "Cancel me",
            request: Self.makeLoopbackSSERequest(port: server.port),
            cache: cache,
            cacheKey: key,
            session: session,
            onTaskFinished: { finished.continuation.finish() }
        ) {
            partial = update.text
            break
        }
        for await _ in finished.stream {}

        #expect(partial == "部分")
        #expect(cache.get(key) == nil)
        #expect(cache.count == 0)
    }
}
