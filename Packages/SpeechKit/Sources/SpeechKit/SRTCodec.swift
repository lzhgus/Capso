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

/// Errors thrown during SRT file I/O or decoding.
public enum SRTCodecError: Error, Sendable, Equatable, LocalizedError {
    case invalidUTF8Data

    public var errorDescription: String? {
        switch self {
        case .invalidUTF8Data:
            return "The SRT file is not valid UTF-8 text."
        }
    }
}

/// SubRip (`.srt`) subtitle parser and serializer supporting single-language and
/// bilingual stacked cues, UTF-8 BOM, `\r\n` / `\n` line endings, and resilient parsing.
public enum SRTCodec: Sendable {
    private static let utf8BOMString = "\u{FEFF}"
    private static let utf8BOMBytes: [UInt8] = [0xEF, 0xBB, 0xBF]

    // MARK: - Timestamp Formatting & Parsing

    /// Formats a non-negative timestamp in seconds as canonical SRT `HH:MM:SS,mmm`.
    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let totalMilliseconds = Int((clamped * 1000.0).rounded())
        let milliseconds = totalMilliseconds % 1000
        let totalSeconds = totalMilliseconds / 1000
        let secs = totalSeconds % 60
        let totalMinutes = totalSeconds / 60
        let mins = totalMinutes % 60
        let hours = totalMinutes / 60
        return String(format: "%02d:%02d:%02d,%03d", hours, mins, secs, milliseconds)
    }

    /// Parses an SRT timestamp (`HH:MM:SS,mmm` or `HH:MM:SS.mmm`) into seconds.
    /// Returns `nil` if the token is malformed or has out-of-range minutes/seconds.
    public static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip any trailing cue settings (e.g., "00:00:01,000 X1:100").
        let token = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? trimmed

        let normalized = token.replacingOccurrences(of: ".", with: ",")
        let commaParts = normalized.split(separator: ",", omittingEmptySubsequences: false)
        guard commaParts.count == 2 else { return nil }

        let hmsParts = commaParts[0].split(separator: ":", omittingEmptySubsequences: false)
        guard hmsParts.count == 3 else { return nil }

        let msStr = String(commaParts[1])
        guard !msStr.isEmpty, msStr.count <= 3, msStr.allSatisfy(\.isASCII), msStr.allSatisfy(\.isNumber) else {
            return nil
        }

        // Right-pad 1- or 2-digit fractional seconds ("5" -> 500ms, "25" -> 250ms).
        let paddedMs = msStr.padding(toLength: 3, withPad: "0", startingAt: 0)

        guard
            let hours = Int(hmsParts[0]),
            let minutes = Int(hmsParts[1]),
            let seconds = Int(hmsParts[2]),
            let milliseconds = Int(paddedMs),
            hours >= 0,
            (0..<60).contains(minutes),
            (0..<60).contains(seconds),
            (0..<1000).contains(milliseconds)
        else {
            return nil
        }

        return Double(hours * 3600 + minutes * 60 + seconds) + Double(milliseconds) / 1000.0
    }

    // MARK: - Serialization

    /// Serializes cues into an SRT string. Cues are ordered by `startTime` (preserving original order on ties).
    public static func serialize(
        _ cues: [SubtitleCue],
        options: SRTExportOptions = .default
    ) -> String {
        let newline = options.lineEnding.isEmpty ? "\n" : options.lineEnding
        let ordered = cues.enumerated().sorted { lhs, rhs in
            if lhs.element.startTime != rhs.element.startTime {
                return lhs.element.startTime < rhs.element.startTime
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var blocks: [String] = []
        blocks.reserveCapacity(ordered.count)

        var sequenceIndex = 1
        for cue in ordered {
            let textLines = renderedLines(for: cue, mode: options.mode)
            guard !textLines.isEmpty else { continue }

            let start = formatTimestamp(cue.startTime)
            let end = formatTimestamp(max(cue.startTime, cue.endTime))
            let blockLines = [
                "\(sequenceIndex)",
                "\(start) --> \(end)",
            ] + textLines

            blocks.append(blockLines.joined(separator: newline))
            sequenceIndex += 1
        }

        let body = blocks.isEmpty ? "" : blocks.joined(separator: newline + newline) + newline
        return options.includeBOM ? utf8BOMString + body : body
    }

    /// Serializes cues into UTF-8 `Data` (with optional UTF-8 BOM).
    public static func serializeData(
        _ cues: [SubtitleCue],
        options: SRTExportOptions = .default
    ) -> Data {
        var stringOptions = options
        stringOptions.includeBOM = false
        let text = serialize(cues, options: stringOptions)
        var data = Data()
        if options.includeBOM {
            data.append(contentsOf: utf8BOMBytes)
        }
        data.append(Data(text.utf8))
        return data
    }

    /// Writes cues to an `.srt` file at `url`.
    public static func write(
        _ cues: [SubtitleCue],
        to url: URL,
        options: SRTExportOptions = .default
    ) throws {
        let data = serializeData(cues, options: options)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Parsing

    /// Parses an SRT string into `[SubtitleCue]`. Malformed blocks are skipped cleanly.
    public static func parse(
        _ content: String,
        options: SRTImportOptions = .default
    ) -> [SubtitleCue] {
        var cleaned = content
        if cleaned.hasPrefix(utf8BOMString) {
            cleaned.removeFirst()
        }

        // Normalize CRLF and CR line endings to LF.
        let normalized = cleaned
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let lines = normalized.components(separatedBy: "\n")

        // Group consecutive non-blank lines into candidate cue blocks.
        var blocks: [[String]] = []
        var currentBlock: [String] = []
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !currentBlock.isEmpty {
                    blocks.append(currentBlock)
                    currentBlock.removeAll(keepingCapacity: true)
                }
            } else {
                currentBlock.append(line)
            }
        }
        if !currentBlock.isEmpty {
            blocks.append(currentBlock)
        }

        var cues: [SubtitleCue] = []
        cues.reserveCapacity(blocks.count)

        for block in blocks {
            if let cue = parseBlock(block, options: options) {
                cues.append(cue)
            }
        }

        return cues
    }

    /// Parses UTF-8 SRT `Data` (stripping UTF-8 BOM if present) into `[SubtitleCue]`.
    public static func parse(
        data: Data,
        options: SRTImportOptions = .default
    ) throws -> [SubtitleCue] {
        var slice = data
        if slice.starts(with: utf8BOMBytes) {
            slice = slice.dropFirst(utf8BOMBytes.count)
        }
        guard let string = String(data: slice, encoding: .utf8) else {
            throw SRTCodecError.invalidUTF8Data
        }
        return parse(string, options: options)
    }

    /// Reads and parses an `.srt` file from `url`.
    public static func read(
        from url: URL,
        options: SRTImportOptions = .default
    ) throws -> [SubtitleCue] {
        let data = try Data(contentsOf: url)
        return try parse(data: data, options: options)
    }

    // MARK: - Private Helpers

    private static func renderedLines(for cue: SubtitleCue, mode: SRTExportMode) -> [String] {
        let primary = cue.primaryText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let secondary = (cue.secondaryText ?? "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        switch mode {
        case .primaryOnly:
            return primary.isEmpty ? [] : primary.components(separatedBy: "\n")
        case .secondaryOnly:
            let chosen = secondary.isEmpty ? primary : secondary
            return chosen.isEmpty ? [] : chosen.components(separatedBy: "\n")
        case .bilingualStacked:
            var lines: [String] = []
            if !primary.isEmpty {
                lines.append(contentsOf: primary.components(separatedBy: "\n"))
            }
            if !secondary.isEmpty {
                lines.append(contentsOf: secondary.components(separatedBy: "\n"))
            }
            return lines
        }
    }

    private static func parseBlock(_ block: [String], options: SRTImportOptions) -> SubtitleCue? {
        guard !block.isEmpty else { return nil }

        // Locate the timestamp line (either index 0 if sequence number was omitted, or index 1).
        var timingLineIndex: Int?
        for idx in 0..<min(block.count, 2) {
            if block[idx].contains("-->") {
                timingLineIndex = idx
                break
            }
        }
        guard let timingIdx = timingLineIndex else { return nil }

        // If the timestamp is on line 1, line 0 should look like a sequence number (allow whitespace/BOM).
        if timingIdx == 1 {
            let seqToken = block[0]
                .replacingOccurrences(of: utf8BOMString, with: "")
                .trimmingCharacters(in: .whitespaces)
            guard Int(seqToken) != nil else { return nil }
        }

        guard let (startTime, endTime) = parseTimingLine(block[timingIdx]) else {
            return nil
        }

        let textLineStart = timingIdx + 1
        guard textLineStart < block.count else { return nil }

        let textLines = block[textLineStart...]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !textLines.isEmpty else { return nil }

        if options.parseBilingualLines, textLines.count >= 2 {
            let primary = textLines[0]
            let secondary = textLines.dropFirst().joined(separator: "\n")
            return SubtitleCue(
                startTime: startTime,
                endTime: endTime,
                primaryText: primary,
                secondaryText: secondary.isEmpty ? nil : secondary
            )
        } else {
            return SubtitleCue(
                startTime: startTime,
                endTime: endTime,
                primaryText: textLines.joined(separator: "\n"),
                secondaryText: nil
            )
        }
    }

    private static func parseTimingLine(_ line: String) -> (TimeInterval, TimeInterval)? {
        guard let arrowRange = line.range(of: "-->") else { return nil }
        let startPart = String(line[..<arrowRange.lowerBound])
        let endPart = String(line[arrowRange.upperBound...])

        guard
            let start = parseTimestamp(startPart),
            let end = parseTimestamp(endPart),
            end >= start
        else {
            return nil
        }
        return (start, end)
    }
}
