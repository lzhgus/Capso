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
    public static func violations(in html: String) -> [HTMLMotionValidationViolation] {
        guard !html.isEmpty else { return [] }

        // Strip HTML comments ONCE (zero-copy fast path when no "<!--" is present).
        let cleaned = stripHTMLComments(from: html)
        var utf8View = cleaned

        var found: [HTMLMotionValidationViolation] = []
        utf8View.withUTF8 { buf in
            let count = buf.count
            guard count > 0 else { return }

            let hasDoubleSlash = containsDoubleSlash(buf)
            let hasScriptTag = containsASCIICaseInsensitive(buf, needle: scriptOpenNeedle)

            if hasDoubleSlash {
                // 1. Inspect external URL references in HTML attributes (src, href, srcset, poster, data, action, etc.).
                //    SVG namespace attributes (`xmlns="http://www.w3.org/2000/svg"`) are explicitly ignored.
                scanExternalAttributes(in: buf, into: &found)

                // 2. Inspect <meta http-equiv="refresh" content="...url=https://...">
                if containsASCIICaseInsensitive(buf, needle: metaOpenNeedle)
                    && containsASCIICaseInsensitive(buf, needle: refreshNeedle) {
                    scanMetaRefresh(in: cleaned, into: &found)
                }

                // 3. Inspect CSS url(...) and @import rules across <style> blocks and inline style="..." attributes.
                let hasCSSURL = containsASCIICaseInsensitive(buf, needle: cssURLNeedle)
                let hasCSSImport = containsASCIICaseInsensitive(buf, needle: cssImportNeedle)
                if hasCSSURL || hasCSSImport {
                    scanCSSExternalResources(
                        in: cleaned,
                        buf: buf,
                        checkURL: hasCSSURL,
                        checkImport: hasCSSImport,
                        into: &found
                    )
                }
            }

            // 4. Inspect executable <script> blocks (excluding JSON data scripts like capso-params).
            if hasScriptTag {
                scanExecutableScripts(
                    buf: buf,
                    checkExternalURLs: hasDoubleSlash,
                    into: &found
                )
            }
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

    // MARK: - Private ASCII Needles & Compiled Fallbacks

    private static let scriptOpenNeedle: [UInt8] = Array("<script".utf8)
    private static let scriptCloseNeedle: [UInt8] = Array("</script".utf8)
    private static let scriptTagName: [UInt8] = Array("script".utf8)
    private static let styleTagName: [UInt8] = Array("style".utf8)
    private static let styleCloseNeedle: [UInt8] = Array("</style".utf8)
    private static let metaOpenNeedle: [UInt8] = Array("<meta".utf8)
    private static let refreshNeedle: [UInt8] = Array("refresh".utf8)
    private static let styleOpenNeedle: [UInt8] = Array("<style".utf8)
    private static let styleAttrNeedle: [UInt8] = Array("style".utf8)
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
    private static let attrType: [UInt8] = Array("type".utf8)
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

    private static let metaRefreshRegex = try! NSRegularExpression(
        pattern: #"<meta\b[^>]*http-equiv\s*=\s*(?:"refresh"|'refresh'|refresh)[^>]*>"#,
        options: [.caseInsensitive]
    )

    private static let cssURLRegex = try! NSRegularExpression(
        pattern: #"url\(\s*(?:"([^"]*)"|'([^']*)'|([^)\s]+))\s*\)"#,
        options: [.caseInsensitive]
    )

    private static let cssImportRegex = try! NSRegularExpression(
        pattern: #"@import\s+(?:url\(\s*)?(?:"([^"]*)"|'([^']*)'|([^\s;)]+))"# ,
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

    // MARK: - Zero-Copy UTF-8 Helpers

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C || b == 0x0B
    }

    @inline(__always)
    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    @inline(__always)
    private static func isAttrNameIdentChar(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A)
            || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x30 && b <= 0x39)
            || b == 0x5F // '_'
            || b == 0x2D // '-'
    }

    private static func containsDoubleSlash(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buf.count
        guard count >= 2 else { return false }
        var i = 0
        while i < count - 1 {
            if buf[i] == 0x2F && buf[i + 1] == 0x2F {
                return true
            }
            i += 1
        }
        return false
    }

    private static func containsColonDoubleSlash(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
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
        needle: [UInt8]
    ) -> Bool {
        let nCount = needle.count
        let bCount = buf.count
        guard nCount > 0, bCount >= nCount else { return false }
        let first = needle[0]
        let limit = bCount - nCount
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

    /// Parses attributes inside an HTML open tag starting right after the tag name up to its
    /// closing `>` (respecting single- and double-quoted attribute values).
    /// Returns the index of the closing `>` byte, or `end` if the open tag is unclosed.
    private static func parseOpenTagAttributes(
        _ buf: UnsafeBufferPointer<UInt8>,
        from start: Int,
        end: Int,
        onAttribute: (_ nameStart: Int, _ nameEnd: Int, _ valStart: Int, _ valEnd: Int) -> Void
    ) -> Int {
        var pos = start
        while pos < end {
            while pos < end && (isASCIIWhitespace(buf[pos]) || buf[pos] == 0x2F) {
                pos += 1
            }
            guard pos < end else { return end }
            if buf[pos] == 0x3E { // '>'
                return pos
            }

            let attrNameStart = pos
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
                            onAttribute(attrNameStart, attrNameEnd, valStart, valEnd)
                        }
                    } else if buf[pos] != 0x3E {
                        let valStart = pos
                        while pos < end && !isASCIIWhitespace(buf[pos]) && buf[pos] != 0x3E {
                            pos += 1
                        }
                        let valEnd = pos
                        if attrNameEnd > attrNameStart {
                            onAttribute(attrNameStart, attrNameEnd, valStart, valEnd)
                        }
                    }
                }
            }
        }
        return end
    }

    /// Finds a rawtext end tag matching `<closeNeedle>\s*>` (e.g. `</script\s*>` or `</style\s*>`).
    private static func findRawtextClose(
        _ buf: UnsafeBufferPointer<UInt8>,
        from start: Int,
        closeNeedle: [UInt8]
    ) -> (closeStart: Int, afterClose: Int)? {
        let count = buf.count
        let needleLen = closeNeedle.count
        var p = start
        while p + needleLen < count {
            if buf[p] == 0x3C && buf[p + 1] == 0x2F
                && matchesASCIICaseInsensitive(buf, at: p, needle: closeNeedle) {
                var end = p + needleLen
                while end < count && isASCIIWhitespace(buf[end]) {
                    end += 1
                }
                if end < count && buf[end] == 0x3E {
                    return (p, end + 1)
                }
            }
            p += 1
        }
        return nil
    }

    private static func stripHTMLComments(from html: String) -> String {
        var copy = html
        let hasComment: Bool = copy.withUTF8 { buf in
            let count = buf.count
            guard count >= 4 else { return false }
            var i = 0
            while i < count - 3 {
                if buf[i] == 0x3C && buf[i + 1] == 0x21 && buf[i + 2] == 0x2D && buf[i + 3] == 0x2D {
                    return true
                }
                i += 1
            }
            return false
        }
        guard hasComment else { return html }

        return copy.withUTF8 { buf in
            let count = buf.count
            var out: [UInt8] = []
            out.reserveCapacity(count)
            var i = 0
            while i < count {
                if i + 3 < count
                    && buf[i] == 0x3C && buf[i + 1] == 0x21
                    && buf[i + 2] == 0x2D && buf[i + 3] == 0x2D {
                    // HTML5 abbreviated empty comments: `<!-->` and `<!--->`
                    if i + 4 < count && buf[i + 4] == 0x3E {
                        i += 5
                        continue
                    }
                    if i + 5 < count && buf[i + 4] == 0x2D && buf[i + 5] == 0x3E {
                        i += 6
                        continue
                    }

                    var j = i + 4
                    var closed = false
                    while j + 2 < count {
                        if buf[j] == 0x2D && buf[j + 1] == 0x2D {
                            if buf[j + 2] == 0x3E { // `-->`
                                i = j + 3
                                closed = true
                                break
                            }
                            if buf[j + 2] == 0x21 && j + 3 < count && buf[j + 3] == 0x3E { // `--!>`
                                i = j + 4
                                closed = true
                                break
                            }
                        }
                        j += 1
                    }
                    if !closed {
                        out.append(contentsOf: buf[i..<count])
                        break
                    }
                } else {
                    out.append(buf[i])
                    i += 1
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    // MARK: - Single-Pass Zero-Copy UTF-8 Scanners

    private static func scanExternalAttributes(
        in buf: UnsafeBufferPointer<UInt8>,
        into violations: inout [HTMLMotionValidationViolation]
    ) {
        let count = buf.count
        var i = 0

        while i < count {
            guard buf[i] == 0x3C, i + 1 < count, isASCIIAlpha(buf[i + 1]) else {
                i += 1
                continue
            }

            let tagNameStart = i + 1
            var tagNameEnd = tagNameStart + 1
            while tagNameEnd < count
                && !isASCIIWhitespace(buf[tagNameEnd])
                && buf[tagNameEnd] != 0x3E
                && buf[tagNameEnd] != 0x2F
            {
                tagNameEnd += 1
            }

            let tagNameLen = tagNameEnd - tagNameStart
            let isScript = tagNameLen == scriptTagName.count
                && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: scriptTagName)
            let isStyle = !isScript && tagNameLen == styleTagName.count
                && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: styleTagName)

            let tagEnd = parseOpenTagAttributes(buf, from: tagNameEnd, end: count) { nameStart, nameEnd, valStart, valEnd in
                guard valEnd > valStart,
                      matchesExactURLAttribute(buf, nameStart: nameStart, nameEnd: nameEnd),
                      hasExternalScheme(buf, start: valStart, end: valEnd)
                else {
                    return
                }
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
            }

            guard tagEnd < count else { break }

            if isScript {
                if let close = findRawtextClose(buf, from: tagEnd + 1, closeNeedle: scriptCloseNeedle) {
                    i = close.afterClose
                } else {
                    break
                }
            } else if isStyle {
                if let close = findRawtextClose(buf, from: tagEnd + 1, closeNeedle: styleCloseNeedle) {
                    i = close.afterClose
                } else {
                    break
                }
            } else {
                i = tagEnd + 1
            }
        }
    }

    private static func scanMetaRefresh(
        in cleaned: String,
        into violations: inout [HTMLMotionValidationViolation]
    ) {
        let nsCleaned = cleaned as NSString
        let range = NSRange(location: 0, length: nsCleaned.length)

        for match in metaRefreshRegex.matches(in: cleaned, options: [], range: range) {
            let tag = nsCleaned.substring(with: match.range)
            if hasExternalScheme(tag) || hasExternalScheme(tag.replacingOccurrences(of: "=", with: " ")) {
                violations.append(
                    HTMLMotionValidationViolation(
                        kind: .externalMetaRefresh,
                        detail: "External URL in meta refresh tag",
                        matchedSnippet: String(tag.prefix(120))
                    )
                )
            }
        }
    }

    private static func scanCSSExternalResources(
        in cleaned: String,
        buf: UnsafeBufferPointer<UInt8>,
        checkURL: Bool,
        checkImport: Bool,
        into violations: inout [HTMLMotionValidationViolation]
    ) {
        let hasStyleBlock = containsASCIICaseInsensitive(buf, needle: styleOpenNeedle)
        let hasInlineStyle = containsASCIICaseInsensitive(buf, needle: styleAttrNeedle)
        guard hasStyleBlock || hasInlineStyle else { return }

        let nsCleaned = cleaned as NSString
        let fullRange = NSRange(location: 0, length: nsCleaned.length)

        var cssChunks: [String] = []
        if hasStyleBlock {
            for match in styleBlockRegex.matches(in: cleaned, options: [], range: fullRange) {
                if match.numberOfRanges > 1 {
                    cssChunks.append(nsCleaned.substring(with: match.range(at: 1)))
                }
            }
        }
        if hasInlineStyle {
            for match in inlineStyleAttrRegex.matches(in: cleaned, options: [], range: fullRange) {
                if let value = firstNonEmptyCapture(in: nsCleaned, match: match) {
                    cssChunks.append(value)
                }
            }
        }

        for var css in cssChunks {
            let (hasDS, hasU, hasImp): (Bool, Bool, Bool) = css.withUTF8 { cssBuf in
                guard containsDoubleSlash(cssBuf) else { return (false, false, false) }
                return (
                    true,
                    checkURL && containsASCIICaseInsensitive(cssBuf, needle: cssURLNeedle),
                    checkImport && containsASCIICaseInsensitive(cssBuf, needle: cssImportNeedle)
                )
            }
            guard hasDS && (hasU || hasImp) else { continue }
            let nsCSS = css as NSString
            let cssRange = NSRange(location: 0, length: nsCSS.length)

            if hasU {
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

            if hasImp {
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
    }

    private static func scanExecutableScripts(
        buf: UnsafeBufferPointer<UInt8>,
        checkExternalURLs: Bool,
        into violations: inout [HTMLMotionValidationViolation]
    ) {
        let count = buf.count
        var i = 0

        while i < count {
            guard buf[i] == 0x3C, i + 1 < count, isASCIIAlpha(buf[i + 1]) else {
                i += 1
                continue
            }

            let tagNameStart = i + 1
            var tagNameEnd = tagNameStart + 1
            while tagNameEnd < count
                && !isASCIIWhitespace(buf[tagNameEnd])
                && buf[tagNameEnd] != 0x3E
                && buf[tagNameEnd] != 0x2F
            {
                tagNameEnd += 1
            }

            let tagNameLen = tagNameEnd - tagNameStart
            let isScript = tagNameLen == scriptTagName.count
                && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: scriptTagName)
            let isStyle = !isScript && tagNameLen == styleTagName.count
                && matchesASCIICaseInsensitive(buf, at: tagNameStart, needle: styleTagName)

            let tagEnd = parseOpenTagAttributes(buf, from: tagNameEnd, end: count) { _, _, _, _ in }
            guard tagEnd < count else { break }

            if !isScript {
                if isStyle {
                    if let close = findRawtextClose(buf, from: tagEnd + 1, closeNeedle: styleCloseNeedle) {
                        i = close.afterClose
                    } else {
                        break
                    }
                } else {
                    i = tagEnd + 1
                }
                continue
            }

            let bodyStart = tagEnd + 1
            let bodyEnd: Int
            if let close = findRawtextClose(buf, from: bodyStart, closeNeedle: scriptCloseNeedle) {
                bodyEnd = close.closeStart
                i = close.afterClose
            } else {
                // Unclosed `<script>`: HTML5 treats the remainder of the document as script rawtext.
                // Scan through `count` rather than aborting early.
                bodyEnd = count
                i = count
            }

            guard bodyEnd > bodyStart else { continue }

            // Zero-allocation quote-aware UTF-8 check for type="application/json" / "application/ld+json".
            if isJSONScriptType(buf, attrStart: tagNameEnd, attrEnd: tagEnd) {
                continue
            }

            let mayHaveNetworkCall =
                containsASCIIExact(buf, start: bodyStart, end: bodyEnd, needle: jsFetchNeedle)
                || containsASCIIExact(buf, start: bodyStart, end: bodyEnd, needle: jsXHRNeedle)
                || containsASCIIExact(buf, start: bodyStart, end: bodyEnd, needle: jsWSNeedle)
                || containsASCIIExact(buf, start: bodyStart, end: bodyEnd, needle: jsESNeedle)
                || containsASCIIExact(buf, start: bodyStart, end: bodyEnd, needle: jsBeaconNeedle)
                || containsASCIIExact(buf, start: bodyStart, end: bodyEnd, needle: jsImportScriptsNeedle)

            let mayHaveExternalURL = checkExternalURLs && containsColonDoubleSlash(buf, start: bodyStart, end: bodyEnd)

            guard mayHaveNetworkCall || mayHaveExternalURL else { continue }

            let body = String(decoding: buf[bodyStart..<bodyEnd], as: UTF8.self)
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
    }

    /// Zero-allocation quote-aware UTF-8 check for `type="application/json"` or `type="application/ld+json"`.
    /// Parses real attribute name/value pairs so spoofed substrings inside other attributes
    /// (e.g. `data-note="type='application/json'"`) cannot bypass script scanning.
    private static func isJSONScriptType(
        _ buf: UnsafeBufferPointer<UInt8>,
        attrStart: Int,
        attrEnd: Int
    ) -> Bool {
        guard attrEnd - attrStart >= 10 else { return false }
        var sawTypeAttr = false
        var isJSON = false
        _ = parseOpenTagAttributes(buf, from: attrStart, end: attrEnd) { nameStart, nameEnd, valStart, valEnd in
            guard !sawTypeAttr else { return }
            guard nameEnd - nameStart == attrType.count,
                  matchesASCIICaseInsensitive(buf, at: nameStart, needle: attrType)
            else {
                return
            }
            sawTypeAttr = true
            var sStart = valStart
            var sEnd = valEnd
            while sStart < sEnd && isASCIIWhitespace(buf[sStart]) { sStart += 1 }
            while sEnd > sStart && isASCIIWhitespace(buf[sEnd - 1]) { sEnd -= 1 }
            let len = sEnd - sStart
            if len == appJSONNeedle.count
                && matchesASCIICaseInsensitive(buf, at: sStart, needle: appJSONNeedle) {
                isJSON = true
            } else if len == appLDJSONNeedle.count
                && matchesASCIICaseInsensitive(buf, at: sStart, needle: appLDJSONNeedle) {
                isJSON = true
            }
        }
        return isJSON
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

    private static func firstNonEmptyCapture(in text: NSString, match: NSTextCheckingResult) -> String? {
        for index in 1..<match.numberOfRanges {
            let groupRange = match.range(at: index)
            if groupRange.location != NSNotFound {
                return text.substring(with: groupRange)
            }
        }
        return nil
    }
}
