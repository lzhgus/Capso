import Foundation
import Network
import os
import Testing
import SharedKit
@testable import TranslationKit

@Suite("Translation provider requests")
struct TranslationProviderRequestTests {
    @Test("OpenAI-compatible providers build chat completion requests")
    func openAICompatibleRequest() throws {
        let config = TranslationProviderConfiguration(
            apiKey: "sk-test",
            endpoint: "https://example.com/v1/chat/completions",
            model: "test-model"
        )

        let request = try ProviderTranslationService.makeRequest(
            text: "Hello",
            target: "zh-Hans",
            provider: .openAICompatible,
            config: config
        )

        #expect(request.url?.absoluteString == "https://example.com/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == "test-model")
        #expect(json["stream"] as? Bool == false)
        #expect((json["messages"] as? [[String: String]])?.count == 2)
    }

    @Test("DeepL providers select Free (:fx) and Pro endpoints and honor explicit endpoints")
    func deepLRequest() throws {
        let freeRequest = try ProviderTranslationService.makeRequest(
            text: "Hello",
            target: "zh-Hans",
            provider: .deepL,
            config: TranslationProviderConfiguration(
                apiKey: "deepl-key:fx",
                endpoint: "",
                model: ""
            )
        )

        #expect(freeRequest.url?.absoluteString == "https://api-free.deepl.com/v2/translate")
        #expect(freeRequest.value(forHTTPHeaderField: "Authorization") == "DeepL-Auth-Key deepl-key:fx")
        let body = try #require(freeRequest.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect((json["text"] as? [String]) == ["Hello"])
        #expect(json["target_lang"] as? String == "ZH-HANS")

        let proRequest = try ProviderTranslationService.makeRequest(
            text: "Hello",
            target: "zh-Hans",
            provider: .deepL,
            config: TranslationProviderConfiguration(
                apiKey: "deepl-pro-key",
                endpoint: "",
                model: ""
            )
        )

        #expect(proRequest.url?.absoluteString == "https://api.deepl.com/v2/translate")
        #expect(proRequest.value(forHTTPHeaderField: "Authorization") == "DeepL-Auth-Key deepl-pro-key")

        let explicitRequest = try ProviderTranslationService.makeRequest(
            text: "Hello",
            target: "zh-Hans",
            provider: .deepL,
            config: TranslationProviderConfiguration(
                apiKey: "deepl-key:fx",
                endpoint: "https://api.deepl.com/v2/translate",
                model: ""
            )
        )

        #expect(explicitRequest.url?.absoluteString == "https://api.deepl.com/v2/translate")
    }

    @Test("Custom providers can omit API keys for local endpoints")
    func customProviderAllowsMissingAPIKey() throws {
        let config = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://localhost:8317/v1/chat/completions",
            model: "gpt-5.4-mini"
        )

        let request = try ProviderTranslationService.makeRequest(
            text: "Hello",
            target: "zh-Hans",
            provider: .custom,
            config: config
        )

        #expect(request.url?.absoluteString == "http://localhost:8317/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("Keyed providers reject cleartext endpoints")
    func keyedProviderRequiresHTTPS() {
        #expect(throws: ProviderTranslationError.badEndpoint) {
            try ProviderTranslationService.makeRequest(
                text: "Hello",
                target: "zh-Hans",
                provider: .openAICompatible,
                config: TranslationProviderConfiguration(
                    apiKey: "secret",
                    endpoint: "http://example.com/v1/chat/completions",
                    model: "test-model"
                )
            )
        }
    }

    @Test("Custom cleartext endpoints are limited to loopback")
    func customHTTPRequiresLoopback() {
        #expect(throws: ProviderTranslationError.badEndpoint) {
            try ProviderTranslationService.makeRequest(
                text: "Hello",
                target: "zh-Hans",
                provider: .custom,
                config: TranslationProviderConfiguration(
                    apiKey: "",
                    endpoint: "http://192.168.1.20:8317/v1/chat/completions",
                    model: "local-model"
                )
            )
        }
    }

    @Test("DeepSeek uses its official compatible endpoint and disables thinking")
    func deepSeekRequest() throws {
        let request = try ProviderTranslationService.makeRequest(
            text: "Hello",
            target: "zh-Hans",
            provider: .deepSeek,
            config: TranslationProviderConfiguration(apiKey: "deepseek-key", endpoint: "", model: "")
        )

        #expect(request.url?.absoluteString == "https://api.deepseek.com/chat/completions")
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == "deepseek-v4-flash")
        #expect((json["thinking"] as? [String: String])?["type"] == "disabled")
    }

    @Test("OpenRouter uses the official compatible endpoint")
    func openRouterRequest() throws {
        let request = try ProviderTranslationService.makeRequest(
            text: "Hello",
            target: "zh-Hans",
            provider: .openRouter,
            config: TranslationProviderConfiguration(apiKey: "openrouter-key", endpoint: "", model: "")
        )

        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == "openrouter/auto")
    }

    @Test("Google Cloud uses its official API-key header and batch text body")
    func googleCloudRequest() throws {
        let request = try ProviderTranslationService.makeRequest(
            text: "First paragraph\n\nSecond paragraph",
            target: "zh-Hans",
            provider: .googleCloud,
            config: TranslationProviderConfiguration(apiKey: "google-key", endpoint: "", model: "")
        )

        #expect(request.url?.absoluteString == "https://translation.googleapis.com/language/translate/v2")
        #expect(request.value(forHTTPHeaderField: "X-Goog-Api-Key") == "google-key")
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["q"] as? [String] == ["First paragraph\n\nSecond paragraph"])
        #expect(json["target"] as? String == "zh-CN")
        #expect(json["format"] as? String == "text")
    }

    @Test("Streaming chat requests opt into SSE")
    func streamingRequest() throws {
        let request = try ProviderTranslationService.makeRequest(
            text: "Hello",
            target: "zh-Hans",
            provider: .openAICompatible,
            config: TranslationProviderConfiguration(
                apiKey: "sk-test",
                endpoint: "https://example.com/v1/chat/completions",
                model: "test-model"
            ),
            stream: true
        )

        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["stream"] as? Bool == true)
    }

    @Test("Translation prompt protects document structure")
    func structurePreservingPrompt() throws {
        let request = try ProviderTranslationService.makeRequest(
            text: "Hello",
            target: "zh-Hans",
            provider: .openAICompatible,
            config: TranslationProviderConfiguration(apiKey: "sk-test", endpoint: "", model: "")
        )
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try #require(json["messages"] as? [[String: String]])
        let prompt = try #require(messages.first?["content"])

        #expect(prompt.contains("paragraph count"))
        #expect(prompt.contains("line breaks"))
        #expect(prompt.contains("lists"))
        #expect(prompt.contains("code"))
        #expect(prompt.contains("URLs"))
    }

    @Test("Google Cloud responses expose text and detected language")
    func googleCloudResponse() throws {
        let data = Data(#"{"data":{"translations":[{"translatedText":"你好","detectedSourceLanguage":"en"}]}}"#.utf8)

        let result = try ProviderTranslationService.parseResponse(data, provider: .googleCloud)

        #expect(result.text == "你好")
        #expect(result.detectedSource == "en")
    }

    @Test("SSE parser distinguishes chat deltas from completion markers")
    func chatStreamEvents() throws {
        let delta = try ProviderTranslationService.parseStreamLine(
            #"data: {"choices":[{"delta":{"content":"你"}}]}"#
        )
        let done = try ProviderTranslationService.parseStreamLine("data: [DONE]")

        #expect(delta == .delta("你"))
        #expect(done == .done)
    }

    @Test("A streamed service error keeps its message without inventing an HTTP status")
    func chatStreamError() {
        #expect(throws: ProviderTranslationError.streamFailed(nil)) {
            try ProviderTranslationService.parseStreamLine(#"data: {"error":{}}"#)
        }
        #expect(throws: ProviderTranslationError.streamFailed("原文 100% %@")) {
            try ProviderTranslationService.parseStreamLine(#"data: {"error":{"message":"原文 100% %@"}}"#)
        }
    }

    @Test("SSE framing rejects an oversized line before a newline arrives")
    func streamLineLimit() throws {
        var decoder = SSELineDecoder(maximumLineBytes: 4)

        for byte in Data("data".utf8) {
            #expect(try decoder.append(byte) == nil)
        }
        #expect(throws: ProviderTranslationError.responseTooLarge) {
            try decoder.append(UInt8(ascii: ":"))
        }
    }

    @Test("Streaming output has a total UTF-8 size bound")
    func streamOutputLimit() throws {
        var accumulator = TranslationStreamAccumulator(maximumUTF8Bytes: 4)

        #expect(try accumulator.append("ab") == "ab")
        #expect(throws: ProviderTranslationError.responseTooLarge) {
            try accumulator.append("你好")
        }
    }

    @Test("Complete provider responses have a total byte bound")
    func completeResponseLimit() throws {
        var accumulator = ProviderResponseDataAccumulator(maximumBytes: 4)

        for byte in Data("data".utf8) {
            try accumulator.append(byte)
        }
        #expect(accumulator.data == Data("data".utf8))
        #expect(throws: ProviderTranslationError.responseTooLarge) {
            try accumulator.append(UInt8(ascii: "!"))
        }
    }

    @Test("Offline policy blocks translate before validating credentials or building requests")
    func offlinePolicyBlocksTranslate() async {
        let offline = NetworkPolicy(isOffline: true)
        let emptyConfig = TranslationProviderConfiguration(apiKey: "", endpoint: "", model: "")

        for provider in TranslationProviderKind.allCases {
            await #expect(throws: ProviderTranslationError.offline) {
                try await ProviderTranslationService.translate(
                    text: "Hello",
                    target: "zh-Hans",
                    provider: provider,
                    config: emptyConfig,
                    networkPolicy: offline
                )
            }
        }
    }

    @Test("Offline policy blocks translationUpdates for both streaming and non-streaming providers")
    func offlinePolicyBlocksTranslationUpdates() async {
        let offline = NetworkPolicy(isOffline: true)
        let emptyConfig = TranslationProviderConfiguration(apiKey: "", endpoint: "", model: "")

        for provider in [TranslationProviderKind.openAICompatible, .deepSeek, .deepL, .googleCloud, .custom] {
            let stream = ProviderTranslationService.translationUpdates(
                text: "Hello",
                target: "zh-Hans",
                provider: provider,
                config: emptyConfig,
                networkPolicy: offline
            )
            await #expect(throws: ProviderTranslationError.offline) {
                for try await _ in stream {}
            }
        }
    }

    @Test("Offline error has a clear localized description")
    func offlineErrorDescription() {
        #expect(
            ProviderTranslationError.offline.errorDescription
                == "Online translation is disabled in Offline Mode."
        )
    }

    // MARK: - Loopback StreamingSSEDelegate End-to-End Coverage

    private final class MockSSELoopbackServer: @unchecked Sendable {
        enum Mode: Sendable {
            case completeWithDone([String])
            case completeWithAnthropicMessageStop([String])
            case prematureEOFWithoutDone([String])
            case completeJSON(String)
            case httpError(statusCode: Int, body: String)
            case hangAfterFirstDelta(String)
        }

        private let listener: NWListener
        private let queue = DispatchQueue(label: "test.translation.sse.loopback", attributes: .concurrent)
        private let state: OSAllocatedUnfairLock<(mode: Mode, openConnections: [NWConnection])>
        let port: UInt16

        init(mode: Mode) async throws {
            let listener = try NWListener(using: .tcp, on: .any)
            self.listener = listener
            let state = OSAllocatedUnfairLock(initialState: (mode: mode, openConnections: [NWConnection]()))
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
            state: OSAllocatedUnfairLock<(mode: Mode, openConnections: [NWConnection])>,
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
            state: OSAllocatedUnfairLock<(mode: Mode, openConnections: [NWConnection])>
        ) {
            let mode = state.withLock { $0.mode }
            switch mode {
            case .completeWithDone(let deltas):
                let body = deltas.map(sseDeltaLine).joined() + "data: [DONE]\n\n"
                sendHTTP(conn: conn, statusLine: "HTTP/1.1 200 OK", contentType: "text/event-stream", body: body)
            case .completeWithAnthropicMessageStop(let deltas):
                let body = deltas.map(sseDeltaLine).joined() + "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
                sendHTTP(conn: conn, statusLine: "HTTP/1.1 200 OK", contentType: "text/event-stream", body: body)
            case .prematureEOFWithoutDone(let deltas):
                let body = deltas.map(sseDeltaLine).joined()
                sendHTTP(conn: conn, statusLine: "HTTP/1.1 200 OK", contentType: "text/event-stream", body: body)
            case .completeJSON(let translated):
                let escaped = translated
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                    .replacingOccurrences(of: "\n", with: "\\n")
                let body = "{\"choices\":[{\"message\":{\"content\":\"\(escaped)\"}}]}"
                sendHTTP(conn: conn, statusLine: "HTTP/1.1 200 OK", contentType: "application/json", body: body)
            case .httpError(let statusCode, let body):
                sendHTTP(conn: conn, statusLine: "HTTP/1.1 \(statusCode) Error", contentType: "text/plain; charset=utf-8", body: body)
            case .hangAfterFirstDelta(let firstDelta):
                state.withLock { $0.openConnections.append(conn) }
                let chunk = sseDeltaLine(firstDelta)
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"
                let hexLen = String(chunk.utf8.count, radix: 16)
                conn.send(content: Data("\(header)\(hexLen)\r\n\(chunk)\r\n".utf8), isComplete: false, completion: .contentProcessed { _ in })
            }
        }

        private static func sendHTTP(conn: NWConnection, statusLine: String, contentType: String, body: String) {
            let bodyData = Data(body.utf8)
            let header = "\(statusLine)\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            var payload = Data(header.utf8)
            payload.append(bodyData)
            conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        }
    }

    private static func makeLoopbackSSERequest(port: UInt16) -> URLRequest {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"stream":true}"#.utf8)
        return req
    }

    @Test("StreamingSSEDelegate handles [DONE] and Anthropic message_stop end-to-end")
    func streamingSSELoopbackCompletesStreams() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let doneServer = try await MockSSELoopbackServer(mode: .completeWithDone(["你", "好", "世界"]))
        defer { doneServer.stop() }
        var doneResults: [ProviderTranslationResult] = []
        for try await update in ProviderTranslationService.streamingTranslationUpdates(
            text: "Hello world",
            request: Self.makeLoopbackSSERequest(port: doneServer.port),
            session: session
        ) {
            doneResults.append(update)
        }
        #expect(doneResults.last?.text == "你好世界")

        let stopServer = try await MockSSELoopbackServer(mode: .completeWithAnthropicMessageStop(["こ", "んにちは"]))
        defer { stopServer.stop() }
        var stopResults: [ProviderTranslationResult] = []
        for try await update in ProviderTranslationService.streamingTranslationUpdates(
            text: "Hello",
            request: Self.makeLoopbackSSERequest(port: stopServer.port),
            session: session
        ) {
            stopResults.append(update)
        }
        #expect(stopResults.last?.text == "こんにちは")
    }

    @Test("StreamingSSEDelegate preserves verbatim non-2xx HTTP error bodies and bounds oversized bodies to 4 KiB")
    func streamingSSELoopbackPreservesBoundedHTTPErrorBody() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let verbatimBody = "Rate limit 100% %@ exceeded\nRetry after 5s"
        let errServer = try await MockSSELoopbackServer(mode: .httpError(statusCode: 429, body: verbatimBody))
        defer { errServer.stop() }

        do {
            for try await _ in ProviderTranslationService.streamingTranslationUpdates(
                text: "Hello",
                request: Self.makeLoopbackSSERequest(port: errServer.port),
                session: session
            ) {}
            Issue.record("Expected HTTP 429 error")
        } catch let error as ProviderTranslationError {
            #expect(error == .httpStatus(429, verbatimBody))
        }

        let oversizedBody = String(repeating: "E", count: 10_000)
        let bigServer = try await MockSSELoopbackServer(mode: .httpError(statusCode: 502, body: oversizedBody))
        defer { bigServer.stop() }

        do {
            for try await _ in ProviderTranslationService.streamingTranslationUpdates(
                text: "Hello",
                request: Self.makeLoopbackSSERequest(port: bigServer.port),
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

    @Test("StreamingSSEDelegate terminates cleanly on mid-stream cancellation")
    func streamingSSELoopbackCancellationTerminatesTask() async throws {
        let server = try await MockSSELoopbackServer(mode: .hangAfterFirstDelta("部分"))
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let finished = AsyncStream<Void>.makeStream()
        var partial: String?
        for try await update in ProviderTranslationService.streamingTranslationUpdates(
            text: "Cancel me",
            request: Self.makeLoopbackSSERequest(port: server.port),
            session: session,
            onTaskFinished: { finished.continuation.finish() }
        ) {
            partial = update.text
            break
        }
        for await _ in finished.stream {}

        #expect(partial == "部分")
    }

    @Test("StreamingSSEDelegate delivers accumulated partial text on clean HTTP EOF without terminal event")
    func streamingSSELoopbackPrematureEOFDeliversAccumulatedText() async throws {
        let server = try await MockSSELoopbackServer(mode: .prematureEOFWithoutDone(["Truncated ", "part"]))
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        var updates: [ProviderTranslationResult] = []
        for try await update in ProviderTranslationService.streamingTranslationUpdates(
            text: "Full paragraph",
            request: Self.makeLoopbackSSERequest(port: server.port),
            session: session
        ) {
            updates.append(update)
        }

        #expect(updates.last?.text == "Truncated part")
    }

    @Test("Public translationUpdates yields translated result for a non-streaming custom provider")
    func publicTranslationUpdatesForNonStreamingCustomProvider() async throws {
        let server = try await MockSSELoopbackServer(mode: .completeJSON("TR[Stream me]"))
        defer { server.stop() }

        let config = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(server.port)/chat",
            model: "local-test"
        )

        var updates: [ProviderTranslationResult] = []
        for try await update in ProviderTranslationService.translationUpdates(
            text: "Stream me",
            target: "zh-Hans",
            provider: .custom,
            config: config
        ) {
            updates.append(update)
        }

        #expect(updates.count == 1)
        #expect(updates.first?.text == "TR[Stream me]")
    }

    @Test("Complete-response translate and non-streaming translationUpdates propagate verbatim HTTP errors")
    func completeResponseHTTPStatusErrorPropagation() async throws {
        let verbatimBody = "Upstream failure 100% %@\nRetry later"
        let server = try await MockSSELoopbackServer(mode: .httpError(statusCode: 500, body: verbatimBody))
        defer { server.stop() }

        let config = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(server.port)/chat",
            model: "local-test"
        )

        await #expect(throws: ProviderTranslationError.httpStatus(500, verbatimBody)) {
            _ = try await ProviderTranslationService.translate(
                text: "Hello",
                target: "zh-Hans",
                provider: .custom,
                config: config
            )
        }

        await #expect(throws: ProviderTranslationError.httpStatus(500, verbatimBody)) {
            for try await _ in ProviderTranslationService.translationUpdates(
                text: "Hello",
                target: "zh-Hans",
                provider: .custom,
                config: config
            ) {}
        }
    }
}
