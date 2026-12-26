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
    public static func detectMatches(in text: String, kinds: Set<SensitiveDataKind>? = nil) -> [SensitiveMatch] {
        let fullRange = NSRange(text.startIndex..., in: text)
        var found: [(kind: SensitiveDataKind, range: Range<String.Index>)] = []
        // Filter before merging overlaps so an excluded kind cannot swallow a selected match.
        for rule in rules where kinds?.contains(rule.kind) ?? true {
            for result in rule.regex.matches(in: text, range: fullRange) {
                // A rule with capture groups redacts the group that matched, not the whole match.
                let groups = (1..<max(1, result.numberOfRanges)).map(result.range(at:))
                let nsRange = groups.first { $0.location != NSNotFound } ?? result.range
                guard let range = Range(nsRange, in: text), !range.isEmpty,
                      rule.isValid(text[range]) else { continue }
                found.append((rule.kind, range))
            }
        }
        found.sort {
            $0.range.lowerBound != $1.range.lowerBound
                ? $0.range.lowerBound < $1.range.lowerBound
                : $0.range.upperBound > $1.range.upperBound
        }

        var merged: [(kind: SensitiveDataKind, range: Range<String.Index>)] = []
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
        let digits = text.compactMap(\.wholeNumberValue)
        guard (13...19).contains(digits.count),
              (3...6).contains(digits[0]) || (digits[0] == 2 && (2...7).contains(digits[1])) else {
            return false
        }
        return passesLuhn(digits)
    }

    static func passesLuhn(_ digits: [Int]) -> Bool {
        let sum = digits.reversed().enumerated().reduce(0) { sum, item in
            guard item.offset % 2 == 1 else { return sum + item.element }
            let doubled = item.element * 2
            return sum + (doubled > 9 ? doubled - 9 : doubled)
        }
        return sum % 10 == 0
    }

    // MARK: - Images

    /// Recognizes text in `image` and returns a box around each sensitive substring.
    public static func detectRegions(
        in image: CGImage,
        languages: [String]? = nil,
        level: RecognitionLevel = .accurate
    ) async throws -> [SensitiveRegion] {
        let imageSize = CGSize(width: image.width, height: image.height)
        let regions = try await TextRecognizer.withFastFallback(
            level: level,
            allowsFastFallback: TextRecognizer.fastReadsPreferredLanguages
        ) { level in
            // Language correction would "fix" keys and addresses into words.
            try await TextRecognizer.performRequest(
                image: image, languages: languages, level: level, usesLanguageCorrection: false
            ) { lines in
                lines.flatMap { line -> [SensitiveRegion] in
                    guard let candidate = line.observation.topCandidates(1).first else { return [] }
                    let lineBox = line.box
                    return detectMatches(in: candidate.string).map { match in
                        let exactBox = (try? candidate.boundingBox(for: match.range)).map {
                            line.pixelRect($0.boundingBox)
                        }
                        return region(
                            for: match,
                            box: exactBox ?? estimatedBox(for: match.range, in: candidate.string, lineBox: lineBox),
                            imageSize: imageSize
                        )
                    }
                }
            }
        }
        return mergeDuplicates(regions)
    }

    /// Same as `detectRegions(in:)` for text that was already recognized. The position
    /// of each match within its line is estimated.
    public static func detectRegions(from textRegions: [TextRegion], imageSize: CGSize) -> [SensitiveRegion] {
        mergeDuplicates(textRegions.flatMap { line in
            detectMatches(in: line.text).map { match in
                region(
                    for: match,
                    box: estimatedBox(for: match.range, in: line.text, lineBox: line.boundingBox),
                    imageSize: imageSize
                )
            }
        })
    }

    /// Adds a margin so glyph edges stay covered, on whole pixels within the image.
    private static func region(for match: SensitiveMatch, box: CGRect, imageSize: CGSize) -> SensitiveRegion {
        let padded = box.insetBy(dx: -4, dy: -2).integral
            .intersection(CGRect(origin: .zero, size: imageSize))
        return SensitiveRegion(kind: match.kind, matchedText: match.matchedText, boundingBox: padded)
    }

    /// The part of `lineBox` holding `range`. Covers both the position by character count
    /// (right for monospaced text) and by typical glyph widths (right for proportional
    /// and mixed-width text), because the font is unknown and showing too much is worse.
    static func estimatedBox(for range: Range<String.Index>, in text: String, lineBox: CGRect) -> CGRect {
        let utf16 = NSRange(range, in: text)
        let length = CGFloat(text.utf16.count)
        guard length > 0 else { return lineBox }
        var start = CGFloat(utf16.lowerBound) / length
        var end = CGFloat(utf16.upperBound) / length

        let font = CTFontCreateUIFontForLanguage(.system, 12, nil)
        let attributes = font.map { [NSAttributedString.Key(kCTFontAttributeName as String): $0] }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let width = CTLineGetOffsetForStringIndex(line, text.utf16.count, nil)
        if width > 0 {
            start = min(start, CTLineGetOffsetForStringIndex(line, utf16.lowerBound, nil) / width)
            end = max(end, CTLineGetOffsetForStringIndex(line, utf16.upperBound, nil) / width)
        }
        return CGRect(
            x: lineBox.minX + start * lineBox.width,
            y: lineBox.minY,
            width: (end - start) * lineBox.width,
            height: lineBox.height
        )
    }

    /// Joins boxes that cover nearly the same area. Neighbors that only touch stay separate.
    static func mergeDuplicates(_ regions: [SensitiveRegion]) -> [SensitiveRegion] {
        var merged: [SensitiveRegion] = []
        for region in regions where !region.boundingBox.isEmpty {
            let box = region.boundingBox
            let duplicate = merged.firstIndex {
                let overlap = $0.boundingBox.intersection(box)
                let smaller = min($0.boundingBox.width * $0.boundingBox.height, box.width * box.height)
                return !overlap.isNull && overlap.width * overlap.height >= smaller * 0.8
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
}
