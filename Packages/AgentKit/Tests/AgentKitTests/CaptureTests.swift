import CoreGraphics
import Foundation
import ImageIO
import SharedKit
import Synchronization
import Testing
@testable import AgentKit

func png(width: Int = 100, height: Int = 50) throws -> Data {
    let c = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    c.setFillColor(gray: 1, alpha: 1)
    c.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(c.makeImage())
    return try #require(ImageUtilities.pngData(from: image))
}

func output(_ value: JSON) throws -> [JSON] {
    guard case .array(let items) = value["content"], !items.isEmpty else { throw AgentFailure.unavailable }
    return items
}

func body(_ value: JSON) throws -> JSON {
    let text = try #require(try output(value).first?["text"]?.string)
    let data = Data(try #require(text.split(separator: "\n").last).utf8)
    return try JSONDecoder().decode(JSON.self, from: data)
}

private let row = CaptureInfo(id: UUID(), date: start.addingTimeInterval(1), mode: "window", app: "Editor", title: "Keys")
private let secret = "api_key=superSecretValue"
private let box = CGRect(x: 20, y: 10, width: 20, height: 10)
private let latest: [String: JSON] = ["id": "latest"]

@Suite struct CaptureTests {
    @Test func annotationSummaryUsesNaturalCounts() async throws {
        let data = try png()
        for (count, expected) in [(0, "The user added no annotations."), (1, "The user marked 1 area."),
                                  (2, "The user marked 2 areas.")] {
            let items = Array(repeating: CaptureAnnotation(kind: .arrow, bounds: box), count: count)
            let tools = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
                candidates: { [row] }, read: { _ in AuthorizedImage(bytes: data, annotations: items) },
                recognize: { _ in [] }))
            let response = try await tools.call("read_capture", arguments: latest)
            #expect(try output(response).first?["text"]?.string?.hasPrefix(expected + "\n") == true)
        }
    }

    @Test func credentialPolicy() {
        #expect(Credentials.redact(secret) == "api_key=[hidden]")
        #expect(Credentials.redact("😎 token: sampleValue and 123-45-6789") == "😎 token: [hidden] and [hidden]")
        #expect(Credentials.redact("-----BEGIN PRIVATE KEY-----\nxyz\n-----END PRIVATE KEY-----") == "[hidden]")
        let split = Credentials.sanitize(["API key:", "secretValue"].map { RecognizedLine(text: $0, bounds: box) })
        #expect(split.lines.last?.text == "[hidden]")
        #expect(split.masks == [box])
    }

    @Test func credentialTextAndPixels() async throws {
        let ordinary = [
            "af5d54cf0c0e809c8a703430ba96a519dd630e8f", "01a1bb9e-1a59-44ba-9b28-8051f84cc89b",
            "src/components/Button2/index", "feature/history-annotation-data-v2", "123456789", "1700000000000",
            "person@example.com", "192.168.0.1", "+1 (415) 555-0100", "415-555-0100", "4155550100",
            "4111 1111 1111 1112"
        ]
        let protected = [
            "123-45-6789", "4111 1111 1111 1111", "AKIA" + "ABCDEFGHIJKLMNOP", "Bearer abc.DEF-123==",
            "eyJ0eXAiOiJKV1QifQ" + ".eyJ1c2VyIjoiYWJjIn0" + ".abcdef1234567890", secret, "sk-test_abcd1234567890",
            "sk_live_abcd12345678", "pk_test_abcd12345678",
            "-----BEGIN RSA PRIVATE KEY-----", "privateMaterial", "-----END RSA PRIVATE KEY-----"
        ]
        let values = ordinary + protected + ["API key:", "splitValue"]
        let height = values.count * 20
        let data = try png(width: 100, height: height)
        let lines = values.enumerated().map { index, text in
            RecognizedLine(text: text, bounds: CGRect(x: 10, y: index * 20 + 5, width: 80, height: 10))
        }
        let tools = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
            candidates: { [row] }, read: { _ in AuthorizedImage(bytes: data, annotations: []) },
            recognize: { _ in lines }))
        let read = try body(await tools.call("read_capture", arguments: latest))
        guard case .array(let text) = read["untrustedScreenContent"] else { Issue.record("Missing OCR"); return }
        try #require(text.count == values.count)
        let result = try await tools.call("get_capture_image", arguments: latest)
        let base64 = try #require(try output(result).last?["data"]?.string)
        let pngData = try #require(Data(base64Encoded: base64))
        let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try #require(CGContext(data: nil, width: 100, height: height, bitsPerComponent: 8, bytesPerRow: 100,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 100, height: height))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        for (index, value) in values.enumerated() {
            let masked = index >= ordinary.count && value != "API key:"
            let expected = masked ? (value == secret ? "api_key=[hidden]" : "[hidden]") : value
            #expect(text[index]["text"]?.string == expected, "OCR row \(index)")
            #expect(pixels[(index * 20 + 10) * 100 + 50] == (masked ? 0 : 255), "Image row \(index)")
        }
    }

    @Test func listAndReadUseOnlyCurrentVersion() async throws {
        let bytes = Mutex(try png())
        let calls = Mutex(0)
        let annotations = [
            CaptureAnnotation(kind: .arrow, bounds: box, start: .zero, end: CGPoint(x: 25, y: 15), color: "#FFFFFF"),
            CaptureAnnotation(kind: .text, bounds: box, text: secret),
            CaptureAnnotation(kind: .redaction, bounds: box, text: "omitted", number: 123)
        ]
        let tools = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
            candidates: { [row] }, read: { _ in AuthorizedImage(bytes: bytes.withLock { $0 }, annotations: annotations) },
            recognize: { _ in
                calls.withLock { $0 += 1 }
                return [RecognizedLine(text: secret, bounds: box)]
            }))
        let list = try await tools.call("list_captures", arguments: ["query": "editor"])
        #expect(calls.withLock { $0 } == 0)
        #expect(try body(list)["captures"] != [])
        let read = try await tools.call("read_capture", arguments: latest)
        let text = String(decoding: try read.data(), as: UTF8.self)
        #expect(!text.contains("superSecretValue") && !text.contains("omitted"))
        #expect(text.contains("untrustedScreenContent") && text.contains("marked 3"))
        guard case .array(let items) = try body(read)["annotations"] else { Issue.record("Missing annotations"); return }
        #expect(items[0]["end"]?["x"]?.double == 0.25)
        #expect(items[0]["bounds"]?["height"]?.double == 0.2)
        #expect(items[0]["untrustedTargetText"] == "[hidden]")
        #expect(items[2]["number"] == nil)
        let cached = try await tools.call("list_captures", arguments: [:])
        #expect(String(decoding: try cached.data(), as: UTF8.self).contains("untrustedTextPreview"))
        let filtered = try await tools.call("list_captures", arguments: ["query": "hidden"])
        #expect(try body(filtered)["captures"] == [])
        _ = try await tools.call("read_capture", arguments: ["id": .string(row.id.uuidString)])
        #expect(calls.withLock { $0 } == 1)
        let changed = try png(width: 101)
        bytes.withLock { $0 = changed }
        _ = try await tools.call("read_capture", arguments: latest)
        #expect(calls.withLock { $0 } == 2)
    }

    @Test func cropAndMaskMatchTopLeftPixels() async throws {
        let data = try png()
        let tools = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
            candidates: { [row] }, read: { _ in AuthorizedImage(bytes: data, annotations: []) },
            recognize: { _ in [RecognizedLine(text: secret, bounds: box)] }))
        let region: JSON = ["x": .number(0.1), "y": 0, "width": .number(0.8), "height": 1]
        let result = try await tools.call("get_capture_image", arguments: ["id": "latest", "max_edge": 40, "region": region])
        #expect(try body(result)["scale"]?.double == 0.5)
        let base64 = try #require(try output(result).last?["data"]?.string)
        let pngData = try #require(Data(base64Encoded: base64))
        let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 40 && image.height == 25)
        let context = try #require(CGContext(data: nil, width: 40, height: 25, bitsPerComponent: 8, bytesPerRow: 40,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 40, height: 25))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        #expect(pixels[7 * 40 + 10] == 0)
        #expect(pixels[18 * 40 + 10] == 255)
        let bad: JSON = ["x": 1, "y": 0, "width": 1, "height": 1]
        await #expect(throws: AgentFailure.invalidArguments) {
            try await tools.call("get_capture_image", arguments: ["id": "latest", "region": bad])
        }
    }

    @Test func recognitionFailureAndMidReadEdit() async throws {
        let data = try png()
        let hide = Mutex(true)
        let tools = CaptureTools(source: CaptureSource(
            policy: { CapturePolicy(enabledSince: start, hideCredentials: hide.withLock { $0 }) },
            candidates: { [row] }, read: { _ in AuthorizedImage(bytes: data, annotations: []) },
            recognize: { _ in throw AgentFailure.storage }))
        await #expect(throws: AgentFailure.recognition) { try await tools.call("get_capture_image", arguments: latest) }
        hide.withLock { $0 = false }
        let result = try await tools.call("get_capture_image", arguments: latest)
        #expect(try output(result).last?["type"] == "image")
        let editing = Mutex(false)
        let changed = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
            candidates: { [row] }, read: { _ in
                guard !editing.withLock({ $0 }) else { throw AgentFailure.editing }
                return AuthorizedImage(bytes: data, annotations: [])
            }, recognize: { _ in editing.withLock { $0 = true }; return [] }))
        await #expect(throws: AgentFailure.editing) { try await changed.call("get_capture_image", arguments: latest) }
    }

    @Test func limitAndVisibility() async throws {
        let data = try png()
        let rows = (0..<55).map { _ in
            CaptureInfo(id: UUID(), date: row.date, mode: "area", app: nil, title: "Window")
        }
        let tools = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
            candidates: { rows }, read: { _ in AuthorizedImage(bytes: data, annotations: []) }, recognize: { _ in [] }))
        for (args, count) in [([String: JSON](), 10), (["limit": 60], 50)] {
            let result = try await tools.call("list_captures", arguments: args)
            guard case .array(let captures) = try body(result)["captures"] else { Issue.record("No list"); return }
            #expect(captures.count == count)
        }
        let invisible = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
            candidates: { ["pdfPage", "recording", "gif", "area"].map {
                CaptureInfo(id: UUID(), date: start.addingTimeInterval(-5), mode: $0, app: "Private", title: nil)
            } }, read: { _ in throw AgentFailure.unavailable }, recognize: { _ in [] }))
        let result = try await invisible.call("read_capture", arguments: latest)
        #expect(result["isError"] == true)
        #expect(try body(result)["message"]?.string?.contains("1 earlier") == true)
        #expect(!String(decoding: try result.data(), as: UTF8.self).contains("Private"))
    }
}

extension CaptureTests {
    @Test func sensitiveAnnotationProtectsIncompleteOCRAndCachedPreview() async throws {
        let data = try png()
        let annotations = Mutex([CaptureAnnotation]())
        let tools = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
            candidates: { [row] }, read: { _ in
                AuthorizedImage(bytes: data, annotations: annotations.withLock { $0 })
            }, recognize: { _ in [RecognizedLine(text: "superSecretValue", bounds: box)] }))
        let first = try await tools.call("read_capture", arguments: latest)
        #expect(String(decoding: try first.data(), as: UTF8.self).contains("superSecretValue"))
        annotations.withLock { $0 = [CaptureAnnotation(kind: .text, bounds: box, text: secret)] }
        for (tool, args) in [("list_captures", [:]), ("read_capture", latest), ("list_captures", [:])] {
            let result = try await tools.call(tool, arguments: args)
            #expect(!String(decoding: try result.data(), as: UTF8.self).contains("superSecretValue"))
        }
    }

    @Test func previewIsWithheldIfEditingStartsWhileListing() async throws {
        let data = try png()
        let second = CaptureInfo(id: UUID(), date: row.date, mode: "area", app: nil, title: nil)
        let editing = Mutex(false)
        let tools = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
            candidates: { [row, second] }, read: { id in
                if id == row.id && editing.withLock({ $0 }) { throw AgentFailure.editing }
                if id == second.id { editing.withLock { $0 = true } }
                return AuthorizedImage(bytes: data, annotations: [])
            }, recognize: { _ in [RecognizedLine(text: "private", bounds: box)] }))
        _ = try await tools.call("read_capture", arguments: latest)
        await #expect(throws: AgentFailure.editing) { try await tools.call("list_captures", arguments: [:]) }
    }
}

extension CaptureTests {
    @Test(arguments: [AgentFailure.editing, .unavailable, .notFound])
    func latestNeverSubstitutesAnOlderScreenshot(_ failure: AgentFailure) async throws {
        let data = try png()
        let pdf = CaptureInfo(id: UUID(), date: row.date, mode: "pdfPage", app: nil, title: nil)
        let older = CaptureInfo(id: UUID(), date: start.addingTimeInterval(0.5), mode: "area", app: nil, title: nil)
        let reads = Mutex([UUID]())
        let tools = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
            candidates: { [pdf, row, older] }, read: { id in
                reads.withLock { $0.append(id) }
                guard id == older.id else { throw failure }
                return AuthorizedImage(bytes: data, annotations: [])
            }, recognize: { _ in [] }))
        for tool in ["read_capture", "get_capture_image"] {
            await #expect(throws: failure) { try await tools.call(tool, arguments: latest) }
        }
        #expect(reads.withLock { $0 } == [row.id, row.id])
        let list = try body(await tools.call("list_captures", arguments: [:]))
        #expect(list["message"]?.string == "Skipped the latest screenshot. \(failure.message)")
        guard case .array(let rows) = list["captures"] else { Issue.record("Missing list"); return }
        #expect(rows.map { $0["id"] } == [.string(older.id.uuidString)])
    }

    @Test func onlyNewestEligibleFailureIsReported() async throws {
        let data = try png()
        let otherEpoch = CaptureInfo(id: UUID(), date: start, mode: "area", app: nil, title: nil)
        let unavailable = CaptureInfo(id: UUID(), date: start, mode: "area", app: nil, title: nil)
        let tools = CaptureTools(source: CaptureSource(policy: { CapturePolicy(enabledSince: start) },
            candidates: { [otherEpoch, row, unavailable] }, read: { id in
                if id == otherEpoch.id { throw AgentFailure.old }
                if id == unavailable.id { throw AgentFailure.unavailable }
                return AuthorizedImage(bytes: data, annotations: [])
            }, recognize: { _ in [] }))
        let read = try body(await tools.call("read_capture", arguments: latest))
        #expect(read["id"] == .string(row.id.uuidString))
        let list = try body(await tools.call("list_captures", arguments: [:]))
        #expect(list["message"] == nil)
    }
}
