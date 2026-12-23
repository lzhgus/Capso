import Darwin
import Foundation

/// High-throughput direct UTF-8 JSON encoder and streaming decoder for `CursorTelemetryData`.
/// Produces sorted-key compact JSON identical to `JSONEncoder` with `.sortedKeys`,
/// and falls back seamlessly to `JSONDecoder` on any non-standard JSON syntax or escape sequence.
internal enum CursorTelemetryCodec {
    // MARK: - Encode

    static func encode(_ data: CursorTelemetryData) throws -> Data {
        guard data.recordingAreaWidth.isFinite, data.recordingAreaHeight.isFinite else {
            return try fallbackEncode(data)
        }

        let estimatedSize = 96 + data.events.count * 76 + (data.keystrokes?.count ?? 0) * 44
        var out: [UInt8] = []
        out.reserveCapacity(estimatedSize)

        // Top-level keys in alphabetical order: events, [journalGeneration], [keystrokes], recordingAreaHeight, recordingAreaWidth
        appendLiteral("{\"events\":[", to: &out)

        let events = data.events
        for i in 0..<events.count {
            if i > 0 { out.append(0x2C) } // ','
            let e = events[i]
            guard e.timestamp.isFinite, e.x.isFinite, e.y.isFinite else {
                return try fallbackEncode(data)
            }
            out.append(0x7B) // '{'
            if let shape = e.shape {
                appendLiteral("\"shape\":\"", to: &out)
                appendShape(shape, to: &out)
                appendLiteral("\",\"timestamp\":", to: &out)
            } else {
                appendLiteral("\"timestamp\":", to: &out)
            }
            appendDouble(e.timestamp, to: &out)
            appendLiteral(",\"type\":\"", to: &out)
            appendEventType(e.type, to: &out)
            appendLiteral("\",\"x\":", to: &out)
            appendDouble(e.x, to: &out)
            appendLiteral(",\"y\":", to: &out)
            appendDouble(e.y, to: &out)
            out.append(0x7D) // '}'
        }
        out.append(0x5D) // ']'

        if let journalGeneration = data.journalGeneration {
            appendLiteral(",\"journalGeneration\":", to: &out)
            appendUInt64(journalGeneration, to: &out)
        }

        if let keystrokes = data.keystrokes {
            appendLiteral(",\"keystrokes\":[", to: &out)
            for i in 0..<keystrokes.count {
                if i > 0 { out.append(0x2C) }
                let k = keystrokes[i]
                guard k.timestamp.isFinite else {
                    return try fallbackEncode(data)
                }
                if k.isCommand {
                    appendLiteral("{\"isCommand\":true,\"label\":", to: &out)
                } else {
                    appendLiteral("{\"isCommand\":false,\"label\":", to: &out)
                }
                appendJSONString(k.label, to: &out)
                appendLiteral(",\"timestamp\":", to: &out)
                appendDouble(k.timestamp, to: &out)
                out.append(0x7D)
            }
            out.append(0x5D)
        }

        appendLiteral(",\"recordingAreaHeight\":", to: &out)
        appendDouble(data.recordingAreaHeight, to: &out)
        appendLiteral(",\"recordingAreaWidth\":", to: &out)
        appendDouble(data.recordingAreaWidth, to: &out)
        out.append(0x7D) // '}'

        return out.withUnsafeBytes { Data($0) }
    }

    private static func fallbackEncode(_ data: CursorTelemetryData) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(data)
    }

    // MARK: - Incremental NDJSON Journal Encode / Replay

    /// Encodes a delta batch of cursor events and keystrokes into newline-delimited
    /// compact JSON records preceded by a 0-based exported-count watermark
    /// (`["w",eventStartIndex,keystrokeStartIndex(,generation)]\n`,
    /// `["e",ts,x,y,"type"(,"shape")]\n`, `["k",ts,"label",isCmd]\n`) suitable for
    /// single-`write()` `O_APPEND` flushing. The watermark and optional generation make
    /// replay crash-idempotent if a base rewrite/compaction commits atomically and
    /// crashes before removing the `.journal` sidecar.
    static func encodeJournalDelta(
        events: [CursorEvent],
        keystrokes: [KeystrokeEvent],
        eventStartIndex: Int = 0,
        keystrokeStartIndex: Int = 0,
        generation: UInt64? = nil
    ) throws -> [UInt8] {
        guard !events.isEmpty || !keystrokes.isEmpty else { return [] }
        var out: [UInt8] = []
        out.reserveCapacity(40 + events.count * 48 + keystrokes.count * 36)

        appendLiteral("[\"w\",", to: &out)
        appendInt64(Int64(max(0, eventStartIndex)), to: &out)
        out.append(0x2C) // ','
        appendInt64(Int64(max(0, keystrokeStartIndex)), to: &out)
        if let generation {
            out.append(0x2C) // ','
            appendUInt64(generation, to: &out)
        }
        appendLiteral("]\n", to: &out)

        for e in events {
            guard e.timestamp.isFinite, e.x.isFinite, e.y.isFinite else {
                throw EncodingError.invalidValue(
                    e,
                    EncodingError.Context(
                        codingPath: [],
                        debugDescription: "Non-finite Double in CursorEvent journal record"
                    )
                )
            }
            appendLiteral("[\"e\",", to: &out)
            appendDouble(e.timestamp, to: &out)
            out.append(0x2C) // ','
            appendDouble(e.x, to: &out)
            out.append(0x2C) // ','
            appendDouble(e.y, to: &out)
            appendLiteral(",\"", to: &out)
            appendEventType(e.type, to: &out)
            if let shape = e.shape {
                appendLiteral("\",\"", to: &out)
                appendShape(shape, to: &out)
                appendLiteral("\"]\n", to: &out)
            } else {
                appendLiteral("\"]\n", to: &out)
            }
        }

        for k in keystrokes {
            guard k.timestamp.isFinite else {
                throw EncodingError.invalidValue(
                    k,
                    EncodingError.Context(
                        codingPath: [],
                        debugDescription: "Non-finite Double in KeystrokeEvent journal record"
                    )
                )
            }
            appendLiteral("[\"k\",", to: &out)
            appendDouble(k.timestamp, to: &out)
            out.append(0x2C) // ','
            appendJSONString(k.label, to: &out)
            if k.isCommand {
                appendLiteral(",true]\n", to: &out)
            } else {
                appendLiteral(",false]\n", to: &out)
            }
        }

        return out
    }

    /// Appends `bytes` to `url` via POSIX `open(O_APPEND)` + single batched `write` loop.
    static func appendBytes(_ bytes: [UInt8], to url: URL) throws {
        guard !bytes.isEmpty else { return }
        let fd = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        }
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = Darwin.close(fd) }

        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var totalWritten = 0
            let totalCount = raw.count
            while totalWritten < totalCount {
                let n = Darwin.write(fd, base.advanced(by: totalWritten), totalCount - totalWritten)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                if n == 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
                totalWritten += n
            }
        }
    }

    /// Replays newline-delimited journal records onto a base `CursorTelemetryData` snapshot.
    ///
    /// Any incomplete trailing line lacking a terminating `\n` (or truncated mid-record due to
    /// power loss / SIGKILL) is safely ignored while recovering all preceding committed records.
    static func replayJournal(_ journalData: Data, onto base: CursorTelemetryData) -> CursorTelemetryData {
        guard !journalData.isEmpty else { return base }

        var events = base.events
        var keystrokes = base.keystrokes ?? []
        var sawKeystrokes = base.keystrokes != nil
        var nextEventIndex: Int?
        var nextKeystrokeIndex: Int?
        // Generation-stamped bases ONLY accept batches whose watermark carries the exact matching
        // generation (skipping unversioned records, 2-field watermarks, and older-generation
        // batches while still recovering any subsequent matching-generation batch appended after a
        // failed journal unlink). Legacy bases (`journalGeneration == nil`) preserve full
        // compatibility with watermark-free and 2-field watermark journals.
        let requiredGeneration = base.journalGeneration
        var acceptCurrentBatch = (requiredGeneration == nil)

        journalData.withUnsafeBytes { raw in
            guard let basePtr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let totalCount = raw.count
            let estimatedNewEvents = totalCount / 44
            if estimatedNewEvents > 0 {
                events.reserveCapacity(events.count + estimatedNewEvents)
            }

            var lineStart = 0
            while lineStart < totalCount {
                // Find the terminating newline; a trailing fragment without '\n' is an
                // uncommitted partial write from a crash and must be ignored.
                var lineEnd = lineStart
                while lineEnd < totalCount && basePtr[lineEnd] != 0x0A {
                    lineEnd &+= 1
                }
                guard lineEnd < totalCount else {
                    break
                }

                var trimmedEnd = lineEnd
                if trimmedEnd > lineStart && basePtr[trimmedEnd - 1] == 0x0D {
                    trimmedEnd &-= 1
                }

                let lineLength = trimmedEnd - lineStart
                if lineLength > 0 {
                    var parser = FastParser(ptr: basePtr.advanced(by: lineStart), count: lineLength)
                    if let record = parser.parseJournalRecord() {
                        switch record {
                        case .watermark(let evStart, let ksStart, let generation):
                            if let requiredGeneration {
                                guard generation == requiredGeneration else {
                                    acceptCurrentBatch = false
                                    nextEventIndex = nil
                                    nextKeystrokeIndex = nil
                                    break
                                }
                            } else if generation != nil {
                                // A generation-stamped batch does not belong to an unversioned legacy base.
                                acceptCurrentBatch = false
                                nextEventIndex = nil
                                nextKeystrokeIndex = nil
                                break
                            }
                            // Reject impossible forward gaps where a watermark starts beyond the
                            // currently known stream counts.
                            if evStart > events.count || ksStart > keystrokes.count {
                                return
                            }
                            acceptCurrentBatch = true
                            nextEventIndex = evStart
                            nextKeystrokeIndex = ksStart
                        case .event(let e):
                            guard acceptCurrentBatch else { break }
                            if let idx = nextEventIndex {
                                nextEventIndex = idx &+ 1
                                if idx < events.count {
                                    break
                                }
                            }
                            events.append(e)
                        case .keystroke(let k):
                            guard acceptCurrentBatch else { break }
                            if let idx = nextKeystrokeIndex {
                                nextKeystrokeIndex = idx &+ 1
                                if idx < keystrokes.count {
                                    break
                                }
                            }
                            keystrokes.append(k)
                            sawKeystrokes = true
                        }
                    } else {
                        // Stop replay on any corrupt/truncated line to preserve the valid prefix.
                        break
                    }
                }

                lineStart = lineEnd + 1
            }
        }

        return CursorTelemetryData(
            recordingAreaWidth: base.recordingAreaWidth,
            recordingAreaHeight: base.recordingAreaHeight,
            events: events,
            keystrokes: sawKeystrokes ? keystrokes : nil,
            journalGeneration: base.journalGeneration
        )
    }

    @inline(__always)
    private static func appendLiteral(_ s: StaticString, to out: inout [UInt8]) {
        let buf = UnsafeBufferPointer(start: s.utf8Start, count: s.utf8CodeUnitCount)
        out.append(contentsOf: buf)
    }

    @inline(__always)
    private static func appendEventType(_ type: CursorEventType, to out: inout [UInt8]) {
        switch type {
        case .move: appendLiteral("move", to: &out)
        case .leftClick: appendLiteral("leftClick", to: &out)
        case .rightClick: appendLiteral("rightClick", to: &out)
        case .keyDown: appendLiteral("keyDown", to: &out)
        case .mouseUp: appendLiteral("mouseUp", to: &out)
        }
    }

    @inline(__always)
    private static func appendShape(_ shape: CursorShape, to out: inout [UInt8]) {
        switch shape {
        case .arrow: appendLiteral("arrow", to: &out)
        case .iBeam: appendLiteral("iBeam", to: &out)
        case .pointingHand: appendLiteral("pointingHand", to: &out)
        case .openHand: appendLiteral("openHand", to: &out)
        case .closedHand: appendLiteral("closedHand", to: &out)
        case .crosshair: appendLiteral("crosshair", to: &out)
        case .resizeLeftRight: appendLiteral("resizeLeftRight", to: &out)
        case .resizeUpDown: appendLiteral("resizeUpDown", to: &out)
        case .operationNotAllowed: appendLiteral("operationNotAllowed", to: &out)
        }
    }

    @inline(__always)
    private static func appendDouble(_ value: Double, to out: inout [UInt8]) {
        if value == 0 {
            out.append(0x30) // '0'
            return
        }
        // Fast path for exact integers (e.g., 1, 100, 1920, 1080).
        if value.rounded(.towardZero) == value && value > -1e15 && value < 1e15 {
            appendInt64(Int64(value), to: &out)
            return
        }
        // Fast path for common normalized coordinates & timestamps with up to 6 fractional digits
        // when multiplying by 1_000_000 yields an exact round-trip representation (zero heap allocation).
        let absVal = value < 0 ? -value : value
        if absVal >= 1e-4 && absVal < 1e9 {
            let scaled = (absVal * 1_000_000.0).rounded()
            if scaled / 1_000_000.0 == absVal {
                if value < 0 { out.append(0x2D) }
                let total = UInt64(scaled)
                let intPart = total / 1_000_000
                var fracPart = total % 1_000_000
                appendUInt64(intPart, to: &out)
                if fracPart > 0 {
                    out.append(0x2E) // '.'
                    var fracDigits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0)
                    fracDigits.5 = UInt8(48 &+ (fracPart % 10)); fracPart /= 10
                    fracDigits.4 = UInt8(48 &+ (fracPart % 10)); fracPart /= 10
                    fracDigits.3 = UInt8(48 &+ (fracPart % 10)); fracPart /= 10
                    fracDigits.2 = UInt8(48 &+ (fracPart % 10)); fracPart /= 10
                    fracDigits.1 = UInt8(48 &+ (fracPart % 10)); fracPart /= 10
                    fracDigits.0 = UInt8(48 &+ fracPart)
                    // Strip trailing zeros
                    var len = 6
                    if fracDigits.5 == 0x30 { len = 5
                        if fracDigits.4 == 0x30 { len = 4
                            if fracDigits.3 == 0x30 { len = 3
                                if fracDigits.2 == 0x30 { len = 2
                                    if fracDigits.1 == 0x30 { len = 1 }
                                }
                            }
                        }
                    }
                    out.append(fracDigits.0)
                    if len >= 2 { out.append(fracDigits.1) }
                    if len >= 3 { out.append(fracDigits.2) }
                    if len >= 4 { out.append(fracDigits.3) }
                    if len >= 5 { out.append(fracDigits.4) }
                    if len == 6 { out.append(fracDigits.5) }
                }
                return
            }
        }
        // Fallback: exact shortest round-trip IEEE-754 formatting via stdlib (Dragonbox/Grisu3).
        var desc = value.description
        desc.withUTF8 { out.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendUInt64(_ v: UInt64, to out: inout [UInt8]) {
        if v < 10 {
            out.append(UInt8(48 &+ v))
            return
        }
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
        var count = 0
        withUnsafeMutableBytes(of: &digits) { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var n = v
            while n > 0 {
                ptr[count] = UInt8(48 &+ (n % 10))
                n /= 10
                count += 1
            }
            var i = count - 1
            while i >= 0 {
                out.append(ptr[i])
                i -= 1
            }
        }
    }

    @inline(__always)
    private static func appendInt64(_ value: Int64, to out: inout [UInt8]) {
        var v = value
        if v < 0 {
            out.append(0x2D) // '-'
            v = -v
        }
        if v < 10 {
            out.append(UInt8(48 &+ v))
            return
        }
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
        var count = 0
        withUnsafeMutableBytes(of: &digits) { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var n = v
            while n > 0 {
                ptr[count] = UInt8(48 &+ (n % 10))
                n /= 10
                count += 1
            }
            var i = count - 1
            while i >= 0 {
                out.append(ptr[i])
                i -= 1
            }
        }
    }

    private static func appendJSONString(_ string: String, to out: inout [UInt8]) {
        out.append(0x22) // '"'
        for byte in string.utf8 {
            switch byte {
            case 0x22: // '"'
                out.append(0x5C); out.append(0x22)
            case 0x5C: // '\'
                out.append(0x5C); out.append(0x5C)
            case 0x08:
                out.append(0x5C); out.append(0x62)
            case 0x0C:
                out.append(0x5C); out.append(0x66)
            case 0x0A:
                out.append(0x5C); out.append(0x6E)
            case 0x0D:
                out.append(0x5C); out.append(0x72)
            case 0x09:
                out.append(0x5C); out.append(0x74)
            case 0x00..<0x20:
                appendLiteral("\\u00", to: &out)
                let hex: (UInt8, UInt8) = (hexDigit(byte >> 4), hexDigit(byte & 0x0F))
                out.append(hex.0)
                out.append(hex.1)
            default:
                out.append(byte)
            }
        }
        out.append(0x22) // '"'
    }

    @inline(__always)
    private static func hexDigit(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? (0x30 &+ nibble) : (0x61 &+ (nibble &- 10))
    }

    // MARK: - Decode

    static func decode(from data: Data) throws -> CursorTelemetryData {
        if let parsed = data.withUnsafeBytes({ raw -> CursorTelemetryData? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            var parser = FastParser(ptr: base, count: raw.count)
            return parser.parseRoot()
        }) {
            return parsed
        }
        // Any unexpected JSON syntax, escape sequence, or invalid document falls back to JSONDecoder.
        return try JSONDecoder().decode(CursorTelemetryData.self, from: data)
    }

    private struct FastParser {
        let ptr: UnsafePointer<UInt8>
        let count: Int
        var pos: Int = 0

        @inline(__always)
        mutating func skipWS() {
            while pos < count {
                let b = ptr[pos]
                if b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 {
                    pos &+= 1
                } else {
                    break
                }
            }
        }

        @inline(__always)
        mutating func expect(_ byte: UInt8) -> Bool {
            skipWS()
            guard pos < count && ptr[pos] == byte else { return false }
            pos &+= 1
            return true
        }

        /// Parses a simple unescaped JSON string slice (returns nil if any `\` escape is encountered -> fallback).
        @inline(__always)
        mutating func parseSimpleStringSpan() -> (start: Int, length: Int)? {
            skipWS()
            guard pos < count && ptr[pos] == 0x22 else { return nil }
            pos &+= 1
            let start = pos
            while pos < count {
                let b = ptr[pos]
                if b == 0x22 {
                    let len = pos &- start
                    pos &+= 1
                    return (start, len)
                }
                if b == 0x5C || b < 0x20 { // backslash escape or control char -> fallback
                    return nil
                }
                pos &+= 1
            }
            return nil
        }

        @inline(__always)
        func spanEquals(_ span: (start: Int, length: Int), _ literal: StaticString) -> Bool {
            guard span.length == literal.utf8CodeUnitCount else { return false }
            return memcmp(ptr.advanced(by: span.start), literal.utf8Start, span.length) == 0
        }

        mutating func parseDouble() -> Double? {
            skipWS()
            let start = pos
            guard pos < count else { return nil }

            var neg = false
            if ptr[pos] == 0x2D { // '-'
                neg = true
                pos &+= 1
                guard pos < count else { return nil }
            }
            // RFC 8259 requires at least one integer digit after optional '-' (reject ".5" / "-.5").
            let firstDigit = ptr[pos]
            guard firstDigit >= 0x30 && firstDigit <= 0x39 else { return nil }
            // Reject JSON-invalid leading zeros (e.g. "01") so JSONDecoder throws the exact error.
            if firstDigit == 0x30 && pos + 1 < count {
                let next = ptr[pos + 1]
                if next >= 0x30 && next <= 0x39 { return nil }
            }

            // Fast path for up to 18 decimal digits without exponent.
            var mantissa: UInt64 = 0
            var digits = 0
            var fracDigits = 0
            var sawDot = false
            var needsStrtod = false

            while pos < count {
                let b = ptr[pos]
                if b >= 0x30 && b <= 0x39 {
                    if digits < 18 {
                        if digits > 0 || b != 0x30 {
                            mantissa = mantissa &* 10 &+ UInt64(b &- 0x30)
                            digits &+= 1
                        }
                        if sawDot { fracDigits &+= 1 }
                    } else {
                        needsStrtod = true
                    }
                    pos &+= 1
                } else if b == 0x2E && !sawDot {
                    sawDot = true
                    pos &+= 1
                    // RFC 8259 requires at least one fractional digit after '.' (reject "1." / "1.e2").
                    guard pos < count && ptr[pos] >= 0x30 && ptr[pos] <= 0x39 else { return nil }
                } else if b == 0x65 || b == 0x45 { // 'e' / 'E'
                    needsStrtod = true
                    pos &+= 1
                    if pos < count && (ptr[pos] == 0x2B || ptr[pos] == 0x2D) {
                        pos &+= 1
                    }
                    var expDigits = false
                    while pos < count && ptr[pos] >= 0x30 && ptr[pos] <= 0x39 {
                        expDigits = true
                        pos &+= 1
                    }
                    if !expDigits { return nil }
                    break
                } else {
                    break
                }
            }

            if !needsStrtod && fracDigits <= 18 && digits <= 15 {
                var val = Double(mantissa)
                if fracDigits > 0 {
                    val /= Self.pow10[fracDigits]
                }
                return neg ? -val : val
            }

            // Exact locale-independent IEEE-754 parse via Swift stdlib (uses C locale, immune to LC_NUMERIC).
            let len = pos - start
            guard len < 64 else { return nil }
            let slice = UnsafeBufferPointer(start: ptr.advanced(by: start), count: len)
            return Double(String(decoding: slice, as: UTF8.self))
        }

        private static let pow10: [Double] = [
            1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
            1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
            1e16, 1e17, 1e18,
        ]

        mutating func parseBool() -> Bool? {
            skipWS()
            if pos + 4 <= count && memcmp(ptr.advanced(by: pos), "true", 4) == 0 {
                pos &+= 4
                return true
            }
            if pos + 5 <= count && memcmp(ptr.advanced(by: pos), "false", 5) == 0 {
                pos &+= 5
                return false
            }
            return nil
        }

        mutating func parseNull() -> Bool {
            skipWS()
            if pos + 4 <= count && memcmp(ptr.advanced(by: pos), "null", 4) == 0 {
                pos &+= 4
                return true
            }
            return false
        }

        mutating func parseRoot() -> CursorTelemetryData? {
            guard expect(0x7B) else { return nil } // '{'
            var width: Double?
            var height: Double?
            var events: [CursorEvent]?
            var keystrokes: [KeystrokeEvent]?
            var journalGeneration: UInt64?

            skipWS()
            if pos < count && ptr[pos] == 0x7D {
                return nil // missing required fields
            }

            while true {
                guard let key = parseSimpleStringSpan(), expect(0x3A) else { return nil }
                if spanEquals(key, "events") {
                    guard let parsed = parseEventsArray() else { return nil }
                    events = parsed
                } else if spanEquals(key, "journalGeneration") {
                    if parseNull() {
                        journalGeneration = nil
                    } else {
                        guard let gen = parseUInt64() else { return nil }
                        journalGeneration = gen
                    }
                } else if spanEquals(key, "keystrokes") {
                    if parseNull() {
                        keystrokes = nil
                    } else {
                        guard let parsed = parseKeystrokesArray() else { return nil }
                        keystrokes = parsed
                    }
                } else if spanEquals(key, "recordingAreaWidth") {
                    guard let v = parseDouble() else { return nil }
                    width = v
                } else if spanEquals(key, "recordingAreaHeight") {
                    guard let v = parseDouble() else { return nil }
                    height = v
                } else {
                    return nil // unknown key -> fallback to JSONDecoder
                }

                skipWS()
                guard pos < count else { return nil }
                let next = ptr[pos]
                if next == 0x2C { // ','
                    pos &+= 1
                } else if next == 0x7D { // '}'
                    pos &+= 1
                    break
                } else {
                    return nil
                }
            }

            skipWS()
            guard pos == count,
                  let w = width,
                  let h = height,
                  let evs = events else {
                return nil
            }
            return CursorTelemetryData(
                recordingAreaWidth: w,
                recordingAreaHeight: h,
                events: evs,
                keystrokes: keystrokes,
                journalGeneration: journalGeneration
            )
        }

        mutating func parseEventsArray() -> [CursorEvent]? {
            guard expect(0x5B) else { return nil } // '['
            var result: [CursorEvent] = []
            // Heuristic reserve based on remaining byte count (~70 bytes per event)
            let est = max(0, (count - pos) / 80)
            if est > 0 { result.reserveCapacity(est) }

            skipWS()
            if pos < count && ptr[pos] == 0x5D {
                pos &+= 1
                return result
            }

            while true {
                guard let event = parseCursorEvent() else { return nil }
                result.append(event)
                skipWS()
                guard pos < count else { return nil }
                let b = ptr[pos]
                if b == 0x2C {
                    pos &+= 1
                } else if b == 0x5D {
                    pos &+= 1
                    return result
                } else {
                    return nil
                }
            }
        }

        mutating func parseCursorEvent() -> CursorEvent? {
            guard expect(0x7B) else { return nil }
            var timestamp: Double?
            var x: Double?
            var y: Double?
            var type: CursorEventType?
            var shape: CursorShape?

            skipWS()
            if pos < count && ptr[pos] == 0x7D { return nil }

            while true {
                guard let key = parseSimpleStringSpan(), expect(0x3A) else { return nil }
                if key.length == 1 {
                    let c = ptr[key.start]
                    if c == 0x78 { // 'x'
                        guard let v = parseDouble() else { return nil }
                        x = v
                    } else if c == 0x79 { // 'y'
                        guard let v = parseDouble() else { return nil }
                        y = v
                    } else {
                        return nil
                    }
                } else if spanEquals(key, "timestamp") {
                    guard let v = parseDouble() else { return nil }
                    timestamp = v
                } else if spanEquals(key, "type") {
                    guard let val = parseSimpleStringSpan(),
                          let parsedType = matchEventType(val) else { return nil }
                    type = parsedType
                } else if spanEquals(key, "shape") {
                    if parseNull() {
                        shape = nil
                    } else {
                        guard let val = parseSimpleStringSpan(),
                              let parsedShape = matchShape(val) else { return nil }
                        shape = parsedShape
                    }
                } else {
                    return nil
                }

                skipWS()
                guard pos < count else { return nil }
                let b = ptr[pos]
                if b == 0x2C {
                    pos &+= 1
                } else if b == 0x7D {
                    pos &+= 1
                    break
                } else {
                    return nil
                }
            }

            guard let ts = timestamp, let xv = x, let yv = y, let tv = type else {
                return nil
            }
            return CursorEvent(timestamp: ts, x: xv, y: yv, type: tv, shape: shape)
        }

        mutating func parseKeystrokesArray() -> [KeystrokeEvent]? {
            guard expect(0x5B) else { return nil }
            var result: [KeystrokeEvent] = []
            skipWS()
            if pos < count && ptr[pos] == 0x5D {
                pos &+= 1
                return result
            }
            while true {
                guard let ks = parseKeystrokeEvent() else { return nil }
                result.append(ks)
                skipWS()
                guard pos < count else { return nil }
                let b = ptr[pos]
                if b == 0x2C {
                    pos &+= 1
                } else if b == 0x5D {
                    pos &+= 1
                    return result
                } else {
                    return nil
                }
            }
        }

        mutating func parseKeystrokeEvent() -> KeystrokeEvent? {
            guard expect(0x7B) else { return nil }
            var timestamp: Double?
            var label: String?
            var isCommand: Bool?

            skipWS()
            if pos < count && ptr[pos] == 0x7D { return nil }

            while true {
                guard let key = parseSimpleStringSpan(), expect(0x3A) else { return nil }
                if spanEquals(key, "timestamp") {
                    guard let v = parseDouble() else { return nil }
                    timestamp = v
                } else if spanEquals(key, "isCommand") {
                    guard let v = parseBool() else { return nil }
                    isCommand = v
                } else if spanEquals(key, "label") {
                    guard let span = parseSimpleStringSpan() else { return nil }
                    let slice = UnsafeBufferPointer(start: ptr.advanced(by: span.start), count: span.length)
                    label = String(decoding: slice, as: UTF8.self)
                } else {
                    return nil
                }

                skipWS()
                guard pos < count else { return nil }
                let b = ptr[pos]
                if b == 0x2C {
                    pos &+= 1
                } else if b == 0x7D {
                    pos &+= 1
                    break
                } else {
                    return nil
                }
            }

            guard let ts = timestamp, let lbl = label, let cmd = isCommand else { return nil }
            return KeystrokeEvent(timestamp: ts, label: lbl, isCommand: cmd)
        }

        @inline(__always)
        func matchEventType(_ span: (start: Int, length: Int)) -> CursorEventType? {
            switch span.length {
            case 4:
                if spanEquals(span, "move") { return .move }
            case 7:
                if spanEquals(span, "keyDown") { return .keyDown }
                if spanEquals(span, "mouseUp") { return .mouseUp }
            case 9:
                if spanEquals(span, "leftClick") { return .leftClick }
            case 10:
                if spanEquals(span, "rightClick") { return .rightClick }
            default:
                break
            }
            return nil
        }

        @inline(__always)
        func matchShape(_ span: (start: Int, length: Int)) -> CursorShape? {
            switch span.length {
            case 5:
                if spanEquals(span, "arrow") { return .arrow }
                if spanEquals(span, "iBeam") { return .iBeam }
            case 8:
                if spanEquals(span, "openHand") { return .openHand }
            case 9:
                if spanEquals(span, "crosshair") { return .crosshair }
            case 10:
                if spanEquals(span, "closedHand") { return .closedHand }
            case 12:
                if spanEquals(span, "pointingHand") { return .pointingHand }
                if spanEquals(span, "resizeUpDown") { return .resizeUpDown }
            case 15:
                if spanEquals(span, "resizeLeftRight") { return .resizeLeftRight }
            case 19:
                if spanEquals(span, "operationNotAllowed") { return .operationNotAllowed }
            default:
                break
            }
            return nil
        }

        enum JournalRecord {
            case watermark(eventIndex: Int, keystrokeIndex: Int, generation: UInt64?)
            case event(CursorEvent)
            case keystroke(KeystrokeEvent)
        }

        mutating func parseNonNegativeInt() -> Int? {
            skipWS()
            guard pos < count else { return nil }
            let first = ptr[pos]
            guard first >= 0x30 && first <= 0x39 else { return nil }
            if first == 0x30 && pos + 1 < count {
                let next = ptr[pos + 1]
                if next >= 0x30 && next <= 0x39 { return nil }
            }
            var value = 0
            while pos < count {
                let b = ptr[pos]
                guard b >= 0x30 && b <= 0x39 else { break }
                let (m, o1) = value.multipliedReportingOverflow(by: 10)
                let (s, o2) = m.addingReportingOverflow(Int(b &- 0x30))
                guard !o1 && !o2 else { return nil }
                value = s
                pos &+= 1
            }
            return value
        }

        mutating func parseUInt64() -> UInt64? {
            skipWS()
            guard pos < count else { return nil }
            let first = ptr[pos]
            guard first >= 0x30 && first <= 0x39 else { return nil }
            if first == 0x30 && pos + 1 < count {
                let next = ptr[pos + 1]
                if next >= 0x30 && next <= 0x39 { return nil }
            }
            var value: UInt64 = 0
            while pos < count {
                let b = ptr[pos]
                guard b >= 0x30 && b <= 0x39 else { break }
                let (m, o1) = value.multipliedReportingOverflow(by: 10)
                let (s, o2) = m.addingReportingOverflow(UInt64(b &- 0x30))
                guard !o1 && !o2 else { return nil }
                value = s
                pos &+= 1
            }
            return value
        }

        /// Parses a JSON string including full RFC 8259 escape sequences (used for keystroke labels).
        mutating func parseJSONString() -> String? {
            skipWS()
            guard pos < count && ptr[pos] == 0x22 else { return nil }
            let openQuote = pos
            pos &+= 1
            let contentStart = pos
            var hasEscape = false
            while pos < count {
                let b = ptr[pos]
                if b == 0x22 {
                    let contentLen = pos &- contentStart
                    pos &+= 1
                    if !hasEscape {
                        let slice = UnsafeBufferPointer(start: ptr.advanced(by: contentStart), count: contentLen)
                        return String(decoding: slice, as: UTF8.self)
                    }
                    let fullData = Data(bytes: ptr.advanced(by: openQuote), count: pos - openQuote)
                    return try? JSONDecoder().decode(String.self, from: fullData)
                }
                if b == 0x5C {
                    hasEscape = true
                    pos &+= 2
                    continue
                }
                if b < 0x20 {
                    return nil
                }
                pos &+= 1
            }
            return nil
        }

        mutating func parseJournalRecord() -> JournalRecord? {
            guard expect(0x5B) else { return nil } // '['
            guard let kind = parseSimpleStringSpan(), kind.length == 1 else { return nil }
            let tag = ptr[kind.start]
            if tag == 0x77 { // 'w' -> watermark [eventStartIndex, keystrokeStartIndex(, generation)]
                guard expect(0x2C), let evStart = parseNonNegativeInt(),
                      expect(0x2C), let ksStart = parseNonNegativeInt() else {
                    return nil
                }
                var generation: UInt64?
                skipWS()
                guard pos < count else { return nil }
                if ptr[pos] == 0x2C {
                    pos &+= 1
                    guard let gen = parseUInt64() else { return nil }
                    generation = gen
                }
                guard expect(0x5D) else { return nil }
                skipWS()
                guard pos == count else { return nil }
                return .watermark(eventIndex: evStart, keystrokeIndex: ksStart, generation: generation)
            } else if tag == 0x65 { // 'e' -> CursorEvent
                guard expect(0x2C), let ts = parseDouble(),
                      expect(0x2C), let x = parseDouble(),
                      expect(0x2C), let y = parseDouble(),
                      expect(0x2C), let typeSpan = parseSimpleStringSpan(),
                      let eventType = matchEventType(typeSpan) else {
                    return nil
                }
                var shape: CursorShape?
                skipWS()
                guard pos < count else { return nil }
                if ptr[pos] == 0x2C {
                    pos &+= 1
                    guard let shapeSpan = parseSimpleStringSpan(),
                          let parsedShape = matchShape(shapeSpan) else {
                        return nil
                    }
                    shape = parsedShape
                }
                guard expect(0x5D) else { return nil } // ']'
                skipWS()
                guard pos == count else { return nil }
                return .event(CursorEvent(timestamp: ts, x: x, y: y, type: eventType, shape: shape))
            } else if tag == 0x6B { // 'k' -> KeystrokeEvent
                guard expect(0x2C), let ts = parseDouble(),
                      expect(0x2C), let label = parseJSONString(),
                      expect(0x2C), let isCmd = parseBool(),
                      expect(0x5D) else {
                    return nil
                }
                skipWS()
                guard pos == count else { return nil }
                return .keystroke(KeystrokeEvent(timestamp: ts, label: label, isCommand: isCmd))
            }
            return nil
        }
    }
}
