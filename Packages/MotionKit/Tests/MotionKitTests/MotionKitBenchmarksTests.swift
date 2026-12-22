// Packages/MotionKit/Tests/MotionKitTests/MotionKitBenchmarksTests.swift

import CoreGraphics
import CoreImage
import EditorKit
import Foundation
import Testing
@testable import MotionKit

@Suite("MotionKit Performance Benchmarks")
struct MotionKitBenchmarksTests {

    @inline(never)
    private static func blackHole<T>(_ value: T) {
        withExtendedLifetime(value) {}
    }

    private static func measureMillis(
        warmup: Int = 1,
        iterations: Int = 5,
        _ body: () throws -> Double
    ) rethrows -> (medianMs: Double, checksum: Double) {
        var checksum = 0.0
        for _ in 0..<warmup {
            checksum += try body()
        }
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let start = clock.now
            checksum += try body()
            let elapsed = start.duration(to: clock.now)
            let ms = Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1e15
            samples.append(ms)
        }
        samples.sort()
        blackHole(checksum)
        return (samples[samples.count / 2], checksum)
    }

    private static func makeLargeOfflineHTML(repeats: Int = 60) -> String {
        let base = BuiltInMotionTemplates.template(id: BuiltInMotionTemplates.titleCardID)!.html
        let repeatedBlocks = (0..<repeats).map { i in
            """
            <div class="block-\(i)" data-var-text="title" style="opacity: 0.9; transform: translate3d(0,0,0);">
              <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/></svg>
              <span>Item \(i) safe content without external urls</span>
            </div>
            """
        }.joined(separator: "\n")
        return base.replacingOccurrences(of: "</body>", with: "\(repeatedBlocks)\n</body>")
    }

    @Test("Benchmark: HTMLMotionValidator & HTMLMotionContract.parseSchema")
    func benchValidatorAndSchema() throws {
        let builtIns = BuiltInMotionTemplates.all.map(\.html)
        let largeHTML = Self.makeLargeOfflineHTML(repeats: 60)

        let builtInValidateRes = Self.measureMillis(warmup: 1, iterations: 5) {
            var count = 0
            for _ in 0..<200 {
                for html in builtIns {
                    count += HTMLMotionValidator.violations(in: html).count
                }
            }
            return Double(count)
        }

        let largeValidateRes = Self.measureMillis(warmup: 1, iterations: 5) {
            var count = 0
            for _ in 0..<100 {
                count += HTMLMotionValidator.violations(in: largeHTML).count
            }
            return Double(count)
        }

        let parseSchemaRes = try Self.measureMillis(warmup: 1, iterations: 5) {
            var total = 0
            for _ in 0..<200 {
                total += try HTMLMotionContract.parseSchema(from: largeHTML).count
            }
            return Double(total)
        }

        print(String(format: "[BENCH][MotionKit] HTMLMotionValidator built-ins (6x200): %.3f ms", builtInValidateRes.medianMs))
        print(String(format: "[BENCH][MotionKit] HTMLMotionValidator large HTML (~20KB x 100): %.3f ms", largeValidateRes.medianMs))
        print(String(format: "[BENCH][MotionKit] HTMLMotionContract.parseSchema (~20KB x 200): %.3f ms", parseSchemaRes.medianMs))
        #expect(builtInValidateRes.checksum == 0)
        #expect(largeValidateRes.checksum == 0)
        #expect(parseSchemaRes.checksum > 0)
    }

    @Test("Benchmark: LRUFrameCache (100k ops, cap=128)")
    @MainActor
    func benchLRUFrameCache() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let img = try #require(ctx.makeImage())
        let cache = LRUFrameCache<String>(capacity: 128, maxBytes: 128 * 1024)
        let keys = (0..<140).map { "templatehash-0123456789abcdef-\($0)" }
        for i in 0..<128 {
            cache.set(img, for: keys[i], costBytesOverride: 256)
        }

        let res = Self.measureMillis(warmup: 1, iterations: 5) {
            var hits = 0
            for i in 0..<100_000 {
                let key = keys[i % 140]
                if cache.get(key) != nil {
                    hits += 1
                } else {
                    cache.set(img, for: key, costBytesOverride: 256)
                }
            }
            return Double(hits)
        }

        print(String(format: "[BENCH][MotionKit] LRUFrameCache (100k ops, cap=128): %.3f ms (hits=%.0f)", res.medianMs, res.checksum))
        #expect(res.checksum > 0)
    }

    @Test("Benchmark: HTMLMotionRasterizer cached custom HTML renderFrame (2000 calls)")
    func benchRasterizerCacheHitCustomHTML() async throws {
        let rasterizer = HTMLMotionRasterizer(maxCacheEntries: 128, quantizationFPS: 60.0, maxPoolSize: 1)
        let largeHTML = Self.makeLargeOfflineHTML(repeats: 60)
        let payload = HTMLOverlayPayload(
            templateID: "custom-bench",
            customHTMLContent: largeHTML,
            parameters: ["title": .string("Bench"), "subtitle": .string("Fast")],
            rect: .fullFrame
        )
        let canvas = CGSize(width: 320, height: 180)

        // Prime 1 frame in cache.
        _ = try await rasterizer.renderFrame(payload: payload, localTime: 1.0, duration: 3.5, canvasSize: canvas)

        let clock = ContinuousClock()
        var samples: [Double] = []
        var checksum = 0.0
        for _ in 0..<5 {
            let start = clock.now
            for _ in 0..<2_000 {
                let img = try await rasterizer.renderFrame(payload: payload, localTime: 1.0, duration: 3.5, canvasSize: canvas)
                checksum += Double(img.extent.width)
            }
            let elapsed = start.duration(to: clock.now)
            let ms = Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1e15
            samples.append(ms)
        }
        samples.sort()
        Self.blackHole(checksum)

        print(String(format: "[BENCH][MotionKit] HTMLMotionRasterizer cached renderFrame (2000 calls, 20KB custom HTML): %.3f ms", samples[samples.count / 2]))
        await rasterizer.shutdown()
        #expect(checksum > 0)
    }

    @Test("Parity: HTMLMotionValidator UTF-8 scanner covers all attribute, CSS, meta, comment, and script edge cases")
    func validatorEdgeCaseParity() {
        // Comments hiding external URLs must be ignored.
        let commentedOut = #"<html><body><!-- <img src="https://evil.com/a.png"> <script>fetch("https://evil.com")</script> --><div>Safe</div></body></html>"#
        #expect(HTMLMotionValidator.violations(in: commentedOut).isEmpty)

        // Uppercase tags, single quotes, unquoted attrs, srcset comma list, xlink:href, meta refresh, inline style.
        let cases: [(String, HTMLMotionViolationKind)] = [
            (#"<IMG SRC=https://evil.com/a.png>"#, .externalAttributeURL),
            (#"<img srcset="local.png 1x, https://evil.com/b.png 2x">"#, .externalAttributeURL),
            (#"<svg><use xlink:href="https://evil.com/icons.svg#a"/></svg>"#, .externalAttributeURL),
            (#"<meta http-equiv="refresh" content="0;url=https://evil.com">"#, .externalMetaRefresh),
            (#"<div style="background: url(https://evil.com/bg.png)"></div>"#, .externalCSSResource),
            (#"<script>new WebSocket("wss://evil.com/ws")</script>"#, .externalScriptNetworkCall),
            (#"<script>const u = "ftp://evil.com/file";</script>"#, .externalScriptURL),
        ]
        for (html, expectedKind) in cases {
            let found = HTMLMotionValidator.violations(in: html)
            #expect(found.contains { $0.kind == expectedKind }, "Expected \(expectedKind) for \(html), got \(found)")
        }

        // JSON script & SVG xmlns must remain allowed.
        let safeJSONAndSVG = """
        <html><body>
          <script id="capso-params" type="application/json">[{"key":"u","kind":"text","defaultValue":"https://example.com"}]</script>
          <svg xmlns="http://www.w3.org/2000/svg"><script>const ns = "http://www.w3.org/2000/svg";</script></svg>
        </body></html>
        """
        #expect(HTMLMotionValidator.violations(in: safeJSONAndSVG).isEmpty)
    }
}
