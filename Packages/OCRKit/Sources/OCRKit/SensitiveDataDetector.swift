import CoreGraphics
import CoreText
import Foundation
import Vision

public enum SensitiveDataKind: String, CaseIterable, Codable, Sendable {
    case email
    case phone
    case ssn
    case creditCard
    case ipv4
    case awsKey
    case bearerToken
    case jwt
    case apiSecret
}

/// A piece of sensitive text within a string.
public struct SensitiveMatch: Equatable, Sendable {
    public let kind: SensitiveDataKind
    public let matchedText: String
    public let range: Range<String.Index>

    public init(kind: SensitiveDataKind, matchedText: String, range: Range<String.Index>) {
        self.kind = kind
        self.matchedText = matchedText
        self.range = range
    }
}

/// A piece of sensitive text within an image.
public struct SensitiveRegion: Equatable, Sendable {
    public let kind: SensitiveDataKind
    public let matchedText: String
    /// Bounding box in image coordinates (top-left origin, pixel dimensions).
    public let boundingBox: CGRect

    public init(kind: SensitiveDataKind, matchedText: String, boundingBox: CGRect) {
        self.kind = kind
        self.matchedText = matchedText
        self.boundingBox = boundingBox
    }
}

/// Finds personal data and credentials in text and images, entirely on device.
public enum SensitiveDataDetector {

    // MARK: - Text

    /// Returns non-overlapping matches in text order. Overlapping finds become one
    /// match, labeled with the kind that starts first (the longest one on a tie).
    public static func detectMatches(in text: String) -> [SensitiveMatch] {
        guard !text.isEmpty else { return [] }

        let features = scanFeatures(in: text)
        if !features.mayMatchAnyRule {
            return []
        }

        let fullRange = NSRange(location: 0, length: text.utf16.count)
        var found: [(kind: SensitiveDataKind, range: Range<String.Index>)] = []

        for ruleIndex in rules.indices {
            guard features.mayMatch(ruleIndex: ruleIndex) else { continue }
            let rule = rules[ruleIndex]
            let matches = rule.regex.matches(in: text, range: fullRange)
            guard !matches.isEmpty else { continue }
            for result in matches {
                // A rule with capture groups redacts the group that matched, not the whole match.
                var nsRange = result.range
                let groupCount = result.numberOfRanges
                if groupCount > 1 {
                    for groupIdx in 1..<groupCount {
                        let candidate = result.range(at: groupIdx)
                        if candidate.location != NSNotFound {
                            nsRange = candidate
                            break
                        }
                    }
                }
                guard let range = Range(nsRange, in: text), !range.isEmpty,
                      rule.isValid(text[range]) else { continue }
                found.append((rule.kind, range))
            }
        }

        guard !found.isEmpty else { return [] }
        if found.count == 1 {
            let item = found[0]
            return [SensitiveMatch(kind: item.kind, matchedText: String(text[item.range]), range: item.range)]
        }

        found.sort {
            $0.range.lowerBound != $1.range.lowerBound
                ? $0.range.lowerBound < $1.range.lowerBound
                : $0.range.upperBound > $1.range.upperBound
        }

        var merged: [(kind: SensitiveDataKind, range: Range<String.Index>)] = []
        merged.reserveCapacity(found.count)
        for item in found {
            if let last = merged.last, item.range.lowerBound < last.range.upperBound {
                let end = max(last.range.upperBound, item.range.upperBound)
                merged[merged.count - 1].range = last.range.lowerBound..<end
            } else {
                merged.append(item)
            }
        }
        return merged.map { SensitiveMatch(kind: $0.kind, matchedText: String(text[$0.range]), range: $0.range) }
    }

    private struct TextFeatures {
        var utf8Count: Int = 0
        var digitCount: Int = 0
        var dashCount: Int = 0
        var dotCount: Int = 0
        var spaceCount: Int = 0
        var hasAt: Bool = false
        var hasPlus: Bool = false
        var hasLParen: Bool = false
        var hasZero: Bool = false
        var hasOne: Bool = false
        var hasKeyValSep: Bool = false
        var maybeNonASCIIDigit: Bool = false
        var hasAWSLead: Bool = false
        var hasBearer: Bool = false
        var hasEyJ: Bool = false
        var hasSecretPrefix: Bool = false
        var hasKeyValKeyword: Bool = false

        @inline(__always)
        var mayMatchAnyRule: Bool {
            hasAt
                || digitCount >= 4
                || maybeNonASCIIDigit
                || hasAWSLead
                || hasBearer
                || hasEyJ
                || hasSecretPrefix
                || (hasKeyValSep && hasKeyValKeyword)
        }

        @inline(__always)
        func mayMatch(ruleIndex: Int) -> Bool {
            switch ruleIndex {
            case 0: // email
                return hasAt && dotCount >= 1 && utf8Count >= 6
            case 1: // phone intl
                return hasPlus && (digitCount >= 8 || maybeNonASCIIDigit)
            case 2: // phone NA
                return (digitCount >= 10 || maybeNonASCIIDigit)
                    && (spaceCount > 0 || dotCount > 0 || dashCount > 0 || hasLParen)
            case 3: // phone trunk
                return (hasZero || maybeNonASCIIDigit)
                    && (digitCount >= 8 || maybeNonASCIIDigit)
                    && (dashCount > 0 || spaceCount > 0)
            case 4: // phone China
                return (hasOne || maybeNonASCIIDigit)
                    && (digitCount >= 11 || maybeNonASCIIDigit)
                    && (dashCount > 0 || spaceCount > 0)
            case 5: // ssn
                return (digitCount >= 9 || maybeNonASCIIDigit) && dashCount >= 2
            case 6: // CC 4-4-4-4
                return (digitCount >= 16 || maybeNonASCIIDigit) && (dashCount >= 3 || spaceCount >= 3)
            case 7: // CC 4-4-4-4-1..3
                return (digitCount >= 17 || maybeNonASCIIDigit) && (dashCount >= 4 || spaceCount >= 4)
            case 8: // CC 4-6-4..5
                return (digitCount >= 14 || maybeNonASCIIDigit) && (dashCount >= 2 || spaceCount >= 2)
            case 9: // CC 13-19
                return digitCount >= 13 || maybeNonASCIIDigit
            case 10: // IPv4
                return (digitCount >= 4 || maybeNonASCIIDigit) && dotCount >= 3
            case 11: // AWS key
                return utf8Count >= 20 && hasAWSLead
            case 12: // Bearer
                return utf8Count >= 8 && hasBearer
            case 13: // JWT
                return utf8Count >= 35 && dotCount >= 2 && hasEyJ
            case 14: // API secret prefix (shortest match: xox[baprs]- + 10 chars = 15 bytes)
                return utf8Count >= 15 && hasSecretPrefix
            case 15: // Key-value secret
                return hasKeyValSep && hasKeyValKeyword
            default:
                return true
            }
        }
    }

    private static func scanFeatures(in text: String) -> TextFeatures {
        if let features = text.utf8.withContiguousStorageIfAvailable({ scanUTF8Buffer($0) }) {
            return features
        }
        var copy = text
        return copy.withUTF8 { scanUTF8Buffer($0) }
    }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
    }

    private static func scanUTF8Buffer(_ buf: UnsafeBufferPointer<UInt8>) -> TextFeatures {
        var f = TextFeatures()
        let n = buf.count
        f.utf8Count = n
        guard n > 0, let base = buf.baseAddress else { return f }

        var i = 0
        while i < n {
            let b = base[i]
            if b < 0x80 {
                if b >= 0x30 && b <= 0x39 {
                    f.digitCount &+= 1
                    if b == 0x30 { f.hasZero = true }
                    else if b == 0x31 { f.hasOne = true }
                } else {
                    switch b {
                    case 0x40: // '@'
                        f.hasAt = true
                    case 0x2B: // '+'
                        f.hasPlus = true
                    case 0x2D: // '-'
                        f.dashCount &+= 1
                    case 0x2E: // '.'
                        f.dotCount &+= 1
                    case 0x20: // ' '
                        f.spaceCount &+= 1
                    case 0x28: // '('
                        f.hasLParen = true
                    case 0x3A, 0x3D: // ':', '='
                        f.hasKeyValSep = true
                    case 0x41: // 'A' -> AKIA/ABIA/ACCA/ASIA or AIza
                        if i + 3 < n {
                            let b1 = base[i + 1], b2 = base[i + 2], b3 = base[i + 3]
                            if b3 == 0x41 && ((b2 == 0x49 && (b1 == 0x4B || b1 == 0x42 || b1 == 0x53)) || (b1 == 0x43 && b2 == 0x43)) {
                                f.hasAWSLead = true
                            } else if b1 == 0x49 && b2 == 0x7A && b3 == 0x61 {
                                f.hasSecretPrefix = true
                            }
                        }
                    case 0x65: // 'e' -> eyJ
                        if !f.hasEyJ && i + 2 < n && base[i + 1] == 0x79 && base[i + 2] == 0x4A {
                            f.hasEyJ = true
                        }
                    case 0x42, 0x62: // 'B'/'b' -> bearer (case-insensitive)
                        if !f.hasBearer && i + 5 < n
                            && asciiLower(base[i + 1]) == 0x65
                            && asciiLower(base[i + 2]) == 0x61
                            && asciiLower(base[i + 3]) == 0x72
                            && asciiLower(base[i + 4]) == 0x65
                            && asciiLower(base[i + 5]) == 0x72 {
                            f.hasBearer = true
                        }
                    case 0x73: // 's' -> sk-
                        if !f.hasSecretPrefix && i + 2 < n && base[i + 1] == 0x6B && base[i + 2] == 0x2D {
                            f.hasSecretPrefix = true
                        }
                    case 0x67: // 'g' -> gh[pousr]_ or github_pat_
                        if !f.hasSecretPrefix && i + 3 < n && base[i + 1] == 0x68 {
                            let b2 = base[i + 2], b3 = base[i + 3]
                            if b3 == 0x5F && (b2 == 0x70 || b2 == 0x6F || b2 == 0x75 || b2 == 0x73 || b2 == 0x72) {
                                f.hasSecretPrefix = true
                            }
                        } else if !f.hasSecretPrefix && i + 10 < n
                            && base[i + 1] == 0x69 && base[i + 2] == 0x74 && base[i + 3] == 0x68
                            && base[i + 4] == 0x75 && base[i + 5] == 0x62 && base[i + 6] == 0x5F
                            && base[i + 7] == 0x70 && base[i + 8] == 0x61 && base[i + 9] == 0x74
                            && base[i + 10] == 0x5F {
                            f.hasSecretPrefix = true
                        }
                    case 0x78: // 'x' -> xox[baprs]-
                        if !f.hasSecretPrefix && i + 4 < n
                            && base[i + 1] == 0x6F && base[i + 2] == 0x78 && base[i + 4] == 0x2D {
                            let b3 = base[i + 3]
                            if b3 == 0x62 || b3 == 0x61 || b3 == 0x70 || b3 == 0x72 || b3 == 0x73 {
                                f.hasSecretPrefix = true
                            }
                        }
                    default:
                        break
                    }
                }
                i &+= 1
            } else if b >= 0xE2 && b <= 0xE9 {
                // U+2000..U+9FFF (General Punctuation, Symbols, Hiragana, Katakana, CJK Ideographs):
                // contains zero Unicode decimal digits (Nd).
                i &+= 3
            } else if b == 0xEF && i + 2 < n {
                let b1 = base[i + 1], b2 = base[i + 2]
                if b1 == 0xBC {
                    if b2 == 0x9A { // '：' (U+FF1A)
                        f.hasKeyValSep = true
                    } else if b2 >= 0x90 && b2 <= 0x99 { // fullwidth digits '０'-'９'
                        f.maybeNonASCIIDigit = true
                    }
                }
                i &+= 3
            } else if b == 0xC2 || b == 0xC3 {
                // Latin-1 Supplement (U+0080..U+00FF): contains zero Unicode decimal digits (Nd).
                i &+= 2
            } else if b >= 0xEA && b <= 0xED {
                // U+A000..U+DFFF: Hangul syllables (U+AC00..U+D7AF) have zero decimal digits.
                if b == 0xEB || b == 0xEC || (b == 0xEA && i + 1 < n && base[i + 1] >= 0xB0)
                    || (b == 0xED && i + 1 < n && base[i + 1] <= 0x9E) {
                    i &+= 3
                } else {
                    f.maybeNonASCIIDigit = true
                    i &+= 3
                }
            } else {
                // Other non-ASCII UTF-8 sequence — conservatively allow digit rules.
                f.maybeNonASCIIDigit = true
                if b < 0xE0 { i &+= 2 }
                else if b < 0xF0 { i &+= 3 }
                else { i &+= 4 }
            }
        }

        // Only scan for key-value secret keywords when a separator (':', '=', '：') is present.
        if f.hasKeyValSep {
            f.hasKeyValKeyword = containsKeyValKeyword(base: base, count: n)
        }
        return f
    }

    private static func containsKeyValKeyword(base: UnsafePointer<UInt8>, count n: Int) -> Bool {
        // Matches case-insensitive "pass", "secret", "token", or "key" (covers all rule 15 branches).
        var i = 0
        while i + 2 < n {
            let b = asciiLower(base[i])
            if b == 0x6B { // 'k' -> "key"
                if asciiLower(base[i + 1]) == 0x65 && asciiLower(base[i + 2]) == 0x79 {
                    return true
                }
            } else if b == 0x70 && i + 3 < n { // 'p' -> "pass"
                if asciiLower(base[i + 1]) == 0x61
                    && asciiLower(base[i + 2]) == 0x73
                    && asciiLower(base[i + 3]) == 0x73 {
                    return true
                }
            } else if b == 0x73 && i + 5 < n { // 's' -> "secret"
                if asciiLower(base[i + 1]) == 0x65
                    && asciiLower(base[i + 2]) == 0x63
                    && asciiLower(base[i + 3]) == 0x72
                    && asciiLower(base[i + 4]) == 0x65
                    && asciiLower(base[i + 5]) == 0x74 {
                    return true
                }
            } else if b == 0x74 && i + 4 < n { // 't' -> "token"
                if asciiLower(base[i + 1]) == 0x6F
                    && asciiLower(base[i + 2]) == 0x6B
                    && asciiLower(base[i + 3]) == 0x65
                    && asciiLower(base[i + 4]) == 0x6E {
                    return true
                }
            }
            i &+= 1
        }
        return false
    }

    private struct Rule: Sendable {
        let kind: SensitiveDataKind
        let regex: NSRegularExpression
        let isValid: @Sendable (Substring) -> Bool

        init(
            _ kind: SensitiveDataKind,
            _ pattern: String,
            options: NSRegularExpression.Options = [],
            isValid: @escaping @Sendable (Substring) -> Bool = { _ in true }
        ) {
            self.kind = kind
            // Patterns are literals below, each covered by a test.
            self.regex = try! NSRegularExpression(pattern: pattern, options: options)
            self.isValid = isValid
        }
    }

    private static let octet = #"(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)"#

    private static let rules: [Rule] = [
        // "icon@2x.png" is a file name, not an address.
        Rule(.email, #"[A-Za-z0-9._%+\-]+@(?!\dx\.)[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}"#),

        // International: "+" and 8-15 digits, but not a signed decimal such as "+1.23456789".
        Rule(.phone, #"(?<![\w+])\+(?!\d+\.\d+(?![\d.]))[1-9](?:[\s.\-()]{0,2}\d){7,14}(?!\d)"#),
        // North America: (415) 555-0132, 415-555-0132, 1 415 555 0132.
        Rule(.phone, #"(?<![\w.+\-])(?:1[ .\-])?(?:\([2-9]\d{2}\) ?|[2-9]\d{2}[ .\-])[2-9]\d{2}[ .\-]\d{4}(?![\w]|[.\-]\d)"#),
        // Trunk prefix: 010-12345678, 020 7946 0958, 03-1234-5678.
        Rule(.phone, #"(?<![\w.+\-])(?<!\d{4} )0\d{1,4}(?:-\d{7,8}|[ \-]\d{3,4}[ \-]\d{3,4})(?![\w]|[.\-]\d| \d{4}\b)"#),
        // China mobile in groups: 138 1234 5678.
        Rule(.phone, #"(?<![\w.+\-])1[3-9]\d[ \-]\d{4}[ \-]\d{4}(?![\w]|[.\-]\d| \d{4}\b)"#),

        Rule(.ssn, #"\b\d{3}-\d{2}-\d{4}\b"#),

        // The lookaheads let a card be found right after or before other digits. Separate
        // rules keep a trailing security code from spoiling the checksum.
        Rule(.creditCard, #"(?<!\d)(?=(\d{4}([ \-])\d{4}\2\d{4}\2\d{4})(?!\d))"#, isValid: isCardNumber),
        Rule(.creditCard, #"(?<!\d)(?=(\d{4}([ \-])\d{4}\2\d{4}\2\d{4}\2\d{1,3})(?!\d))"#, isValid: isCardNumber),
        Rule(.creditCard, #"(?<!\d)(?=(\d{4}([ \-])\d{6}\2\d{4,5})(?!\d))"#, isValid: isCardNumber),
        Rule(.creditCard, #"(?<!\d)\d{13,19}(?!\d)"#, isValid: isCardNumber),

        // Four-part versions ("v1.2.3.4", "version 1.2.3.4") look the same as addresses.
        Rule(
            .ipv4,
            #"(?<![\w.])(?<!\b(?:version|ver|build|release)[.: ]{1,2})(?:\#(octet)\.){3}\#(octet)(?!\w|\.\d)"#,
            options: .caseInsensitive
        ),

        Rule(.awsKey, #"\b(?:AKIA|ABIA|ACCA|ASIA)[0-9A-Z]{16}\b"#),
        // Needs a digit or some length, so "bearer of bad news" is left alone.
        Rule(
            .bearerToken,
            #"\bBearer\s+(?=[A-Za-z0-9\-._~+/]*\d|[A-Za-z0-9\-._~+/]{20})[A-Za-z0-9\-._~+/]+=*"#,
            options: .caseInsensitive
        ),
        Rule(.jwt, #"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#),
        Rule(.apiSecret, #"\b(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z\-_]{35})"#),
        // key=value, key: "value", "key": "value". Only the value is captured.
        Rule(
            .apiSecret,
            #"(?:password|passwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key)["'”’]?\s*(?:[:=]=|=>|[:=：])\s*(?:["“”]([^"“”]+)["“”]|['‘’]([^'‘’]+)['‘’]|["'`“”‘’]?([^\s,;'"`“”‘’]+))"#,
            options: .caseInsensitive
        ),
    ]

    /// Luhn checksum plus a plausible first digit, which rules out timestamps
    /// ("1700000000000") and compact dates ("20240115123045").
    private static func isCardNumber(_ text: Substring) -> Bool {
        // Fast zero-allocation UTF-8 path for ASCII card numbers (99.99% of inputs).
        var count = 0
        var firstDigit = -1
        var secondDigit = -1
        var luhnSumEven = 0 // sum assuming total digit count is even (rightmost digit at index count-1)
        var luhnSumOdd = 0  // sum assuming total digit count is odd
        var hasNonASCII = false

        for byte in text.utf8 {
            if byte >= 0x30 && byte <= 0x39 {
                let d = Int(byte &- 0x30)
                if count == 0 { firstDigit = d }
                else if count == 1 { secondDigit = d }
                let doubled = d &* 2
                let adjusted = doubled > 9 ? doubled &- 9 : doubled
                if (count & 1) == 0 {
                    luhnSumEven &+= adjusted
                    luhnSumOdd &+= d
                } else {
                    luhnSumEven &+= d
                    luhnSumOdd &+= adjusted
                }
                count &+= 1
            } else if byte >= 0x80 {
                hasNonASCII = true
                break
            }
        }

        if hasNonASCII {
            let digits = text.compactMap(\.wholeNumberValue)
            guard (13...19).contains(digits.count),
                  (3...6).contains(digits[0]) || (digits[0] == 2 && (2...7).contains(digits[1])) else {
                return false
            }
            return passesLuhn(digits)
        }

        guard (13...19).contains(count),
              (3...6).contains(firstDigit) || (firstDigit == 2 && (2...7).contains(secondDigit)) else {
            return false
        }
        let sum = (count & 1) == 0 ? luhnSumEven : luhnSumOdd
        return sum % 10 == 0
    }

    static func passesLuhn(_ digits: [Int]) -> Bool {
        var sum = 0
        var shouldDouble = false
        for digit in digits.reversed() {
            if shouldDouble {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
            shouldDouble.toggle()
        }
        return sum % 10 == 0
    }

    // MARK: - Images

    /// Cached immutable CoreText system UI font attributes for `estimatedBox` layout.
    /// `CTFont` and `CFDictionary` are immutable and thread-safe across queues.
    private nonisolated(unsafe) static let estimatedBoxCFAttributes: CFDictionary? = {
        guard let font = CTFontCreateUIFontForLanguage(.system, 12, nil) else { return nil }
        let dict: [CFString: Any] = [kCTFontAttributeName: font]
        return dict as CFDictionary
    }()

    /// Precomputed advance widths for ASCII code points 0..<128 in the 12pt system UI font.
    /// Avoids creating CoreText `CTLine` objects for pure-ASCII lines (emails, IPs, keys, etc.).
    private static let asciiAdvanceWidths: [CGFloat] = {
        var widths = [CGFloat](repeating: 0, count: 128)
        guard let font = CTFontCreateUIFontForLanguage(.system, 12, nil) else { return widths }
        var chars = (0..<128).map { UniChar($0) }
        var glyphs = [CGGlyph](repeating: 0, count: 128)
        var advances = [CGSize](repeating: .zero, count: 128)
        CTFontGetGlyphsForCharacters(font, &chars, &glyphs, 128)
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyphs, &advances, 128)
        for i in 0..<128 {
            widths[i] = advances[i].width
        }
        return widths
    }()

    /// Recognizes text in `image` and returns a box around each sensitive substring.
    public static func detectRegions(
        in image: CGImage,
        languages: [String]? = nil,
        level: RecognitionLevel = .accurate
    ) async throws -> [SensitiveRegion] {
        let imageSize = CGSize(width: image.width, height: image.height)
        return try await TextRecognizer.withFastFallback(
            level: level,
            allowsFastFallback: TextRecognizer.fastReadsPreferredLanguages
        ) { level in
            // Language correction would "fix" keys and addresses into words.
            try await TextRecognizer.performRequest(
                image: image, languages: languages, level: level, usesLanguageCorrection: false
            ) { observations in
                detectRegions(from: observations, imageSize: imageSize)
            }
        }
    }

    /// Extracts exact-box sensitive regions directly from live `VNRecognizedTextObservation`s
    /// using `VNRecognizedText.boundingBox(for:)` (falling back to glyph-width estimation only
    /// if Vision does not return a substring box). Enables zero-extra-Vision-pass redaction
    /// from a single unified `VNImageRequestHandler` run.
    public static func detectRegions(
        from observations: [VNRecognizedTextObservation],
        imageSize: CGSize
    ) -> [SensitiveRegion] {
        var result: [SensitiveRegion] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let matches = detectMatches(in: candidate.string)
            guard !matches.isEmpty else { continue }
            let lineBox = TextRecognizer.pixelRect(fromVision: observation.boundingBox, imageSize: imageSize)
            var cachedLayout: LineLayout?
            for match in matches {
                let exactBox = (try? candidate.boundingBox(for: match.range)).map {
                    TextRecognizer.pixelRect(fromVision: $0.boundingBox, imageSize: imageSize)
                }
                let box: CGRect
                if let exactBox {
                    box = exactBox
                } else {
                    let layout = cachedLayout ?? makeLineLayout(for: candidate.string)
                    cachedLayout = layout
                    box = estimatedBox(for: match.range, in: candidate.string, lineBox: lineBox, layout: layout)
                }
                result.append(region(for: match, box: box, imageSize: imageSize))
            }
        }
        return mergeDuplicates(result)
    }

    /// Same as `detectRegions(in:)` for text that was already recognized. The position
    /// of each match within its line is estimated.
    public static func detectRegions(from textRegions: [TextRegion], imageSize: CGSize) -> [SensitiveRegion] {
        var result: [SensitiveRegion] = []
        for line in textRegions {
            let matches = detectMatches(in: line.text)
            guard !matches.isEmpty else { continue }
            let layout = makeLineLayout(for: line.text)
            for match in matches {
                result.append(
                    region(
                        for: match,
                        box: estimatedBox(for: match.range, in: line.text, lineBox: line.boundingBox, layout: layout),
                        imageSize: imageSize
                    )
                )
            }
        }
        return mergeDuplicates(result)
    }

    /// Adds a margin so glyph edges stay covered, on whole pixels within the image.
    private static func region(for match: SensitiveMatch, box: CGRect, imageSize: CGSize) -> SensitiveRegion {
        let padded = box.insetBy(dx: -4, dy: -2).integral
            .intersection(CGRect(origin: .zero, size: imageSize))
        return SensitiveRegion(kind: match.kind, matchedText: match.matchedText, boundingBox: padded)
    }

    private enum LineLayout {
        /// Prefix sums of ASCII glyph advances (`prefixWidths[k]` = advance width of first `k` bytes).
        case ascii(prefixWidths: [CGFloat])
        /// CoreText line layout for strings containing non-ASCII characters (CJK, diacritics, emoji).
        case coreText(utf16Length: CGFloat, ctLine: CTLine, totalWidth: CGFloat)
    }

    private static func makeLineLayout(for text: String) -> LineLayout {
        let advances = asciiAdvanceWidths
        var isASCII = true
        for b in text.utf8 where b >= 0x80 {
            isASCII = false
            break
        }
        if isASCII {
            let count = text.utf8.count
            var prefix = [CGFloat](repeating: 0, count: count + 1)
            var sum: CGFloat = 0
            var idx = 0
            for b in text.utf8 {
                sum += advances[Int(b)]
                idx &+= 1
                prefix[idx] = sum
            }
            return .ascii(prefixWidths: prefix)
        }
        let utf16Count = text.utf16.count
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, estimatedBoxCFAttributes)!
        let line = CTLineCreateWithAttributedString(attrStr)
        let width = CTLineGetOffsetForStringIndex(line, utf16Count, nil)
        return .coreText(utf16Length: CGFloat(utf16Count), ctLine: line, totalWidth: width)
    }

    /// The part of `lineBox` holding `range`. Covers both the position by character count
    /// (right for monospaced text) and by typical glyph widths (right for proportional
    /// and mixed-width text), because the font is unknown and showing too much is worse.
    static func estimatedBox(for range: Range<String.Index>, in text: String, lineBox: CGRect) -> CGRect {
        guard !text.isEmpty else { return lineBox }
        return estimatedBox(for: range, in: text, lineBox: lineBox, layout: makeLineLayout(for: text))
    }

    private static func estimatedBox(
        for range: Range<String.Index>,
        in text: String,
        lineBox: CGRect,
        layout: LineLayout
    ) -> CGRect {
        switch layout {
        case .ascii(let prefixWidths):
            let length = prefixWidths.count - 1
            guard length > 0 else { return lineBox }
            let lower = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
            let upper = text.utf8.distance(from: text.startIndex, to: range.upperBound)
            let invLen = 1.0 / CGFloat(length)
            var start = CGFloat(lower) * invLen
            var end = CGFloat(upper) * invLen
            let totalWidth = prefixWidths[length]
            if totalWidth > 0 {
                start = min(start, prefixWidths[lower] / totalWidth)
                end = max(end, prefixWidths[upper] / totalWidth)
            }
            return CGRect(
                x: lineBox.minX + start * lineBox.width,
                y: lineBox.minY,
                width: (end - start) * lineBox.width,
                height: lineBox.height
            )
        case .coreText(let utf16Length, let ctLine, let totalWidth):
            guard utf16Length > 0 else { return lineBox }
            let utf16 = NSRange(range, in: text)
            var start = CGFloat(utf16.lowerBound) / utf16Length
            var end = CGFloat(utf16.upperBound) / utf16Length
            if totalWidth > 0 {
                start = min(start, CTLineGetOffsetForStringIndex(ctLine, utf16.lowerBound, nil) / totalWidth)
                end = max(end, CTLineGetOffsetForStringIndex(ctLine, utf16.upperBound, nil) / totalWidth)
            }
            return CGRect(
                x: lineBox.minX + start * lineBox.width,
                y: lineBox.minY,
                width: (end - start) * lineBox.width,
                height: lineBox.height
            )
        }
    }

    /// Joins boxes that cover nearly the same area. Neighbors that only touch stay separate.
    static func mergeDuplicates(_ regions: [SensitiveRegion]) -> [SensitiveRegion] {
        guard regions.count > 1 else {
            return regions.filter { !$0.boundingBox.isEmpty }
        }

        // For small inputs, direct linear scan has zero hashing overhead.
        if regions.count <= 32 {
            var merged: [SensitiveRegion] = []
            merged.reserveCapacity(regions.count)
            for region in regions where !region.boundingBox.isEmpty {
                let box = region.boundingBox
                let boxArea = box.width * box.height
                let duplicate = merged.firstIndex {
                    let existing = $0.boundingBox
                    let overlap = existing.intersection(box)
                    guard !overlap.isNull else { return false }
                    let smaller = min(existing.width * existing.height, boxArea)
                    return overlap.width * overlap.height >= smaller * 0.8
                }
                if let duplicate {
                    let existing = merged[duplicate]
                    merged[duplicate] = SensitiveRegion(
                        kind: existing.kind,
                        matchedText: existing.matchedText,
                        boundingBox: existing.boundingBox.union(box)
                    )
                } else {
                    merged.append(region)
                }
            }
            return merged
        }

        // Spatial hash grid for O(N) duplicate merging while preserving exact firstIndex semantics.
        let cellW: CGFloat = 128
        let cellH: CGFloat = 64
        let maxCellsPerBox = 16

        @inline(__always)
        func cellKey(_ cx: Int32, _ cy: Int32) -> Int64 {
            (Int64(cx) << 32) | Int64(UInt32(bitPattern: cy))
        }

        @inline(__always)
        func cellBounds(for rect: CGRect) -> (minX: Int32, maxX: Int32, minY: Int32, maxY: Int32) {
            let minX = Int32(clamping: Int64(floor(rect.minX / cellW)))
            let maxX = Int32(clamping: Int64(floor(rect.maxX / cellW)))
            let minY = Int32(clamping: Int64(floor(rect.minY / cellH)))
            let maxY = Int32(clamping: Int64(floor(rect.maxY / cellH)))
            return (minX, maxX, minY, maxY)
        }

        var merged: [SensitiveRegion] = []
        merged.reserveCapacity(regions.count)
        var grid: [Int64: [Int]] = [:]
        grid.reserveCapacity(regions.count)
        var oversized: [Int] = []
        var isOversized: [Bool] = []
        isOversized.reserveCapacity(regions.count)

        func registerIndex(_ idx: Int, box: CGRect) {
            let bounds = cellBounds(for: box)
            let spanX = Int64(bounds.maxX) - Int64(bounds.minX) + 1
            let spanY = Int64(bounds.maxY) - Int64(bounds.minY) + 1
            if spanX * spanY > Int64(maxCellsPerBox) {
                if !isOversized[idx] {
                    isOversized[idx] = true
                    oversized.append(idx)
                }
                return
            }
            var cy = bounds.minY
            while cy <= bounds.maxY {
                var cx = bounds.minX
                while cx <= bounds.maxX {
                    let key = cellKey(cx, cy)
                    if grid[key]?.last != idx {
                        grid[key, default: []].append(idx)
                    }
                    cx &+= 1
                }
                cy &+= 1
            }
        }

        for region in regions where !region.boundingBox.isEmpty {
            let box = region.boundingBox
            let boxArea = box.width * box.height
            let bounds = cellBounds(for: box)
            let spanX = Int64(bounds.maxX) - Int64(bounds.minX) + 1
            let spanY = Int64(bounds.maxY) - Int64(bounds.minY) + 1

            var bestDuplicate = Int.max

            if spanX * spanY > Int64(maxCellsPerBox) {
                // Rare oversized box: scan existing merged boxes directly.
                for idx in merged.indices {
                    let existing = merged[idx].boundingBox
                    let overlap = existing.intersection(box)
                    if !overlap.isNull {
                        let smaller = min(existing.width * existing.height, boxArea)
                        if overlap.width * overlap.height >= smaller * 0.8 {
                            bestDuplicate = idx
                            break
                        }
                    }
                }
            } else {
                for idx in oversized where idx < bestDuplicate {
                    let existing = merged[idx].boundingBox
                    let overlap = existing.intersection(box)
                    if !overlap.isNull {
                        let smaller = min(existing.width * existing.height, boxArea)
                        if overlap.width * overlap.height >= smaller * 0.8 {
                            bestDuplicate = idx
                            break
                        }
                    }
                }
                var cy = bounds.minY
                while cy <= bounds.maxY {
                    var cx = bounds.minX
                    while cx <= bounds.maxX {
                        if let bucket = grid[cellKey(cx, cy)] {
                            for idx in bucket {
                                if idx >= bestDuplicate { continue }
                                let existing = merged[idx].boundingBox
                                let overlap = existing.intersection(box)
                                if !overlap.isNull {
                                    let smaller = min(existing.width * existing.height, boxArea)
                                    if overlap.width * overlap.height >= smaller * 0.8 {
                                        bestDuplicate = idx
                                    }
                                }
                            }
                        }
                        cx &+= 1
                    }
                    cy &+= 1
                }
            }

            if bestDuplicate < Int.max {
                let existing = merged[bestDuplicate]
                let updatedBox = existing.boundingBox.union(box)
                merged[bestDuplicate] = SensitiveRegion(
                    kind: existing.kind,
                    matchedText: existing.matchedText,
                    boundingBox: updatedBox
                )
                if updatedBox != existing.boundingBox {
                    registerIndex(bestDuplicate, box: updatedBox)
                }
            } else {
                let newIdx = merged.count
                merged.append(region)
                isOversized.append(false)
                registerIndex(newIdx, box: box)
            }
        }
        return merged
    }
}
