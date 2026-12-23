import Foundation

public enum TranslationTextBlock: Equatable, Sendable {
    case paragraph(String)
    case bulletList([String])
    case numberedList([NumberedTranslationItem])
}

public struct NumberedTranslationItem: Equatable, Sendable {
    public let number: Int
    public let text: String

    public init(number: Int, text: String) {
        self.number = number
        self.text = text
    }
}

public enum TranslationTextBlockParser {
    public static func parse(_ text: String) -> [TranslationTextBlock] {
        guard !text.isEmpty else { return [] }
        if let blocks = text.utf8.withContiguousStorageIfAvailable({ parseUTF8($0) }) {
            return blocks
        }
        var copy = text
        return copy.withUTF8 { parseUTF8($0) }
    }

    private static func parseUTF8(_ buf: UnsafeBufferPointer<UInt8>) -> [TranslationTextBlock] {
        guard let base = buf.baseAddress else { return [] }
        let total = buf.count

        var blocks: [TranslationTextBlock] = []
        blocks.reserveCapacity(max(8, total / 128))
        var bullets: [String] = []
        var numbers: [NumberedTranslationItem] = []
        var paragraphBytes: [UInt8] = []
        var hasParagraph = false

        @inline(__always)
        func flushBullets() {
            guard !bullets.isEmpty else { return }
            blocks.append(.bulletList(bullets))
            bullets.removeAll(keepingCapacity: true)
        }
        @inline(__always)
        func flushNumbers() {
            guard !numbers.isEmpty else { return }
            blocks.append(.numberedList(numbers))
            numbers.removeAll(keepingCapacity: true)
        }
        @inline(__always)
        func flushParagraph() {
            guard hasParagraph else { return }
            blocks.append(.paragraph(String(decoding: paragraphBytes, as: UTF8.self)))
            paragraphBytes.removeAll(keepingCapacity: true)
            hasParagraph = false
        }
        @inline(__always)
        func flushAll() {
            flushBullets()
            flushNumbers()
            flushParagraph()
        }

        // Fast check for whether the text contains only standard LF/CR newlines (no Unicode LS/PS/NEL/VT/FF).
        var pos = 0
        while pos <= total {
            let lineStart = pos
            let lineEnd: Int
            var nextPos = total
            var foundNewline = false

            // Jump to next '\n' via SIMD memchr, then scan only if CR or rare Unicode newline could appear before it.
            let remaining = total - pos
            let scanLimit: Int
            if remaining > 0, let nlPtr = memchr(base.advanced(by: pos), 0x0A, remaining) {
                scanLimit = base.distance(to: nlPtr.assumingMemoryBound(to: UInt8.self))
            } else {
                scanLimit = total
            }

            // Check for CR, VT, FF, NEL (C2 85), or LS/PS (E2 80 A8/A9) in [pos..<scanLimit].
            var cur = pos
            var earlyNewlineEnd = -1
            while cur < scanLimit {
                let b = base[cur]
                if b == 0x0D {
                    earlyNewlineEnd = cur
                    nextPos = (cur + 1 == scanLimit && scanLimit < total) ? (scanLimit + 1) : (cur + 1)
                    foundNewline = true
                    break
                } else if b == 0x0B || b == 0x0C {
                    earlyNewlineEnd = cur
                    nextPos = cur + 1
                    foundNewline = true
                    break
                } else if b == 0xC2 && cur + 1 < scanLimit && base[cur &+ 1] == 0x85 {
                    earlyNewlineEnd = cur
                    nextPos = cur + 2
                    foundNewline = true
                    break
                } else if b == 0xE2 && cur + 2 < scanLimit && base[cur &+ 1] == 0x80
                            && (base[cur &+ 2] == 0xA8 || base[cur &+ 2] == 0xA9) {
                    earlyNewlineEnd = cur
                    nextPos = cur + 3
                    foundNewline = true
                    break
                }
                cur &+= 1
            }

            if foundNewline {
                lineEnd = earlyNewlineEnd
            } else if scanLimit < total {
                lineEnd = scanLimit
                nextPos = scanLimit + 1
                foundNewline = true
            } else {
                lineEnd = total
            }

            // Trim horizontal whitespace on [lineStart..<lineEnd].
            var s = lineStart
            var e = lineEnd
            while s < e {
                let b = base[s]
                if b == 0x20 || b == 0x09 {
                    s &+= 1
                } else if b < 0x80 {
                    break
                } else if let skip = horizontalUnicodeWhitespaceLength(base: base, at: s, end: e) {
                    s &+= skip
                } else {
                    break
                }
            }
            while e > s {
                let b = base[e &- 1]
                if b == 0x20 || b == 0x09 {
                    e &-= 1
                } else if b < 0x80 {
                    break
                } else if let skip = trailingHorizontalUnicodeWhitespaceLength(base: base, start: s, end: e) {
                    e &-= skip
                } else {
                    break
                }
            }

            if s == e {
                flushAll()
            } else {
                let firstByte = base[s]
                if let bulletStart = matchBulletPrefixUTF8(base: base, firstByte: firstByte, start: s, end: e) {
                    flushNumbers()
                    flushParagraph()
                    bullets.append(String(decoding: UnsafeBufferPointer(start: base.advanced(by: bulletStart), count: e - bulletStart), as: UTF8.self))
                } else if let (num, contentStart) = matchNumberPrefixUTF8(base: base, firstByte: firstByte, start: s, end: e) {
                    flushBullets()
                    flushParagraph()
                    numbers.append(NumberedTranslationItem(
                        number: num ?? (numbers.count + 1),
                        text: String(decoding: UnsafeBufferPointer(start: base.advanced(by: contentStart), count: e - contentStart), as: UTF8.self)
                    ))
                } else {
                    flushBullets()
                    flushNumbers()
                    if hasParagraph {
                        paragraphBytes.append(0x0A)
                    } else {
                        hasParagraph = true
                    }
                    paragraphBytes.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: s), count: e - s))
                }
            }

            if !foundNewline {
                break
            }
            pos = nextPos
        }

        flushAll()
        return blocks
    }

    @inline(__always)
    private static func horizontalUnicodeWhitespaceLength(
        base: UnsafePointer<UInt8>,
        at i: Int,
        end: Int
    ) -> Int? {
        let b0 = base[i]
        if b0 == 0xC2 && i + 1 < end && base[i &+ 1] == 0xA0 { return 2 } // U+00A0
        if b0 == 0xE1 && i + 2 < end && base[i &+ 1] == 0x9A && base[i &+ 2] == 0x80 { return 3 } // U+1680
        if b0 == 0xE2 && i + 2 < end {
            let b1 = base[i &+ 1], b2 = base[i &+ 2]
            if b1 == 0x80 && ((b2 >= 0x80 && b2 <= 0x8A) || b2 == 0xAF) { return 3 } // U+2000..200A, U+202F
            if b1 == 0x81 && b2 == 0x9F { return 3 } // U+205F
        }
        if b0 == 0xE3 && i + 2 < end && base[i &+ 1] == 0x80 && base[i &+ 2] == 0x80 { return 3 } // U+3000
        return nil
    }

    @inline(__always)
    private static func trailingHorizontalUnicodeWhitespaceLength(
        base: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> Int? {
        if end - start >= 2 && base[end &- 2] == 0xC2 && base[end &- 1] == 0xA0 { return 2 }
        if end - start >= 3 {
            if let len = horizontalUnicodeWhitespaceLength(base: base, at: end &- 3, end: end), len == 3 {
                return 3
            }
        }
        return nil
    }

    @inline(__always)
    private static func skipWhitespaceUTF8(base: UnsafePointer<UInt8>, from start: Int, end: Int) -> Int {
        var cur = start
        while cur < end {
            let b = base[cur]
            if b == 0x20 || b == 0x09 {
                cur &+= 1
            } else if b < 0x80 {
                break
            } else if let skip = horizontalUnicodeWhitespaceLength(base: base, at: cur, end: end) {
                cur &+= skip
            } else {
                break
            }
        }
        return cur
    }

    @inline(__always)
    private static func matchBulletPrefixUTF8(
        base: UnsafePointer<UInt8>,
        firstByte: UInt8,
        start: Int,
        end: Int
    ) -> Int? {
        let afterMarker: Int
        if firstByte == 0x2D || firstByte == 0x2A { // '-' or '*'
            afterMarker = start &+ 1
        } else if firstByte == 0xE2 && start + 2 < end && base[start &+ 1] == 0x80 && base[start &+ 2] == 0xA2 {
            // '•' (U+2022)
            afterMarker = start &+ 3
        } else {
            return nil
        }
        return skipWhitespaceUTF8(base: base, from: afterMarker, end: end)
    }

    @inline(__always)
    private static func decodeNonASCIIUTF8Scalar(
        base: UnsafePointer<UInt8>,
        at i: Int,
        end: Int
    ) -> (Unicode.Scalar, Int)? {
        let b0 = base[i]
        if b0 >= 0xC2 && b0 <= 0xDF {
            guard i + 1 < end else { return nil }
            let b1 = base[i &+ 1]
            guard (b1 & 0xC0) == 0x80 else { return nil }
            let cp = (UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)
            guard cp >= 0x80, let scalar = Unicode.Scalar(cp) else { return nil }
            return (scalar, 2)
        } else if b0 >= 0xE0 && b0 <= 0xEF {
            guard i + 2 < end else { return nil }
            let b1 = base[i &+ 1], b2 = base[i &+ 2]
            guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 else { return nil }
            let cp = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
            guard cp >= 0x800, let scalar = Unicode.Scalar(cp) else { return nil }
            return (scalar, 3)
        } else if b0 >= 0xF0 && b0 <= 0xF4 {
            guard i + 3 < end else { return nil }
            let b1 = base[i &+ 1], b2 = base[i &+ 2], b3 = base[i &+ 3]
            guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80 else { return nil }
            let cp = (UInt32(b0 & 0x07) << 18) | (UInt32(b1 & 0x3F) << 12) | (UInt32(b2 & 0x3F) << 6) | UInt32(b3 & 0x3F)
            guard cp >= 0x10000, let scalar = Unicode.Scalar(cp) else { return nil }
            return (scalar, 4)
        }
        return nil
    }

    @inline(__always)
    private static func matchNumberPrefixUTF8(
        base: UnsafePointer<UInt8>,
        firstByte: UInt8,
        start: Int,
        end: Int
    ) -> (Int?, Int)? {
        guard (firstByte >= 0x30 && firstByte <= 0x39) || firstByte >= 0x80 else { return nil }
        var cur = start
        var value = 0
        var overflowed = false
        var hasNonASCIIDigit = false

        while cur < end {
            let b = base[cur]
            if b >= 0x30 && b <= 0x39 {
                if !overflowed && !hasNonASCIIDigit {
                    let (mul, mOv) = value.multipliedReportingOverflow(by: 10)
                    let (add, aOv) = mul.addingReportingOverflow(Int(b &- 0x30))
                    if mOv || aOv {
                        overflowed = true
                    } else {
                        value = add
                    }
                }
                cur &+= 1
            } else if b >= 0x80,
                      let (scalar, len) = decodeNonASCIIUTF8Scalar(base: base, at: cur, end: end),
                      scalar.properties.generalCategory == .decimalNumber {
                hasNonASCIIDigit = true
                cur &+= len
            } else {
                break
            }
        }
        guard cur > start && cur < end else { return nil }
        let sep = base[cur]
        let afterSep: Int
        if sep == 0x2E || sep == 0x29 { // '.' or ')'
            afterSep = cur &+ 1
        } else if sep == 0xE3 && cur + 2 < end && base[cur &+ 1] == 0x80 && base[cur &+ 2] == 0x81 {
            // '、' (U+3001)
            afterSep = cur &+ 3
        } else {
            return nil
        }
        let contentStart = skipWhitespaceUTF8(base: base, from: afterSep, end: end)
        return ((overflowed || hasNonASCIIDigit) ? nil : value, contentStart)
    }
}
