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
    /// Maximum supported hours component (`999_999:59:59,999`).
    /// Guarantees millisecond conversion fits cleanly in exact IEEE-754 `Double` and 64-bit `Int`
    /// so parsing, serialization, and formatting can never overflow.
    public static let maxSupportedHours: Int = 999_999
    private static let maxSupportedSeconds: TimeInterval = Double(maxSupportedHours) * 3600.0 + 3599.999
    private static let maxSupportedMilliseconds: Int = maxSupportedHours * 3_600_000 + 3_599_999

    @inline(__always)
    private static func clampedMilliseconds(from seconds: TimeInterval) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        if seconds >= maxSupportedSeconds { return maxSupportedMilliseconds }
        let scaled = (seconds * 1000.0).rounded()
        guard scaled.isFinite, scaled > 0 else { return 0 }
        return scaled >= Double(maxSupportedMilliseconds) ? maxSupportedMilliseconds : Int(scaled)
    }

    // MARK: - Timestamp Formatting & Parsing

    /// Formats a non-negative timestamp in seconds as canonical SRT `HH:MM:SS,mmm`.
    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(16)
        appendTimestamp(seconds, to: &out)
        return String(decoding: out, as: UTF8.self)
    }

    @inline(__always)
    private static func appendInt(_ value: Int, to out: inout [UInt8]) {
        if value < 10 {
            out.append(0x30 &+ UInt8(value))
            return
        }
        let start = out.count
        var v = value
        while v > 0 {
            out.append(0x30 &+ UInt8(v % 10))
            v /= 10
        }
        out[start...].reverse()
    }

    @inline(__always)
    private static func appendTwoDigits(_ value: Int, to out: inout [UInt8]) {
        out.append(0x30 &+ UInt8(value / 10))
        out.append(0x30 &+ UInt8(value % 10))
    }

    @inline(__always)
    private static func appendTimestamp(_ seconds: TimeInterval, to out: inout [UInt8]) {
        let totalMilliseconds = clampedMilliseconds(from: seconds)
        let ms = totalMilliseconds % 1000
        let totalSeconds = totalMilliseconds / 1000
        let secs = totalSeconds % 60
        let totalMinutes = totalSeconds / 60
        let mins = totalMinutes % 60
        let hours = totalMinutes / 60

        if hours < 100 { appendTwoDigits(hours, to: &out) } else { appendInt(hours, to: &out) }
        out.append(0x3A) // ':'
        appendTwoDigits(mins, to: &out)
        out.append(0x3A) // ':'
        appendTwoDigits(secs, to: &out)
        out.append(0x2C) // ','
        out.append(0x30 &+ UInt8(ms / 100))
        appendTwoDigits(ms % 100, to: &out)
    }

    /// Parses an SRT timestamp (`HH:MM:SS,mmm` or `HH:MM:SS.mmm`) into seconds.
    /// Returns `nil` if the token is malformed or has out-of-range minutes/seconds.
    public static func parseTimestamp(_ raw: String) -> TimeInterval? {
        parseTimestamp(raw[...])
    }

    private static func parseTimestamp(_ slice: Substring) -> TimeInterval? {
        let utf8 = slice.utf8
        let scalars = slice.unicodeScalars
        var idx = utf8.startIndex
        let end = utf8.endIndex

        while idx < end {
            let b = utf8[idx]
            if b < 0x80 {
                guard isASCIIWhitespace(b) else { break }
                idx = utf8.index(after: idx)
            } else if scalars[idx].properties.isWhitespace {
                idx = scalars.index(after: idx)
            } else {
                break
            }
        }
        guard idx < end else { return nil }

        func readDigits(maxDigits: Int? = nil, maxValue: Int) -> (value: Int, count: Int)? {
            var value = 0
            var count = 0
            while idx < end {
                let b = utf8[idx]
                guard b >= 0x30 && b <= 0x39 else { break }
                count &+= 1
                if let maxDigits, count > maxDigits { return nil }
                let (m, mo) = value.multipliedReportingOverflow(by: 10)
                let (a, ao) = m.addingReportingOverflow(Int(b &- 0x30))
                if mo || ao || a > maxValue { return nil }
                value = a
                idx = utf8.index(after: idx)
            }
            return count > 0 ? (value, count) : nil
        }

        guard let (hours, _) = readDigits(maxValue: maxSupportedHours),
              idx < end, utf8[idx] == 0x3A else { return nil } // ':'
        idx = utf8.index(after: idx)

        guard let (minutes, _) = readDigits(maxValue: 59),
              idx < end, utf8[idx] == 0x3A else { return nil } // ':'
        idx = utf8.index(after: idx)

        guard let (seconds, _) = readDigits(maxValue: 59),
              idx < end, (utf8[idx] == 0x2C || utf8[idx] == 0x2E) else { return nil } // ',' or '.'
        idx = utf8.index(after: idx)

        guard let (rawMS, msDigits) = readDigits(maxDigits: 3, maxValue: 999) else { return nil }
        let ms = msDigits == 1 ? rawMS * 100 : (msDigits == 2 ? rawMS * 10 : rawMS)

        // Remaining bytes (if any) must begin with whitespace (e.g. positioning tags "X1:100").
        if idx < end {
            let b = utf8[idx]
            if b < 0x80 ? !isASCIIWhitespace(b) : !scalars[idx].properties.isWhitespace {
                return nil
            }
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

        let nl: [UInt8] = options.lineEnding.isEmpty ? [0x0A] : Array(options.lineEnding.utf8)
        let isLF = nl.count == 1 && nl[0] == 0x0A
        let arrow: [UInt8] = [0x20, 0x2D, 0x2D, 0x3E, 0x20] // " --> "

        let isSorted = (1..<cues.count).allSatisfy { cues[$0].startTime >= cues[$0 - 1].startTime }
        let orderedIndices: [Int]? = isSorted ? nil : (0..<cues.count).sorted { lhs, rhs in
            cues[lhs].startTime != cues[rhs].startTime ? cues[lhs].startTime < cues[rhs].startTime : lhs < rhs
        }

        var out: [UInt8] = []
        out.reserveCapacity(cues.count * 96 + 8)
        if options.includeBOM { out.append(contentsOf: [0xEF, 0xBB, 0xBF]) }

        var sequenceIndex = 1
        var hasWrittenBlock = false

        for pos in 0..<cues.count {
            let cue = cues[orderedIndices?[pos] ?? pos]
            let primary = trimmedSlice(cue.primaryText[...], horizontalOnly: false)
            let secondary = options.mode == .primaryOnly
                ? Substring()
                : cue.secondaryText.map { trimmedSlice($0[...], horizontalOnly: false) } ?? Substring()

            let writePrimary: Bool
            let writeSecondary: Bool
            switch options.mode {
            case .primaryOnly:
                guard !primary.isEmpty else { continue }
                (writePrimary, writeSecondary) = (true, false)
            case .secondaryOnly:
                if !secondary.isEmpty { (writePrimary, writeSecondary) = (false, true) }
                else if !primary.isEmpty { (writePrimary, writeSecondary) = (true, false) }
                else { continue }
            case .bilingualStacked:
                guard !primary.isEmpty || !secondary.isEmpty else { continue }
                (writePrimary, writeSecondary) = (!primary.isEmpty, !secondary.isEmpty)
            }

            if hasWrittenBlock { out.append(contentsOf: nl) }
            hasWrittenBlock = true

            appendInt(sequenceIndex, to: &out)
            out.append(contentsOf: nl)
            appendTimestamp(cue.startTime, to: &out)
            out.append(contentsOf: arrow)
            appendTimestamp(max(cue.startTime, cue.endTime), to: &out)
            out.append(contentsOf: nl)

            if writePrimary {
                appendNormalizedLines(primary, newlineBytes: nl, isLF: isLF, to: &out)
                out.append(contentsOf: nl)
            }
            if writeSecondary {
                appendNormalizedLines(secondary, newlineBytes: nl, isLF: isLF, to: &out)
                out.append(contentsOf: nl)
            }
            sequenceIndex &+= 1
        }

        return String(decoding: out, as: UTF8.self)
    }

    private static func appendNormalizedLines(
        _ slice: Substring,
        newlineBytes: [UInt8],
        isLF: Bool,
        to out: inout [UInt8]
    ) {
        let utf8 = slice.utf8
        if isLF && !utf8.contains(0x0D) {
            out.append(contentsOf: utf8)
            return
        }
        var chunkStart = utf8.startIndex
        var idx = chunkStart
        let end = utf8.endIndex
        while idx < end {
            let b = utf8[idx]
            if b == 0x0A || b == 0x0D {
                if idx > chunkStart { out.append(contentsOf: utf8[chunkStart..<idx]) }
                out.append(contentsOf: newlineBytes)
                idx = utf8.index(after: idx)
                if b == 0x0D, idx < end, utf8[idx] == 0x0A {
                    idx = utf8.index(after: idx)
                }
                chunkStart = idx
            } else {
                idx = utf8.index(after: idx)
            }
        }
        if chunkStart < end { out.append(contentsOf: utf8[chunkStart..<end]) }
    }

    // MARK: - Parsing

    /// Parses an SRT string into `[SubtitleCue]`. Malformed blocks are skipped cleanly.
    public static func parse(
        _ content: String,
        options: SRTImportOptions = .default
    ) -> [SubtitleCue] {
        guard !content.isEmpty else { return [] }

        let utf8 = content.utf8
        var pos = utf8.startIndex
        let end = utf8.endIndex
        if content.unicodeScalars.first == "\u{FEFF}" {
            pos = content.unicodeScalars.index(after: pos)
        }

        var cues: [SubtitleCue] = []
        cues.reserveCapacity(max(8, utf8.count / 128))
        var blockLines: [Substring] = []
        blockLines.reserveCapacity(8)

        func flushBlock() {
            defer { blockLines.removeAll(keepingCapacity: true) }
            guard blockLines.count >= 2 else { return }

            var timingIdx = -1
            var arrowStart: String.Index = content.startIndex
            var arrowEnd: String.Index = content.startIndex
            for idx in 0..<min(blockLines.count, 2) {
                if let range = findArrow(in: blockLines[idx]) {
                    timingIdx = idx
                    arrowStart = range.lowerBound
                    arrowEnd = range.upperBound
                    break
                }
            }
            guard timingIdx >= 0 else { return }
            if timingIdx == 1 && !isSequenceNumber(blockLines[0]) { return }

            let timingLine = blockLines[timingIdx]
            guard let startTime = parseTimestamp(timingLine[..<arrowStart]),
                  let endTime = parseTimestamp(timingLine[arrowEnd...]),
                  endTime >= startTime else {
                return
            }

            let textStart = timingIdx + 1
            guard textStart < blockLines.count else { return }
            if blockLines.count - textStart == 1 {
                let single = trimmedSlice(blockLines[textStart], horizontalOnly: true)
                if !single.isEmpty {
                    cues.append(SubtitleCue(startTime: startTime, endTime: endTime, primaryText: String(single), secondaryText: nil))
                }
                return
            }

            let textLines = blockLines[textStart...].map { trimmedSlice($0, horizontalOnly: true) }.filter { !$0.isEmpty }
            guard let first = textLines.first else { return }
            if options.parseBilingualLines {
                let secondary = textLines.count > 1 ? textLines.dropFirst().joined(separator: "\n") : nil
                cues.append(SubtitleCue(startTime: startTime, endTime: endTime, primaryText: String(first), secondaryText: secondary))
            } else {
                cues.append(SubtitleCue(startTime: startTime, endTime: endTime, primaryText: textLines.joined(separator: "\n"), secondaryText: nil))
            }
        }

        while pos < end {
            let lineStart = pos
            var lineEnd = end
            var scan = pos
            while scan < end {
                let b = utf8[scan]
                if b == 0x0A {
                    lineEnd = scan
                    pos = utf8.index(after: scan)
                    break
                } else if b == 0x0D {
                    lineEnd = scan
                    let next = utf8.index(after: scan)
                    pos = (next < end && utf8[next] == 0x0A) ? utf8.index(after: next) : next
                    break
                }
                scan = utf8.index(after: scan)
            }
            if scan == end { pos = end }

            let line = content[lineStart..<lineEnd]
            if trimmedSlice(line, horizontalOnly: true).isEmpty {
                if !blockLines.isEmpty { flushBlock() }
            } else {
                blockLines.append(line)
            }
        }
        if !blockLines.isEmpty { flushBlock() }

        return cues
    }

    // MARK: - UTF-8 Slice Helpers

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    @inline(__always)
    private static func isHorizontalWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace
            && scalar.value != 0x0085
            && scalar.value != 0x2028
            && scalar.value != 0x2029
    }

    private static func trimmedSlice(_ slice: Substring, horizontalOnly: Bool) -> Substring {
        let utf8 = slice.utf8
        let scalars = slice.unicodeScalars
        var start = utf8.startIndex
        var end = utf8.endIndex

        while start < end {
            let b = utf8[start]
            if b < 0x80 {
                let isWS = horizontalOnly ? (b == 0x20 || b == 0x09) : isASCIIWhitespace(b)
                guard isWS else { break }
                start = utf8.index(after: start)
            } else {
                let s = scalars[start]
                guard (horizontalOnly ? isHorizontalWhitespace(s) : s.properties.isWhitespace) else { break }
                start = scalars.index(after: start)
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b < 0x80 {
                let isWS = horizontalOnly ? (b == 0x20 || b == 0x09) : isASCIIWhitespace(b)
                guard isWS else { break }
                end = prev
            } else {
                let sIdx = scalars.index(before: end)
                let s = scalars[sIdx]
                guard (horizontalOnly ? isHorizontalWhitespace(s) : s.properties.isWhitespace) else { break }
                end = sIdx
            }
        }
        return slice[start..<end]
    }

    @inline(__always)
    private static func findArrow(in line: Substring) -> Range<String.Index>? {
        let utf8 = line.utf8
        var i = utf8.startIndex
        let end = utf8.endIndex
        while i < end {
            if utf8[i] == 0x2D { // '-'
                let i1 = utf8.index(after: i)
                if i1 < end, utf8[i1] == 0x2D {
                    let i2 = utf8.index(after: i1)
                    if i2 < end, utf8[i2] == 0x3E { // '>'
                        return i..<utf8.index(after: i2)
                    }
                }
            }
            i = utf8.index(after: i)
        }
        return nil
    }

    private static func isSequenceNumber(_ line: Substring) -> Bool {
        var trimmed = trimmedSlice(line, horizontalOnly: true)
        while trimmed.unicodeScalars.first == "\u{FEFF}" {
            trimmed = trimmedSlice(trimmed[trimmed.unicodeScalars.index(after: trimmed.unicodeScalars.startIndex)...], horizontalOnly: true)
        }
        let utf8 = trimmed.utf8
        var idx = utf8.startIndex
        let end = utf8.endIndex
        guard idx < end else { return false }
        if utf8[idx] == 0x2B || utf8[idx] == 0x2D { idx = utf8.index(after: idx) }
        guard idx < end else { return false }
        while idx < end {
            let b = utf8[idx]
            guard b >= 0x30 && b <= 0x39 else { return false }
            idx = utf8.index(after: idx)
        }
        return true
    }
}
