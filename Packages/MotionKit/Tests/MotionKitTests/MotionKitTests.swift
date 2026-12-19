// Packages/MotionKit/Tests/MotionKitTests/MotionKitTests.swift

import CoreGraphics
import CoreImage
import EditorKit
import Foundation
import Testing
@testable import MotionKit

@Suite("MotionKit")
struct MotionKitTests {

    // MARK: - Module & Template Registry

    @Test("exposes 6 built-in offline templates with valid schemas")
    func builtInTemplatesSchemaParsing() throws {
        #expect(BuiltInMotionTemplates.all.count == 6)

        let expectedIDs = [
            BuiltInMotionTemplates.titleCardID,
            BuiltInMotionTemplates.lowerThirdID,
            BuiltInMotionTemplates.calloutBadgeID,
            BuiltInMotionTemplates.stepIndicatorID,
            BuiltInMotionTemplates.commandBannerID,
            BuiltInMotionTemplates.endCardID,
        ]
        #expect(BuiltInMotionTemplates.all.map(\.id) == expectedIDs)

        for template in BuiltInMotionTemplates.all {
            let parsed = try HTMLMotionContract.parseSchema(from: template.html)
            #expect(!parsed.isEmpty, "Template \(template.id) must declare capso-params")
            #expect(parsed == template.schema)
            #expect(template.defaultParameters.count == parsed.count)
            // Every built-in template must pass strict offline validation.
            try HTMLMotionValidator.validate(html: template.html)
        }

        // Verify expected parameter keys & kinds for each of the 6 templates.
        let titleKeys = Set(BuiltInMotionTemplates.schema(forTemplateID: "title-card").map(\.key))
        #expect(titleKeys == ["title", "subtitle", "accentColor", "alignment"])
        let alignmentParam = BuiltInMotionTemplates.schema(forTemplateID: "title-card")
            .first(where: { $0.key == "alignment" })
        #expect(alignmentParam?.kind == .select)
        #expect(alignmentParam?.options == ["left", "center", "right"])

        let lowerThirdKeys = Set(BuiltInMotionTemplates.schema(forTemplateID: "lower-third").map(\.key))
        #expect(lowerThirdKeys == ["name", "role", "accentColor"])

        let calloutKeys = Set(BuiltInMotionTemplates.schema(forTemplateID: "callout-badge").map(\.key))
        #expect(calloutKeys == ["label", "detail", "badgeColor"])

        let stepSchema = BuiltInMotionTemplates.schema(forTemplateID: "step-indicator")
        #expect(Set(stepSchema.map(\.key)) == ["stepNumber", "totalSteps", "stepTitle", "accentColor"])
        let stepNumberParam = stepSchema.first(where: { $0.key == "stepNumber" })
        #expect(stepNumberParam?.kind == .number)
        #expect(stepNumberParam?.defaultValue == .number(1))

        let commandSchema = BuiltInMotionTemplates.schema(forTemplateID: "command-banner")
        #expect(Set(commandSchema.map(\.key)) == ["command", "caption", "theme"])
        let themeParam = commandSchema.first(where: { $0.key == "theme" })
        #expect(themeParam?.kind == .select)
        #expect(themeParam?.options == ["dark", "light", "terminal"])

        let endCardKeys = Set(BuiltInMotionTemplates.schema(forTemplateID: "end-card").map(\.key))
        #expect(endCardKeys == ["headline", "subtext", "urlText", "accentColor"])

        // Lookup tolerates `.html` suffix as well.
        #expect(BuiltInMotionTemplates.template(id: "title-card.html")?.id == "title-card")
    }

    @Test("parses all 5 parameter kinds including boolean and merges overrides")
    func contractSupportsAllParamKinds() throws {
        let html = """
        <!DOCTYPE html>
        <html>
        <head>
        <script type="application/json" id="capso-params">
        [
          { "key": "heading", "label": "Heading", "kind": "text", "defaultValue": "Hello" },
          { "key": "tint", "label": "Tint", "kind": "color", "defaultValue": "#FF00AA" },
          { "key": "scale", "label": "Scale", "kind": "number", "defaultValue": 1.25, "minValue": 0.5, "maxValue": 2.0, "step": 0.25 },
          { "key": "showIcon", "label": "Show Icon", "kind": "boolean", "defaultValue": true },
          { "key": "mode", "label": "Mode", "kind": "select", "defaultValue": "compact", "options": ["compact", "expanded"] }
        ]
        </script>
        </head>
        <body></body>
        </html>
        """

        let schemas = try HTMLMotionContract.parseSchema(from: html)
        #expect(schemas.count == 5)
        #expect(schemas.map(\.kind) == [.text, .color, .number, .boolean, .select])
        #expect(schemas[3].defaultValue == .bool(true))

        let merged = HTMLMotionContract.mergedParameters(
            ["heading": .string("Custom"), "showIcon": .bool(false)],
            with: schemas
        )
        #expect(merged["heading"] == .string("Custom"))
        #expect(merged["showIcon"] == .bool(false))
        #expect(merged["tint"] == .string("#FF00AA"))
        #expect(merged["scale"] == .number(1.25))
        #expect(merged["mode"] == .string("compact"))
    }

    @Test("rejects malformed schema JSON and duplicate parameter keys")
    func contractRejectsInvalidSchemas() {
        let invalidJSONHTML = """
        <html><head><script id="capso-params" type="application/json">{ not json }</script></head></html>
        """
        #expect(throws: HTMLMotionContractError.self) {
            _ = try HTMLMotionContract.parseSchema(from: invalidJSONHTML)
        }

        let duplicateKeyHTML = """
        <html><head><script id="capso-params" type="application/json">
        [
          { "key": "title", "label": "A", "kind": "text", "defaultValue": "1" },
          { "key": "title", "label": "B", "kind": "text", "defaultValue": "2" }
        ]
        </script></head></html>
        """
        #expect(throws: HTMLMotionContractError.duplicateParameterKey("title")) {
            _ = try HTMLMotionContract.parseSchema(from: duplicateKeyHTML)
        }
    }

    // MARK: - Offline Security Validator

    @Test("validator rejects external scripts, stylesheets, images, CSS URLs, and fetch calls")
    func validatorBlocksExternalResources() {
        let cases: [(name: String, html: String)] = [
            (
                "external https script",
                #"<html><head><script src="https://cdn.example.com/app.js"></script></head><body></body></html>"#
            ),
            (
                "external stylesheet link",
                #"<html><head><link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Inter"></head><body></body></html>"#
            ),
            (
                "external https img",
                #"<html><body><img src="https://example.com/logo.png" /></body></html>"#
            ),
            (
                "external http img",
                #"<html><body><img src="http://example.com/logo.png" /></body></html>"#
            ),
            (
                "protocol-relative script",
                #"<html><head><script src="//cdn.example.com/bundle.js"></script></head></html>"#
            ),
            (
                "CSS @import external font",
                #"<html><head><style>@import url("https://fonts.example.com/font.css");</style></head></html>"#
            ),
            (
                "CSS url() external image",
                #"<html><head><style>.box { background-image: url('https://example.com/bg.png'); }</style></head></html>"#
            ),
            (
                "inline fetch() call",
                #"<html><body><script>fetch("https://api.example.com/data");</script></body></html>"#
            ),
            (
                "inline XMLHttpRequest",
                #"<html><body><script>const x = new XMLHttpRequest();</script></body></html>"#
            ),
        ]

        for testCase in cases {
            let violations = HTMLMotionValidator.violations(in: testCase.html)
            #expect(!violations.isEmpty, "Expected violation for \(testCase.name)")
            #expect(throws: HTMLMotionValidationError.self) {
                try HTMLMotionValidator.validate(html: testCase.html)
            }
        }
    }

    @Test("validator accepts clean offline templates with inline SVG and data URIs")
    func validatorAcceptsOfflineTemplates() throws {
        let cleanHTML = """
        <!DOCTYPE html>
        <html>
        <head>
          <script id="capso-params" type="application/json">
          [{ "key": "urlText", "label": "URL", "kind": "text", "defaultValue": "capso.app" }]
          </script>
          <style>
            html, body { background: transparent; }
            .icon { background-image: url("data:image/svg+xml;utf8,<svg></svg>"); }
          </style>
        </head>
        <body>
          <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/></svg>
          <script>
            window.capsoOnSeek = function(t, d) { document.body.style.opacity = String(Math.min(1, t)); };
          </script>
        </body>
        </html>
        """

        #expect(HTMLMotionValidator.violations(in: cleanHTML).isEmpty)
        try HTMLMotionValidator.validate(html: cleanHTML)
    }

    @Test("compiles offline WKContentRuleList on MainActor")
    @MainActor
    func compilesOfflineContentRuleList() async throws {
        let ruleList = try await HTMLMotionValidator.compileOfflineContentRuleList()
        #expect(ruleList.identifier == HTMLMotionValidator.offlineContentRuleListIdentifier)
    }

    // MARK: - Offscreen WKWebView Rasterizer

    @Test("rasterizer renders title-card deterministically with alpha preservation, seek diff, and cache hit")
    func rasterizerTitleCardDeterministicSeekAndCache() async throws {
        let rasterizer = HTMLMotionRasterizer(maxCacheEntries: 32, quantizationFPS: 60.0, maxPoolSize: 1)
        let canvasSize = CGSize(width: 640, height: 360)
        let payload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            parameters: [
                "title": .string("Chapter 01"),
                "subtitle": .string("Deterministic Offline Motion"),
                "accentColor": .string("#3B82F6"),
                "alignment": .string("center"),
            ],
            rect: .fullFrame
        )

        // 1. Render at t = 0.0 (animation start: card opacity = 0)
        let frameStart = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 0.0,
            duration: 3.5,
            canvasSize: canvasSize
        )
        #expect(frameStart.extent.width == 640)
        #expect(frameStart.extent.height == 360)

        // 2. Render at t = 1.2 (card fully entered and settled)
        let frameMid = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 1.2,
            duration: 3.5,
            canvasSize: canvasSize
        )
        #expect(frameMid.extent.width == 640)
        #expect(frameMid.extent.height == 360)

        let statsAfterTwoFrames = await rasterizer.stats()
        #expect(statsAfterTwoFrames.cacheMisses == 2)
        #expect(statsAfterTwoFrames.cacheHits == 0)
        #expect(statsAfterTwoFrames.snapshotCount == 2)

        // 3. Repeat render at t = 1.2 -> must hit cache without taking another snapshot.
        let frameMidCached = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 1.2,
            duration: 3.5,
            canvasSize: canvasSize
        )
        #expect(frameMidCached.extent == frameMid.extent)

        // Also test a timestamp within the same 1/60s quantization bucket (1.201s -> same bucket as 1.200s).
        let frameMidBucketCached = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 1.201,
            duration: 3.5,
            canvasSize: canvasSize
        )
        #expect(frameMidBucketCached.extent == frameMid.extent)

        let statsAfterCacheHits = await rasterizer.stats()
        #expect(statsAfterCacheHits.cacheHits == 2)
        #expect(statsAfterCacheHits.snapshotCount == 2)

        // 4. Inspect RGBA pixel buffers for transparency preservation & deterministic seek difference.
        let rgbaStart = try renderToRGBABytes(frameStart, width: 640, height: 360)
        let rgbaMid = try renderToRGBABytes(frameMid, width: 640, height: 360)

        // Top-left corner (4, 4) should be fully transparent (alpha == 0) in both frames.
        let cornerAlphaStart = alphaAt(x: 4, y: 4, width: 640, rgba: rgbaStart)
        let cornerAlphaMid = alphaAt(x: 4, y: 4, width: 640, rgba: rgbaMid)
        #expect(cornerAlphaStart == 0, "Expected transparent background at top-left corner for t=0.0")
        #expect(cornerAlphaMid == 0, "Expected transparent background at top-left corner for t=1.2")

        // Center pixel (320, 180) at t = 1.2 should be visibly rendered (high alpha) because alignment is center.
        let centerAlphaMid = alphaAt(x: 320, y: 180, width: 640, rgba: rgbaMid)
        #expect(centerAlphaMid > 180, "Expected opaque title card at center for t=1.2, got alpha=\(centerAlphaMid)")

        // Measure pixel difference between t = 0.0 and t = 1.2.
        let diff = meanAbsolutePixelDifference(rgbaStart, rgbaMid)
        #expect(diff > 5.0, "Expected meaningful pixel difference between t=0.0 and t=1.2, got \(diff)")

        // 5. Reject unsafe custom HTML with remote script inside rasterizer.
        let unsafePayload = HTMLOverlayPayload(
            templateID: "custom",
            customHTMLContent: #"<html><head><script src="https://evil.example.com/x.js"></script></head><body></body></html>"#
        )
        await #expect(throws: HTMLMotionValidationError.self) {
            _ = try await rasterizer.renderFrame(
                payload: unsafePayload,
                localTime: 0.5,
                duration: 2.0,
                canvasSize: canvasSize
            )
        }

        await rasterizer.releaseWebViews()
    }

    @Test("rasterizer applies dynamic parameter overrides and renders all 6 built-in templates")
    func rasterizerAppliesParamsAndRendersAllTemplates() async throws {
        let rasterizer = HTMLMotionRasterizer(maxCacheEntries: 32, quantizationFPS: 60.0, maxPoolSize: 2)
        let canvasSize = CGSize(width: 480, height: 270)

        // Verify changing parameters invalidates cache and alters rendered pixels.
        let bluePayload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            parameters: [
                "title": .string("Alpha"),
                "subtitle": .string("First"),
                "accentColor": .string("#0066FF"),
                "alignment": .string("center"),
            ],
            rect: .fullFrame
        )
        let redPayload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            parameters: [
                "title": .string("Omega Release"),
                "subtitle": .string("Second Variant"),
                "accentColor": .string("#FF2244"),
                "alignment": .string("center"),
            ],
            rect: .fullFrame
        )

        let blueFrame = try await rasterizer.renderFrame(
            payload: bluePayload,
            localTime: 1.2,
            duration: 3.5,
            canvasSize: canvasSize
        )
        let redFrame = try await rasterizer.renderFrame(
            payload: redPayload,
            localTime: 1.2,
            duration: 3.5,
            canvasSize: canvasSize
        )

        let blueBytes = try renderToRGBABytes(blueFrame, width: 480, height: 270)
        let redBytes = try renderToRGBABytes(redFrame, width: 480, height: 270)
        let paramDiff = meanAbsolutePixelDifference(blueBytes, redBytes)
        #expect(paramDiff > 0.5, "Expected parameter override to change rendered pixels, got diff=\(paramDiff)")

        // Render every built-in template at t = 1.2 and verify valid dimensions, transparency, and visible content.
        for template in BuiltInMotionTemplates.all {
            let payload = HTMLOverlayPayload(
                templateID: template.id,
                parameters: template.defaultParameters,
                rect: .fullFrame
            )
            let image = try await rasterizer.renderFrame(
                payload: payload,
                localTime: 1.2,
                duration: template.defaultDuration,
                canvasSize: canvasSize
            )
            #expect(image.extent.width == 480)
            #expect(image.extent.height == 270)

            let rgba = try renderToRGBABytes(image, width: 480, height: 270)
            var opaquePixels = 0
            var transparentPixels = 0
            for index in stride(from: 3, to: rgba.count, by: 4) {
                if rgba[index] == 0 {
                    transparentPixels += 1
                } else if rgba[index] > 180 {
                    opaquePixels += 1
                }
            }
            #expect(transparentPixels > 1000, "Template \(template.id) should preserve transparent backdrop")
            #expect(opaquePixels > 500, "Template \(template.id) should draw visible opaque pixels at t=1.2")
        }

        await rasterizer.releaseWebViews()
    }

    @Test("rasterizer scales non-full-frame templates by payload.rect exactly once on a 1000x500 canvas")
    func rasterizerNonFullFrameTemplateSizing() async throws {
        let rasterizer = HTMLMotionRasterizer(maxCacheEntries: 16, quantizationFPS: 60.0, maxPoolSize: 2)
        let canvasSize = CGSize(width: 1000, height: 500)

        let templateIDs = [
            BuiltInMotionTemplates.lowerThirdID,
            BuiltInMotionTemplates.calloutBadgeID,
        ]

        for templateID in templateIDs {
            let template = try #require(BuiltInMotionTemplates.template(id: templateID))
            let payload = template.makeDefaultPayload()
            #expect(payload.rect != .fullFrame, "Template \(templateID) should use a non-full-frame default rect")

            let image = try await rasterizer.renderFrame(
                payload: payload,
                localTime: 1.2,
                duration: template.defaultDuration,
                canvasSize: canvasSize
            )

            let expectedWidth = canvasSize.width * payload.rect.width
            let expectedHeight = canvasSize.height * payload.rect.height
            #expect(
                abs(image.extent.width - expectedWidth) <= 1.0,
                "Template \(templateID) width \(image.extent.width) should match \(expectedWidth) ±1px"
            )
            #expect(
                abs(image.extent.height - expectedHeight) <= 1.0,
                "Template \(templateID) height \(image.extent.height) should match \(expectedHeight) ±1px"
            )

            let widthInt = Int(image.extent.width.rounded())
            let heightInt = Int(image.extent.height.rounded())
            let rgba = try renderToRGBABytes(image, width: widthInt, height: heightInt)
            var opaquePixels = 0
            var transparentPixels = 0
            for index in stride(from: 3, to: rgba.count, by: 4) {
                if rgba[index] == 0 {
                    transparentPixels += 1
                } else if rgba[index] > 180 {
                    opaquePixels += 1
                }
            }
            #expect(transparentPixels > 100, "Template \(templateID) should preserve transparent backdrop")
            #expect(opaquePixels > 100, "Template \(templateID) should draw visible opaque pixels")
        }

        await rasterizer.releaseWebViews()
    }

    @Test("rasterizer fails closed when WKContentRuleList compilation fails")
    func rasterizerFailsClosedWhenRuleListCompilationFails() async {
        let expectedError = HTMLMotionValidationError.contentRuleListCompilationFailed(
            "Simulated WKContentRuleList compilation failure"
        )
        let rasterizer = HTMLMotionRasterizer(
            maxCacheEntries: 8,
            quantizationFPS: 60.0,
            maxPoolSize: 1,
            offlineRuleListCompiler: {
                throw expectedError
            }
        )

        let payload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            rect: .fullFrame
        )

        await #expect(throws: expectedError) {
            _ = try await rasterizer.renderFrame(
                payload: payload,
                localTime: 1.0,
                duration: 3.5,
                canvasSize: CGSize(width: 320, height: 180)
            )
        }

        // Subsequent attempts must continue failing closed rather than caching a nil rule list.
        await #expect(throws: expectedError) {
            _ = try await rasterizer.renderFrame(
                payload: payload,
                localTime: 1.0,
                duration: 3.5,
                canvasSize: CGSize(width: 320, height: 180)
            )
        }

        let stats = await rasterizer.stats()
        #expect(stats.snapshotCount == 0)
        #expect(stats.cachedFrameCount == 0)
    }

    @Test("concurrent releaseWebViews fails queued renderFrame waiter promptly without hanging")
    func concurrentReleaseWebViewsFailsQueuedWaiterPromptly() async throws {
        @MainActor
        final class WaiterGate {
            private var continuation: CheckedContinuation<Void, Never>?
            private var signalled = false

            func signal() {
                signalled = true
                continuation?.resume()
                continuation = nil
            }

            func wait() async {
                if signalled { return }
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                }
            }
        }

        let gate = await MainActor.run { WaiterGate() }
        let precompiledRuleList = try await HTMLMotionValidator.compileOfflineContentRuleList()

        let rasterizer = HTMLMotionRasterizer(
            maxCacheEntries: 8,
            quantizationFPS: 60.0,
            maxPoolSize: 1,
            offlineRuleListCompiler: {
                precompiledRuleList
            },
            onSlotWaiterEnqueued: {
                gate.signal()
            }
        )

        let canvasSize = CGSize(width: 480, height: 270)
        let firstPayload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            parameters: ["title": .string("First")],
            rect: .fullFrame
        )
        let secondPayload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.lowerThirdID,
            parameters: ["name": .string("Second")],
            rect: .fullFrame
        )

        let firstTask = Task {
            try await rasterizer.renderFrame(
                payload: firstPayload,
                localTime: 0.5,
                duration: 3.5,
                canvasSize: canvasSize
            )
        }
        let secondTask = Task {
            try await rasterizer.renderFrame(
                payload: secondPayload,
                localTime: 1.0,
                duration: 4.0,
                canvasSize: canvasSize
            )
        }

        // Wait until the second renderFrame is deterministically queued in slotWaiters.
        await gate.wait()

        let clock = ContinuousClock()
        let start = clock.now
        await rasterizer.releaseWebViews()

        await #expect(throws: HTMLMotionRasterizerError.webViewReleased) {
            _ = try await secondTask.value
        }

        do {
            _ = try await firstTask.value
        } catch let error as HTMLMotionRasterizerError {
            #expect(error == .webViewReleased)
        }

        let elapsed = start.duration(to: clock.now)
        #expect(elapsed < .seconds(2), "Queued waiter and in-flight render should complete promptly on releaseWebViews(), took \(elapsed)")

        // Subsequent render after releaseWebViews() must allocate a fresh slot and succeed.
        let recovered = try await rasterizer.renderFrame(
            payload: firstPayload,
            localTime: 1.2,
            duration: 3.5,
            canvasSize: canvasSize
        )
        #expect(recovered.extent.width == 480)
        #expect(recovered.extent.height == 270)

        await rasterizer.releaseWebViews()
    }

    // MARK: - Pixel Inspection Helpers

    private func renderToRGBABytes(_ image: CIImage, width: Int, height: Int) throws -> [UInt8] {
        let context = CIContext(options: [.useSoftwareRenderer: false])
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        context.render(
            image,
            toBitmap: &bytes,
            rowBytes: width * 4,
            bounds: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)),
            format: .RGBA8,
            colorSpace: colorSpace
        )
        return bytes
    }

    private func alphaAt(x: Int, y: Int, width: Int, rgba: [UInt8]) -> UInt8 {
        let index = (y * width + x) * 4 + 3
        return rgba[index]
    }

    private func meanAbsolutePixelDifference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var totalDiff: Int = 0
        for i in 0..<lhs.count {
            totalDiff += abs(Int(lhs[i]) - Int(rhs[i]))
        }
        return Double(totalDiff) / Double(lhs.count)
    }
}
