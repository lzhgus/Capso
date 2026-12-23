// Packages/MotionKit/Sources/MotionKit/HTMLMotionValidator.swift

import Foundation

/// Category of offline-security violation detected in an HTML motion template.
public enum HTMLMotionViolationKind: String, Sendable, Equatable, Hashable {
    case externalAttributeURL
    case externalCSSResource
    case externalScriptNetworkCall
    case externalScriptURL
    case externalMetaRefresh
}

/// A single static offline-validation finding inside an HTML template.
public struct HTMLMotionValidationViolation: Sendable, Equatable, Hashable {
    public let kind: HTMLMotionViolationKind
    public let detail: String
    public let matchedSnippet: String

    public init(kind: HTMLMotionViolationKind, detail: String, matchedSnippet: String) {
        self.kind = kind
        self.detail = detail
        self.matchedSnippet = matchedSnippet
    }
}

/// Error thrown when an HTML template fails offline security validation or rule-list compilation.
public enum HTMLMotionValidationError: Error, LocalizedError, Sendable, Equatable {
    case externalResourcesDisallowed([HTMLMotionValidationViolation])
    case contentRuleListCompilationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .externalResourcesDisallowed(let violations):
            let summary = violations
                .prefix(3)
                .map { "\($0.detail) (\($0.matchedSnippet))" }
                .joined(separator: "; ")
            return "HTML motion template must be 100% offline. Disallowed references: \(summary)"
        case .contentRuleListCompilationFailed(let reason):
            return "Failed to compile offline WKContentRuleList: \(reason)"
        }
    }
}

/// Validates that HTML motion templates are completely self-contained and offline,
/// and provides a compiled `WKContentRuleList` that blocks all remote network requests at runtime.
public enum HTMLMotionValidator: Sendable {

    /// Identifier used when storing the compiled offline content rule list.
    public static let offlineContentRuleListIdentifier = "com.capso.motionkit.offline-network-block.v1"

    /// Maximum recursive validation depth for nested `<iframe srcdoc="...">` documents.
    private static let maxSrcdocDepth = 4

    /// WebKit content-blocker rule list JSON blocking all remote network schemes.
    public static let offlineContentRuleListJSON: String = """
    [
      {
        "trigger": {
          "url-filter": "^https?://"
        },
        "action": {
          "type": "block"
        }
      },
      {
        "trigger": {
          "url-filter": "^wss?://"
        },
        "action": {
          "type": "block"
        }
      },
      {
        "trigger": {
          "url-filter": "^ftp://"
        },
        "action": {
          "type": "block"
        }
      }
    ]
    """

    /// Statically validates that `html` contains no external URLs or network calls.
    /// Throws `HTMLMotionValidationError.externalResourcesDisallowed` if any violation is found.
    public static func validate(html: String) throws {
        let found = violations(in: html)
        if !found.isEmpty {
            throw HTMLMotionValidationError.externalResourcesDisallowed(found)
        }
    }

    /// Scans `html` and returns all detected offline-security violations.
    public static func violations(in html: String) -> [HTMLMotionValidationViolation] {
        guard !html.isEmpty else { return [] }
        var found: [HTMLMotionValidationViolation] = []
        scanDocument(html, depth: 0, into: &found)
        return found
    }

    /// Returns true if a URL is allowed for offline navigation inside the motion WebView.
    public static func isAllowedOfflineNavigationURL(_ url: URL?) -> Bool {
        guard let url else { return true }
        let scheme = url.scheme?.lowercased()
        switch scheme {
        case nil, "", "about", "data":
            return true
        default:
            return false
        }
    }

    // MARK: - Private ASCII Needles & Compiled Regexes

    private static let scriptTagName: [UInt8] = Array("script".utf8)
    private static let scriptCloseNeedle: [UInt8] = Array("</script".utf8)
    private static let styleTagName: [UInt8] = Array("style".utf8)
    private static let styleCloseNeedle: [UInt8] = Array("</style".utf8)
    private static let svgTagName: [UInt8] = Array("svg".utf8)
    private static let mathTagName: [UInt8] = Array("math".utf8)
    private static let annotationXMLTagName: [UInt8] = Array("annotation-xml".utf8)
    private static let mglyphTagName: [UInt8] = Array("mglyph".utf8)
    private static let malignmarkTagName: [UInt8] = Array("malignmark".utf8)
    private static let fontTagName: [UInt8] = Array("font".utf8)
    private static let cdataOpenNeedle: [UInt8] = Array("<![CDATA[".utf8)
    private static let attrColor: [UInt8] = Array("color".utf8)
    private static let attrFace: [UInt8] = Array("face".utf8)
    private static let attrSize: [UInt8] = Array("size".utf8)
    private static let textareaTagName: [UInt8] = Array("textarea".utf8)
    private static let textareaCloseNeedle: [UInt8] = Array("</textarea".utf8)
    private static let titleTagName: [UInt8] = Array("title".utf8)
    private static let titleCloseNeedle: [UInt8] = Array("</title".utf8)
    private static let iframeTagName: [UInt8] = Array("iframe".utf8)
    private static let iframeCloseNeedle: [UInt8] = Array("</iframe".utf8)
    private static let xmpTagName: [UInt8] = Array("xmp".utf8)
    private static let xmpCloseNeedle: [UInt8] = Array("</xmp".utf8)
    private static let noembedTagName: [UInt8] = Array("noembed".utf8)
    private static let noembedCloseNeedle: [UInt8] = Array("</noembed".utf8)
    private static let noframesTagName: [UInt8] = Array("noframes".utf8)
    private static let noframesCloseNeedle: [UInt8] = Array("</noframes".utf8)
    private static let noscriptTagName: [UInt8] = Array("noscript".utf8)
    private static let noscriptCloseNeedle: [UInt8] = Array("</noscript".utf8)
    private static let metaTagName: [UInt8] = Array("meta".utf8)
    private static let refreshValue: [UInt8] = Array("refresh".utf8)
    private static let cssURLNeedle: [UInt8] = Array("url(".utf8)
    private static let cssImportNeedle: [UInt8] = Array("@import".utf8)

    private static let attrSrc: [UInt8] = Array("src".utf8)
    private static let attrHref: [UInt8] = Array("href".utf8)
    private static let attrSrcset: [UInt8] = Array("srcset".utf8)
    private static let attrPoster: [UInt8] = Array("poster".utf8)
    private static let attrAction: [UInt8] = Array("action".utf8)
    private static let attrFormaction: [UInt8] = Array("formaction".utf8)
    private static let attrData: [UInt8] = Array("data".utf8)
    private static let attrBackground: [UInt8] = Array("background".utf8)
    private static let attrPing: [UInt8] = Array("ping".utf8)
    private static let attrManifest: [UInt8] = Array("manifest".utf8)
    private static let attrXlinkHref: [UInt8] = Array("xlink:href".utf8)
    private static let attrEncoding: [UInt8] = Array("encoding".utf8)
    private static let attrType: [UInt8] = Array("type".utf8)
    private static let attrStyle: [UInt8] = Array("style".utf8)
    private static let attrSrcdoc: [UInt8] = Array("srcdoc".utf8)
    private static let attrHTTPEquiv: [UInt8] = Array("http-equiv".utf8)
    private static let attrContent: [UInt8] = Array("content".utf8)
    private static let appJSONNeedle: [UInt8] = Array("application/json".utf8)
    private static let appLDJSONNeedle: [UInt8] = Array("application/ld+json".utf8)

    private static let jsFetchNeedle: [UInt8] = Array("fetch".utf8)
    private static let jsXHRNeedle: [UInt8] = Array("XMLHttpRequest".utf8)
    private static let jsWSNeedle: [UInt8] = Array("WebSocket".utf8)
    private static let jsESNeedle: [UInt8] = Array("EventSource".utf8)
    private static let jsBeaconNeedle: [UInt8] = Array("sendBeacon".utf8)
    private static let jsImportScriptsNeedle: [UInt8] = Array("importScripts".utf8)

    private static let externalURLSchemeRegex = try! NSRegularExpression(
        pattern: #"(?:^|[\s,])(?:https?:|wss?:|ftp:)?//[^\s'",)]+"#,
        options: [.caseInsensitive]
    )

    private static let jsNetworkCallRegex = try! NSRegularExpression(
        pattern: #"\b(?:fetch\s*\(|XMLHttpRequest\b|WebSocket\b|EventSource\b|sendBeacon\s*\(|importScripts\s*\()"#,
        options: []
    )

    private static let jsExternalURLRegex = try! NSRegularExpression(
        pattern: #"(?:https?:|wss?:|ftp:)//[^\s'"`<>)]+"#,
        options: [.caseInsensitive]
    )

    // MARK: - Unified HTML5-Aware Single-Pass Scanner

    private enum ElementNS: UInt8, Equatable {
        case html
        case svg
        case math
    }

    private enum OpenTagKind: UInt8, Equatable {
        case other
        case svg
        case math
        case svgTitle
        case svgDesc
        case svgForeignObject
        case mathAnnotationHTML
        case mathAnnotationXML
        case mathTextIntegration
        case foreignStyle
        case foreignScript

        @inline(__always)
        var isHTMLIntegrationPoint: Bool {
            switch self {
            case .svgTitle, .svgDesc, .svgForeignObject, .mathAnnotationHTML:
                return true
            default:
                return false
            }
        }

        @inline(__always)
        var isIntegrationOrMathTextPoint: Bool {
            isHTMLIntegrationPoint || self == .mathTextIntegration
        }
    }

    private struct OpenElement {
        let ns: ElementNS
        let kind: OpenTagKind
        let name: String
        let isSpecial: Bool
        let isHTMLScopeBarrier: Bool
        let collectorIndex: Int // index into active foreign <style>/<script> collector array, or -1
    }

    private enum ForeignCollectorKind: UInt8 {
        case style
        case script
    }

    private struct ForeignTextCollector {
        let kind: ForeignCollectorKind
        var text: String = ""
    }

    /// WHATWG HTML5 §13.1.2 void HTML elements (do not remain on the stack of open elements).
    private static let htmlVoidTags: Set<String> = [
        "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame",
        "hr", "img", "input", "keygen", "link", "meta", "param", "source", "track", "wbr"
    ]

    /// WHATWG HTML5 §13.2.4.2 HTML-namespace "special" category elements.
    private static let htmlSpecialTags: Set<String> = [
        "address", "applet", "area", "article", "aside", "base", "basefont", "bgsound",
        "blockquote", "body", "br", "button", "caption", "center", "col", "colgroup",
        "dd", "details", "dir", "div", "dl", "dt", "embed", "fieldset", "figcaption",
        "figure", "footer", "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5",
        "h6", "head", "header", "hgroup", "hr", "html", "iframe", "img", "input",
        "keygen", "li", "link", "listing", "main", "marquee", "menu", "meta", "nav",
        "noembed", "noframes", "noscript", "object", "ol", "p", "param", "plaintext",
        "pre", "script", "search", "section", "select", "source", "style", "summary",
        "table", "tbody", "td", "tfoot", "th", "thead", "title", "tr", "track", "ul",
        "wbr", "xmp"
    ]

    /// WHATWG HTML5 §13.2.4.2 HTML-namespace default scope barriers.
    private static let htmlScopeBarrierTags: Set<String> = [
        "applet", "caption", "html", "marquee", "object", "table", "td", "template", "th"
    ]

    /// HTML start tags that implicitly close an open `<p>` in button scope (WHATWG §13.2.6.4.7).
    private static let htmlImplicitPClosingTags: Set<String> = [
        "address", "article", "aside", "blockquote", "details", "div", "dl", "fieldset",
        "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "hgroup", "hr", "main", "menu", "nav", "ol", "p", "pre", "search",
        "section", "table", "ul"
    ]

    private static func scanDocument(
        _ html: String,
        depth: Int,
        into violations: inout [HTMLMotionValidationViolation]
    ) {
        guard !html.isEmpty else { return }
        var utf8View = html
        utf8View.withUTF8 { buf in
            let count = buf.count
            guard count > 0 else { return }
            scanSlice(buf, start: 0, end: count, depth: depth, into: &violations)
        }
    }

    private static func scanSlice(
        _ buf: UnsafeBufferPointer<UInt8>,
        start sliceStart: Int,
        end sliceEnd: Int,
        depth: Int,
        into violations: inout [HTMLMotionValidationViolation]
    ) {
        // Lightweight WHATWG HTML5 §13.2.6 stack of open elements (only active when inside `<svg>`/`<math>`).
        // Index stacks give O(1) end-tag eligibility checks and O(N) total amortized stack work across all inputs.
        var openElements: [OpenElement] = []
        var foreignIndices: [Int] = []
        var htmlIndices: [Int] = []
        var specialIndices: [Int] = []
        var htmlScopeBarrierIndices: [Int] = []
        var foreignIndicesByName: [String: [Int]] = [:]
        var htmlIndicesByName: [String: [Int]] = [:]

        // Foreign `<style>` and executable `<script>` Data-state text collectors (strictly O(N)).
        var collectors: [ForeignTextCollector] = []
        var activeStyleCollectors: [Int] = []
        var activeScriptCollectors: [Int] = []

        @inline(__always)
        func flushCollector(_ collectorIndex: Int) {
            let text = collectors[collectorIndex].text
            collectors[collectorIndex].text = ""
            guard !text.isEmpty else { return }
            switch collectors[collectorIndex].kind {
            case .style:
                scanCSSChunk(text, into: &violations)
            case .script:
                var copy = text
                copy.withUTF8 { scriptBuf in
                    scanExecutableScriptBody(scriptBuf, start: 0, end: scriptBuf.count, into: &violations)
                }
            }
        }

        @inline(__always)
        func pushElement(
            ns: ElementNS,
            kind: OpenTagKind,
            name: String,
            isSpecial: Bool,
            isHTMLScopeBarrier: Bool = false,
            collectorKind: ForeignCollectorKind? = nil
        ) {
            let idx = openElements.count
            var collectorIdx = -1
            if let collectorKind {
                collectorIdx = collectors.count
                collectors.append(ForeignTextCollector(kind: collectorKind))
                switch collectorKind {
                case .style: activeStyleCollectors.append(collectorIdx)
                case .script: activeScriptCollectors.append(collectorIdx)
                }
            }
            openElements.append(
                OpenElement(
                    ns: ns,
                    kind: kind,
                    name: name,
                    isSpecial: isSpecial,
                    isHTMLScopeBarrier: isHTMLScopeBarrier,
                    collectorIndex: collectorIdx
                )
            )
            if ns == .html {
                htmlIndices.append(idx)
                htmlIndicesByName[name, default: []].append(idx)
            } else {
                foreignIndices.append(idx)
                foreignIndicesByName[name, default: []].append(idx)
            }
            if isSpecial {
                specialIndices.append(idx)
            }
            if isHTMLScopeBarrier {
                htmlScopeBarrierIndices.append(idx)
            }
        }

        @inline(__always)
        func popTopElement() {
            guard let removed = openElements.popLast() else { return }
            if removed.ns == .html {
                _ = htmlIndices.popLast()
                _ = htmlIndicesByName[removed.name]?.popLast()
            } else {
                _ = foreignIndices.popLast()
                _ = foreignIndicesByName[removed.name]?.popLast()
            }
            if removed.isSpecial {
                _ = specialIndices.popLast()
            }
            if removed.isHTMLScopeBarrier {
                _ = htmlScopeBarrierIndices.popLast()
            }
            if removed.collectorIndex >= 0 {
                switch collectors[removed.collectorIndex].kind {
                case .style: _ = activeStyleCollectors.popLast()
                case .script: _ = activeScriptCollectors.popLast()
                }
                flushCollector(removed.collectorIndex)
            }
        }

        @inline(__always)
        func popDownTo(index targetIndex: Int) {
            while openElements.count > targetIndex {
                popTopElement()
            }
        }

        /// WHATWG §13.2.6.5 breakout pop: pops at least one element, then continues popping until
        /// the stack is empty or the current node is in HTML namespace or an HTML/MathML-text integration point.
        @inline(__always)
        func popForeignBreakout() {
            guard !openElements.isEmpty else { return }
            popTopElement()
            while let last = openElements.last {
                if last.ns == .html || last.kind.isIntegrationOrMathTextPoint {
                    break
                }
                popTopElement()
            }
        }

        @inline(__always)
        func appendForeignDataText(_ text: String) {
            if let styleIdx = activeStyleCollectors.last {
                collectors[styleIdx].text.append(text)
            }
            if let scriptIdx = activeScriptCollectors.last {
                collectors[scriptIdx].text.append(text)
            }
        }

        @inline(__always)
        func isForeignModeForStartTag(nameStart: Int, nameLen: Int) -> Bool {
            guard let current = openElements.last else { return false }
            if current.ns == .html { return false }
            if current.kind.isHTMLIntegrationPoint { return false }
            if current.kind == .mathTextIntegration {
                // WHATWG §13.2.6.1: inside MathML text integration points, only `<mglyph>` and `<malignmark>` stay in MathML.
                if (nameLen == mglyphTagName.count && matchesASCIICaseInsensitive(buf, at: nameStart, needle: mglyphTagName))
                    || (nameLen == malignmarkTagName.count && matchesASCIICaseInsensitive(buf, at: nameStart, needle: malignmarkTagName))
                {
                    return true
                }
                return false
            }
            if current.kind == .mathAnnotationXML {
                // WHATWG §13.2.6.1 rule 5: `<svg>` start tag inside MathML `<annotation-xml>` dispatches to HTML mode.
                if nameLen == svgTagName.count && matchesASCIICaseInsensitive(buf, at: nameStart, needle: svgTagName) {
                    return false
                }
                return true
            }
            return true
        }

        @inline(__always)
        func lowercaseTagName(start: Int, len: Int) -> String {
            var bytes = [UInt8]()
            bytes.reserveCapacity(len)
            for k in 0..<len {
                bytes.append(asciiLower(buf[start + k]))
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        var i = sliceStart
        while i < sliceEnd {
            if buf[i] != 0x3C { // '<'
                let textStart = i
                i += 1
                while i < sliceEnd && buf[i] != 0x3C {
                    i += 1
                }
                if !activeStyleCollectors.isEmpty || !activeScriptCollectors.isEmpty {
                    let decoded = decodeEntitiesIfNeeded(buf, start: textStart, end: i, isAttributeValue: false)
                    appendForeignDataText(decoded)
                }
                continue
            }

            // 1a. HTML comment `<!-- ... -->` in Data state (HTML or foreign).
            if i + 3 < sliceEnd
                && buf[i + 1] == 0x21 // '!'
                && buf[i + 2] == 0x2D // '-'
                && buf[i + 3] == 0x2D // '-'
            {
                // HTML5 abbreviated empty comments: `<!-->` and `<!--->`
                if i + 4 < sliceEnd && buf[i + 4] == 0x3E {
                    i += 5
                    continue
                }
                if i + 5 < sliceEnd && buf[i + 4] == 0x2D && buf[i + 5] == 0x3E {
                    i += 6
                    continue
                }

                var j = i + 4
                var closed = false
                while j + 2 < sliceEnd {
                    if buf[j] == 0x2D && buf[j + 1] == 0x2D {
                        if buf[j + 2] == 0x3E { // `-->`
                            i = j + 3
                            closed = true
                            break
                        }
                        if buf[j + 2] == 0x21 && j + 3 < sliceEnd && buf[j + 3] == 0x3E { // `--!>`
                            i = j + 4
                            closed = true
                            break
                        }
                    }
                    j += 1
                }
                if !closed {
                    // HTML5 EOF comment state: an unclosed `<!--` consumes to EOF (strictly O(N)).
                    i = sliceEnd
                }
                continue
            }

            // 1b. Foreign CDATA section `<![CDATA[ ... ]]>` (WHATWG §13.2.5.42: allowed iff adjusted current node is NOT HTML).
            if let current = openElements.last, current.ns != .html,
               i + cdataOpenNeedle.count <= sliceEnd,
               matchesASCIIExact(buf, at: i, needle: cdataOpenNeedle)
            {
                let dataStart = i + cdataOpenNeedle.count
                var j = dataStart
                var dataEnd = sliceEnd
                var afterCDATA = sliceEnd
                while j + 2 < sliceEnd {
                    if buf[j] == 0x5D && buf[j + 1] == 0x5D && buf[j + 2] == 0x3E { // `]]>`
                        dataEnd = j
                        afterCDATA = j + 3
                        break
                    }
                    j += 1
                }
                if (!activeStyleCollectors.isEmpty || !activeScriptCollectors.isEmpty) && dataEnd > dataStart {
                    let rawCDATA = String(decoding: buf[dataStart..<dataEnd], as: UTF8.self)
                    appendForeignDataText(rawCDATA)
                }
                i = afterCDATA
                continue
            }

            // 1c. Bogus comments & DOCTYPE (`<?...`, `<!...` other than `<!--`/foreign CDATA) — consume up to first `>`.
            if i + 1 < sliceEnd && (buf[i + 1] == 0x3F || buf[i + 1] == 0x21) { // '?' or '!'
                var j = i + 2
                while j < sliceEnd && buf[j] != 0x3E {
                    j += 1
                }
                i = j < sliceEnd ? (j + 1) : sliceEnd
                continue
            }

            // 2. End tag (`</[A-Za-z]...>`), empty end tag (`</>`), or end-tag bogus comment (`</` + non-alpha).
            if i + 1 < sliceEnd && buf[i + 1] == 0x2F { // '/'
                if i + 2 >= sliceEnd {
                    // `</` at EOF is literal text in HTML5 Data state.
                    if !activeStyleCollectors.isEmpty || !activeScriptCollectors.isEmpty {
                        appendForeignDataText("</")
                    }
                    i = sliceEnd
                    continue
                }
                if buf[i + 2] == 0x3E { // `</>`
                    i += 3
                    continue
                }
                if !isASCIIAlpha(buf[i + 2]) {
                    // WHATWG §13.2.5.7 -> Bogus comment state: consumes up to the first `>`.
                    var j = i + 2
                    while j < sliceEnd && buf[j] != 0x3E {
                        j += 1
                    }
                    i = j < sliceEnd ? (j + 1) : sliceEnd
                    continue
                }

                let nameStart = i + 2
                var nameEnd = nameStart + 1
                while nameEnd < sliceEnd
                    && !isASCIIWhitespace(buf[nameEnd])
                    && buf[nameEnd] != 0x3E // '>'
                    && buf[nameEnd] != 0x2F // '/'
                {
                    nameEnd += 1
                }
                let nameLen = nameEnd - nameStart
                if let current = openElements.last {
                    let lowerName = lowercaseTagName(start: nameStart, len: nameLen)
                    if current.ns != .html {
                        // WHATWG §13.2.6.1: end tags when adjusted current node is in SVG/MathML go to foreign content.
                        if lowerName == "p" || lowerName == "br" {
                            popForeignBreakout()
                        } else {
                            let htmlBarrier = htmlIndices.last ?? -1
                            if let matchIdx = foreignIndicesByName[lowerName]?.last, matchIdx > htmlBarrier {
                                popDownTo(index: matchIdx)
                            }
                        }
                    } else {
                        // HTML mode end tag while inside an enclosing foreign integration point.
                        let foreignBarrier = foreignIndices.last ?? -1
                        if htmlSpecialTags.contains(lowerName) {
                            let scopeBarrier = htmlScopeBarrierIndices.last ?? -1
                            if let matchIdx = htmlIndicesByName[lowerName]?.last,
                               matchIdx > foreignBarrier,
                               scopeBarrier <= matchIdx
                            {
                                popDownTo(index: matchIdx)
                            }
                        } else {
                            // WHATWG §13.2.6.4.7 "Any other end tag": stops at any special element.
                            let specialBarrier = specialIndices.last ?? -1
                            if let matchIdx = htmlIndicesByName[lowerName]?.last,
                               matchIdx > foreignBarrier,
                               matchIdx > specialBarrier
                            {
                                popDownTo(index: matchIdx)
                            }
                        }
                    }
                }
                let endTagClose = parseOpenTagAttributes(buf, from: nameEnd, end: sliceEnd) { _, _, _, _, _ in }.tagEnd
                i = endTagClose < sliceEnd ? (endTagClose + 1) : sliceEnd
                continue
            }

            // 3. Open tag: `<[A-Za-z]...` (otherwise literal `<` in Data state).
            guard i + 1 < sliceEnd, isASCIIAlpha(buf[i + 1]) else {
                if !activeStyleCollectors.isEmpty || !activeScriptCollectors.isEmpty {
                    appendForeignDataText("<")
                }
                i += 1
                continue
            }

            let tagStart = i
            let tagNameStart = i + 1
            var tagNameEnd = tagNameStart + 1
            while tagNameEnd < sliceEnd
                && !isASCIIWhitespace(buf[tagNameEnd])
                && buf[tagNameEnd] != 0x3E // '>'
                && buf[tagNameEnd] != 0x2F // '/'
            {
                tagNameEnd += 1
            }

            let tagNameLen = tagNameEnd - tagNameStart
            var inForeignContent = isForeignModeForStartTag(nameStart: tagNameStart, nameLen: tagNameLen)

            // WHATWG §13.2.6.5: unconditional HTML breakout start tags exit foreign content.
            if inForeignContent && isForeignContentBreakoutTag(buf, nameStart: tagNameStart, nameLen: tagNameLen) {
                popForeignBreakout()
                inForeignContent = false
            }

            let isScript = tagNameLen == scriptTagName.count
                && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: scriptTagName)
            let isStyle = !isScript && tagNameLen == styleTagName.count
                && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: styleTagName)
            let isMeta = !isScript && !isStyle && tagNameLen == metaTagName.count
                && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: metaTagName)
            let isForeignFont = inForeignContent
                && tagNameLen == fontTagName.count
                && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: fontTagName)

            var inertHTMLCloseNeedle: [UInt8]? = nil
            if !inForeignContent && !isScript && !isStyle && !isMeta {
                switch tagNameLen {
                case 3:
                    if matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: xmpTagName) {
                        inertHTMLCloseNeedle = xmpCloseNeedle
                    }
                case 5:
                    if matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: titleTagName) {
                        inertHTMLCloseNeedle = titleCloseNeedle
                    }
                case 6:
                    if matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: iframeTagName) {
                        inertHTMLCloseNeedle = iframeCloseNeedle
                    }
                case 7:
                    if matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: noembedTagName) {
                        inertHTMLCloseNeedle = noembedCloseNeedle
                    }
                case 8:
                    if matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: textareaTagName) {
                        inertHTMLCloseNeedle = textareaCloseNeedle
                    } else if matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: noframesTagName) {
                        inertHTMLCloseNeedle = noframesCloseNeedle
                    } else if matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: noscriptTagName) {
                        inertHTMLCloseNeedle = noscriptCloseNeedle
                    }
                default:
                    break
                }
            }

            var scriptTypeAttrCount = 0
            var scriptTypeIsJSON = false
            var isMetaRefresh = false
            var metaContentRanges: [(start: Int, end: Int)] = []
            var encodingAttrCount = 0
            var annotationXMLIsHTMLIntegration = false
            var fontTriggersBreakout = false
            let currentForeignNS: ElementNS? = inForeignContent ? openElements.last?.ns : nil
            let isMathAnnotationXML = (currentForeignNS == .math)
                && tagNameLen == annotationXMLTagName.count
                && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: annotationXMLTagName)

            let parsedTag = parseOpenTagAttributes(buf, from: tagNameEnd, end: sliceEnd) { nameStart, nameEnd, valStart, valEnd, hasValue in
                let nameLen = nameEnd - nameStart

                if isForeignFont {
                    if (nameLen == attrColor.count && matchesASCIICaseInsensitive(buf, at: nameStart, needle: attrColor))
                        || (nameLen == attrFace.count && matchesASCIICaseInsensitive(buf, at: nameStart, needle: attrFace))
                        || (nameLen == attrSize.count && matchesASCIICaseInsensitive(buf, at: nameStart, needle: attrSize))
                    {
                        fontTriggersBreakout = true
                    }
                }

                if isMathAnnotationXML,
                   nameLen == attrEncoding.count,
                   matchesASCIICaseInsensitive(buf, at: nameStart, needle: attrEncoding)
                {
                    encodingAttrCount += 1
                    // WHATWG HTML5: first `encoding` attribute wins; exact ASCII case-insensitive match
                    // after case-sensitive WHATWG named/numeric entity decoding with NO whitespace trimming.
                    if encodingAttrCount == 1 && hasValue {
                        let decoded = decodeEntitiesIfNeeded(buf, start: valStart, end: valEnd, isAttributeValue: true)
                        let lowered = decoded.lowercased()
                        if lowered == "text/html" || lowered == "application/xhtml+xml" {
                            annotationXMLIsHTMLIntegration = true
                        }
                    }
                }

                if isScript,
                   nameLen == attrType.count,
                   matchesASCIICaseInsensitive(buf, at: nameStart, needle: attrType)
                {
                    scriptTypeAttrCount += 1
                    if scriptTypeAttrCount == 1 && hasValue {
                        var sStart = valStart
                        var sEnd = valEnd
                        while sStart < sEnd && isASCIIWhitespace(buf[sStart]) { sStart += 1 }
                        while sEnd > sStart && isASCIIWhitespace(buf[sEnd - 1]) { sEnd -= 1 }
                        let trimmedLen = sEnd - sStart
                        if (trimmedLen == appJSONNeedle.count
                            && matchesASCIICaseInsensitive(buf, at: sStart, needle: appJSONNeedle))
                            || (trimmedLen == appLDJSONNeedle.count
                                && matchesASCIICaseInsensitive(buf, at: sStart, needle: appLDJSONNeedle))
                        {
                            scriptTypeIsJSON = true
                        }
                    } else {
                        // Multiple or valueless `type` attributes: treat conservatively as executable.
                        scriptTypeIsJSON = false
                    }
                }

                if isMeta, hasValue {
                    if nameLen == attrHTTPEquiv.count,
                       matchesASCIICaseInsensitive(buf, at: nameStart, needle: attrHTTPEquiv)
                    {
                        if matchesRefreshHTTPEquiv(buf, valStart: valStart, valEnd: valEnd) {
                            isMetaRefresh = true
                        }
                    } else if nameLen == attrContent.count,
                              matchesASCIICaseInsensitive(buf, at: nameStart, needle: attrContent)
                    {
                        metaContentRanges.append((valStart, valEnd))
                    }
                }

                guard hasValue, valEnd > valStart else { return }

                // 3a. External URL attributes (src, href, srcset, poster, action, formaction, data, background, ping, manifest, xlink:href).
                if matchesExactURLAttribute(buf, nameStart: nameStart, nameEnd: nameEnd) {
                    inspectExternalURLAttribute(buf, valStart: valStart, valEnd: valEnd, into: &violations)
                    return
                }

                // 3b. Inline `style` attribute (quoted OR unquoted).
                if nameLen == attrStyle.count,
                   matchesASCIICaseInsensitive(buf, at: nameStart, needle: attrStyle)
                {
                    let rawStyle = decodeEntitiesIfNeeded(buf, start: valStart, end: valEnd, isAttributeValue: true)
                    scanCSSChunk(rawStyle, into: &violations)
                    return
                }

                // 3c. `<iframe srcdoc="...">` (entity-decoded and recursively validated with bounded depth).
                if nameLen == attrSrcdoc.count,
                   matchesASCIICaseInsensitive(buf, at: nameStart, needle: attrSrcdoc)
                {
                    if depth >= maxSrcdocDepth {
                        violations.append(
                            HTMLMotionValidationViolation(
                                kind: .externalAttributeURL,
                                detail: "Nested srcdoc attribute exceeds maximum validation depth",
                                matchedSnippet: String(
                                    String(decoding: buf[valStart..<min(valEnd, valStart + 120)], as: UTF8.self)
                                        .prefix(120)
                                )
                            )
                        )
                    } else {
                        let decodedDoc = decodeEntitiesIfNeeded(buf, start: valStart, end: valEnd, isAttributeValue: true)
                        scanDocument(decodedDoc, depth: depth + 1, into: &violations)
                    }
                }
            }

            let tagEnd = parsedTag.tagEnd
            let isSelfClosing = parsedTag.isSelfClosing

            // WHATWG §13.2.6.5: `<font>` with `color`, `face`, or `size` breaks out of foreign content.
            if fontTriggersBreakout {
                popForeignBreakout()
                inForeignContent = false
            }

            // 4. Check EVERY `<meta http-equiv="refresh" content="...">` attribute collected from this tag.
            if isMeta && isMetaRefresh {
                for contentRange in metaContentRanges where contentRange.end > contentRange.start {
                    let decodedContent = decodeEntitiesIfNeeded(buf, start: contentRange.start, end: contentRange.end, isAttributeValue: true)
                    let normalized = normalizeMetaRefreshContent(decodedContent)
                    if hasExternalScheme(decodedContent) || hasExternalScheme(normalized) {
                        let snippetEnd = min(sliceEnd, tagEnd < sliceEnd ? tagEnd + 1 : sliceEnd)
                        let tagSnippet = String(decoding: buf[tagStart..<snippetEnd], as: UTF8.self)
                        violations.append(
                            HTMLMotionValidationViolation(
                                kind: .externalMetaRefresh,
                                detail: "External URL in meta refresh tag",
                                matchedSnippet: String(tagSnippet.prefix(120))
                            )
                        )
                        break
                    }
                }
            }

            guard tagEnd < sliceEnd else { break }

            // 5. HTML-mode rawtext/RCDATA (`<script>`, `<style>`, `<textarea>`, `<title>`, `<iframe>`, `<xmp>`, `<noembed>`, `<noframes>`, `<noscript>`).
            if !inForeignContent {
                if isScript {
                    let bodyStart = tagEnd + 1
                    let bodyEnd: Int
                    if let close = findRawtextClose(buf, from: bodyStart, end: sliceEnd, closeNeedle: scriptCloseNeedle) {
                        bodyEnd = close.closeStart
                        i = close.afterClose
                    } else {
                        bodyEnd = sliceEnd
                        i = sliceEnd
                    }
                    let isUnambiguouslyJSON = (scriptTypeAttrCount == 1 && scriptTypeIsJSON)
                    if bodyEnd > bodyStart && !isUnambiguouslyJSON {
                        scanExecutableScriptBody(buf, start: bodyStart, end: bodyEnd, into: &violations)
                    }
                    continue
                }
                if isStyle {
                    let bodyStart = tagEnd + 1
                    let bodyEnd: Int
                    if let close = findRawtextClose(buf, from: bodyStart, end: sliceEnd, closeNeedle: styleCloseNeedle) {
                        bodyEnd = close.closeStart
                        i = close.afterClose
                    } else {
                        bodyEnd = sliceEnd
                        i = sliceEnd
                    }
                    if bodyEnd > bodyStart {
                        scanCSSUTF8(buf, start: bodyStart, end: bodyEnd, into: &violations)
                    }
                    continue
                }
                if let closeNeedle = inertHTMLCloseNeedle {
                    let bodyStart = tagEnd + 1
                    if let close = findRawtextClose(buf, from: bodyStart, end: sliceEnd, closeNeedle: closeNeedle) {
                        i = close.afterClose
                    } else {
                        i = sliceEnd
                    }
                    continue
                }

                // HTML-mode `<svg>` / `<math>` start tags honor `/>` self-closing per WHATWG §13.2.6.4.7.
                if tagNameLen == svgTagName.count
                    && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: svgTagName)
                {
                    if !isSelfClosing {
                        pushElement(ns: .svg, kind: .svg, name: "svg", isSpecial: false)
                    }
                    i = tagEnd + 1
                    continue
                }
                if tagNameLen == mathTagName.count
                    && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: mathTagName)
                {
                    if !isSelfClosing {
                        pushElement(ns: .math, kind: .math, name: "math", isSpecial: false)
                    }
                    i = tagEnd + 1
                    continue
                }

                // Track non-void HTML elements ONLY while inside an enclosing foreign element (zero overhead for pure HTML).
                // Note: HTML ignores syntactic `/>` on non-void elements (e.g. `<desc/>` remains open until `</desc>`).
                if !foreignIndices.isEmpty {
                    let lowerName = lowercaseTagName(start: tagNameStart, len: tagNameLen)
                    if htmlImplicitPClosingTags.contains(lowerName) {
                        let foreignBarrier = foreignIndices.last ?? -1
                        let scopeBarrier = htmlScopeBarrierIndices.last ?? -1
                        if let pIdx = htmlIndicesByName["p"]?.last,
                           pIdx > foreignBarrier,
                           pIdx > scopeBarrier
                        {
                            popDownTo(index: pIdx)
                        }
                    }
                    if !htmlVoidTags.contains(lowerName) {
                        pushElement(
                            ns: .html,
                            kind: .other,
                            name: lowerName,
                            isSpecial: htmlSpecialTags.contains(lowerName),
                            isHTMLScopeBarrier: htmlScopeBarrierTags.contains(lowerName)
                        )
                    }
                }
                i = tagEnd + 1
                continue
            }

            // 6. Foreign-content start tag (SVG or MathML): honors `/>`, stays in HTML5 Data state (even for `<style>`/`<script>`).
            if !isSelfClosing, let foreignNS = openElements.last?.ns, foreignNS != .html {
                let lowerName = lowercaseTagName(start: tagNameStart, len: tagNameLen)
                if foreignNS == .svg {
                    if isStyle {
                        pushElement(ns: .svg, kind: .foreignStyle, name: "style", isSpecial: false, collectorKind: .style)
                    } else if isScript {
                        let isUnambiguouslyJSON = (scriptTypeAttrCount == 1 && scriptTypeIsJSON)
                        pushElement(
                            ns: .svg,
                            kind: .foreignScript,
                            name: "script",
                            isSpecial: false,
                            collectorKind: isUnambiguouslyJSON ? nil : .script
                        )
                    } else if lowerName == "title" {
                        pushElement(ns: .svg, kind: .svgTitle, name: "title", isSpecial: true)
                    } else if lowerName == "desc" {
                        pushElement(ns: .svg, kind: .svgDesc, name: "desc", isSpecial: true)
                    } else if lowerName == "foreignobject" {
                        pushElement(ns: .svg, kind: .svgForeignObject, name: "foreignobject", isSpecial: true)
                    } else if lowerName == "svg" {
                        pushElement(ns: .svg, kind: .svg, name: "svg", isSpecial: false)
                    } else {
                        pushElement(ns: .svg, kind: .other, name: lowerName, isSpecial: false)
                    }
                } else { // .math
                    if isMathAnnotationXML {
                        pushElement(
                            ns: .math,
                            kind: annotationXMLIsHTMLIntegration ? .mathAnnotationHTML : .mathAnnotationXML,
                            name: "annotation-xml",
                            isSpecial: true
                        )
                    } else if lowerName == "mi" || lowerName == "mo" || lowerName == "mn" || lowerName == "ms" || lowerName == "mtext" {
                        pushElement(ns: .math, kind: .mathTextIntegration, name: lowerName, isSpecial: true)
                    } else if lowerName == "math" {
                        pushElement(ns: .math, kind: .math, name: "math", isSpecial: false)
                    } else {
                        pushElement(ns: .math, kind: .other, name: lowerName, isSpecial: false)
                    }
                }
            }
            i = tagEnd + 1
        }

        // Flush any unclosed foreign `<style>` or executable `<script>` elements at EOF.
        while !openElements.isEmpty {
            popTopElement()
        }
    }

    /// WHATWG HTML5 §13.2.6.5 unconditional start-tag names that break out of SVG/MathML foreign content
    /// (excluding `<font>`, which breaks out conditionally on `color`/`face`/`size`, and excluding `<main>`).
    private static let foreignBreakoutTags: Set<String> = [
        "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt",
        "em", "embed", "h1", "h2", "h3", "h4", "h5", "h6", "head", "hr", "i", "img", "li",
        "listing", "menu", "meta", "nobr", "ol", "p", "pre", "ruby", "s", "small",
        "span", "strong", "strike", "sub", "sup", "table", "tt", "u", "ul", "var"
    ]

    private static func isForeignContentBreakoutTag(
        _ buf: UnsafeBufferPointer<UInt8>,
        nameStart: Int,
        nameLen: Int
    ) -> Bool {
        guard nameLen >= 1 && nameLen <= 10 else { return false }
        var lower = [UInt8]()
        lower.reserveCapacity(nameLen)
        for k in 0..<nameLen {
            lower.append(asciiLower(buf[nameStart + k]))
        }
        return foreignBreakoutTags.contains(String(decoding: lower, as: UTF8.self))
    }

    // MARK: - Sub-Scanners (Attributes, CSS, Executable Script)

    private static func inspectExternalURLAttribute(
        _ buf: UnsafeBufferPointer<UInt8>,
        valStart: Int,
        valEnd: Int,
        into violations: inout [HTMLMotionValidationViolation]
    ) {
        if hasExternalScheme(buf, start: valStart, end: valEnd) {
            let rawValue = String(decoding: buf[valStart..<valEnd], as: UTF8.self)
            let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                violations.append(
                    HTMLMotionValidationViolation(
                        kind: .externalAttributeURL,
                        detail: "External URL in HTML attribute",
                        matchedSnippet: String(trimmed.prefix(120))
                    )
                )
            }
            return
        }

        // If the attribute value contains '&', decode HTML entities (e.g. `https&#58;//evil.com`) and re-check.
        if containsByte(buf, start: valStart, end: valEnd, byte: 0x26) {
            let decoded = decodeEntitiesIfNeeded(buf, start: valStart, end: valEnd, isAttributeValue: true)
            let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && hasExternalScheme(trimmed) {
                violations.append(
                    HTMLMotionValidationViolation(
                        kind: .externalAttributeURL,
                        detail: "External URL in HTML attribute",
                        matchedSnippet: String(trimmed.prefix(120))
                    )
                )
            }
        }
    }

    private static func matchesRefreshHTTPEquiv(
        _ buf: UnsafeBufferPointer<UInt8>,
        valStart: Int,
        valEnd: Int
    ) -> Bool {
        var sStart = valStart
        var sEnd = valEnd
        while sStart < sEnd && isASCIIWhitespace(buf[sStart]) { sStart += 1 }
        while sEnd > sStart && isASCIIWhitespace(buf[sEnd - 1]) { sEnd -= 1 }
        if sEnd - sStart == refreshValue.count
            && matchesASCIICaseInsensitive(buf, at: sStart, needle: refreshValue)
        {
            return true
        }
        if containsByte(buf, start: sStart, end: sEnd, byte: 0x26) {
            let decoded = decodeEntitiesIfNeeded(buf, start: sStart, end: sEnd, isAttributeValue: true)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return decoded == "refresh"
        }
        return false
    }

    private static func normalizeMetaRefreshContent(_ content: String) -> String {
        var out = String()
        out.reserveCapacity(content.count)
        for ch in content {
            switch ch {
            case "=", ";", "'", "\"":
                out.append(" ")
            default:
                out.append(ch)
            }
        }
        return out
    }

    private static func scanCSSChunk(
        _ css: String,
        into violations: inout [HTMLMotionValidationViolation]
    ) {
        var copy = css
        copy.withUTF8 { cssBuf in
            scanCSSUTF8(cssBuf, start: 0, end: cssBuf.count, into: &violations)
        }
    }

    @inline(__always)
    private static func isCSSIdentByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A)
            || (b >= 0x30 && b <= 0x39)
            || b == 0x5F // '_'
            || b == 0x2D // '-'
            || b >= 0x80
    }

    @inline(__always)
    private static func skipCSSWhitespaceAndComments(
        _ buf: UnsafeBufferPointer<UInt8>,
        pos: inout Int,
        end: Int
    ) {
        while pos < end {
            if isASCIIWhitespace(buf[pos]) {
                pos += 1
            } else if pos + 1 < end && buf[pos] == 0x2F && buf[pos + 1] == 0x2A { // `/*`
                pos += 2
                while pos + 1 < end && !(buf[pos] == 0x2A && buf[pos + 1] == 0x2F) {
                    pos += 1
                }
                pos = (pos + 1 < end) ? (pos + 2) : end
            } else {
                break
            }
        }
    }

    /// Reads one CSS escape sequence starting at `pos` (where `buf[pos] == '\\'`) and advances `pos`.
    private static func appendCSSUnescapedByte(
        _ buf: UnsafeBufferPointer<UInt8>,
        pos: inout Int,
        end: Int,
        into out: inout [UInt8]
    ) {
        pos += 1 // consume '\\'
        guard pos < end else { return }
        let first = buf[pos]
        if first == 0x0A || first == 0x0D || first == 0x0C {
            // Escaped newline inside CSS string is line continuation.
            if first == 0x0D && pos + 1 < end && buf[pos + 1] == 0x0A {
                pos += 2
            } else {
                pos += 1
            }
            return
        }
        if hexDigitValue(first) != nil {
            var codePoint: UInt32 = 0
            var digits = 0
            while pos < end && digits < 6, let d = hexDigitValue(buf[pos]) {
                codePoint = codePoint &* 16 &+ d
                pos += 1
                digits += 1
            }
            // CSS Syntax §4.3.7 consumes a single trailing whitespace (or CRLF) after a hex escape.
            if pos < end && isASCIIWhitespace(buf[pos]) {
                if buf[pos] == 0x0D && pos + 1 < end && buf[pos + 1] == 0x0A {
                    pos += 2
                } else {
                    pos += 1
                }
            }
            if codePoint > 0 && codePoint <= 0x10FFFF, let scalar = Unicode.Scalar(codePoint) {
                for u in scalar.utf8 { out.append(u) }
            }
        } else {
            out.append(first)
            pos += 1
        }
    }

    @inline(__always)
    private static func hexDigitValue(_ b: UInt8) -> UInt32? {
        if b >= 0x30 && b <= 0x39 { return UInt32(b - 0x30) }
        if b >= 0x41 && b <= 0x46 { return UInt32(b - 0x41 + 10) }
        if b >= 0x61 && b <= 0x66 { return UInt32(b - 0x61 + 10) }
        return nil
    }

    /// Reads a CSS quoted string (`"..."` or `'...'`) starting at the opening quote, returning the unescaped value.
    private static func readCSSQuotedString(
        _ buf: UnsafeBufferPointer<UInt8>,
        pos: inout Int,
        end: Int
    ) -> String {
        let quote = buf[pos]
        pos += 1
        var out: [UInt8] = []
        while pos < end {
            let b = buf[pos]
            if b == quote {
                pos += 1
                break
            }
            if b == 0x0A || b == 0x0D || b == 0x0C {
                // Unescaped newline ends a bad-string token in CSS.
                break
            }
            if b == 0x5C { // '\\'
                appendCSSUnescapedByte(buf, pos: &pos, end: end, into: &out)
                continue
            }
            out.append(b)
            pos += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Strictly O(N) forward-only CSS scanner detecting external URLs in `url(...)` and `@import`.
    /// Never backtracks on malformed or unterminated `url(` tokens.
    private static func scanCSSUTF8(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        into violations: inout [HTMLMotionValidationViolation]
    ) {
        guard end > start else { return }
        let mayHaveURL = containsDoubleSlash(buf, start: start, end: end)
            || containsByte(buf, start: start, end: end, byte: 0x5C)
        guard mayHaveURL else { return }
        let hasU = containsASCIICaseInsensitive(buf, start: start, end: end, needle: cssURLNeedle)
        let hasImp = containsASCIICaseInsensitive(buf, start: start, end: end, needle: cssImportNeedle)
        guard hasU || hasImp else { return }

        var pos = start
        while pos < end {
            let b = buf[pos]

            // Skip CSS comments `/* ... */`.
            if b == 0x2F && pos + 1 < end && buf[pos + 1] == 0x2A {
                pos += 2
                while pos + 1 < end && !(buf[pos] == 0x2A && buf[pos + 1] == 0x2F) {
                    pos += 1
                }
                pos = (pos + 1 < end) ? (pos + 2) : end
                continue
            }

            // Skip standalone CSS string literals (so `content: "url(https://...)"` is not treated as an active URL).
            if b == 0x22 || b == 0x27 {
                _ = readCSSQuotedString(buf, pos: &pos, end: end)
                continue
            }

            // `@import "..."` or `@import url(...)`
            if hasImp && b == 0x40 && pos + cssImportNeedle.count <= end
                && matchesASCIICaseInsensitive(buf, at: pos, needle: cssImportNeedle)
            {
                let afterImport = pos + cssImportNeedle.count
                if afterImport == end || !isCSSIdentByte(buf[afterImport]) {
                    pos = afterImport
                    skipCSSWhitespaceAndComments(buf, pos: &pos, end: end)
                    if pos < end && (buf[pos] == 0x22 || buf[pos] == 0x27) {
                        let importValue = readCSSQuotedString(buf, pos: &pos, end: end)
                        let trimmed = importValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        if hasExternalScheme(trimmed) {
                            violations.append(
                                HTMLMotionValidationViolation(
                                    kind: .externalCSSResource,
                                    detail: "External URL in CSS @import",
                                    matchedSnippet: String(trimmed.prefix(120))
                                )
                            )
                        }
                    }
                    // If `url(` follows `@import`, the main loop handles `url(` on the next iteration.
                    continue
                }
            }

            // `url(...)` (quoted or unquoted, with CSS escape unescaping, strictly forward-only).
            if hasU && (b == 0x75 || b == 0x55) && pos + 4 <= end
                && matchesASCIICaseInsensitive(buf, at: pos, needle: cssURLNeedle)
                && (pos == start || !isCSSIdentByte(buf[pos - 1]))
            {
                pos += 4
                skipCSSWhitespaceAndComments(buf, pos: &pos, end: end)
                guard pos < end else { break }

                let extracted: String
                if buf[pos] == 0x22 || buf[pos] == 0x27 {
                    extracted = readCSSQuotedString(buf, pos: &pos, end: end)
                } else {
                    var out: [UInt8] = []
                    while pos < end {
                        let ch = buf[pos]
                        if isASCIIWhitespace(ch) || ch == 0x29 || ch == 0x28 || ch == 0x22 || ch == 0x27 {
                            break
                        }
                        if ch == 0x5C {
                            appendCSSUnescapedByte(buf, pos: &pos, end: end, into: &out)
                            continue
                        }
                        out.append(ch)
                        pos += 1
                    }
                    extracted = String(decoding: out, as: UTF8.self)
                }

                let trimmed = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && hasExternalScheme(trimmed) {
                    violations.append(
                        HTMLMotionValidationViolation(
                            kind: .externalCSSResource,
                            detail: "External URL in CSS url()",
                            matchedSnippet: String(trimmed.prefix(120))
                        )
                    )
                }
                continue
            }

            pos += 1
        }
    }

    private static func scanExecutableScriptBody(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        into violations: inout [HTMLMotionValidationViolation]
    ) {
        let mayHaveNetworkCall =
            containsASCIIExact(buf, start: start, end: end, needle: jsFetchNeedle)
            || containsASCIIExact(buf, start: start, end: end, needle: jsXHRNeedle)
            || containsASCIIExact(buf, start: start, end: end, needle: jsWSNeedle)
            || containsASCIIExact(buf, start: start, end: end, needle: jsESNeedle)
            || containsASCIIExact(buf, start: start, end: end, needle: jsBeaconNeedle)
            || containsASCIIExact(buf, start: start, end: end, needle: jsImportScriptsNeedle)

        let mayHaveExternalURL = containsColonDoubleSlash(buf, start: start, end: end)
        guard mayHaveNetworkCall || mayHaveExternalURL else { return }

        let body = String(decoding: buf[start..<end], as: UTF8.self)
        let nsBody = body as NSString
        let bodyRange = NSRange(location: 0, length: nsBody.length)

        if mayHaveNetworkCall {
            for callMatch in jsNetworkCallRegex.matches(in: body, options: [], range: bodyRange) {
                let snippet = nsBody.substring(with: callMatch.range)
                violations.append(
                    HTMLMotionValidationViolation(
                        kind: .externalScriptNetworkCall,
                        detail: "Network API call disallowed in offline HTML motion script",
                        matchedSnippet: snippet
                    )
                )
            }
        }

        if mayHaveExternalURL {
            for urlMatch in jsExternalURLRegex.matches(in: body, options: [], range: bodyRange) {
                let snippet = nsBody.substring(with: urlMatch.range)
                // Allow standard XML/SVG namespace URI strings inside DOM helpers if present.
                if snippet.lowercased().hasPrefix("http://www.w3.org/") {
                    continue
                }
                violations.append(
                    HTMLMotionValidationViolation(
                        kind: .externalScriptURL,
                        detail: "External URL inside executable script",
                        matchedSnippet: String(snippet.prefix(120))
                    )
                )
            }
        }
    }

    // MARK: - Zero-Copy UTF-8 HTML5 Tokenizer & Entity Decoding Helpers

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
    }

    /// WHATWG Infra ASCII whitespace: strictly HT (0x09), LF (0x0A), FF (0x0C), CR (0x0D), SP (0x20).
    /// Excludes vertical tab (0x0B) so HTML tokenization matches WebKit/WHATWG §13.2.5.
    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
    }

    @inline(__always)
    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    private static func containsByte(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        byte: UInt8
    ) -> Bool {
        var i = start
        while i < end {
            if buf[i] == byte { return true }
            i += 1
        }
        return false
    }

    private static func containsDoubleSlash(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> Bool {
        guard end - start >= 2 else { return false }
        var i = start
        let limit = end - 1
        while i < limit {
            if buf[i] == 0x2F && buf[i + 1] == 0x2F {
                return true
            }
            i += 1
        }
        return false
    }

    private static func containsColonDoubleSlash(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> Bool {
        guard end - start >= 3 else { return false }
        var i = start
        let limit = end - 2
        while i < limit {
            if buf[i] == 0x3A && buf[i + 1] == 0x2F && buf[i + 2] == 0x2F {
                return true
            }
            i += 1
        }
        return false
    }

    private static func containsASCIICaseInsensitive(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        needle: [UInt8]
    ) -> Bool {
        let nCount = needle.count
        guard nCount > 0, end - start >= nCount else { return false }
        let first = needle[0]
        let limit = end - nCount
        var i = start
        while i <= limit {
            if asciiLower(buf[i]) == first {
                var matched = true
                var j = 1
                while j < nCount {
                    if asciiLower(buf[i + j]) != needle[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched { return true }
            }
            i += 1
        }
        return false
    }

    private static func containsASCIIExact(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        needle: [UInt8]
    ) -> Bool {
        let nCount = needle.count
        guard nCount > 0, end - start >= nCount else { return false }
        let first = needle[0]
        let limit = end - nCount
        var i = start
        while i <= limit {
            if buf[i] == first {
                var matched = true
                var j = 1
                while j < nCount {
                    if buf[i + j] != needle[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched { return true }
            }
            i += 1
        }
        return false
    }

    @inline(__always)
    private static func matchesASCIIExact(
        _ buf: UnsafeBufferPointer<UInt8>,
        at offset: Int,
        needle: [UInt8]
    ) -> Bool {
        let len = needle.count
        guard offset >= 0, offset + len <= buf.count else { return false }
        for j in 0..<len {
            if buf[offset + j] != needle[j] {
                return false
            }
        }
        return true
    }

    @inline(__always)
    private static func matchesASCIICaseInsensitive(
        _ buf: UnsafeBufferPointer<UInt8>,
        at offset: Int,
        needle: [UInt8]
    ) -> Bool {
        let len = needle.count
        guard offset >= 0, offset + len <= buf.count else { return false }
        for j in 0..<len {
            if asciiLower(buf[offset + j]) != needle[j] {
                return false
            }
        }
        return true
    }

    /// O(1) last-byte dispatch matching any of the 11 URL-bearing HTML attributes by exact
    /// attribute name slice `buf[nameStart..<nameEnd]` (ASCII case-insensitive).
    @inline(__always)
    private static func matchesExactURLAttribute(
        _ buf: UnsafeBufferPointer<UInt8>,
        nameStart: Int,
        nameEnd: Int
    ) -> Bool {
        let len = nameEnd - nameStart
        guard len >= 3 && len <= 10 else { return false }

        @inline(__always)
        func check(_ attr: [UInt8]) -> Bool {
            len == attr.count && matchesASCIICaseInsensitive(buf, at: nameStart, needle: attr)
        }

        switch asciiLower(buf[nameEnd - 1]) {
        case 0x63: // 'c' -> src
            return check(attrSrc)
        case 0x66: // 'f' -> href, xlink:href
            return check(attrHref) || check(attrXlinkHref)
        case 0x74: // 't' -> srcset, manifest
            return check(attrSrcset) || check(attrManifest)
        case 0x72: // 'r' -> poster
            return check(attrPoster)
        case 0x6E: // 'n' -> action, formaction
            return check(attrAction) || check(attrFormaction)
        case 0x61: // 'a' -> data
            return check(attrData)
        case 0x64: // 'd' -> background
            return check(attrBackground)
        case 0x67: // 'g' -> ping
            return check(attrPing)
        default:
            return false
        }
    }

    /// Parses attributes inside an HTML open or end tag starting right after the tag name up to its
    /// closing `>` (respecting single- and double-quoted attribute values and reporting valueless attributes).
    /// Returns `(tagEnd, isSelfClosing)` where `isSelfClosing` is true ONLY when `/` appears immediately
    /// before `>` outside any attribute name or value (WHATWG HTML5 §13.2.5.40).
    private static func parseOpenTagAttributes(
        _ buf: UnsafeBufferPointer<UInt8>,
        from start: Int,
        end: Int,
        onAttribute: (
            _ nameStart: Int,
            _ nameEnd: Int,
            _ valStart: Int,
            _ valEnd: Int,
            _ hasValue: Bool
        ) -> Void
    ) -> (tagEnd: Int, isSelfClosing: Bool) {
        var pos = start
        while pos < end {
            while pos < end {
                let b = buf[pos]
                if isASCIIWhitespace(b) {
                    pos += 1
                    continue
                }
                if b == 0x2F { // '/'
                    if pos + 1 < end && buf[pos + 1] == 0x3E { // `/>` outside attribute name/value
                        return (pos + 1, true)
                    }
                    pos += 1
                    continue
                }
                break
            }
            guard pos < end else { return (end, false) }
            if buf[pos] == 0x3E { // '>'
                return (pos, false)
            }

            let attrNameStart = pos
            if pos < end && buf[pos] == 0x3D { // WHATWG §13.2.5.32: leading '=' starts attribute name
                pos += 1
            }
            while pos < end
                && !isASCIIWhitespace(buf[pos])
                && buf[pos] != 0x3D // '='
                && buf[pos] != 0x3E // '>'
                && buf[pos] != 0x2F // '/'
            {
                pos += 1
            }
            let attrNameEnd = pos

            while pos < end && isASCIIWhitespace(buf[pos]) {
                pos += 1
            }

            if pos < end && buf[pos] == 0x3D { // '='
                pos += 1
                while pos < end && isASCIIWhitespace(buf[pos]) {
                    pos += 1
                }
                if pos < end {
                    let quote = buf[pos]
                    if quote == 0x22 || quote == 0x27 { // '"' or '\''
                        pos += 1
                        let valStart = pos
                        while pos < end && buf[pos] != quote {
                            pos += 1
                        }
                        let valEnd = pos
                        if pos < end {
                            pos += 1 // consume closing quote
                        }
                        if attrNameEnd > attrNameStart {
                            onAttribute(attrNameStart, attrNameEnd, valStart, valEnd, true)
                        }
                    } else if buf[pos] != 0x3E {
                        let valStart = pos
                        while pos < end && !isASCIIWhitespace(buf[pos]) && buf[pos] != 0x3E {
                            pos += 1
                        }
                        let valEnd = pos
                        if attrNameEnd > attrNameStart {
                            onAttribute(attrNameStart, attrNameEnd, valStart, valEnd, true)
                        }
                    } else if attrNameEnd > attrNameStart {
                        // `attr=>` has an explicit `=` with empty value.
                        onAttribute(attrNameStart, attrNameEnd, pos, pos, true)
                    }
                } else if attrNameEnd > attrNameStart {
                    onAttribute(attrNameStart, attrNameEnd, pos, pos, true)
                }
            } else if attrNameEnd > attrNameStart {
                // Valueless attribute (e.g. `<script type type="application/json">`).
                onAttribute(attrNameStart, attrNameEnd, attrNameEnd, attrNameEnd, false)
            }
        }
        return (end, false)
    }

    /// Finds an HTML5 rawtext end tag (`</script` or `</style` followed by `>`, `/`, or ASCII whitespace),
    /// advancing through any trailing end-tag attributes to the closing `>`.
    private static func findRawtextClose(
        _ buf: UnsafeBufferPointer<UInt8>,
        from start: Int,
        end: Int,
        closeNeedle: [UInt8]
    ) -> (closeStart: Int, afterClose: Int)? {
        let needleLen = closeNeedle.count
        var p = start
        while p + needleLen < end {
            if buf[p] == 0x3C && buf[p + 1] == 0x2F
                && matchesASCIICaseInsensitive(buf, at: p, needle: closeNeedle)
            {
                let delimPos = p + needleLen
                let delim = buf[delimPos]
                if delim == 0x3E { // '>'
                    return (p, delimPos + 1)
                }
                if delim == 0x2F || isASCIIWhitespace(delim) { // '/' or ASCII whitespace
                    let tagEnd = parseOpenTagAttributes(buf, from: delimPos, end: end) { _, _, _, _, _ in }.tagEnd
                    if tagEnd < end {
                        return (p, tagEnd + 1)
                    }
                    // Unclosed end tag reached end of slice: fail-safe by treating remainder as rawtext.
                    return nil
                }
            }
            p += 1
        }
        return nil
    }

    /// Decodes WHATWG HTML5 character references (case-sensitive named entities plus decimal/hex
    /// numeric references) in a single pass when `&` is present.
    private static func decodeEntitiesIfNeeded(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        isAttributeValue: Bool = true
    ) -> String {
        guard containsByte(buf, start: start, end: end, byte: 0x26) else {
            return String(decoding: buf[start..<end], as: UTF8.self)
        }

        var out: [UInt8] = []
        out.reserveCapacity(end - start)
        var i = start
        while i < end {
            if buf[i] != 0x26 { // '&'
                out.append(buf[i])
                i += 1
                continue
            }

            // Numeric character reference: `&#...;` or `&#x...;`
            if i + 2 < end && buf[i + 1] == 0x23 { // '#'
                let isHex = (buf[i + 2] == 0x78 || buf[i + 2] == 0x58) // 'x' / 'X'
                var j = isHex ? (i + 3) : (i + 2)
                let digitStart = j
                var codePoint: UInt32 = 0
                var overflowed = false

                if isHex {
                    while j < end {
                        let b = buf[j]
                        let digit: UInt32
                        if b >= 0x30 && b <= 0x39 {
                            digit = UInt32(b - 0x30)
                        } else if b >= 0x41 && b <= 0x46 {
                            digit = UInt32(b - 0x41 + 10)
                        } else if b >= 0x61 && b <= 0x66 {
                            digit = UInt32(b - 0x61 + 10)
                        } else {
                            break
                        }
                        if !overflowed {
                            let next = codePoint &* 16 &+ digit
                            if codePoint > 0x10FFFF / 16 || next > 0x10FFFF {
                                overflowed = true
                            } else {
                                codePoint = next
                            }
                        }
                        j += 1
                    }
                } else {
                    while j < end {
                        let b = buf[j]
                        guard b >= 0x30 && b <= 0x39 else { break }
                        let digit = UInt32(b - 0x30)
                        if !overflowed {
                            let next = codePoint &* 10 &+ digit
                            if codePoint > 0x10FFFF / 10 || next > 0x10FFFF {
                                overflowed = true
                            } else {
                                codePoint = next
                            }
                        }
                        j += 1
                    }
                }

                if j > digitStart {
                    if j < end && buf[j] == 0x3B { // optional ';'
                        j += 1
                    }
                    if !overflowed && codePoint != 0, let scalar = Unicode.Scalar(codePoint) {
                        for u in scalar.utf8 {
                            out.append(u)
                        }
                    } else {
                        out.append(contentsOf: buf[i..<j])
                    }
                    i = j
                    continue
                }
            }

            // Named character reference: exact case-sensitive WHATWG spelling.
            var j = i + 1
            while j < end && isASCIIAlpha(buf[j]) && (j - (i + 1)) < 32 {
                j += 1
            }
            let nameLen = j - (i + 1)
            let hasSemi = (j < end && buf[j] == 0x3B)
            if nameLen >= 2 {
                // WHATWG §13.2.5.73: legacy semicolon-less references inside attribute values are
                // not decoded when immediately followed by `=` or ASCII alphanumeric.
                let blockedByAttrFollow = isAttributeValue && !hasSemi && j < end
                    && (buf[j] == 0x3D || isASCIIAlpha(buf[j]) || (buf[j] >= 0x30 && buf[j] <= 0x39))
                if !blockedByAttrFollow,
                   let replacement = decodeNamedEntity(buf, nameStart: i + 1, nameLen: nameLen, hasSemicolon: hasSemi)
                {
                    out.append(replacement)
                    i = hasSemi ? (j + 1) : j
                    continue
                }
            }

            out.append(buf[i])
            i += 1
        }

        return String(decoding: out, as: UTF8.self)
    }

    /// Decodes WHATWG HTML5 named character references that resolve to ASCII syntax/whitespace
    /// bytes (`0x09..0x7E`) using exact case-sensitive WHATWG spellings.
    private static func decodeNamedEntity(
        _ buf: UnsafeBufferPointer<UInt8>,
        nameStart: Int,
        nameLen: Int,
        hasSemicolon: Bool
    ) -> UInt8? {
        @inline(__always)
        func eqExact(_ literal: StaticString) -> Bool {
            guard nameLen == literal.utf8CodeUnitCount else { return false }
            return literal.withUTF8Buffer { lit in
                for k in 0..<nameLen {
                    if buf[nameStart + k] != lit[k] { return false }
                }
                return true
            }
        }

        switch nameLen {
        case 2:
            if eqExact("lt") || eqExact("LT") { return 0x3C } // '<'
            if eqExact("gt") || eqExact("GT") { return 0x3E } // '>'
        case 3:
            if eqExact("amp") || eqExact("AMP") { return 0x26 } // '&'
            guard hasSemicolon else { return nil }
            if eqExact("sol") { return 0x2F } // '/'
            if eqExact("Tab") { return 0x09 } // '\t'
            if eqExact("num") { return 0x23 } // '#'
            if eqExact("ast") { return 0x2A } // '*'
            if eqExact("hat") { return 0x5E } // '^'
        case 4:
            if eqExact("quot") || eqExact("QUOT") { return 0x22 } // '"'
            guard hasSemicolon else { return nil }
            if eqExact("apos") { return 0x27 } // '\''
            if eqExact("nbsp") { return 0x20 } // ' '
            if eqExact("lpar") { return 0x28 } // '('
            if eqExact("rpar") { return 0x29 } // ')'
            if eqExact("semi") { return 0x3B } // ';'
            if eqExact("excl") { return 0x21 } // '!'
            if eqExact("plus") { return 0x2B } // '+'
            if eqExact("bsol") { return 0x5C } // '\\'
            if eqExact("lsqb") { return 0x5B } // '['
            if eqExact("rsqb") { return 0x5D } // ']'
            if eqExact("lcub") { return 0x7B } // '{'
            if eqExact("rcub") { return 0x7D } // '}'
            if eqExact("vert") { return 0x7C } // '|'
        case 5:
            guard hasSemicolon else { return nil }
            if eqExact("colon") { return 0x3A } // ':'
            if eqExact("quest") { return 0x3F } // '?'
            if eqExact("comma") { return 0x2C } // ','
            if eqExact("grave") { return 0x60 } // '`'
        case 6:
            guard hasSemicolon else { return nil }
            if eqExact("equals") { return 0x3D } // '='
            if eqExact("percnt") { return 0x25 } // '%'
            if eqExact("commat") { return 0x40 } // '@'
            if eqExact("dollar") { return 0x24 } // '$'
            if eqExact("period") { return 0x2E } // '.'
            if eqExact("midast") { return 0x2A } // '*'
            if eqExact("lbrack") { return 0x5B } // '['
            if eqExact("rbrack") { return 0x5D } // ']'
            if eqExact("lbrace") { return 0x7B } // '{'
            if eqExact("rbrace") { return 0x7D } // '}'
            if eqExact("lowbar") { return 0x5F } // '_'
            if eqExact("verbar") { return 0x7C } // '|'
        case 7:
            guard hasSemicolon else { return nil }
            if eqExact("NewLine") { return 0x0A } // '\n'
        case 8:
            guard hasSemicolon else { return nil }
            if eqExact("UnderBar") { return 0x5F } // '_'
        case 12:
            guard hasSemicolon else { return nil }
            if eqExact("VerticalLine") { return 0x7C } // '|'
        case 16:
            guard hasSemicolon else { return nil }
            if eqExact("DiacriticalGrave") { return 0x60 } // '`'
        default:
            break
        }
        return nil
    }

    /// Pure UTF-8 check matching `(?:^|[\s,])(?:https?:|wss?:|ftp:)?//[^\s'",)]+` (case-insensitive).
    private static func hasExternalScheme(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> Bool {
        guard end - start >= 3 else { return false }

        var i = start
        while i < end - 2 {
            if buf[i] == 0x2F && buf[i + 1] == 0x2F {
                let nextByte = buf[i + 2]
                if nextByte >= 0x80 {
                    let s = String(decoding: buf[start..<end], as: UTF8.self)
                    return hasExternalSchemeRegexFallback(s)
                }
                let validAfter = !isASCIIWhitespace(nextByte)
                    && nextByte != 0x27 // '\''
                    && nextByte != 0x22 // '"'
                    && nextByte != 0x2C // ','
                    && nextByte != 0x29 // ')'
                if validAfter {
                    if i == start {
                        return true
                    }
                    let prevByte = buf[i - 1]
                    if prevByte >= 0x80 {
                        let s = String(decoding: buf[start..<end], as: UTF8.self)
                        return hasExternalSchemeRegexFallback(s)
                    }
                    if isASCIIWhitespace(prevByte) || prevByte == 0x2C {
                        return true
                    }
                    if prevByte == 0x3A { // ':'
                        let colonIdx = i - 1
                        let schemeStart: Int?
                        if matchesBackward(buf, minStart: start, before: colonIdx, lower: [0x68, 0x74, 0x74, 0x70, 0x73]) {
                            schemeStart = colonIdx - 5
                        } else if matchesBackward(buf, minStart: start, before: colonIdx, lower: [0x68, 0x74, 0x74, 0x70]) {
                            schemeStart = colonIdx - 4
                        } else if matchesBackward(buf, minStart: start, before: colonIdx, lower: [0x77, 0x73, 0x73]) {
                            schemeStart = colonIdx - 3
                        } else if matchesBackward(buf, minStart: start, before: colonIdx, lower: [0x66, 0x74, 0x70]) {
                            schemeStart = colonIdx - 3
                        } else if matchesBackward(buf, minStart: start, before: colonIdx, lower: [0x77, 0x73]) {
                            schemeStart = colonIdx - 2
                        } else {
                            schemeStart = nil
                        }

                        if let sStart = schemeStart {
                            if sStart == start {
                                return true
                            }
                            let beforeScheme = buf[sStart - 1]
                            if beforeScheme >= 0x80 {
                                let s = String(decoding: buf[start..<end], as: UTF8.self)
                                return hasExternalSchemeRegexFallback(s)
                            }
                            if isASCIIWhitespace(beforeScheme) || beforeScheme == 0x2C {
                                return true
                            }
                        }
                    }
                }
            }
            i += 1
        }
        return false
    }

    @inline(__always)
    private static func matchesBackward(
        _ buf: UnsafeBufferPointer<UInt8>,
        minStart: Int,
        before endIdx: Int,
        lower: [UInt8]
    ) -> Bool {
        let len = lower.count
        guard endIdx - minStart >= len else { return false }
        let s = endIdx - len
        for k in 0..<len {
            if asciiLower(buf[s + k]) != lower[k] { return false }
        }
        return true
    }

    private static func hasExternalScheme(_ value: String) -> Bool {
        var copy = value
        return copy.withUTF8 { buf in
            hasExternalScheme(buf, start: 0, end: buf.count)
        }
    }

    private static func hasExternalSchemeRegexFallback(_ value: String) -> Bool {
        let nsValue = value as NSString
        let range = NSRange(location: 0, length: nsValue.length)
        return externalURLSchemeRegex.firstMatch(in: value, options: [], range: range) != nil
    }
}
