import CapsoTestSupport
import CoreGraphics
import Foundation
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
        let warmup = 1
        let iterations = 20
        var blockCounts: [Int] = []
        blockCounts.reserveCapacity(warmup + iterations)
        let medianMs = measureMedianMicroseconds(warmup: warmup, iterations: iterations) {
            let count = TranslationTextBlockParser.parse(document).count
            blockCounts.append(count)
            blackBox(count)
        } / 1000.0
        print(String(format: "[BENCH][TranslationKit] TranslationTextBlockParser.parse(2000 lines x%d): %.3f ms/pass (blocks=%d)", iterations, medianMs, blockCounts.last ?? 0))
        #expect(blockCounts.count == warmup + iterations)
        #expect(blockCounts.allSatisfy { $0 > 0 && $0 == blockCounts[0] })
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

        let warmup = 1
        let iterations = 10
        var lengths: [Int] = []
        lengths.reserveCapacity(warmup + iterations)
        let medianMs = measureMedianMicroseconds(warmup: warmup, iterations: iterations) {
            let length = TranslationTextLayout.compose(lines).utf8.count
            lengths.append(length)
            blackBox(length)
        } / 1000.0
        print(String(format: "[BENCH][TranslationKit] TranslationTextLayout.compose(1000 staggered lines x%d): %.3f ms/pass (utf8=%d)", iterations, medianMs, lengths.last ?? 0))
        #expect(lengths.count == warmup + iterations)
        #expect(lengths.allSatisfy { $0 > 0 && $0 == lengths[0] })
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

        let warmup = 1
        let iterations = 10
        var lengths: [Int] = []
        lengths.reserveCapacity(warmup + iterations)
        let medianMs = measureMedianMicroseconds(warmup: warmup, iterations: iterations) {
            let length = TranslationTextLayout.compose(lines).utf8.count
            lengths.append(length)
            blackBox(length)
        } / 1000.0
        print(String(format: "[BENCH][TranslationKit] TranslationTextLayout.compose(1000 2-col lines x%d): %.3f ms/pass (utf8=%d)", iterations, medianMs, lengths.last ?? 0))
        #expect(lengths.count == warmup + iterations)
        #expect(lengths.allSatisfy { $0 > 0 && $0 == lengths[0] })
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

        let warmup = 1
        let iterations = 5
        var charCounts: [Int] = []
        charCounts.reserveCapacity(warmup + iterations)
        let medianMs = try measureMedianMicroseconds(warmup: warmup, iterations: iterations) {
            var chars = 0
            for line in sseLines {
                if case .delta(let delta) = try ProviderTranslationService.parseStreamLine(line) {
                    chars += delta.utf8.count
                }
            }
            charCounts.append(chars)
            blackBox(chars)
        } / 1000.0
        print(String(format: "[BENCH][TranslationKit] parseStreamLine(%d events): %.3f ms/pass (%.0f events/s, bytes=%d)", sseLines.count, medianMs, Double(sseLines.count) / (medianMs / 1000.0), charCounts.last ?? 0))
        #expect(charCounts.count == warmup + iterations)
        #expect(charCounts.allSatisfy { $0 > 0 && $0 == charCounts[0] })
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
        let warmup = 1
        var checksums: [Int] = []
        checksums.reserveCapacity(warmup + 1)
        let medianMs = try measureMedianMicroseconds(warmup: warmup, iterations: 1) {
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
            checksums.append(checksum)
            blackBox(checksum)
        } / 1000.0
        print(String(format: "[BENCH][TranslationKit] makeRequest+parseResponse(%d calls): %.3f ms (%.0f calls/s, checksum=%d)", iterations, medianMs, Double(iterations) / (medianMs / 1000.0), checksums.last ?? 0))
        #expect(checksums.count == warmup + 1)
        #expect(checksums.allSatisfy { $0 > 0 && $0 == checksums[0] })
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

        let server = try await MockSSELoopbackServer(mode: .rawJSONOrStream(jsonBody: jsonBody, sseBody: sseBody))
        defer { server.stop() }

        let jsonConfig = TranslationProviderConfiguration(
            apiKey: "",
            endpoint: "http://127.0.0.1:\(server.port)/json",
            model: "local-test"
        )

        let jsonWarmup = 1
        let jsonIterations = 5
        var jsonByteCounts: [Int] = []
        jsonByteCounts.reserveCapacity(jsonWarmup + jsonIterations)
        let jsonMedianMs = try await measureMedianMicroseconds(warmup: jsonWarmup, iterations: jsonIterations) {
            let res = try await ProviderTranslationService.translate(
                text: "Hello",
                target: "zh-Hans",
                provider: .custom,
                config: jsonConfig
            )
            let count = res.text.utf8.count
            jsonByteCounts.append(count)
            blackBox(count)
        } / 1000.0
        print(String(format: "[BENCH][TranslationKit] loopback translate(%d KB x%d): %.3f ms/req (bytes=%d)", jsonBody.count / 1024, jsonIterations, jsonMedianMs, jsonByteCounts.last ?? 0))
        #expect(jsonByteCounts.count == jsonWarmup + jsonIterations)
        #expect(jsonByteCounts.allSatisfy { $0 > 0 && $0 == jsonByteCounts[0] })

        let sseIterations = 5
        var sseByteCounts: [Int] = []
        sseByteCounts.reserveCapacity(sseIterations)
        let sseMedianMs = try measureMedianMicroseconds(warmup: 0, iterations: sseIterations) {
            var decoder = SSELineDecoder(maximumLineBytes: 64 * 1024)
            var acc = TranslationStreamAccumulator(maximumUTF8Bytes: 4 * 1024 * 1024)
            for byte in sseBody {
                if let line = try decoder.append(byte) {
                    if case .delta(let delta) = try ProviderTranslationService.parseStreamLine(line) {
                        _ = try acc.append(delta)
                    }
                }
            }
            let count = acc.text.utf8.count
            sseByteCounts.append(count)
            blackBox(count)
        } / 1000.0
        print(String(format: "[BENCH][TranslationKit] SSELineDecoder+parseStreamLine(3000 SSE events x%d): %.3f ms/stream (bytes=%d)", sseIterations, sseMedianMs, sseByteCounts.last ?? 0))
        #expect(sseByteCounts.count == sseIterations)
        #expect(sseByteCounts.allSatisfy { $0 > 0 && $0 == sseByteCounts[0] })

        // Also benchmark chunked 16 KB SSE framing (the production URLSessionDataDelegate path).
        var chunkedByteCounts: [Int] = []
        chunkedByteCounts.reserveCapacity(sseIterations)
        let chunkedMedianMs = try measureMedianMicroseconds(warmup: 0, iterations: sseIterations) {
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
            let count = acc.text.utf8.count
            chunkedByteCounts.append(count)
            blackBox(count)
        } / 1000.0
        print(String(format: "[BENCH][TranslationKit] SSELineDecoder(16KB chunked)+parseStreamLine(3000 SSE events x%d): %.3f ms/stream (bytes=%d)", sseIterations, chunkedMedianMs, chunkedByteCounts.last ?? 0))
        #expect(chunkedByteCounts == sseByteCounts)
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
}
