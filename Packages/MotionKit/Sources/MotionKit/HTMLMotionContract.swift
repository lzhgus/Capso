// Packages/MotionKit/Sources/MotionKit/HTMLMotionContract.swift

import EditorKit
import Foundation

/// Errors thrown when parsing or applying the Capso HTML motion contract.
public enum HTMLMotionContractError: Error, LocalizedError, Sendable, Equatable {
    case invalidSchemaJSON(String)
    case duplicateParameterKey(String)
    case emptyParameterKey
    case invalidParameterSerialization(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSchemaJSON(let reason):
            return "Failed to decode <script id=\"capso-params\"> JSON schema: \(reason)"
        case .duplicateParameterKey(let key):
            return "Duplicate HTML motion parameter key '\(key)' in capso-params schema."
        case .emptyParameterKey:
            return "HTML motion parameter key must not be empty."
        case .invalidParameterSerialization(let reason):
            return "Failed to serialize HTML motion parameters: \(reason)"
        }
    }
}

/// Deterministic contract between Capso and HTML motion templates.
///
/// Templates declare editable parameters in:
/// ```html
/// <script id="capso-params" type="application/json">[...]</script>
/// ```
/// At runtime, `capso-runtime.js` is injected to expose:
/// - `window.capso.applyParams(map)`
/// - `window.capso.seek(localTime, duration)`
public enum HTMLMotionContract: Sendable {

    /// Element ID for the embedded parameter schema JSON block.
    public static let paramsScriptElementID = "capso-params"

    /// Injectable JavaScript runtime (`capso-runtime.js`) installed into every motion WebView.
    public static let runtimeScript: String = """
    // capso-runtime.js
    (function () {
      'use strict';

      if (window.capso && window.capso.__capsoRuntimeInstalled) {
        return;
      }

      const state = {
        params: Object.create(null),
        time: 0,
        duration: 0,
      };

      function stringifyParam(value) {
        if (value === null || value === undefined) {
          return '';
        }
        if (typeof value === 'boolean') {
          return value ? 'true' : 'false';
        }
        return String(value);
      }

      function applyParams(map) {
        if (!map || typeof map !== 'object') {
          return;
        }
        const root = document.documentElement;
        const keys = Object.keys(map);
        const textNodes = document.querySelectorAll ? document.querySelectorAll('[data-var-text]') : [];
        let textNodesByKey = null;
        if (textNodes.length > 0) {
          textNodesByKey = Object.create(null);
          for (let j = 0; j < textNodes.length; j++) {
            const attrKey = textNodes[j].getAttribute('data-var-text');
            if (!attrKey) continue;
            if (!textNodesByKey[attrKey]) {
              textNodesByKey[attrKey] = [textNodes[j]];
            } else {
              textNodesByKey[attrKey].push(textNodes[j]);
            }
          }
        }

        for (let i = 0; i < keys.length; i++) {
          const key = keys[i];
          const rawValue = map[key];
          const textValue = stringifyParam(rawValue);
          state.params[key] = rawValue;

          if (root) {
            root.style.setProperty('--capso-' + key, textValue);
            root.setAttribute('data-capso-' + key, textValue);
          }

          const targets = textNodesByKey ? textNodesByKey[key] : null;
          if (targets) {
            for (let j = 0; j < targets.length; j++) {
              targets[j].textContent = textValue;
            }
          }
        }

        if (typeof window.capsoOnParams === 'function') {
          window.capsoOnParams(Object.assign({}, state.params));
        }

        if (root) {
          void root.offsetHeight;
        }
      }

      function collectAnimations() {
        if (typeof document.getAnimations !== 'function') {
          return [];
        }
        try {
          return document.getAnimations({ subtree: true });
        } catch (_) {
          try {
            return document.getAnimations();
          } catch (_) {
            return [];
          }
        }
      }

      function seek(localTime, duration) {
        const numericTime = Number(localTime);
        const numericDuration = Number(duration);
        const t = Number.isFinite(numericTime) ? Math.max(0, numericTime) : 0;
        const d = Number.isFinite(numericDuration) ? Math.max(0, numericDuration) : 0;
        const progress = d > 0 ? Math.max(0, Math.min(1, t / d)) : 0;

        state.time = t;
        state.duration = d;

        const root = document.documentElement;
        if (root) {
          root.style.setProperty('--capso-time', t + 's');
          root.style.setProperty('--capso-duration', d + 's');
          root.style.setProperty('--capso-progress', String(progress));
        }

        const timeMs = t * 1000;
        const animations = collectAnimations();
        for (let i = 0; i < animations.length; i++) {
          const animation = animations[i];
          try {
            animation.pause();
            animation.currentTime = timeMs;
          } catch (_) {
            // Ignore animations that cannot be scrubbed directly.
          }
        }

        if (typeof window.capsoOnSeek === 'function') {
          window.capsoOnSeek(t, d);
        }

        if (root) {
          void root.offsetHeight;
        }
      }

      function settle() {
        if (document.documentElement) {
          void document.documentElement.offsetHeight;
        }
        return Promise.resolve(true);
      }
      settle.__capsoDefault = true;

      function bootstrapDefaults() {
        const schemaNode = document.getElementById('capso-params');
        if (!schemaNode) {
          return;
        }
        try {
          const parsed = JSON.parse(schemaNode.textContent || '[]');
          const list = Array.isArray(parsed)
            ? parsed
            : (parsed.params || parsed.parameters || parsed.schema || []);
          if (!Array.isArray(list)) {
            return;
          }
          const defaults = Object.create(null);
          for (let i = 0; i < list.length; i++) {
            const entry = list[i];
            if (!entry || typeof entry.key !== 'string') {
              continue;
            }
            if (!(entry.key in state.params)) {
              const fallback = entry.defaultValue !== undefined ? entry.defaultValue : entry.default;
              if (fallback !== undefined) {
                defaults[entry.key] = fallback;
              }
            }
          }
          if (Object.keys(defaults).length > 0) {
            applyParams(defaults);
          }
        } catch (_) {
          // Schema errors are surfaced via Swift parsing.
        }
      }

      window.capso = {
        __capsoRuntimeInstalled: true,
        get params() {
          return Object.assign({}, state.params);
        },
        get time() {
          return state.time;
        },
        get duration() {
          return state.duration;
        },
        applyParams: applyParams,
        seek: seek,
        settle: settle,
      };

      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', bootstrapDefaults, { once: true });
      } else {
        bootstrapDefaults();
      }
    })();
    """

    /// Parses `<script id="capso-params" type="application/json">` from template HTML into `[HTMLParamSchema]`.
    ///
    /// Returns an empty array if the template does not declare a `capso-params` script tag.
    public static func parseSchema(from html: String) throws -> [HTMLParamSchema] {
        guard let rawJSON = extractParamsScriptBody(from: html) else {
            return []
        }

        let trimmed = rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }

        guard let data = trimmed.data(using: .utf8) else {
            throw HTMLMotionContractError.invalidSchemaJSON("Script contents are not valid UTF-8.")
        }

        let entries: [RawParamSchema]
        let decoder = JSONDecoder()

        if let directList = try? decoder.decode([RawParamSchema].self, from: data) {
            entries = directList
        } else if let wrapper = try? decoder.decode(RawParamSchemaWrapper.self, from: data),
                  let wrappedList = wrapper.resolvedParams {
            entries = wrappedList
        } else {
            do {
                _ = try decoder.decode([RawParamSchema].self, from: data)
                entries = []
            } catch {
                throw HTMLMotionContractError.invalidSchemaJSON(error.localizedDescription)
            }
        }

        var seenKeys = Set<String>()
        var result: [HTMLParamSchema] = []
        result.reserveCapacity(entries.count)

        for entry in entries {
            let schema = try entry.toHTMLParamSchema()
            guard !schema.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw HTMLMotionContractError.emptyParameterKey
            }
            guard seenKeys.insert(schema.key).inserted else {
                throw HTMLMotionContractError.duplicateParameterKey(schema.key)
            }
            result.append(schema)
        }

        return result
    }

    /// Extracts default parameter values keyed by `schema.key`.
    public static func defaultParameters(from schemas: [HTMLParamSchema]) -> [String: HTMLParamValue] {
        var defaults: [String: HTMLParamValue] = [:]
        defaults.reserveCapacity(schemas.count)
        for schema in schemas {
            defaults[schema.key] = schema.defaultValue
        }
        return defaults
    }

    /// Merges caller-provided overrides onto template defaults from `schemas`.
    public static func mergedParameters(
        _ overrides: [String: HTMLParamValue],
        with schemas: [HTMLParamSchema]
    ) -> [String: HTMLParamValue] {
        var merged = defaultParameters(from: schemas)
        for (key, value) in overrides {
            merged[key] = value
        }
        return merged
    }

    /// Deterministically encodes a parameter dictionary as a JSON object string (sorted keys).
    public static func serializeParametersJSON(_ parameters: [String: HTMLParamValue]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(parameters)
            guard let json = String(data: data, encoding: .utf8) else {
                throw HTMLMotionContractError.invalidParameterSerialization("UTF-8 encoding failed.")
            }
            return json
        } catch let error as HTMLMotionContractError {
            throw error
        } catch {
            throw HTMLMotionContractError.invalidParameterSerialization(error.localizedDescription)
        }
    }

    // MARK: - Private Parsing Helpers

    private static let scriptTagRegex: NSRegularExpression = {
        // Matches any <script ...>...</script> block across multiple lines.
        let pattern = #"<script\b([^>]*)>([\s\S]*?)</script>"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let idAttrRegex: NSRegularExpression = {
        let pattern = #"\bid\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let typeAttrRegex: NSRegularExpression = {
        let pattern = #"\btype\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let paramsIDNeedle: [UInt8] = Array("capso-params".utf8)
    private static let scriptOpenNeedle: [UInt8] = Array("<script".utf8)
    private static let scriptCloseNeedle: [UInt8] = Array("</script>".utf8)

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
    }

    private static func findNeedleCaseInsensitive(
        _ buf: UnsafeBufferPointer<UInt8>,
        needle: [UInt8],
        from start: Int = 0
    ) -> Int? {
        let nCount = needle.count
        let bCount = buf.count
        guard nCount > 0, start >= 0, bCount - start >= nCount else { return nil }
        let first = needle[0]
        let limit = bCount - nCount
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
                if matched { return i }
            }
            i += 1
        }
        return nil
    }

    private static func extractParamsScriptBody(from html: String) -> String? {
        // Zero-copy UTF-8 scan: locate "capso-params" directly without copying HTML or running full-doc regex.
        var copy = html
        return copy.withUTF8 { buf in
            let count = buf.count
            var searchFrom = 0
            while let idPos = findNeedleCaseInsensitive(buf, needle: paramsIDNeedle, from: searchFrom) {
                var tagStart = idPos
                while tagStart > 0 && buf[tagStart] != 0x3C && buf[tagStart] != 0x3E {
                    tagStart -= 1
                }
                if buf[tagStart] == 0x3C,
                   let scriptMatch = findNeedleCaseInsensitive(buf, needle: scriptOpenNeedle, from: tagStart),
                   scriptMatch == tagStart {
                    var tagEnd = idPos + paramsIDNeedle.count
                    while tagEnd < count && buf[tagEnd] != 0x3E {
                        tagEnd += 1
                    }
                    if tagEnd < count,
                       let closePos = findNeedleCaseInsensitive(buf, needle: scriptCloseNeedle, from: tagEnd + 1) {
                        let attributes = String(decoding: buf[(tagStart + 7)..<tagEnd], as: UTF8.self)
                        if let idValue = firstCapturedGroup(in: attributes, regex: idAttrRegex),
                           idValue.caseInsensitiveCompare(paramsScriptElementID) == .orderedSame {
                            if let typeValue = firstCapturedGroup(in: attributes, regex: typeAttrRegex) {
                                let normalizedType = typeValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                if normalizedType != "application/json" {
                                    searchFrom = closePos + scriptCloseNeedle.count
                                    continue
                                }
                            }
                            return String(decoding: buf[(tagEnd + 1)..<closePos], as: UTF8.self)
                        }
                    }
                }
                searchFrom = idPos + paramsIDNeedle.count
            }
            return nil
        }
    }

    private static func firstCapturedGroup(in text: String, regex: NSRegularExpression) -> String? {
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else {
            return nil
        }
        for groupIndex in 1..<match.numberOfRanges {
            let groupRange = match.range(at: groupIndex)
            if groupRange.location != NSNotFound {
                return nsText.substring(with: groupRange)
            }
        }
        return nil
    }
}

// MARK: - Flexible Schema Decoding

private struct RawParamSchemaWrapper: Decodable {
    let params: [RawParamSchema]?
    let parameters: [RawParamSchema]?
    let schema: [RawParamSchema]?

    var resolvedParams: [RawParamSchema]? {
        params ?? parameters ?? schema
    }
}

private struct RawParamSchema: Decodable {
    let key: String
    let label: String?
    let kind: HTMLParamKind?
    let type: HTMLParamKind?
    let defaultValue: HTMLParamValue?
    let `default`: HTMLParamValue?
    let minValue: Double?
    let maxValue: Double?
    let min: Double?
    let max: Double?
    let step: Double?
    let options: [String]?

    func toHTMLParamSchema() throws -> HTMLParamSchema {
        guard let resolvedKind = kind ?? type else {
            throw HTMLMotionContractError.invalidSchemaJSON("Missing 'kind' for parameter '\(key)'.")
        }
        guard let resolvedDefault = defaultValue ?? `default` else {
            throw HTMLMotionContractError.invalidSchemaJSON("Missing 'defaultValue' for parameter '\(key)'.")
        }

        return HTMLParamSchema(
            key: key,
            label: label ?? key,
            kind: resolvedKind,
            defaultValue: resolvedDefault,
            minValue: minValue ?? min,
            maxValue: maxValue ?? max,
            step: step,
            options: options
        )
    }
}
