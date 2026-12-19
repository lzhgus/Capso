// Packages/MotionKit/Sources/MotionKit/HTMLMotionValidator.swift

import Foundation
import WebKit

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
        var found: [HTMLMotionValidationViolation] = []

        // 1. Inspect external URL references in HTML attributes (src, href, srcset, poster, data, action, etc.).
        //    SVG namespace attributes (`xmlns="http://www.w3.org/2000/svg"`) are explicitly ignored.
        found.append(contentsOf: scanExternalAttributes(in: html))

        // 2. Inspect <meta http-equiv="refresh" content="...url=https://...">
        found.append(contentsOf: scanMetaRefresh(in: html))

        // 3. Inspect CSS url(...) and @import rules across <style> blocks and inline style="..." attributes.
        found.append(contentsOf: scanCSSExternalResources(in: html))

        // 4. Inspect executable <script> blocks (excluding JSON data scripts like capso-params).
        found.append(contentsOf: scanExecutableScripts(in: html))

        return found
    }

    /// Compiles (or loads from store) the runtime `WKContentRuleList` blocking all remote network traffic.
    @MainActor
    public static func compileOfflineContentRuleList(
        store: WKContentRuleListStore? = nil
    ) async throws -> WKContentRuleList {
        let resolvedStore = store ?? makeDefaultStore()
        return try await withCheckedThrowingContinuation { continuation in
            resolvedStore.compileContentRuleList(
                forIdentifier: offlineContentRuleListIdentifier,
                encodedContentRuleList: offlineContentRuleListJSON
            ) { ruleList, error in
                if let error {
                    continuation.resume(
                        throwing: HTMLMotionValidationError.contentRuleListCompilationFailed(
                            error.localizedDescription
                        )
                    )
                } else if let ruleList {
                    continuation.resume(returning: ruleList)
                } else {
                    continuation.resume(
                        throwing: HTMLMotionValidationError.contentRuleListCompilationFailed(
                            "WebKit returned neither a WKContentRuleList nor an error."
                        )
                    )
                }
            }
        }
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

    // MARK: - Private Rule Store Helper

    @MainActor
    private static func makeDefaultStore() -> WKContentRuleListStore {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapsoMotionKitRuleLists", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        if let customStore = WKContentRuleListStore(url: cacheDir) {
            return customStore
        }
        return WKContentRuleListStore.default()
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

    private static let cssURLRegex = try! NSRegularExpression(
        pattern: #"url\(\s*(?:"([^"]*)"|'([^']*)'|([^)\s]+))\s*\)"#,
        options: [.caseInsensitive]
    )

    private static let cssImportRegex = try! NSRegularExpression(
        pattern: #"@import\s+(?:url\(\s*)?(?:"([^"]*)"|'([^']*)'|([^\s;)]+))"# ,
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

    private static func stripHTMLComments(from html: String) -> String {
        let range = NSRange(location: 0, length: (html as NSString).length)
        return htmlCommentRegex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: "")
    }

    private static func stripScriptBodies(from html: String) -> String {
        let range = NSRange(location: 0, length: (html as NSString).length)
        return scriptBlockRegex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: "<script$1></script>")
    }

    private static func scanExternalAttributes(in html: String) -> [HTMLMotionValidationViolation] {
        // Strip comments and script bodies so JS strings aren't double-matched as HTML tags,
        // while keeping <script src="https://..."> opening tags intact.
        let cleaned = stripScriptBodies(from: stripHTMLComments(from: html))
        let nsCleaned = cleaned as NSString
        let range = NSRange(location: 0, length: nsCleaned.length)
        var violations: [HTMLMotionValidationViolation] = []

        for match in externalAttributeRegex.matches(in: cleaned, options: [], range: range) {
            guard let rawValue = firstNonEmptyCapture(in: nsCleaned, match: match) else { continue }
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

    private static func scanMetaRefresh(in html: String) -> [HTMLMotionValidationViolation] {
        let cleaned = stripHTMLComments(from: html)
        let nsCleaned = cleaned as NSString
        let range = NSRange(location: 0, length: nsCleaned.length)
        var violations: [HTMLMotionValidationViolation] = []

        for match in metaRefreshRegex.matches(in: cleaned, options: [], range: range) {
            let tag = nsCleaned.substring(with: match.range)
            if hasExternalScheme(tag) {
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

    private static func scanCSSExternalResources(in html: String) -> [HTMLMotionValidationViolation] {
        let cleaned = stripHTMLComments(from: html)
        let nsCleaned = cleaned as NSString
        let fullRange = NSRange(location: 0, length: nsCleaned.length)

        var cssChunks: [String] = []
        for match in styleBlockRegex.matches(in: cleaned, options: [], range: fullRange) {
            if match.numberOfRanges > 1 {
                cssChunks.append(nsCleaned.substring(with: match.range(at: 1)))
            }
        }
        for match in inlineStyleAttrRegex.matches(in: cleaned, options: [], range: fullRange) {
            if let value = firstNonEmptyCapture(in: nsCleaned, match: match) {
                cssChunks.append(value)
            }
        }

        var violations: [HTMLMotionValidationViolation] = []
        for css in cssChunks {
            let nsCSS = css as NSString
            let cssRange = NSRange(location: 0, length: nsCSS.length)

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

        return violations
    }

    private static func scanExecutableScripts(in html: String) -> [HTMLMotionValidationViolation] {
        let cleaned = stripHTMLComments(from: html)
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

            let nsBody = body as NSString
            let bodyRange = NSRange(location: 0, length: nsBody.length)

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

        return violations
    }

    private static func extractScriptType(from attributes: String) -> String? {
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
