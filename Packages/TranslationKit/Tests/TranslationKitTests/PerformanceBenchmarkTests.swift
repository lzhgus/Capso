import CoreGraphics
import Foundation
import Network
import os
import SharedKit
import Testing
@testable import TranslationKit

@Suite("TranslationKit Performance Benchmarks", .serialized)
struct TranslationKitPerformanceBenchmarkTests {
    @Test("Benchmark TranslationTextBlockParser.parse on 2,000-line mixed document")
    func benchmarkTextBlockParser() {
        var lines: [String] = []
        lines.reserveCapacity(2000)
        for i in 0..<400 {
            lines.append("This is paragraph line \(i) discussing local screen capture performance.")
            lines.append("• Bullet item A for section \(i) with some extra detail")
            lines.append("- Bullet item B for section \(i) with 中文内容")
            lines.append("\(i + 1). Numbered item one in section \(i)")
            lines.append("")
        }
        let document = lines.joined(separator: "\n")
        let iterations = 20
        let clock = ContinuousClock()

        _ = TranslationTextBlockParser.parse(document)

        let start = clock.now
        var totalBlocks = 0
        for _ in 0..<iterations {
            totalBlocks += TranslationTextBlockParser.parse(document).count
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][TranslationKit] TranslationTextBlockParser.parse(2000 lines x%d): %.3f ms (%.3f ms/pass, blocks=%d)", iterations, ms, ms / Double(iterations), totalBlocks / iterations))
        #expect(totalBlocks > 0)
    }

    @Test("Benchmark TranslationTextLayout.compose on 1,000-line staggered/multi-column layout")
    func benchmarkTextLayoutComposeStaggered() {
        var lines: [TranslationTextLine] = []
        lines.reserveCapacity(1000)
        // Staggered X positions (simulating indented code/table/multi-pane UI where column clustering sees many X buckets)
        for i in 0..<1000 {
            let x = CGFloat((i % 250) * 120)
            let y = CGFloat((i / 4) * 24)
            let text: String
            switch i % 5 {
            case 0: text = "let value\(i) = computeResult(input: \(i))"
            case 1: text = "• Bullet list entry number \(i)"
            case 2: text = "\(i + 1). Numbered step description \(i)"
            case 3: text = "这是一段中文说明文本第\(i)行"
            default: text = "Regular prose line number \(i) with natural wrapping."
            }
            lines.append(TranslationTextLine(text: text, frame: CGRect(x: x, y: y, width: 110, height: 18)))
        }

        let iterations = 10
        let clock = ContinuousClock()
        _ = TranslationTextLayout.compose(lines)

        let start = clock.now
        var totalLength = 0
        for _ in 0..<iterations {
            totalLength += TranslationTextLayout.compose(lines).utf8.count
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][TranslationKit] TranslationTextLayout.compose(1000 staggered lines x%d): %.3f ms (%.3f ms/pass, utf8=%d)", iterations, ms, ms / Double(iterations), totalLength / iterations))
        #expect(totalLength > 0)
    }

    @Test("Benchmark TranslationTextLayout.compose on 1,000-line 2-column document")
    func benchmarkTextLayoutComposeTwoColumn() {
        var lines: [TranslationTextLine] = []
        lines.reserveCapacity(1000)
        for i in 0..<500 {
            let y = CGFloat(20 + i * 24)
            lines.append(TranslationTextLine(text: "Left column paragraph line \(i) with text.", frame: CGRect(x: 20, y: y, width: 300, height: 18)))
            lines.append(TranslationTextLine(text: "Right column paragraph line \(i) with text.", frame: CGRect(x: 420, y: y, width: 300, height: 18)))
        }

        let iterations = 10
        let clock = ContinuousClock()
        _ = TranslationTextLayout.compose(lines)

        let start = clock.now
        var totalLength = 0
        for _ in 0..<iterations {
            totalLength += TranslationTextLayout.compose(lines).utf8.count
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][TranslationKit] TranslationTextLayout.compose(1000 2-col lines x%d): %.3f ms (%.3f ms/pass, utf8=%d)", iterations, ms, ms / Double(iterations), totalLength / iterations))
        #expect(totalLength > 0)
    }

    @Test("Benchmark ProviderTranslationService.parseStreamLine on 5,000 SSE events")
    func benchmarkParseStreamLines() throws {
        var sseLines: [String] = []
        sseLines.reserveCapacity(5001)
        let tokens = ["Hello", " ", "world", "!", " 你好", "世界", "，", "测试", "\\n", "stream"]
        for i in 0..<5000 {
            let tok = tokens[i % tokens.count]
            sseLines.append(#"data: {"id":"chatcmpl-123","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":""# + tok + #""},"finish_reason":null}]}"#)
        }
        sseLines.append("data: [DONE]")

        let iterations = 5
        let clock = ContinuousClock()
        for line in sseLines.prefix(50) {
            _ = try ProviderTranslationService.parseStreamLine(line)
        }

        let start = clock.now
        var totalChars = 0
        for _ in 0..<iterations {
            for line in sseLines {
                if case .delta(let delta) = try ProviderTranslationService.parseStreamLine(line) {
                    totalChars += delta.utf8.count
                }
            }
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        let totalEvents = sseLines.count * iterations
        print(String(format: "[BENCH][TranslationKit] parseStreamLine(%d events): %.3f ms (%.0f events/s, bytes=%d)", totalEvents, ms, Double(totalEvents) / (ms / 1000.0), totalChars))
        #expect(totalChars > 0)
    }

    @Test("Benchmark ProviderTranslationService.makeRequest + parseResponse on 1,000 calls")
    func benchmarkMakeRequestAndParseResponse() throws {
        let config = TranslationProviderConfiguration(
            apiKey: "sk-benchmark-key-12345",
            endpoint: "https://example.com/v1/chat/completions",
            model: "gpt-4o-mini"
        )
        let responseData = Data(#"{"id":"chatcmpl-1","choices":[{"index":0,"message":{"role":"assistant","content":"这是一段翻译后的文本，保留了所有格式和标点符号。"},"finish_reason":"stop"}]}"#.utf8)

        let iterations = 1000
        let clock = ContinuousClock()
        _ = try ProviderTranslationService.makeRequest(text: "Hello", target: "zh-Hans", provider: .openAICompatible, config: config)
        _ = try ProviderTranslationService.parseResponse(responseData, provider: .openAICompatible)

        let start = clock.now
        var checksum = 0
        for i in 0..<iterations {
            let req = try ProviderTranslationService.makeRequest(
                text: "Translate paragraph number \(i) with preserved markdown and code.",
                target: "zh-Hans",
                provider: .openAICompatible,
                config: config
            )
            let res = try ProviderTranslationService.parseResponse(responseData, provider: .openAICompatible)
            checksum &+= (req.httpBody?.count ?? 0) &+ res.text.utf8.count
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][TranslationKit] makeRequest+parseResponse(%d calls): %.3f ms (%.0f calls/s, checksum=%d)", iterations, ms, Double(iterations) / (ms / 1000.0), checksum))
        #expect(checksum > 0)
    }

    @Test("Benchmark ProviderTranslationService end-to-end loopback HTTP response & SSE streaming")
    func benchmarkLoopbackHTTPResponseAndStreaming() async throws {
        // Prepare a ~512 KB JSON response body and a ~400 KB SSE stream body (3,000 events)
        let repeatedContent = String(repeating: "Translated line with preserved structure and punctuation. ", count: 9000)
        let jsonBody = Data("{\"choices\":[{\"message\":{\"content\":\"\(repeatedContent)\"}}]}".utf8)

        var sseBuilder = ""
        sseBuilder.reserveCapacity(400_000)
        for i in 0..<3000 {
            sseBuilder += "data: {\"choices\":[{\"delta\":{\"content\":\"tok\(i % 100) \"}}]}\n\n"
        }
        sseBuilder += "data: [DONE]\n\n"
        let sseBody = Data(sseBuilder.utf8)

        final class LoopbackHTTPServer: @unchecked Sendable {
            private let listener: NWListener
            let port: UInt16
            private let queue = DispatchQueue(label: "bench.loopback.http")

            init(jsonBody: Data, sseBody: Data) async throws {
                let listener = try NWListener(using: .tcp, on: .any)
                self.listener = listener
                let queue = self.queue
                let portBox = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
                    let resumed = OSAllocatedUnfairLock(initialState: false)
                    listener.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            let shouldResume = resumed.withLock { flag -> Bool in
                                guard !flag else { return false }
                                flag = true
                                return true
                            }
                            if shouldResume {
                                cont.resume(returning: listener.port?.rawValue ?? 0)
                            }
                        case .failed(let err):
                            let shouldResume = resumed.withLock { flag -> Bool in
                                guard !flag else { return false }
                                flag = true
                                return true
                            }
                            if shouldResume {
                                cont.resume(throwing: err)
                            }
                        default:
                            break
                        }
                    }
                    listener.newConnectionHandler = { conn in
                        conn.start(queue: queue)
                        func readRequest(buffer: Data) {
                            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, _ in
                                var next = buffer
                                if let data { next.append(data) }
                                if let headerEnd = next.range(of: Data("\r\n\r\n".utf8)) {
                                    let reqStr = String(data: next[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
                                    let isStream = reqStr.contains("/stream")
                                    let body = isStream ? sseBody : jsonBody
                                    let contentType = isStream ? "text/event-stream" : "application/json"
                                    let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                                    var response = Data(header.utf8)
                                    response.append(body)
                                    conn.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                                } else if !isComplete {
                                    readRequest(buffer: next)
                                }
                            }
                        }
                        readRequest(buffer: Data())
                    }
                    listener.start(queue: queue)
                }
                self.port = portBox
            }

            func stop() {
                listener.cancel()
            }
        }

        let server = try await LoopbackHTTPServer(jsonBody: jsonBody, sseBody: sseBody)
        defer { server.stop() }

        let jsonConfig = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(server.port)/json",
            model: "local-test"
        )
        let sseConfig = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(server.port)/stream",
            model: "local-test"
        )

        // Warmup
        _ = try await ProviderTranslationService.translate(
            text: "warmup",
            target: "zh-Hans",
            provider: .custom,
            config: jsonConfig
        )

        let clock = ContinuousClock()
        let jsonIterations = 5
        let t0 = clock.now
        var jsonTotalBytes = 0
        for _ in 0..<jsonIterations {
            let res = try await ProviderTranslationService.translate(
                text: "Hello",
                target: "zh-Hans",
                provider: .custom,
                config: jsonConfig
            )
            jsonTotalBytes += res.text.utf8.count
        }
        let jsonElapsed = clock.now - t0
        let jsonMs = Double(jsonElapsed.components.seconds) * 1000.0 + Double(jsonElapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][TranslationKit] loopback translate(%d KB x%d): %.3f ms (%.3f ms/req, bytes=%d)", jsonBody.count / 1024, jsonIterations, jsonMs, jsonMs / Double(jsonIterations), jsonTotalBytes))
        #expect(jsonTotalBytes > 0)

        let sseIterations = 5
        let t1 = clock.now
        var sseTotalBytes = 0
        for _ in 0..<sseIterations {
            var decoder = SSELineDecoder(maximumLineBytes: 64 * 1024)
            var acc = TranslationStreamAccumulator(maximumUTF8Bytes: 4 * 1024 * 1024)
            for byte in sseBody {
                if let line = try decoder.append(byte) {
                    if case .delta(let delta) = try ProviderTranslationService.parseStreamLine(line) {
                        _ = try acc.append(delta)
                    }
                }
            }
            sseTotalBytes += acc.text.utf8.count
        }
        let sseElapsed = clock.now - t1
        let sseMs = Double(sseElapsed.components.seconds) * 1000.0 + Double(sseElapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][TranslationKit] SSELineDecoder+parseStreamLine(3000 SSE events x%d): %.3f ms (%.3f ms/stream, bytes=%d)", sseIterations, sseMs, sseMs / Double(sseIterations), sseTotalBytes))
        #expect(sseTotalBytes > 0)

        // Also benchmark chunked 16 KB SSE framing (the production URLSessionDataDelegate path).
        let t2 = clock.now
        var chunkedBytes = 0
        for _ in 0..<sseIterations {
            var decoder = SSELineDecoder(maximumLineBytes: 64 * 1024)
            var acc = TranslationStreamAccumulator(maximumUTF8Bytes: 4 * 1024 * 1024)
            var pos = 0
            while pos < sseBody.count {
                let end = min(pos + 16_384, sseBody.count)
                let slice = sseBody[pos..<end]
                try decoder.append(contentsOf: slice) { line in
                    if case .delta(let delta) = try ProviderTranslationService.parseStreamLine(line) {
                        try acc.appendInPlace(delta)
                    }
                }
                pos = end
            }
            chunkedBytes += acc.text.utf8.count
        }
        let chunkedElapsed = clock.now - t2
        let chunkedMs = Double(chunkedElapsed.components.seconds) * 1000.0 + Double(chunkedElapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][TranslationKit] SSELineDecoder(16KB chunked)+parseStreamLine(3000 SSE events x%d): %.3f ms (%.3f ms/stream, bytes=%d)", sseIterations, chunkedMs, chunkedMs / Double(sseIterations), chunkedBytes))
        #expect(chunkedBytes == sseTotalBytes)
    }

    // MARK: - Edge-Case & Differential Correctness Tests

    @Test("Edge cases: FastJSONReader handles escapes, UTF-16 surrogates, null content, and malformed JSON")
    func fastJSONReaderEdgeCases() throws {
        let escapedLine = #"data: {"id":"1","choices":[{"index":0,"delta":{"content":"Hi \"A\"\\B\n\u4F60\u597D\uD83C\uDF89"},"finish_reason":null}],"usage":{"tokens":42,"ok":true}}"#
        let parsed = try ProviderTranslationService.parseStreamLine(escapedLine)
        #expect(parsed == .delta("Hi \"A\"\\B\n你好🎉"))

        let nullContent = #"data: {"choices":[{"delta":{"content":null}}]}"#
        #expect(try ProviderTranslationService.parseStreamLine(nullContent) == .ignored)

        for bad in [
            "data: {truncated",
            "data: [1, 2, 3]",
            #"data: {"choices":[{"delta":{"content":"unterminated}}"#,
            #"data: {"choices":[]} trailing"#,
        ] {
            #expect(throws: ProviderTranslationError.badResponse) {
                _ = try ProviderTranslationService.parseStreamLine(bad)
            }
        }

        let deepLData = Data(#"{"translations":[{"detected_source_language":"EN","text":"  Bonjour\\nMonde  "}]}"#.utf8)
        let deepL = try ProviderTranslationService.parseResponse(deepLData, provider: .deepL)
        #expect(deepL.text == #"Bonjour\nMonde"#)
        #expect(deepL.detectedSource == "EN")

        var decoder = SSELineDecoder(maximumLineBytes: 32)
        var lines: [String] = []
        try decoder.append(contentsOf: Data("data: hel".utf8)) { lines.append($0) }
        try decoder.append(contentsOf: Data("lo\r\ndata: world\n".utf8)) { lines.append($0) }
        #expect(lines == ["data: hello", "data: world"])

        var smallDecoder = SSELineDecoder(maximumLineBytes: 4)
        #expect(throws: ProviderTranslationError.responseTooLarge) {
            try smallDecoder.append(contentsOf: Data("12345\n".utf8)) { _ in }
        }
    }

    @Test("Edge cases: TranslationTextBlockParser handles CRLF, CR, Unicode newlines, and CJK numbering")
    func blockParserEdgeCases() {
        let input = "\u{3000}• First\r\n- Second\r* Third\u{2028}\n1、一\r\n2) Two\n99999999999999999999999. Overflow\n\nPara 1\r\nPara 2"
        let blocks = TranslationTextBlockParser.parse(input)
        #expect(blocks == [
            .bulletList(["First", "Second", "Third"]),
            .numberedList([
                NumberedTranslationItem(number: 1, text: "一"),
                NumberedTranslationItem(number: 2, text: "Two"),
                NumberedTranslationItem(number: 3, text: "Overflow"),
            ]),
            .paragraph("Para 1\nPara 2"),
        ])
    }

    @Test("Benchmark BEFORE vs AFTER: TranslationResponseCache hit & translateBatch dedup+concurrency")
    func benchmarkCacheAndBatchBeforeVsAfter() async throws {
        final class BenchTranslationServer: @unchecked Sendable {
            private let listener: NWListener
            private let queue = DispatchQueue(label: "bench.translation.cache", attributes: .concurrent)
            private let delayMs: Int
            let port: UInt16

            init(delayMs: Int) async throws {
                self.delayMs = delayMs
                let listener = try NWListener(using: .tcp, on: .any)
                self.listener = listener
                let queue = self.queue
                let dMs = delayMs
                self.port = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
                    let resumed = OSAllocatedUnfairLock(initialState: false)
                    listener.stateUpdateHandler = { st in
                        switch st {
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
                        Self.readAndRespond(conn: conn, queue: queue, delayMs: dMs, buffer: Data())
                    }
                    listener.start(queue: queue)
                }
            }

            private static func readAndRespond(
                conn: NWConnection,
                queue: DispatchQueue,
                delayMs: Int,
                buffer: Data
            ) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, _ in
                    var next = buffer
                    if let data { next.append(data) }
                    if next.range(of: Data("\r\n\r\n".utf8)) != nil {
                        let reply: @Sendable () -> Void = {
                            let body = Data(#"{"choices":[{"message":{"content":"你好世界，翻译结果。"}}]}"#.utf8)
                            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                            var resp = Data(header.utf8)
                            resp.append(body)
                            conn.send(content: resp, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                        }
                        if delayMs > 0 {
                            queue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: reply)
                        } else {
                            reply()
                        }
                        return
                    }
                    if !isComplete {
                        Self.readAndRespond(conn: conn, queue: queue, delayMs: delayMs, buffer: next)
                    }
                }
            }

            func stop() { listener.cancel() }
        }

        // 1. Cache Hit Speedup (zero server delay -> pure loopback HTTP vs opt-in LRU cache hit)
        let fastServer = try await BenchTranslationServer(delayMs: 0)
        defer { fastServer.stop() }
        let fastConfig = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(fastServer.port)/v1/chat/completions",
            model: "local-bench"
        )
        let texts = (0..<20).map { "Screen capture UI label number \($0)" }
        let cache = TranslationResponseCache(capacity: 256)

        // Warm connection & prime cache
        for t in texts {
            _ = try await ProviderTranslationService.translate(
                text: t,
                target: "zh-Hans",
                provider: .custom,
                config: fastConfig,
                cache: cache
            )
        }

        let clock = ContinuousClock()
        let tBeforeCache = clock.now
        for _ in 0..<2 {
            for t in texts {
                _ = try await ProviderTranslationService.translate(
                    text: t,
                    target: "zh-Hans",
                    provider: .custom,
                    config: fastConfig,
                    cache: nil
                )
            }
        }
        let beforeCacheElapsed = clock.now - tBeforeCache
        let beforeCacheMs = Double(beforeCacheElapsed.components.seconds) * 1000.0 + Double(beforeCacheElapsed.components.attoseconds) / 1e15

        let tAfterCache = clock.now
        for _ in 0..<2 {
            for t in texts {
                _ = try await ProviderTranslationService.translate(
                    text: t,
                    target: "zh-Hans",
                    provider: .custom,
                    config: fastConfig,
                    cache: cache
                )
            }
        }
        let afterCacheElapsed = clock.now - tAfterCache
        let afterCacheMs = Double(afterCacheElapsed.components.seconds) * 1000.0 + Double(afterCacheElapsed.components.attoseconds) / 1e15
        let cacheSpeedup = beforeCacheMs / max(afterCacheMs, 1e-6)
        print(String(format: "[BENCH][TranslationKit] BEFORE uncached(40 calls): %.3f ms | AFTER cache hit(40 calls): %.4f ms | speedup: %.1fx", beforeCacheMs, afterCacheMs, cacheSpeedup))
        #expect(cache.stats.hits == 40)

        // 2. Multi-region Batch (40 regions, 16 unique strings, 10ms simulated RTT)
        let rttServer = try await BenchTranslationServer(delayMs: 10)
        defer { rttServer.stop() }
        let rttConfig = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(rttServer.port)/v1/chat/completions",
            model: "local-bench"
        )
        let regions = (0..<40).map { "OCR region text \($0 % 16)" }

        let tBeforeBatch = clock.now
        var seqOut: [ProviderTranslationResult] = []
        seqOut.reserveCapacity(regions.count)
        for r in regions {
            seqOut.append(try await ProviderTranslationService.translate(
                text: r,
                target: "zh-Hans",
                provider: .custom,
                config: rttConfig
            ))
        }
        let beforeBatchElapsed = clock.now - tBeforeBatch
        let beforeBatchMs = Double(beforeBatchElapsed.components.seconds) * 1000.0 + Double(beforeBatchElapsed.components.attoseconds) / 1e15

        let tAfterBatch = clock.now
        let batchOut = try await ProviderTranslationService.translateBatch(
            regions,
            target: "zh-Hans",
            provider: .custom,
            config: rttConfig,
            maxConcurrency: 4
        )
        let afterBatchElapsed = clock.now - tAfterBatch
        let afterBatchMs = Double(afterBatchElapsed.components.seconds) * 1000.0 + Double(afterBatchElapsed.components.attoseconds) / 1e15
        let batchSpeedup = beforeBatchMs / max(afterBatchMs, 1e-6)
        print(String(format: "[BENCH][TranslationKit] BEFORE seq(40 regions/16 unique, 10ms RTT): %.2f ms | AFTER translateBatch(concurrency=4, dedup): %.2f ms | speedup: %.2fx", beforeBatchMs, afterBatchMs, batchSpeedup))
        #expect(batchOut == seqOut)
    }
}
