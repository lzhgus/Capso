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
    ///
    /// Uses single-pass comment stripping and provably-equivalent UTF-8 literal pre-filters
    /// (preserving exact ICU Unicode case-folding semantics when non-ASCII bytes are present)
    /// to avoid running regexes on offline templates that lack candidate tokens.
    public static func violations(in html: String) -> [HTMLMotionValidationViolation] {
        guard !html.isEmpty else { return [] }

        let cleaned = stripHTMLCommentsIfPresent(from: html)
        let hints = scanHints(in: cleaned)
        var found: [HTMLMotionValidationViolation] = []

        // 1. Inspect external URL references in HTML attributes (src, href, srcset, poster, data, action, etc.).
        //    SVG namespace attributes (`xmlns="http://www.w3.org/2000/svg"`) are explicitly ignored.
        if hints.hasDoubleSlash && hints.hasEquals {
            found.append(contentsOf: scanExternalAttributes(in: cleaned, hints: hints))
        }

        // 2. Inspect <meta http-equiv="refresh" content="...url=https://...">
        if hints.hasDoubleSlash && (hints.hasASCIIFoldingUnicode || (hints.hasMetaOpen && hints.hasRefreshWord)) {
            found.append(contentsOf: scanMetaRefresh(in: cleaned))
        }

        // 3. Inspect CSS url(...) and @import rules across <style> blocks and inline style="..." attributes.
        if hints.hasDoubleSlash && (hints.hasASCIIFoldingUnicode || hints.hasURLParen || hints.hasAtImport) {
            found.append(contentsOf: scanCSSExternalResources(in: cleaned, hints: hints))
        }

        // 4. Inspect executable <script> blocks (excluding JSON data scripts like capso-params).
        if hints.hasASCIIFoldingUnicode || (hints.hasScriptOpen && hints.hasScriptClose) {
            found.append(contentsOf: scanExecutableScripts(in: cleaned))
        }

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

    // MARK: - Private Static Scanners

    private static let htmlCommentRegex = try! NSRegularExpression(
        pattern: #"<!--[\s\S]*?-->"#,
        options: []
    )

    // Matches URL-bearing HTML attributes with external schemes (http://, https://, ws://, wss://, ftp://, or protocol-relative //).
    private static let externalAttributeRegex = try! NSRegularExpression(
        pattern: #"(?<![a-zA-Z0-9_-])(?:src|href|srcset|poster|action|formaction|data|background|ping|manifest|xlink:href)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#,
        options: [.caseInsensitive]
    )

    private static let externalURLSchemeRegex = try! NSRegularExpression(
        pattern: #"(?:^|[\s,])(?:https?:|wss?:|ftp:)?//[^\s'",)]+"#,
        options: [.caseInsensitive]
    )

    private static let metaRefreshRegex = try! NSRegularExpression(
        pattern: #"<meta\b[^>]*http-equiv\s*=\s*(?:"refresh"|'refresh'|refresh)[^>]*>"#,
        options: [.caseInsensitive]
    )

    private static let anchoredExternalURLSchemeRegex = try! NSRegularExpression(
        pattern: #"^(?:https?:|wss?:|ftp:)?//[^\s'",)]+"#,
        options: [.caseInsensitive]
    )

    private static let cssURLRegex = try! NSRegularExpression(
        pattern: #"url\(\s*(?:"([^"]*)"|'([^']*)'|([^)\s]+))\s*\)"#,
        options: [.caseInsensitive]
    )

    private static let cssImportRegex = try! NSRegularExpression(
        pattern: #"@import\s+(?:url\(\s*)?(?:"([^"]*)"|'([^']*)'|([^\s;)]+))"#,
        options: [.caseInsensitive]
    )

    private static let scriptBlockRegex = try! NSRegularExpression(
        pattern: #"<script\b([^>]*)>([\s\S]*?)</script>"#,
        options: [.caseInsensitive]
    )

    private static let scriptTypeAttrRegex = try! NSRegularExpression(
        pattern: #"\btype\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#,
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

    private static let styleBlockRegex = try! NSRegularExpression(
        pattern: #"<style\b[^>]*>([\s\S]*?)</style>"#,
        options: [.caseInsensitive]
    )

    private static let inlineStyleAttrRegex = try! NSRegularExpression(
        pattern: #"\bstyle\s*=\s*(?:"([^"]*)"|'([^']*)')"#,
        options: [.caseInsensitive]
    )

    // MARK: - Provably-Equivalent UTF-8 Pre-Filter Needles

    private static let commentOpenNeedle: [UInt8] = Array("<!--".utf8)
    private static let commentCloseNeedle: [UInt8] = Array("-->".utf8)
    private static let scriptOpenNeedle: [UInt8] = Array("<script".utf8)
    private static let scriptCloseNeedle: [UInt8] = Array("</script>".utf8)
    private static let styleOpenNeedle: [UInt8] = Array("<style".utf8)
    private static let styleCloseNeedle: [UInt8] = Array("</style>".utf8)
    private static let styleWordNeedle: [UInt8] = Array("style".utf8)
    private static let metaOpenNeedle: [UInt8] = Array("<meta".utf8)
    private static let refreshWordNeedle: [UInt8] = Array("refresh".utf8)
    private static let urlParenNeedle: [UInt8] = Array("url(".utf8)
    private static let atImportNeedle: [UInt8] = Array("@import".utf8)

    private static let jsFetchNeedle: [UInt8] = Array("fetch".utf8)
    private static let jsXHRNeedle: [UInt8] = Array("XMLHttpRequest".utf8)
    private static let jsWSNeedle: [UInt8] = Array("WebSocket".utf8)
    private static let jsESNeedle: [UInt8] = Array("EventSource".utf8)
    private static let jsBeaconNeedle: [UInt8] = Array("sendBeacon".utf8)
    private static let jsImportScriptsNeedle: [UInt8] = Array("importScripts".utf8)

    private struct ScanHints {
        /// True iff UTF-8 bytes contain any non-ASCII Unicode scalar whose ICU full case folding
        /// maps to ASCII letters:
        /// - U+00DF (`ß` -> `ss`, UTF-8 `C3 9F`)
        /// - U+017F (`ſ` -> `s`, UTF-8 `C5 BF`)
        /// - U+1E9E (`ẞ` -> `ss`, UTF-8 `E1 BA 9E`)
        /// - U+212A (`K` -> `k`, UTF-8 `E2 84 AA`)
        /// - U+FB00...U+FB06 (`ﬀ`..`ﬆ` -> `ff`/`fi`/`fl`/`ffi`/`ffl`/`st`, UTF-8 `EF AC 80..86`)
        let hasASCIIFoldingUnicode: Bool
        let hasDoubleSlash: Bool
        let hasEquals: Bool
        let hasScriptOpen: Bool
        let hasScriptClose: Bool
        let hasStyleOpen: Bool
        let hasStyleClose: Bool
        let hasStyleWord: Bool
        let hasMetaOpen: Bool
        let hasRefreshWord: Bool
        let hasURLParen: Bool
        let hasAtImport: Bool
    }

    @inline(__always)
    private static func isASCIIFoldingUnicodeAt(
        _ buf: UnsafeBufferPointer<UInt8>,
        index i: Int,
        count: Int
    ) -> Bool {
        let b = buf[i]
        switch b {
        case 0xC3:
            // U+00DF LATIN SMALL LETTER SHARP S (`ß`, C3 9F) folds to "ss".
            return i + 1 < count && buf[i + 1] == 0x9F
        case 0xC5:
            // U+017F LATIN SMALL LETTER LONG S (`ſ`, C5 BF) folds to "s".
            return i + 1 < count && buf[i + 1] == 0xBF
        case 0xE1:
            // U+1E9E LATIN CAPITAL LETTER SHARP S (`ẞ`, E1 BA 9E) folds to "ss".
            return i + 2 < count && buf[i + 1] == 0xBA && buf[i + 2] == 0x9E
        case 0xE2:
            // U+212A KELVIN SIGN (`K`, E2 84 AA) folds to "k".
            return i + 2 < count && buf[i + 1] == 0x84 && buf[i + 2] == 0xAA
        case 0xEF:
            // U+FB00...U+FB06 Latin ligatures (`ﬀ`..`ﬆ`, EF AC 80..86) fold to "ff"/"fi"/"fl"/"ffi"/"ffl"/"st".
            return i + 2 < count && buf[i + 1] == 0xAC && buf[i + 2] >= 0x80 && buf[i + 2] <= 0x86
        default:
            return false
        }
    }

    private static func scanHints(in text: String) -> ScanHints {
        var copy = text
        return copy.withUTF8 { buf in
            let count = buf.count
            var hasASCIIFoldingUnicode = false
            var hasDoubleSlash = false
            var hasEquals = false
            var i = 0
            while i < count {
                let b = buf[i]
                if b >= 0xC3 && isASCIIFoldingUnicodeAt(buf, index: i, count: count) {
                    hasASCIIFoldingUnicode = true
                }
                if b == 0x3D { hasEquals = true }
                if b == 0x2F && i + 1 < count && buf[i + 1] == 0x2F {
                    hasDoubleSlash = true
                }
                i += 1
            }

            guard !hasASCIIFoldingUnicode else {
                // Only rely on non-letter ASCII tokens (`//`, `=`) and run ICU case-insensitive regexes directly.
                return ScanHints(
                    hasASCIIFoldingUnicode: true,
                    hasDoubleSlash: hasDoubleSlash,
                    hasEquals: hasEquals,
                    hasScriptOpen: true,
                    hasScriptClose: true,
                    hasStyleOpen: true,
                    hasStyleClose: true,
                    hasStyleWord: true,
                    hasMetaOpen: true,
                    hasRefreshWord: true,
                    hasURLParen: true,
                    hasAtImport: true
                )
            }

            let hasScriptOpen = containsASCIICaseInsensitive(buf, needle: scriptOpenNeedle)
            let hasScriptClose = hasScriptOpen && containsASCIICaseInsensitive(buf, needle: scriptCloseNeedle)
            if !hasDoubleSlash {
                return ScanHints(
                    hasASCIIFoldingUnicode: false,
                    hasDoubleSlash: false,
                    hasEquals: hasEquals,
                    hasScriptOpen: hasScriptOpen,
                    hasScriptClose: hasScriptClose,
                    hasStyleOpen: false,
                    hasStyleClose: false,
                    hasStyleWord: false,
                    hasMetaOpen: false,
                    hasRefreshWord: false,
                    hasURLParen: false,
                    hasAtImport: false
                )
            }

            let hasStyleOpen = containsASCIICaseInsensitive(buf, needle: styleOpenNeedle)
            let hasStyleClose = hasStyleOpen && containsASCIICaseInsensitive(buf, needle: styleCloseNeedle)
            let hasStyleWord = hasEquals && containsASCIICaseInsensitive(buf, needle: styleWordNeedle)
            let hasMetaOpen = containsASCIICaseInsensitive(buf, needle: metaOpenNeedle)
            let hasRefreshWord = hasMetaOpen && containsASCIICaseInsensitive(buf, needle: refreshWordNeedle)
            let hasURLParen = containsASCIICaseInsensitive(buf, needle: urlParenNeedle)
            let hasAtImport = containsASCIICaseInsensitive(buf, needle: atImportNeedle)

            return ScanHints(
                hasASCIIFoldingUnicode: false,
                hasDoubleSlash: true,
                hasEquals: hasEquals,
                hasScriptOpen: hasScriptOpen,
                hasScriptClose: hasScriptClose,
                hasStyleOpen: hasStyleOpen,
                hasStyleClose: hasStyleClose,
                hasStyleWord: hasStyleWord,
                hasMetaOpen: hasMetaOpen,
                hasRefreshWord: hasRefreshWord,
                hasURLParen: hasURLParen,
                hasAtImport: hasAtImport
            )
        }
    }

    private static func stripHTMLCommentsIfPresent(from html: String) -> String {
        var copy = html
        let hasCommentDelimiters: Bool = copy.withUTF8 { buf in
            containsASCIIExact(buf, needle: commentOpenNeedle)
                && containsASCIIExact(buf, needle: commentCloseNeedle)
        }
        guard hasCommentDelimiters else { return html }
        let range = NSRange(location: 0, length: (html as NSString).length)
        return htmlCommentRegex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: "")
    }

    private static func stripScriptBodies(from html: String) -> String {
        let range = NSRange(location: 0, length: (html as NSString).length)
        return scriptBlockRegex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: "<script$1></script>")
    }

    private static func scanExternalAttributes(
        in cleaned: String,
        hints: ScanHints
    ) -> [HTMLMotionValidationViolation] {
        // Strip script bodies so JS strings aren't double-matched as HTML tags,
        // while keeping <script src="https://..."> opening tags intact.
        let target: String
        if hints.hasASCIIFoldingUnicode || (hints.hasScriptOpen && hints.hasScriptClose) {
            target = stripScriptBodies(from: cleaned)
        } else {
            target = cleaned
        }
        let nsTarget = target as NSString
        let range = NSRange(location: 0, length: nsTarget.length)
        var violations: [HTMLMotionValidationViolation] = []

        for match in externalAttributeRegex.matches(in: target, options: [], range: range) {
            guard let rawValue = firstNonEmptyCapture(in: nsTarget, match: match) else { continue }
            let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if hasExternalScheme(trimmed) {
                violations.append(
                    HTMLMotionValidationViolation(
                        kind: .externalAttributeURL,
                        detail: "External URL in HTML attribute",
                        matchedSnippet: String(trimmed.prefix(120))
                    )
                )
            }
        }
        return violations
    }

    private static func scanMetaRefresh(in cleaned: String) -> [HTMLMotionValidationViolation] {
        let nsCleaned = cleaned as NSString
        let range = NSRange(location: 0, length: nsCleaned.length)
        var violations: [HTMLMotionValidationViolation] = []

        for match in metaRefreshRegex.matches(in: cleaned, options: [], range: range) {
            let tag = nsCleaned.substring(with: match.range)
            var isExternal = hasExternalScheme(tag)
            if !isExternal,
               let httpEquiv = extractFirstHTMLAttribute(named: "http-equiv", fromTag: tag),
               httpEquiv.lowercased() == "refresh",
               let contentValue = extractFirstHTMLAttribute(named: "content", fromTag: tag),
               let destination = extractMetaRefreshDestination(from: contentValue),
               startsWithExternalScheme(destination)
            {
                isExternal = true
            }
            if isExternal {
                violations.append(
                    HTMLMotionValidationViolation(
                        kind: .externalMetaRefresh,
                        detail: "External URL in meta refresh tag",
                        matchedSnippet: String(tag.prefix(120))
                    )
                )
            }
        }
        return violations
    }

    private static func scanCSSExternalResources(
        in cleaned: String,
        hints: ScanHints
    ) -> [HTMLMotionValidationViolation] {
        let nsCleaned = cleaned as NSString
        let fullRange = NSRange(location: 0, length: nsCleaned.length)

        var cssChunks: [String] = []
        if hints.hasASCIIFoldingUnicode || (hints.hasStyleOpen && hints.hasStyleClose) {
            for match in styleBlockRegex.matches(in: cleaned, options: [], range: fullRange) {
                if match.numberOfRanges > 1 {
                    cssChunks.append(nsCleaned.substring(with: match.range(at: 1)))
                }
            }
        }
        if hints.hasASCIIFoldingUnicode || (hints.hasStyleWord && hints.hasEquals) {
            for match in inlineStyleAttrRegex.matches(in: cleaned, options: [], range: fullRange) {
                if let value = firstNonEmptyCapture(in: nsCleaned, match: match) {
                    cssChunks.append(value)
                }
            }
        }

        var violations: [HTMLMotionValidationViolation] = []
        for css in cssChunks {
            var copy = css
            let (hasDS, hasFolding, hasURL, hasImp): (Bool, Bool, Bool, Bool) = copy.withUTF8 { buf in
                var folding = false
                var doubleSlash = false
                let count = buf.count
                var i = 0
                while i < count {
                    let b = buf[i]
                    if b >= 0xC3 && isASCIIFoldingUnicodeAt(buf, index: i, count: count) {
                        folding = true
                    }
                    if b == 0x2F && i + 1 < count && buf[i + 1] == 0x2F {
                        doubleSlash = true
                    }
                    i += 1
                }
                guard doubleSlash else { return (false, folding, false, false) }
                guard !folding else { return (true, true, true, true) }
                return (
                    true,
                    false,
                    containsASCIICaseInsensitive(buf, needle: urlParenNeedle),
                    containsASCIICaseInsensitive(buf, needle: atImportNeedle)
                )
            }
            guard hasDS else { continue }

            let nsCSS = css as NSString
            let cssRange = NSRange(location: 0, length: nsCSS.length)

            if hasFolding || hasURL {
                for match in cssURLRegex.matches(in: css, options: [], range: cssRange) {
                    if let urlValue = firstNonEmptyCapture(in: nsCSS, match: match),
                       hasExternalScheme(urlValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        violations.append(
                            HTMLMotionValidationViolation(
                                kind: .externalCSSResource,
                                detail: "External URL in CSS url()",
                                matchedSnippet: String(urlValue.prefix(120))
                            )
                        )
                    }
                }
            }

            if hasFolding || hasImp {
                for match in cssImportRegex.matches(in: css, options: [], range: cssRange) {
                    if let importValue = firstNonEmptyCapture(in: nsCSS, match: match),
                       hasExternalScheme(importValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        violations.append(
                            HTMLMotionValidationViolation(
                                kind: .externalCSSResource,
                                detail: "External URL in CSS @import",
                                matchedSnippet: String(importValue.prefix(120))
                            )
                        )
                    }
                }
            }
        }

        return violations
    }

    private static func scanExecutableScripts(in cleaned: String) -> [HTMLMotionValidationViolation] {
        let nsCleaned = cleaned as NSString
        let fullRange = NSRange(location: 0, length: nsCleaned.length)
        var violations: [HTMLMotionValidationViolation] = []

        for match in scriptBlockRegex.matches(in: cleaned, options: [], range: fullRange) {
            guard match.numberOfRanges >= 3 else { continue }
            let attrs = nsCleaned.substring(with: match.range(at: 1))
            let body = nsCleaned.substring(with: match.range(at: 2))

            // Ignore pure JSON data blocks such as <script id="capso-params" type="application/json">.
            if let scriptType = extractScriptType(from: attrs) {
                let normalized = scriptType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if normalized == "application/json" || normalized == "application/ld+json" {
                    continue
                }
            }

            var bodyCopy = body
            let (mayHaveCall, mayHaveURL): (Bool, Bool) = bodyCopy.withUTF8 { buf in
                let call = containsASCIIExact(buf, needle: jsFetchNeedle)
                    || containsASCIIExact(buf, needle: jsXHRNeedle)
                    || containsASCIIExact(buf, needle: jsWSNeedle)
                    || containsASCIIExact(buf, needle: jsESNeedle)
                    || containsASCIIExact(buf, needle: jsBeaconNeedle)
                    || containsASCIIExact(buf, needle: jsImportScriptsNeedle)
                let url = containsColonDoubleSlash(buf)
                return (call, url)
            }
            guard mayHaveCall || mayHaveURL else { continue }

            let nsBody = body as NSString
            let bodyRange = NSRange(location: 0, length: nsBody.length)

            if mayHaveCall {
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

            if mayHaveURL {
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

        return violations
    }

    private static func extractScriptType(from attributes: String) -> String? {
        guard !attributes.isEmpty else { return nil }
        let nsAttrs = attributes as NSString
        let range = NSRange(location: 0, length: nsAttrs.length)
        guard let match = scriptTypeAttrRegex.firstMatch(in: attributes, options: [], range: range) else {
            return nil
        }
        return firstNonEmptyCapture(in: nsAttrs, match: match)
    }

    private static func hasExternalScheme(_ value: String) -> Bool {
        let nsValue = value as NSString
        let range = NSRange(location: 0, length: nsValue.length)
        return externalURLSchemeRegex.firstMatch(in: value, options: [], range: range) != nil
    }

    private static func startsWithExternalScheme(_ value: String) -> Bool {
        let nsValue = value as NSString
        let range = NSRange(location: 0, length: nsValue.length)
        return anchoredExternalURLSchemeRegex.firstMatch(in: value, options: [], range: range) != nil
    }

    /// Parses real HTML attributes on a single opening tag (respecting quoted attribute values so
    /// text like `data-note="content=//8A"` is never misidentified as a `content` attribute) and
    /// returns the first matching attribute's value.
    private static func extractFirstHTMLAttribute(named targetName: String, fromTag tag: String) -> String? {
        let targetBytes = Array(targetName.utf8)
        var copy = tag
        return copy.withUTF8 { buf in
            let count = buf.count
            var i = 0
            // Advance past `<tagName`.
            while i < count && buf[i] != 0x3C { i += 1 }
            guard i < count else { return nil }
            i += 1
            while i < count && !isHTMLASCIIWhitespace(buf[i]) && buf[i] != 0x3E && buf[i] != 0x2F {
                i += 1
            }

            while i < count {
                while i < count && (isHTMLASCIIWhitespace(buf[i]) || buf[i] == 0x2F) {
                    i += 1
                }
                guard i < count, buf[i] != 0x3E else { return nil }

                let nameStart = i
                if i < count && buf[i] == 0x3D {
                    i += 1
                }
                while i < count && !isHTMLASCIIWhitespace(buf[i]) && buf[i] != 0x3D && buf[i] != 0x3E && buf[i] != 0x2F {
                    i += 1
                }
                let nameEnd = i

                while i < count && isHTMLASCIIWhitespace(buf[i]) { i += 1 }

                var valStart = i
                var valEnd = i
                var hasValue = false
                if i < count && buf[i] == 0x3D { // '='
                    i += 1
                    while i < count && isHTMLASCIIWhitespace(buf[i]) { i += 1 }
                    if i < count {
                        let q = buf[i]
                        if q == 0x22 || q == 0x27 {
                            i += 1
                            valStart = i
                            while i < count && buf[i] != q { i += 1 }
                            valEnd = i
                            if i < count { i += 1 }
                            hasValue = true
                        } else if buf[i] != 0x3E {
                            valStart = i
                            while i < count && !isHTMLASCIIWhitespace(buf[i]) && buf[i] != 0x3E { i += 1 }
                            valEnd = i
                            hasValue = true
                        }
                    }
                }

                if (nameEnd - nameStart) == targetBytes.count {
                    var matched = true
                    for k in 0..<targetBytes.count {
                        if asciiLower(buf[nameStart + k]) != targetBytes[k] {
                            matched = false
                            break
                        }
                    }
                    if matched {
                        return hasValue ? String(decoding: buf[valStart..<valEnd], as: UTF8.self) : ""
                    }
                }
            }
            return nil
        }
    }

    /// Extracts the redirect URL destination from a `<meta http-equiv="refresh" content="...">`
    /// value per WHATWG HTML5 §4.2.5.3 without mutating delimiters inside the destination URL.
    private static func extractMetaRefreshDestination(from content: String) -> String? {
        var copy = content
        return copy.withUTF8 { buf in
            let count = buf.count
            var i = 0
            while i < count && isHTMLASCIIWhitespace(buf[i]) { i += 1 }
            // Per WHATWG §4.2.5.3, a valid refresh pragma must start with an ASCII digit or `;`.
            guard i < count, (buf[i] >= 0x30 && buf[i] <= 0x39) || buf[i] == 0x3B else { return nil }
            // Skip numeric delay (digits and decimal point).
            while i < count && ((buf[i] >= 0x30 && buf[i] <= 0x39) || buf[i] == 0x2E) {
                i += 1
            }
            // Advance to `;`, `,`, or whitespace delimiter after delay; if none, there is no redirect URL.
            while i < count && buf[i] != 0x3B && buf[i] != 0x2C && !isHTMLASCIIWhitespace(buf[i]) {
                i += 1
            }
            guard i < count else { return nil }
            while i < count && isHTMLASCIIWhitespace(buf[i]) { i += 1 }
            if i < count && (buf[i] == 0x3B || buf[i] == 0x2C) {
                i += 1
                while i < count && isHTMLASCIIWhitespace(buf[i]) { i += 1 }
            }
            guard i < count else { return nil }

            // Strip optional `url =` prefix (ASCII case-insensitive).
            if i + 3 <= count
                && asciiLower(buf[i]) == 0x75 // 'u'
                && asciiLower(buf[i + 1]) == 0x72 // 'r'
                && asciiLower(buf[i + 2]) == 0x6C // 'l'
            {
                var j = i + 3
                while j < count && isHTMLASCIIWhitespace(buf[j]) { j += 1 }
                if j < count && buf[j] == 0x3D { // '='
                    j += 1
                    while j < count && isHTMLASCIIWhitespace(buf[j]) { j += 1 }
                    i = j
                }
            }
            guard i < count else { return nil }

            var end = count
            if buf[i] == 0x22 || buf[i] == 0x27 {
                let quote = buf[i]
                i += 1
                var closeIdx = i
                while closeIdx < count && buf[closeIdx] != quote {
                    closeIdx += 1
                }
                end = closeIdx
            }
            while i < end && isHTMLASCIIWhitespace(buf[i]) { i += 1 }
            while end > i && isHTMLASCIIWhitespace(buf[end - 1]) { end -= 1 }
            guard end > i else { return nil }
            return String(decoding: buf[i..<end], as: UTF8.self)
        }
    }

    @inline(__always)
    private static func isHTMLASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
    }

    private static func firstNonEmptyCapture(in text: NSString, match: NSTextCheckingResult) -> String? {
        for index in 1..<match.numberOfRanges {
            let groupRange = match.range(at: index)
            if groupRange.location != NSNotFound {
                return text.substring(with: groupRange)
            }
        }
        return nil
    }

    // MARK: - Low-Level UTF-8 Substring Helpers

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
    }

    private static func containsColonDoubleSlash(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        guard buf.count >= 3 else { return false }
        var i = 0
        let limit = buf.count - 2
        while i < limit {
            if buf[i] == 0x3A && buf[i + 1] == 0x2F && buf[i + 2] == 0x2F {
                return true
            }
            i += 1
        }
        return false
    }

    private static func containsASCIIExact(
        _ buf: UnsafeBufferPointer<UInt8>,
        needle: [UInt8]
    ) -> Bool {
        let nCount = needle.count
        guard nCount > 0, buf.count >= nCount else { return false }
        let first = needle[0]
        let limit = buf.count - nCount
        var i = 0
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

    private static func containsASCIICaseInsensitive(
        _ buf: UnsafeBufferPointer<UInt8>,
        needle: [UInt8]
    ) -> Bool {
        let nCount = needle.count
        guard nCount > 0, buf.count >= nCount else { return false }
        let first = needle[0]
        let limit = buf.count - nCount
        var i = 0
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
}
