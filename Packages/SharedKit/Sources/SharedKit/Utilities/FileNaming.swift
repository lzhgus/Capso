// Packages/SharedKit/Sources/SharedKit/Utilities/FileNaming.swift
import Foundation
import UniformTypeIdentifiers

public enum CaptureType: Sendable {
    case screenshot
    case recording
}

public enum FileFormat: String, Sendable {
    case png
    case jpeg
    case heic
    case mp4
    case gif
    case mov

    public init?(pathExtension: String) {
        switch pathExtension.lowercased() {
        case "png":
            self = .png
        case "jpg", "jpeg":
            self = .jpeg
        case "heic", "heif":
            self = .heic
        case "mp4":
            self = .mp4
        case "gif":
            self = .gif
        case "mov":
            self = .mov
        default:
            return nil
        }
    }

    public var contentType: UTType {
        switch self {
        case .png:
            return .png
        case .jpeg:
            return .jpeg
        case .heic:
            return .heic
        case .mp4:
            return .mpeg4Movie
        case .gif:
            return .gif
        case .mov:
            return .quickTimeMovie
        }
    }
}

public enum FileNaming {
    public static let defaultScreenshotTemplate = "Capso Screenshot{source} {timestamp}"
    public static let defaultRecordingTemplate = "Capso Recording {timestamp}"

    private static let maxBaseNameUTF8Length = 200
    private static let randomAlphabetUTF8: [UInt8] = Array("0123456789abcdefghijklmnopqrstuvwxyz".utf8)

    private static let formatterLock = NSLock()
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH.mm.ss"
        return f
    }()

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM"
        return f
    }()

    public static func generateName(
        for type: CaptureType,
        date: Date = Date(),
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        template: String? = nil
    ) -> String {
        let fallback = defaultTemplate(for: type)
        let rawTemplate = template ?? fallback
        let effectiveTemplate = isBlankString(rawTemplate) ? fallback : rawTemplate
        let rendered = renderAndSanitizeTemplate(
            effectiveTemplate,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle
        )
        if rendered.isEmpty && effectiveTemplate != fallback {
            return generateName(
                for: type,
                date: date,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                template: fallback
            )
        }
        return rendered.isEmpty ? fallbackBaseName(for: type) : rendered
    }

    public static func fileExtension(for format: FileFormat) -> String {
        format.rawValue
    }

    public static func generateFileName(
        for type: CaptureType,
        format: FileFormat,
        date: Date = Date(),
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        template: String? = nil
    ) -> String {
        "\(generateName(for: type, date: date, sourceAppName: sourceAppName, sourceWindowTitle: sourceWindowTitle, template: template)).\(fileExtension(for: format))"
    }

    public static func generateFileURL(
        in directory: URL,
        type: CaptureType,
        format: FileFormat,
        date: Date = Date(),
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        template: String? = nil
    ) -> URL {
        directory.appendingPathComponent(
            generateFileName(
                for: type,
                format: format,
                date: date,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                template: template
            )
        )
    }

    public static func monthlyDirectory(in baseDirectory: URL, date: Date = Date()) -> URL {
        let monthName: String
        if FastDateFormatting.isCurrentCalendarGregorian,
           let parts = FastDateFormatting.localParts(for: date) {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(7)
            FastDateFormatting.appendYearMonth(parts, to: &bytes)
            monthName = String(decoding: bytes, as: UTF8.self)
        } else {
            monthName = formatterLock.withLock { monthFormatter.string(from: date) }
        }
        return baseDirectory.appendingPathComponent(monthName, isDirectory: true)
    }

    private static func isBlankString(_ s: String) -> Bool {
        for byte in s.utf8 {
            if byte >= 0x80 {
                return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0x0B && byte != 0x0C {
                return false
            }
        }
        return true
    }

    private static func renderAndSanitizeTemplate(
        _ template: String,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?
    ) -> String {
        // Lazily computed token values so unused tokens incur zero cost.
        var cachedLocalParts: FastDateFormatting.Parts?
        var computedLocalParts = false
        var cachedDateBytes: [UInt8]?
        var cachedTimeBytes: [UInt8]?
        var cachedAppBytes: [UInt8]?
        var cachedWindowBytes: [UInt8]?

        @inline(__always)
        func localParts() -> FastDateFormatting.Parts? {
            if !computedLocalParts {
                computedLocalParts = true
                if FastDateFormatting.isCurrentCalendarGregorian {
                    cachedLocalParts = FastDateFormatting.localParts(for: date)
                }
            }
            return cachedLocalParts
        }

        func appendDate(to out: inout [UInt8]) {
            if let existing = cachedDateBytes {
                out.append(contentsOf: existing)
                return
            }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(10)
            if let parts = localParts() {
                FastDateFormatting.appendDateYYYYMMDD(parts, to: &bytes)
            } else {
                let s = formatterLock.withLock { dateFormatter.string(from: date) }
                bytes.append(contentsOf: s.utf8)
            }
            cachedDateBytes = bytes
            out.append(contentsOf: bytes)
        }

        func appendTime(to out: inout [UInt8]) {
            if let existing = cachedTimeBytes {
                out.append(contentsOf: existing)
                return
            }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(8)
            if let parts = localParts() {
                FastDateFormatting.appendTimeHHDotMMDotSS(parts, to: &bytes)
            } else {
                let s = formatterLock.withLock { timeFormatter.string(from: date) }
                bytes.append(contentsOf: s.utf8)
            }
            cachedTimeBytes = bytes
            out.append(contentsOf: bytes)
        }

        func sanitizedAppBytes() -> [UInt8] {
            if let existing = cachedAppBytes { return existing }
            let bytes = sanitizedTokenBytes(sourceAppName)
            cachedAppBytes = bytes
            return bytes
        }

        func sanitizedWindowBytes() -> [UInt8] {
            if let existing = cachedWindowBytes { return existing }
            let bytes = sanitizedTokenBytes(sourceWindowTitle)
            cachedWindowBytes = bytes
            return bytes
        }

        var output: [UInt8] = []
        output.reserveCapacity(template.utf8.count + 48)

        var templateCopy = template
        templateCopy.withUTF8 { utf8 in
            let count = utf8.count
            var i = 0
            while i < count {
                let b = utf8[i]
                if b == 0x7B { // '{'
                    if matchToken(utf8, at: i, token: "{timestamp}") {
                        appendDate(to: &output)
                        output.append(0x20) // ' '
                        output.append(0x61) // 'a'
                        output.append(0x74) // 't'
                        output.append(0x20) // ' '
                        appendTime(to: &output)
                        i += 11
                        continue
                    } else if matchToken(utf8, at: i, token: "{source}") {
                        let app = sanitizedAppBytes()
                        if !app.isEmpty {
                            output.append(0x20) // ' '
                            output.append(0x2D) // '-'
                            output.append(0x20) // ' '
                            output.append(contentsOf: app)
                        }
                        i += 8
                        continue
                    } else if matchToken(utf8, at: i, token: "{date}") {
                        appendDate(to: &output)
                        i += 6
                        continue
                    } else if matchToken(utf8, at: i, token: "{time}") {
                        appendTime(to: &output)
                        i += 6
                        continue
                    } else if matchToken(utf8, at: i, token: "{app}") {
                        output.append(contentsOf: sanitizedAppBytes())
                        i += 5
                        continue
                    } else if matchToken(utf8, at: i, token: "{window}") {
                        output.append(contentsOf: sanitizedWindowBytes())
                        i += 8
                        continue
                    } else if matchToken(utf8, at: i, token: "{random}") {
                        appendRandomToken(to: &output)
                        i += 8
                        continue
                    }
                }
                appendSanitizedByte(b, to: &output)
                i += 1
            }
        }

        return finalizeSanitizedBaseName(&output)
    }

    @inline(__always)
    private static func matchToken(_ utf8: UnsafeBufferPointer<UInt8>, at index: Int, token: StaticString) -> Bool {
        let len = token.utf8CodeUnitCount
        guard index + len <= utf8.count else { return false }
        let tokenPtr = token.utf8Start
        for j in 1..<len {
            if utf8[index + j] != tokenPtr[j] { return false }
        }
        return true
    }

    @inline(__always)
    private static func appendSanitizedByte(_ b: UInt8, to out: inout [UInt8]) {
        if b == 0x2F || b == 0x3A || b == 0x00 { // '/', ':', '\0'
            out.append(0x2D) // '-'
        } else if b >= 0x20 {
            out.append(b)
        }
    }

    private static func sanitizedTokenBytes(_ name: String?) -> [UInt8] {
        guard var name, !name.isEmpty else { return [] }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(name.utf8.count)
        name.withUTF8 { utf8 in
            for b in utf8 {
                appendSanitizedByte(b, to: &bytes)
            }
        }
        return trimUTF8WhitespaceBytes(bytes)
    }

    private static func finalizeSanitizedBaseName(_ bytes: inout [UInt8]) -> String {
        guard !bytes.isEmpty else { return "" }

        // Check whether leading/trailing bytes are non-ASCII (rare Unicode whitespace).
        var start = 0
        var end = bytes.count
        var hasBoundaryNonASCII = false

        while start < end {
            let b = bytes[start]
            if b >= 0x80 { hasBoundaryNonASCII = true; break }
            if isASCIIWhitespace(b) { start += 1 } else { break }
        }
        while end > start {
            let b = bytes[end - 1]
            if b >= 0x80 { hasBoundaryNonASCII = true; break }
            if isASCIIWhitespace(b) || b == 0x2E { // whitespace or trailing '.'
                end -= 1
            } else {
                break
            }
        }

        if hasBoundaryNonASCII {
            var s = String(decoding: bytes[start..<end], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            while s.hasSuffix(".") {
                s.removeLast()
            }
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return capToByteLength(s, bytes: maxBaseNameUTF8Length)
        }

        guard start < end else { return "" }

        // Cap to maxBaseNameUTF8Length respecting UTF-8 scalar boundaries.
        if end - start > maxBaseNameUTF8Length {
            var cut = start + maxBaseNameUTF8Length
            // Back up if cut lands in the middle of a multi-byte UTF-8 continuation byte (10xxxxxx).
            while cut > start && (bytes[cut] & 0xC0) == 0x80 {
                cut -= 1
            }
            end = cut
            // Trim trailing whitespace after capping.
            while end > start {
                let b = bytes[end - 1]
                if b >= 0x80 {
                    return String(decoding: bytes[start..<end], as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if isASCIIWhitespace(b) { end -= 1 } else { break }
            }
        }

        guard start < end else { return "" }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    private static func trimUTF8WhitespaceBytes(_ bytes: [UInt8]) -> [UInt8] {
        var start = 0
        var end = bytes.count
        while start < end {
            let b = bytes[start]
            if b >= 0x80 {
                let s = String(decoding: bytes[start..<end], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return Array(s.utf8)
            }
            if isASCIIWhitespace(b) { start += 1 } else { break }
        }
        while end > start {
            let b = bytes[end - 1]
            if b >= 0x80 {
                let s = String(decoding: bytes[start..<end], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return Array(s.utf8)
            }
            if isASCIIWhitespace(b) { end -= 1 } else { break }
        }
        if start == 0 && end == bytes.count { return bytes }
        return Array(bytes[start..<end])
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    private static func capToByteLength(_ value: String, bytes: Int) -> String {
        guard value.utf8.count > bytes else { return value }
        var result = ""
        var usedBytes = 0
        for scalar in value.unicodeScalars {
            let scalarBytes = scalar.utf8.count
            guard usedBytes + scalarBytes <= bytes else { break }
            result.unicodeScalars.append(scalar)
            usedBytes += scalarBytes
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func appendRandomToken(length: Int = 8, to out: inout [UInt8]) {
        // Generate 64 random bits once (enough for 8 base-36 digits: 36^8 < 2^42).
        var rng = SystemRandomNumberGenerator()
        var value = rng.next()
        for _ in 0..<length {
            let idx = Int(value % 36)
            value /= 36
            out.append(randomAlphabetUTF8[idx])
        }
    }

    private static func defaultTemplate(for type: CaptureType) -> String {
        switch type {
        case .screenshot:
            defaultScreenshotTemplate
        case .recording:
            defaultRecordingTemplate
        }
    }

    private static func fallbackBaseName(for type: CaptureType) -> String {
        switch type {
        case .screenshot:
            "Capso Screenshot"
        case .recording:
            "Capso Recording"
        }
    }
}
