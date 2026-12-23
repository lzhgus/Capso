// Packages/SpeechKit/Sources/SpeechKit/SRTCodec.swift

import EditorKit
import Foundation

/// Output text layout when serializing subtitles to SubRip (`.srt`) format.
public enum SRTExportMode: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    /// Export only `SubtitleCue.primaryText`.
    case primaryOnly
    /// Export `primaryText` on the first line followed by `secondaryText` when non-empty.
    case bilingualStacked
    /// Export `secondaryText`, falling back to `primaryText` when `secondaryText` is absent or empty.
    case secondaryOnly
}

/// Configuration for serializing `[SubtitleCue]` to `.srt`.
public struct SRTExportOptions: Sendable, Equatable {
    public var mode: SRTExportMode
    public var lineEnding: String
    public var includeBOM: Bool

    public init(
        mode: SRTExportMode = .primaryOnly,
        lineEnding: String = "\n",
        includeBOM: Bool = false
    ) {
        self.mode = mode
        self.lineEnding = lineEnding
        self.includeBOM = includeBOM
    }

    public static let `default` = SRTExportOptions()
}

/// Configuration for parsing `.srt` content into `[SubtitleCue]`.
public struct SRTImportOptions: Sendable, Equatable {
    /// When `true`, a cue block containing multiple lines splits the first line into
    /// `primaryText` and subsequent lines into `secondaryText`.
    /// When `false`, all text lines are joined into `primaryText` and `secondaryText` is `nil`.
    public var parseBilingualLines: Bool

    public init(parseBilingualLines: Bool = false) {
        self.parseBilingualLines = parseBilingualLines
    }

    public static let `default` = SRTImportOptions()
}

/// SubRip (`.srt`) subtitle parser and serializer supporting single-language and
/// bilingual stacked cues, UTF-8 BOM, `\r\n` / `\n` line endings, and resilient parsing.
public enum SRTCodec: Sendable {
    private static let utf8BOMBytes: [UInt8] = [0xEF, 0xBB, 0xBF]

    /// Maximum supported hours component (`999_999:59:59,999`).
    /// Guarantees millisecond conversion fits cleanly in exact IEEE-754 `Double` and 64-bit `Int`
    /// so parsing, serialization, and formatting can never overflow.
    public static let maxSupportedHours: Int = 999_999
    private static let maxSupportedSeconds: TimeInterval = Double(maxSupportedHours) * 3600.0 + 3599.999
    private static let maxSupportedMilliseconds: Int = maxSupportedHours * 3_600_000 + 3_599_999

    @inline(__always)
    private static func clampedMilliseconds(from seconds: TimeInterval) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        if seconds >= maxSupportedSeconds {
            return maxSupportedMilliseconds
        }
        let scaled = (seconds * 1000.0).rounded()
        guard scaled.isFinite, scaled > 0 else { return 0 }
        if scaled >= Double(maxSupportedMilliseconds) {
            return maxSupportedMilliseconds
        }
        return Int(scaled)
    }

    // MARK: - Timestamp Formatting & Parsing

    /// Formats a non-negative timestamp in seconds as canonical SRT `HH:MM:SS,mmm`.
    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let totalMilliseconds = clampedMilliseconds(from: seconds)
        let milliseconds = totalMilliseconds % 1000
        let totalSeconds = totalMilliseconds / 1000
        let secs = totalSeconds % 60
        let totalMinutes = totalSeconds / 60
        let mins = totalMinutes % 60
        let hours = totalMinutes / 60

        if hours < 100 {
            return String(unsafeUninitializedCapacity: 12) { buf in
                buf[0] = 0x30 &+ UInt8(hours / 10)
                buf[1] = 0x30 &+ UInt8(hours % 10)
                buf[2] = 0x3A // ':'
                buf[3] = 0x30 &+ UInt8(mins / 10)
                buf[4] = 0x30 &+ UInt8(mins % 10)
                buf[5] = 0x3A // ':'
                buf[6] = 0x30 &+ UInt8(secs / 10)
                buf[7] = 0x30 &+ UInt8(secs % 10)
                buf[8] = 0x2C // ','
                buf[9] = 0x30 &+ UInt8(milliseconds / 100)
                buf[10] = 0x30 &+ UInt8((milliseconds / 10) % 10)
                buf[11] = 0x30 &+ UInt8(milliseconds % 10)
                return 12
            }
        }
        var out: [UInt8] = []
        out.reserveCapacity(16)
        appendTimestamp(seconds, to: &out)
        return String(decoding: out, as: UTF8.self)
    }

    @inline(__always)
    private static func appendUnsignedInt(_ value: Int, to out: inout [UInt8]) {
        if value < 10 {
            out.append(0x30 &+ UInt8(value))
            return
        }
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var v = value
        var count = 0
        withUnsafeMutableBytes(of: &digits) { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            while v > 0 {
                ptr[count] = 0x30 &+ UInt8(v % 10)
                v /= 10
                count &+= 1
            }
            var i = count &- 1
            while i >= 0 {
                out.append(ptr[i])
                i &-= 1
            }
        }
    }

    @inline(__always)
    private static func appendTimestamp(_ seconds: TimeInterval, to out: inout [UInt8]) {
        let totalMilliseconds = clampedMilliseconds(from: seconds)
        let milliseconds = totalMilliseconds % 1000
        let totalSeconds = totalMilliseconds / 1000
        let secs = totalSeconds % 60
        let totalMinutes = totalSeconds / 60
        let mins = totalMinutes % 60
        let hours = totalMinutes / 60

        if hours < 100 {
            out.append(0x30 &+ UInt8(hours / 10))
            out.append(0x30 &+ UInt8(hours % 10))
        } else {
            appendUnsignedInt(hours, to: &out)
        }
        out.append(0x3A)
        out.append(0x30 &+ UInt8(mins / 10))
        out.append(0x30 &+ UInt8(mins % 10))
        out.append(0x3A)
        out.append(0x30 &+ UInt8(secs / 10))
        out.append(0x30 &+ UInt8(secs % 10))
        out.append(0x2C)
        out.append(0x30 &+ UInt8(milliseconds / 100))
        out.append(0x30 &+ UInt8((milliseconds / 10) % 10))
        out.append(0x30 &+ UInt8(milliseconds % 10))
    }

    /// Parses an SRT timestamp (`HH:MM:SS,mmm` or `HH:MM:SS.mmm`) into seconds.
    /// Returns `nil` if the token is malformed or has out-of-range minutes/seconds.
    public static func parseTimestamp(_ raw: String) -> TimeInterval? {
        if let parsed: TimeInterval? = raw.utf8.withContiguousStorageIfAvailable({ buf in
            guard let base = buf.baseAddress else { return nil }
            return parseTimestampUTF8(base: base, start: 0, end: buf.count)
        }) {
            return parsed
        }
        var copy = raw
        return copy.withUTF8 { buf in
            guard let base = buf.baseAddress else { return nil }
            return parseTimestampUTF8(base: base, start: 0, end: buf.count)
        }
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    /// Returns the UTF-8 byte length (1...4) of a Unicode whitespace scalar at `base[index..<end]`,
    /// or `0` if not whitespace. When `horizontalOnly` is `true`, excludes line-breaking scalars.
    @inline(__always)
    private static func leadingWhitespaceByteLength(
        base: UnsafePointer<UInt8>,
        index: Int,
        end: Int,
        horizontalOnly: Bool
    ) -> Int {
        guard index < end else { return 0 }
        let b0 = base[index]
        if b0 < 0x80 {
            if horizontalOnly {
                return (b0 == 0x20 || b0 == 0x09) ? 1 : 0
            }
            return isASCIIWhitespace(b0) ? 1 : 0
        }

        let len: Int
        let codePoint: UInt32
        if (b0 & 0xE0) == 0xC0 {
            guard index + 2 <= end else { return 0 }
            let b1 = base[index &+ 1]
            guard (b1 & 0xC0) == 0x80 else { return 0 }
            len = 2
            codePoint = (UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)
            if codePoint < 0x80 { return 0 }
        } else if (b0 & 0xF0) == 0xE0 {
            guard index + 3 <= end else { return 0 }
            let b1 = base[index &+ 1]
            let b2 = base[index &+ 2]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return 0 }
            len = 3
            codePoint = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
            if codePoint < 0x800 { return 0 }
        } else if (b0 & 0xF8) == 0xF0 {
            guard index + 4 <= end else { return 0 }
            let b1 = base[index &+ 1]
            let b2 = base[index &+ 2]
            let b3 = base[index &+ 3]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return 0 }
            len = 4
            codePoint = (UInt32(b0 & 0x07) << 18)
                | (UInt32(b1 & 0x3F) << 12)
                | (UInt32(b2 & 0x3F) << 6)
                | UInt32(b3 & 0x3F)
            if codePoint < 0x10000 { return 0 }
        } else {
            return 0
        }

        guard let scalar = Unicode.Scalar(codePoint), scalar.properties.isWhitespace else {
            return 0
        }
        if horizontalOnly && (codePoint == 0x0085 || codePoint == 0x2028 || codePoint == 0x2029) {
            return 0
        }
        return len
    }

    @inline(__always)
    private static func trailingWhitespaceByteLength(
        base: UnsafePointer<UInt8>,
        start: Int,
        end: Int,
        horizontalOnly: Bool
    ) -> Int {
        guard end > start else { return 0 }
        let last = base[end &- 1]
        if last < 0x80 {
            if horizontalOnly {
                return (last == 0x20 || last == 0x09) ? 1 : 0
            }
            return isASCIIWhitespace(last) ? 1 : 0
        }
        var lead = end &- 1
        var steps = 0
        while lead > start && (base[lead] & 0xC0) == 0x80 && steps < 3 {
            lead &-= 1
            steps &+= 1
        }
        let len = leadingWhitespaceByteLength(
            base: base,
            index: lead,
            end: end,
            horizontalOnly: horizontalOnly
        )
        return (lead + len == end) ? len : 0
    }

    private static func parseTimestampUTF8(
        base: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> TimeInterval? {
        var i = start
        while i < end {
            let wsLen = leadingWhitespaceByteLength(base: base, index: i, end: end, horizontalOnly: false)
            if wsLen == 0 { break }
            i &+= wsLen
        }
        guard i < end else { return nil }

        // Parse hours (1+ ASCII digits, bounded to maxSupportedHours so millisecond conversion cannot overflow).
        let hStart = i
        var hours = 0
        while i < end {
            let b = base[i]
            guard b >= 0x30 && b <= 0x39 else { break }
            let (m, mo) = hours.multipliedReportingOverflow(by: 10)
            let (a, ao) = m.addingReportingOverflow(Int(b &- 0x30))
            if mo || ao || a > maxSupportedHours { return nil }
            hours = a
            i &+= 1
        }
        guard i > hStart, i < end, base[i] == 0x3A else { return nil } // ':'
        i &+= 1

        // Parse minutes (1+ ASCII digits, 0..<60).
        let mStart = i
        var minutes = 0
        while i < end {
            let b = base[i]
            guard b >= 0x30 && b <= 0x39 else { break }
            minutes = minutes &* 10 &+ Int(b &- 0x30)
            if minutes >= 60 { return nil }
            i &+= 1
        }
        guard i > mStart, i < end, base[i] == 0x3A else { return nil } // ':'
        i &+= 1

        // Parse seconds (1+ ASCII digits, 0..<60).
        let sStart = i
        var seconds = 0
        while i < end {
            let b = base[i]
            guard b >= 0x30 && b <= 0x39 else { break }
            seconds = seconds &* 10 &+ Int(b &- 0x30)
            if seconds >= 60 { return nil }
            i &+= 1
        }
        guard i > sStart, i < end, (base[i] == 0x2C || base[i] == 0x2E) else { return nil } // ',' or '.'
        i &+= 1

        // Parse milliseconds (1..3 ASCII digits, right-padded with zeros to 3 digits).
        let msStart = i
        var ms = 0
        while i < end {
            let b = base[i]
            guard b >= 0x30 && b <= 0x39 else { break }
            ms = ms &* 10 &+ Int(b &- 0x30)
            i &+= 1
            if i - msStart > 3 { return nil }
        }
        let msDigits = i - msStart
        guard msDigits >= 1 else { return nil }
        if msDigits == 1 { ms &*= 100 }
        else if msDigits == 2 { ms &*= 10 }

        // Remaining bytes (if any) must begin with whitespace (e.g. cue positioning settings "X1:100").
        if i < end && leadingWhitespaceByteLength(base: base, index: i, end: end, horizontalOnly: false) == 0 {
            return nil
        }

        let total = Double(hours) * 3600.0 + Double(minutes * 60 + seconds) + Double(ms) / 1000.0
        guard total.isFinite, total <= maxSupportedSeconds else { return nil }
        return total
    }

    // MARK: - Serialization

    /// Serializes cues into an SRT string. Cues are ordered by `startTime` (preserving original order on ties).
    public static func serialize(
        _ cues: [SubtitleCue],
        options: SRTExportOptions = .default
    ) -> String {
        guard !cues.isEmpty else {
            return options.includeBOM ? "\u{FEFF}" : ""
        }

        let newlineBytes: [UInt8] = options.lineEnding.isEmpty ? [0x0A] : Array(options.lineEnding.utf8)

        // O(N) check to avoid sorting when cues are already ordered by startTime.
        var isSorted = true
        for i in 1..<cues.count {
            if cues[i].startTime < cues[i - 1].startTime {
                isSorted = false
                break
            }
        }

        let orderedIndices: [Int]?
        if isSorted {
            orderedIndices = nil
        } else {
            var indices = Array(0..<cues.count)
            indices.sort { lhs, rhs in
                let lt = cues[lhs].startTime
                let rt = cues[rhs].startTime
                if lt != rt { return lt < rt }
                return lhs < rhs
            }
            orderedIndices = indices
        }

        var out: [UInt8] = []
        out.reserveCapacity(cues.count * 96 + 8)
        if options.includeBOM {
            out.append(contentsOf: utf8BOMBytes)
        }

        let arrowBytes: [UInt8] = [0x20, 0x2D, 0x2D, 0x3E, 0x20] // " --> "
        var sequenceIndex = 1
        var hasWrittenBlock = false
        let mode = options.mode

        for pos in 0..<cues.count {
            let cue = cues[orderedIndices?[pos] ?? pos]
            let primaryRange = trimmedUTF8Range(of: cue.primaryText)
            let secondaryRange: Range<String.Index>?
            if mode == .primaryOnly {
                secondaryRange = nil
            } else if let sec = cue.secondaryText {
                secondaryRange = trimmedUTF8Range(of: sec)
            } else {
                secondaryRange = nil
            }

            let hasPrimary = primaryRange != nil
            let hasSecondary = secondaryRange != nil

            let writePrimary: Bool
            let writeSecondary: Bool
            switch mode {
            case .primaryOnly:
                guard hasPrimary else { continue }
                writePrimary = true
                writeSecondary = false
            case .secondaryOnly:
                if hasSecondary {
                    writePrimary = false
                    writeSecondary = true
                } else if hasPrimary {
                    writePrimary = true
                    writeSecondary = false
                } else {
                    continue
                }
            case .bilingualStacked:
                guard hasPrimary || hasSecondary else { continue }
                writePrimary = hasPrimary
                writeSecondary = hasSecondary
            }

            if hasWrittenBlock {
                out.append(contentsOf: newlineBytes)
            }
            hasWrittenBlock = true

            appendUnsignedInt(sequenceIndex, to: &out)
            out.append(contentsOf: newlineBytes)
            appendTimestamp(cue.startTime, to: &out)
            out.append(contentsOf: arrowBytes)
            appendTimestamp(max(cue.startTime, cue.endTime), to: &out)
            out.append(contentsOf: newlineBytes)

            if writePrimary, let range = primaryRange {
                appendNormalizedLines(cue.primaryText[range], newlineBytes: newlineBytes, to: &out)
                out.append(contentsOf: newlineBytes)
            }
            if writeSecondary, let sec = cue.secondaryText, let range = secondaryRange {
                appendNormalizedLines(sec[range], newlineBytes: newlineBytes, to: &out)
                out.append(contentsOf: newlineBytes)
            }

            sequenceIndex &+= 1
        }

        return String(decoding: out, as: UTF8.self)
    }

    private static func trimmedUTF8Range(of text: String) -> Range<String.Index>? {
        guard !text.isEmpty else { return nil }
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex

        while start < end {
            let b = utf8[start]
            if isASCIIWhitespace(b) {
                start = utf8.index(after: start)
            } else if b < 0x80 {
                break
            } else if text.unicodeScalars[start].properties.isWhitespace {
                start = text.unicodeScalars.index(after: start)
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if isASCIIWhitespace(b) {
                end = prev
            } else if b < 0x80 {
                break
            } else {
                let sIdx = text.unicodeScalars.index(before: end)
                if text.unicodeScalars[sIdx].properties.isWhitespace {
                    end = sIdx
                } else {
                    break
                }
            }
        }
        return start < end ? start..<end : nil
    }

    private static func appendNormalizedLines(
        _ slice: Substring,
        newlineBytes: [UInt8],
        to out: inout [UInt8]
    ) {
        let writeBody: (UnsafeBufferPointer<UInt8>) -> Void = { buf in
            guard let base = buf.baseAddress else { return }
            let n = buf.count
            // Fast path: if newlineBytes is "\n" and there is no '\r', copy whole slice in one memcpy!
            if newlineBytes.count == 1 && newlineBytes[0] == 0x0A && memchr(base, 0x0D, n) == nil {
                out.append(contentsOf: buf)
                return
            }
            var chunkStart = 0
            var i = 0
            while i < n {
                let b = base[i]
                if b == 0x0A {
                    if i > chunkStart {
                        out.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: chunkStart), count: i - chunkStart))
                    }
                    out.append(contentsOf: newlineBytes)
                    i &+= 1
                    chunkStart = i
                } else if b == 0x0D {
                    if i > chunkStart {
                        out.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: chunkStart), count: i - chunkStart))
                    }
                    out.append(contentsOf: newlineBytes)
                    if i + 1 < n && base[i + 1] == 0x0A {
                        i &+= 2
                    } else {
                        i &+= 1
                    }
                    chunkStart = i
                } else {
                    i &+= 1
                }
            }
            if n > chunkStart {
                out.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: chunkStart), count: n - chunkStart))
            }
        }
        if slice.utf8.withContiguousStorageIfAvailable(writeBody) == nil {
            var copy = String(slice)
            copy.withUTF8(writeBody)
        }
    }

    // MARK: - Parsing

    /// Parses an SRT string into `[SubtitleCue]`. Malformed blocks are skipped cleanly.
    public static func parse(
        _ content: String,
        options: SRTImportOptions = .default
    ) -> [SubtitleCue] {
        guard !content.isEmpty else { return [] }
        if let cues = content.utf8.withContiguousStorageIfAvailable({ parseUTF8($0, options: options) }) {
            return cues
        }
        var copy = content
        return copy.withUTF8 { parseUTF8($0, options: options) }
    }

    private static func parseUTF8(
        _ buf: UnsafeBufferPointer<UInt8>,
        options: SRTImportOptions
    ) -> [SubtitleCue] {
        guard let base = buf.baseAddress else { return [] }
        let total = buf.count
        var pos = 0

        // Strip leading UTF-8 BOM if present.
        if total >= 3 && base[0] == 0xEF && base[1] == 0xBB && base[2] == 0xBF {
            pos = 3
        }

        var cues: [SubtitleCue] = []
        cues.reserveCapacity(max(8, total / 128))
        var blockLines: [(start: Int, end: Int)] = []
        blockLines.reserveCapacity(8)
        var textAccum: [UInt8] = []
        textAccum.reserveCapacity(256)

        @inline(__always)
        func trimHorizontal(_ start: Int, _ end: Int) -> (Int, Int) {
            var s = start
            var e = end
            while s < e {
                let wsLen = leadingWhitespaceByteLength(base: base, index: s, end: e, horizontalOnly: true)
                if wsLen == 0 { break }
                s &+= wsLen
            }
            while e > s {
                let wsLen = trailingWhitespaceByteLength(base: base, start: s, end: e, horizontalOnly: true)
                if wsLen == 0 { break }
                e &-= wsLen
            }
            return (s, e)
        }

        @inline(__always)
        func findArrow(in start: Int, end: Int) -> Int? {
            let limit = end - 2
            var i = start
            while i < limit {
                if base[i] == 0x2D && base[i &+ 1] == 0x2D && base[i &+ 2] == 0x3E {
                    return i
                }
                i &+= 1
            }
            return nil
        }

        @inline(__always)
        func isSequenceNumber(start: Int, end: Int) -> Bool {
            var s = start
            var e = end
            // Skip any inline UTF-8 BOM or leading/trailing horizontal whitespace.
            while s < e {
                let wsLen = leadingWhitespaceByteLength(base: base, index: s, end: e, horizontalOnly: true)
                if wsLen > 0 {
                    s &+= wsLen
                } else if s + 2 < e && base[s] == 0xEF && base[s &+ 1] == 0xBB && base[s &+ 2] == 0xBF {
                    s &+= 3
                } else {
                    break
                }
            }
            while e > s {
                let wsLen = trailingWhitespaceByteLength(base: base, start: s, end: e, horizontalOnly: true)
                if wsLen == 0 { break }
                e &-= wsLen
            }
            guard s < e else { return false }
            if base[s] == 0x2D || base[s] == 0x2B { s &+= 1 }
            guard s < e else { return false }
            var i = s
            while i < e {
                let b = base[i]
                guard b >= 0x30 && b <= 0x39 else { return false }
                i &+= 1
            }
            return true
        }

        func flushBlock() {
            let lineCount = blockLines.count
            guard lineCount >= 2 else {
                blockLines.removeAll(keepingCapacity: true)
                return
            }

            // Locate the timing line at index 0 or 1.
            var timingIdx = -1
            var arrowPos = -1
            let maxCheck = min(lineCount, 2)
            for idx in 0..<maxCheck {
                let line = blockLines[idx]
                if let pos = findArrow(in: line.start, end: line.end) {
                    timingIdx = idx
                    arrowPos = pos
                    break
                }
            }
            guard timingIdx >= 0 else {
                blockLines.removeAll(keepingCapacity: true)
                return
            }

            if timingIdx == 1 {
                let seqLine = blockLines[0]
                guard isSequenceNumber(start: seqLine.start, end: seqLine.end) else {
                    blockLines.removeAll(keepingCapacity: true)
                    return
                }
            }

            let timingLine = blockLines[timingIdx]
            guard let startTime = parseTimestampUTF8(base: base, start: timingLine.start, end: arrowPos),
                  let endTime = parseTimestampUTF8(base: base, start: arrowPos + 3, end: timingLine.end),
                  endTime >= startTime else {
                blockLines.removeAll(keepingCapacity: true)
                return
            }

            let textStartIdx = timingIdx + 1
            guard textStartIdx < lineCount else {
                blockLines.removeAll(keepingCapacity: true)
                return
            }

            let textLineCount = lineCount - textStartIdx
            if textLineCount == 1 {
                let (s, e) = trimHorizontal(blockLines[textStartIdx].start, blockLines[textStartIdx].end)
                if s < e {
                    let primary = String(decoding: UnsafeBufferPointer(start: base.advanced(by: s), count: e - s), as: UTF8.self)
                    cues.append(SubtitleCue(startTime: startTime, endTime: endTime, primaryText: primary, secondaryText: nil))
                }
            } else if options.parseBilingualLines {
                var primary: String?
                textAccum.removeAll(keepingCapacity: true)
                for idx in textStartIdx..<lineCount {
                    let (s, e) = trimHorizontal(blockLines[idx].start, blockLines[idx].end)
                    guard s < e else { continue }
                    if primary == nil {
                        primary = String(decoding: UnsafeBufferPointer(start: base.advanced(by: s), count: e - s), as: UTF8.self)
                    } else {
                        if !textAccum.isEmpty { textAccum.append(0x0A) }
                        textAccum.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: s), count: e - s))
                    }
                }
                if let primary {
                    let secondary = textAccum.isEmpty ? nil : String(decoding: textAccum, as: UTF8.self)
                    cues.append(SubtitleCue(startTime: startTime, endTime: endTime, primaryText: primary, secondaryText: secondary))
                }
            } else {
                textAccum.removeAll(keepingCapacity: true)
                for idx in textStartIdx..<lineCount {
                    let (s, e) = trimHorizontal(blockLines[idx].start, blockLines[idx].end)
                    guard s < e else { continue }
                    if !textAccum.isEmpty { textAccum.append(0x0A) }
                    textAccum.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: s), count: e - s))
                }
                if !textAccum.isEmpty {
                    let primary = String(decoding: textAccum, as: UTF8.self)
                    cues.append(SubtitleCue(startTime: startTime, endTime: endTime, primaryText: primary, secondaryText: nil))
                }
            }

            blockLines.removeAll(keepingCapacity: true)
        }

        // Single-pass line scan using SIMD memchr for '\n' while handling '\r\n' and lone '\r'.
        while pos < total {
            let lineStart = pos
            let lineEnd: Int
            let remaining = total - pos
            if let nlPtr = memchr(base.advanced(by: pos), 0x0A, remaining) {
                let nlPos = base.distance(to: nlPtr.assumingMemoryBound(to: UInt8.self))
                // Check for a lone '\r' before this '\n'.
                if let crPtr = memchr(base.advanced(by: pos), 0x0D, nlPos - pos) {
                    let crPos = base.distance(to: crPtr.assumingMemoryBound(to: UInt8.self))
                    lineEnd = crPos
                    pos = (crPos + 1 == nlPos) ? (nlPos + 1) : (crPos + 1)
                } else {
                    lineEnd = nlPos
                    pos = nlPos + 1
                }
            } else if let crPtr = memchr(base.advanced(by: pos), 0x0D, remaining) {
                let crPos = base.distance(to: crPtr.assumingMemoryBound(to: UInt8.self))
                lineEnd = crPos
                pos = crPos + 1
            } else {
                lineEnd = total
                pos = total
            }

            let (ts, te) = trimHorizontal(lineStart, lineEnd)
            if ts == te {
                if !blockLines.isEmpty {
                    flushBlock()
                }
            } else {
                blockLines.append((lineStart, lineEnd))
            }
        }

        if !blockLines.isEmpty {
            flushBlock()
        }

        return cues
    }
}
