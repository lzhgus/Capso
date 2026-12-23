import AppKit
import CoreGraphics
import ImageIO

public enum ClipboardPinContentResult: Sendable {
    case image(CGImage)
    case tooLarge
    case unsupported
}

@MainActor
public enum ClipboardPinContentReader {
    private static let padding = NSEdgeInsets(top: 24, left: 26, bottom: 24, right: 26)
    private static let maxTextLength = 100_000
    private static let maxRichDataSize = 4 * 1_024 * 1_024
    nonisolated private static let maxEncodedImageSize = 128 * 1_024 * 1_024
    nonisolated private static let maxImagePixelCount = 40_000_000
    nonisolated private static let maxImageDimension = 32_768

    private enum ImageReadResult: Sendable {
        case image(CGImage)
        case tooLarge
        case unsupported
    }

    private struct PasteboardImageSnapshot: Sendable {
        let primaryData: Data?
        let remainingTypeRawValues: [String]
        let foundOversizedData: Bool
    }

    private static let supportedImagePasteboardTypes: [NSPasteboard.PasteboardType] = [
        .png,
        NSPasteboard.PasteboardType("public.jpeg"),
        NSPasteboard.PasteboardType("public.heic"),
        NSPasteboard.PasteboardType("com.compuserve.gif"),
        .tiff,
    ]

    nonisolated static func isSafeImageDimensions(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0,
              width <= maxImageDimension, height <= maxImageDimension else {
            return false
        }
        return width <= maxImagePixelCount / height
    }

    static func attributedText(from pasteboard: NSPasteboard) -> NSAttributedString? {
        attributedText(
            rtfdData: pasteboard.data(forType: .rtfd),
            rtfData: pasteboard.data(forType: .rtf)
        )
    }

    private static func attributedText(rtfdData: Data?, rtfData: Data?) -> NSAttributedString? {
        for (data, documentType) in [
            (rtfdData, NSAttributedString.DocumentType.rtfd),
            (rtfData, NSAttributedString.DocumentType.rtf),
        ] {
            guard let data else { continue }
            if let attributed = try? NSAttributedString(
                data: data,
                options: [.documentType: documentType],
                documentAttributes: nil
            ) {
                return attributed
            }
        }
        return nil
    }

    static func htmlText(from pasteboard: NSPasteboard) -> String? {
        guard let html = pasteboard.string(forType: .html) else { return nil }
        return htmlText(fromHTML: html)
    }

    private static func htmlText(fromHTML html: String) -> String? {
        guard !html.isEmpty else { return nil }
        var htmlCopy = html
        let decodedBytes: [UInt8] = htmlCopy.withUTF8 { utf8 in
            let count = utf8.count
            var out: [UInt8] = []
            out.reserveCapacity(count)

            var i = 0
            while i < count {
                let b = utf8[i]
                if b == 0x3C { // '<'
                    // 1. Check for <script\b[^>]*>...</script\s*> or <style\b[^>]*>...</style\s*>
                    if let afterBlock = matchScriptOrStyleBlock(utf8, at: i) {
                        i = afterBlock
                        continue
                    }
                    // 2. Find closing '>' for <[^>]+>
                    var closeIdx = i + 1
                    while closeIdx < count && utf8[closeIdx] != 0x3E { // '>'
                        closeIdx += 1
                    }
                    if closeIdx < count && closeIdx > i + 1 {
                        if isBlockBreakTag(utf8, start: i + 1, end: closeIdx) {
                            out.append(0x0A) // '\n'
                        }
                        i = closeIdx + 1
                        continue
                    }
                    out.append(b)
                    i += 1
                } else if b == 0x26 { // '&'
                    if let nextIdx = decodeHTMLEntityAt(utf8, at: i, into: &out) {
                        i = nextIdx
                    } else {
                        out.append(0x26)
                        i += 1
                    }
                } else {
                    out.append(b)
                    i += 1
                }
            }
            return out
        }

        return compactHTMLOutputLines(decodedBytes)
    }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
    }

    @inline(__always)
    private static func isASCIIWordChar(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A)
            || (b >= 0x30 && b <= 0x39)
            || b == 0x5F
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    private static func matchASCIIPrefixCI(
        _ utf8: UnsafeBufferPointer<UInt8>,
        at index: Int,
        _ literal: StaticString
    ) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard index + len <= utf8.count else { return false }
        let ptr = literal.utf8Start
        for j in 0..<len {
            if asciiLower(utf8[index + j]) != ptr[j] { return false }
        }
        return true
    }

    private static func matchScriptOrStyleBlock(
        _ utf8: UnsafeBufferPointer<UInt8>,
        at openAngle: Int
    ) -> Int? {
        let count = utf8.count
        let tagStart = openAngle + 1
        let tagLiteral: StaticString
        let tagLen: Int
        if matchASCIIPrefixCI(utf8, at: tagStart, "script") {
            tagLiteral = "script"
            tagLen = 6
        } else if matchASCIIPrefixCI(utf8, at: tagStart, "style") {
            tagLiteral = "style"
            tagLen = 5
        } else {
            return nil
        }

        let afterName = tagStart + tagLen
        // Require word boundary \b after tag name.
        if afterName < count && isASCIIWordChar(utf8[afterName]) {
            return nil
        }

        // Find end of opening tag `[^>]*>`
        var cursor = afterName
        while cursor < count && utf8[cursor] != 0x3E {
            cursor += 1
        }
        guard cursor < count else { return nil }
        cursor += 1 // past '>'

        // Find matching closing `</script\s*>` or `</style\s*>`
        while cursor + 2 + tagLen < count {
            if utf8[cursor] == 0x3C && utf8[cursor + 1] == 0x2F // "</"
                && matchASCIIPrefixCI(utf8, at: cursor + 2, tagLiteral) {
                var end = cursor + 2 + tagLen
                while end < count && isASCIIWhitespace(utf8[end]) {
                    end += 1
                }
                if end < count && utf8[end] == 0x3E { // '>'
                    return end + 1
                }
            }
            cursor += 1
        }
        return nil
    }

    /// Matches `<\s*(br\s*/?|/\s*(p|div|li|h[1-6]|tr))\s*>` given bytes inside `<...>`.
    private static func isBlockBreakTag(
        _ utf8: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> Bool {
        var s = start
        var e = end
        while s < e && isASCIIWhitespace(utf8[s]) { s += 1 }
        while e > s && isASCIIWhitespace(utf8[e - 1]) { e -= 1 }
        guard s < e else { return false }

        let first = utf8[s]
        if first == 0x2F { // '/'
            s += 1
            while s < e && isASCIIWhitespace(utf8[s]) { s += 1 }
            let len = e - s
            if len == 1 {
                return asciiLower(utf8[s]) == 0x70 // 'p'
            } else if len == 2 {
                let c0 = asciiLower(utf8[s])
                let c1 = asciiLower(utf8[s + 1])
                if c0 == 0x6C && c1 == 0x69 { return true } // "li"
                if c0 == 0x74 && c1 == 0x72 { return true } // "tr"
                if c0 == 0x68 && c1 >= 0x31 && c1 <= 0x36 { return true } // "h1".."h6"
                return false
            } else if len == 3 {
                return asciiLower(utf8[s]) == 0x64
                    && asciiLower(utf8[s + 1]) == 0x69
                    && asciiLower(utf8[s + 2]) == 0x76 // "div"
            }
            return false
        } else if asciiLower(first) == 0x62 && s + 1 < e && asciiLower(utf8[s + 1]) == 0x72 { // "br"
            var rest = s + 2
            while rest < e && isASCIIWhitespace(utf8[rest]) { rest += 1 }
            if rest == e { return true }
            if rest + 1 == e && utf8[rest] == 0x2F { return true } // "br/"
            return false
        }
        return false
    }

    /// Decodes an HTML entity starting at `&` (`index`). Returns the index after `;` if decoded.
    private static func decodeHTMLEntityAt(
        _ utf8: UnsafeBufferPointer<UInt8>,
        at index: Int,
        into out: inout [UInt8]
    ) -> Int? {
        let count = utf8.count
        let entityStart = index + 1
        let limit = min(count, entityStart + 12)
        var semi = -1
        var cursor = entityStart
        while cursor < limit {
            let c = utf8[cursor]
            if c == 0x3B { // ';'
                semi = cursor
                break
            }
            if c == 0x26 { // '&'
                return nil
            }
            cursor += 1
        }
        guard semi > entityStart else { return nil }
        let len = semi - entityStart

        if utf8[entityStart] == 0x23 { // '#'
            if len >= 2 && (utf8[entityStart + 1] == 0x78 || utf8[entityStart + 1] == 0x58) {
                // Hex numeric entity: #x...
                guard len > 2 else { return nil }
                var value: UInt32 = 0
                for j in (entityStart + 2)..<semi {
                    let c = utf8[j]
                    let digit: UInt32
                    if c >= 0x30 && c <= 0x39 {
                        digit = UInt32(c - 0x30)
                    } else if c >= 0x41 && c <= 0x46 {
                        digit = UInt32(c - 0x41 + 10)
                    } else if c >= 0x61 && c <= 0x66 {
                        digit = UInt32(c - 0x61 + 10)
                    } else {
                        return nil
                    }
                    if value > 0x10FFFF { return nil }
                    value = (value << 4) | digit
                }
                guard let scalar = UnicodeScalar(value) else { return nil }
                appendUTF8(scalar, to: &out)
                return semi + 1
            } else {
                // Decimal numeric entity: #...
                guard len >= 2 else { return nil }
                var value: UInt32 = 0
                for j in (entityStart + 1)..<semi {
                    let c = utf8[j]
                    guard c >= 0x30 && c <= 0x39 else { return nil }
                    if value > 0x10FFFF { return nil }
                    value = value * 10 + UInt32(c - 0x30)
                }
                guard let scalar = UnicodeScalar(value) else { return nil }
                appendUTF8(scalar, to: &out)
                return semi + 1
            }
        }

        // Named entities (case-insensitive): amp, lt, gt, quot, apos, nbsp
        switch len {
        case 2:
            let c0 = asciiLower(utf8[entityStart])
            let c1 = asciiLower(utf8[entityStart + 1])
            if c0 == 0x6C && c1 == 0x74 { out.append(0x3C); return semi + 1 } // lt -> '<'
            if c0 == 0x67 && c1 == 0x74 { out.append(0x3E); return semi + 1 } // gt -> '>'
        case 3:
            if asciiLower(utf8[entityStart]) == 0x61
                && asciiLower(utf8[entityStart + 1]) == 0x6D
                && asciiLower(utf8[entityStart + 2]) == 0x70 { // amp
                out.append(0x26)
                return semi + 1
            }
        case 4:
            let c0 = asciiLower(utf8[entityStart])
            let c1 = asciiLower(utf8[entityStart + 1])
            let c2 = asciiLower(utf8[entityStart + 2])
            let c3 = asciiLower(utf8[entityStart + 3])
            if c0 == 0x71 && c1 == 0x75 && c2 == 0x6F && c3 == 0x74 { out.append(0x22); return semi + 1 } // quot
            if c0 == 0x61 && c1 == 0x70 && c2 == 0x6F && c3 == 0x73 { out.append(0x27); return semi + 1 } // apos
            if c0 == 0x6E && c1 == 0x62 && c2 == 0x73 && c3 == 0x70 { out.append(0x20); return semi + 1 } // nbsp
        default:
            break
        }
        return nil
    }

    @inline(__always)
    private static func appendUTF8(_ scalar: UnicodeScalar, to out: inout [UInt8]) {
        let v = scalar.value
        if v < 0x80 {
            out.append(UInt8(v))
        } else if v < 0x800 {
            out.append(UInt8(0xC0 | (v >> 6)))
            out.append(UInt8(0x80 | (v & 0x3F)))
        } else if v < 0x10000 {
            out.append(UInt8(0xE0 | (v >> 12)))
            out.append(UInt8(0x80 | ((v >> 6) & 0x3F)))
            out.append(UInt8(0x80 | (v & 0x3F)))
        } else {
            out.append(UInt8(0xF0 | (v >> 18)))
            out.append(UInt8(0x80 | ((v >> 12) & 0x3F)))
            out.append(UInt8(0x80 | ((v >> 6) & 0x3F)))
            out.append(UInt8(0x80 | (v & 0x3F)))
        }
    }

    /// Splits by newlines, trims each line's whitespace, drops empty lines, and joins with `\n`.
    /// Handles both ASCII and Unicode newlines/whitespace in a single pass without per-line `String` allocations.
    private static func compactHTMLOutputLines(_ bytes: [UInt8]) -> String? {
        guard !bytes.isEmpty else { return nil }
        var compacted: [UInt8] = []
        compacted.reserveCapacity(bytes.count)
        let count = bytes.count
        var lineStart = 0

        func flushLine(from rawStart: Int, to rawEnd: Int) {
            var s = rawStart
            var e = rawEnd
            while s < e && isASCIIWhitespace(bytes[s]) { s += 1 }
            while e > s && isASCIIWhitespace(bytes[e - 1]) { e -= 1 }
            guard s < e else { return }

            // Only invoke CharacterSet trimming if a boundary byte is non-ASCII (e.g. U+00A0 NBSP or U+3000).
            if bytes[s] >= 0x80 || bytes[e - 1] >= 0x80 {
                let trimmed = String(decoding: bytes[s..<e], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                if !compacted.isEmpty {
                    compacted.append(0x0A)
                }
                compacted.append(contentsOf: trimmed.utf8)
                return
            }

            if !compacted.isEmpty {
                compacted.append(0x0A)
            }
            compacted.append(contentsOf: bytes[s..<e])
        }

        var i = 0
        while i < count {
            let b = bytes[i]
            if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                flushLine(from: lineStart, to: i)
                if b == 0x0D && i + 1 < count && bytes[i + 1] == 0x0A {
                    i += 2
                } else {
                    i += 1
                }
                lineStart = i
            } else if b == 0xC2 && i + 1 < count && bytes[i + 1] == 0x85 {
                // U+0085 NEXT LINE (NEL)
                flushLine(from: lineStart, to: i)
                i += 2
                lineStart = i
            } else if b == 0xE2 && i + 2 < count && bytes[i + 1] == 0x80
                && (bytes[i + 2] == 0xA8 || bytes[i + 2] == 0xA9) {
                // U+2028 LINE SEPARATOR or U+2029 PARAGRAPH SEPARATOR
                flushLine(from: lineStart, to: i)
                i += 3
                lineStart = i
            } else {
                i += 1
            }
        }
        flushLine(from: lineStart, to: count)
        guard !compacted.isEmpty else { return nil }
        return String(decoding: compacted, as: UTF8.self)
    }

    static func fileListText(from pasteboard: NSPasteboard) -> String? {
        fileListText(for: fileURLs(from: pasteboard))
    }

    private static func fileListText(for urls: [URL]) -> String? {
        guard !urls.isEmpty else { return nil }

        let displayed = urls.prefix(100).map { url in
            "\(url.lastPathComponent)\n\(url.path)"
        }
        var lines = displayed.joined(separator: "\n\n")
        if urls.count > displayed.count {
            lines += "\n\n+\(urls.count - displayed.count) more"
        }
        return lines
    }

    private static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        return pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: options
        ) as? [URL] ?? []
    }

    public static func render(
        from pasteboard: NSPasteboard = .general,
        visibleFrame: CGRect? = nil
    ) -> ClipboardPinContentResult {
        let rtfdData = pasteboard.data(forType: .rtfd)
        let rtfData = pasteboard.data(forType: .rtf)
        let htmlData = pasteboard.data(forType: .html)
        let plainString = pasteboard.string(forType: .string)

        if (rtfdData?.count ?? 0) > maxRichDataSize
            || (rtfData?.count ?? 0) > maxRichDataSize
            || (htmlData?.count ?? 0) > maxRichDataSize
            || (plainString?.utf16.count ?? 0) > maxTextLength {
            return .tooLarge
        }

        let urls = fileURLs(from: pasteboard)
        if urls.count == 1, ImageFileReader.isSupported(urls[0]) {
            switch readImage(at: urls[0]) {
            case let .image(image): return .image(image)
            case .tooLarge: return .tooLarge
            case .unsupported: break
            }
        }
        if !urls.isEmpty,
           let text = fileListText(for: urls),
           let image = renderCard(plainAttributedString(text), visibleFrame: visibleFrame) {
            return .image(image)
        }

        if let attributed = attributedText(rtfdData: rtfdData, rtfData: rtfData) {
            let content = attributed.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !content.isEmpty {
                guard attributed.length <= maxTextLength else { return .tooLarge }
                if let image = renderCard(attributed, visibleFrame: visibleFrame) {
                    return .image(image)
                }
            }
        }

        switch readImage(from: pasteboard) {
        case let .image(image): return .image(image)
        case .tooLarge: return .tooLarge
        case .unsupported: break
        }

        if let html = htmlData.flatMap({ String(data: $0, encoding: .utf8) }) ?? pasteboard.string(forType: .html),
           let text = htmlText(fromHTML: html) {
            guard text.utf16.count <= maxTextLength else { return .tooLarge }
            if let image = renderCard(plainAttributedString(text), visibleFrame: visibleFrame) {
                return .image(image)
            }
        }

        guard let text = plainString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return .unsupported
        }

        let pathURL = URL(fileURLWithPath: text)
        if text.hasPrefix("/"), ImageFileReader.isSupported(pathURL) {
            switch readImage(at: pathURL) {
            case let .image(image): return .image(image)
            case .tooLarge: return .tooLarge
            case .unsupported: break
            }
        }

        if let color = clipboardColor(from: text),
           let image = renderColorCard(color: color, label: text) {
            return .image(image)
        }

        guard let image = renderCard(plainAttributedString(text), visibleFrame: visibleFrame) else {
            return .unsupported
        }
        return .image(image)
    }

    /// Asynchronous variant of `render(from:visibleFrame:)` that freezes
    /// immutable pasteboard payloads and `changeCount` on `@MainActor` before
    /// crossing any `await`, then performs ImageIO decoding and file inspection
    /// off the main thread without re-reading changed pasteboard contents.
    public static func renderAsync(
        from pasteboard: NSPasteboard = .general,
        visibleFrame: CGRect? = nil,
        priority: TaskPriority = .userInitiated
    ) async -> ClipboardPinContentResult {
        await renderAsync(
            from: pasteboard,
            visibleFrame: visibleFrame,
            priority: priority,
            readFileOverride: nil,
            decodeDataOverride: nil
        )
    }

    static func renderAsync(
        from pasteboard: NSPasteboard = .general,
        visibleFrame: CGRect? = nil,
        priority: TaskPriority = .userInitiated,
        readFileOverride: (@Sendable (URL) async -> CGImage?)?,
        decodeDataOverride: (@Sendable (Data) async -> CGImage?)?
    ) async -> ClipboardPinContentResult {
        let resolvedVisibleFrame = visibleFrame ?? NSScreen.main?.visibleFrame
        let initialChangeCount = pasteboard.changeCount
        let rtfdData = pasteboard.data(forType: .rtfd)
        let rtfData = pasteboard.data(forType: .rtf)
        let htmlData = pasteboard.data(forType: .html)
        let plainString = pasteboard.string(forType: .string)

        if (rtfdData?.count ?? 0) > maxRichDataSize
            || (rtfData?.count ?? 0) > maxRichDataSize
            || (htmlData?.count ?? 0) > maxRichDataSize
            || (plainString?.utf16.count ?? 0) > maxTextLength {
            return .tooLarge
        }

        // Freeze HTML fallback string before crossing any `await`.
        let htmlString = htmlData.flatMap { String(data: $0, encoding: .utf8) }
            ?? pasteboard.string(forType: .html)
        let urls = fileURLs(from: pasteboard)
        guard pasteboard.changeCount == initialChangeCount else {
            return .unsupported
        }

        if urls.count == 1, ImageFileReader.isSupported(urls[0]) {
            let fileURL = urls[0]
            let imageResult: ImageReadResult
            if let readFileOverride {
                if let image = await readFileOverride(fileURL) {
                    imageResult = .image(image)
                } else {
                    imageResult = .unsupported
                }
            } else {
                imageResult = await Task.detached(priority: priority) {
                    Self.readImage(at: fileURL)
                }.value
            }
            switch imageResult {
            case let .image(image): return .image(image)
            case .tooLarge: return .tooLarge
            case .unsupported: break
            }
        }
        if !urls.isEmpty,
           let text = fileListText(for: urls),
           let image = renderCard(plainAttributedString(text), visibleFrame: resolvedVisibleFrame) {
            return .image(image)
        }

        if let attributed = attributedText(rtfdData: rtfdData, rtfData: rtfData) {
            let content = attributed.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !content.isEmpty {
                guard attributed.length <= maxTextLength else { return .tooLarge }
                if let image = renderCard(attributed, visibleFrame: resolvedVisibleFrame) {
                    return .image(image)
                }
            }
        }

        // Only snapshot pasteboard image representations if the pasteboard has not
        // changed since our initial snapshot.
        if pasteboard.changeCount == initialChangeCount,
           let imageSnapshot = snapshotPrimaryImageCandidate(
               from: pasteboard,
               initialChangeCount: initialChangeCount
           ) {
            var foundOversizedData = imageSnapshot.foundOversizedData

            if let primaryData = imageSnapshot.primaryData {
                let primaryResult = await decodeImageDataAsync(
                    primaryData,
                    priority: priority,
                    decodeDataOverride: decodeDataOverride
                )
                switch primaryResult {
                case let .image(image): return .image(image)
                case .tooLarge: foundOversizedData = true
                case .unsupported: break
                }
            }

            // Fallback to lower-priority representations only while changeCount is unchanged.
            for rawType in imageSnapshot.remainingTypeRawValues {
                guard pasteboard.changeCount == initialChangeCount else { break }
                let type = NSPasteboard.PasteboardType(rawType)
                guard let data = pasteboard.data(forType: type) else { continue }
                guard pasteboard.changeCount == initialChangeCount else { break }
                guard data.count <= maxEncodedImageSize else {
                    foundOversizedData = true
                    continue
                }
                let fallbackResult = await decodeImageDataAsync(
                    data,
                    priority: priority,
                    decodeDataOverride: decodeDataOverride
                )
                switch fallbackResult {
                case let .image(image): return .image(image)
                case .tooLarge: foundOversizedData = true
                case .unsupported: continue
                }
            }

            if foundOversizedData {
                return .tooLarge
            }
        }

        if let html = htmlString,
           let text = htmlText(fromHTML: html) {
            guard text.utf16.count <= maxTextLength else { return .tooLarge }
            if let image = renderCard(plainAttributedString(text), visibleFrame: resolvedVisibleFrame) {
                return .image(image)
            }
        }

        guard let text = plainString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return .unsupported
        }

        let pathURL = URL(fileURLWithPath: text)
        if text.hasPrefix("/"), ImageFileReader.isSupported(pathURL) {
            let imageResult: ImageReadResult
            if let readFileOverride {
                if let image = await readFileOverride(pathURL) {
                    imageResult = .image(image)
                } else {
                    imageResult = .unsupported
                }
            } else {
                imageResult = await Task.detached(priority: priority) {
                    Self.readImage(at: pathURL)
                }.value
            }
            switch imageResult {
            case let .image(image): return .image(image)
            case .tooLarge: return .tooLarge
            case .unsupported: break
            }
        }

        if let color = clipboardColor(from: text),
           let image = renderColorCard(color: color, label: text) {
            return .image(image)
        }

        guard let image = renderCard(plainAttributedString(text), visibleFrame: resolvedVisibleFrame) else {
            return .unsupported
        }
        return .image(image)
    }

    private static func snapshotPrimaryImageCandidate(
        from pasteboard: NSPasteboard,
        initialChangeCount: Int
    ) -> PasteboardImageSnapshot? {
        guard pasteboard.changeCount == initialChangeCount else { return nil }
        let available = Set(pasteboard.types ?? [])
        let matchingTypes = supportedImagePasteboardTypes.filter { available.isEmpty || available.contains($0) }
        var primaryData: Data?
        var remainingTypeRawValues: [String] = []
        var foundOversizedData = false

        for (index, type) in matchingTypes.enumerated() {
            guard pasteboard.changeCount == initialChangeCount else { return nil }
            guard let data = pasteboard.data(forType: type) else { continue }
            guard pasteboard.changeCount == initialChangeCount else { return nil }
            guard data.count <= maxEncodedImageSize else {
                foundOversizedData = true
                continue
            }
            primaryData = data
            remainingTypeRawValues = matchingTypes.dropFirst(index + 1).map(\.rawValue)
            break
        }

        guard pasteboard.changeCount == initialChangeCount else { return nil }
        return PasteboardImageSnapshot(
            primaryData: primaryData,
            remainingTypeRawValues: remainingTypeRawValues,
            foundOversizedData: foundOversizedData
        )
    }

    private static func decodeImageDataAsync(
        _ data: Data,
        priority: TaskPriority,
        decodeDataOverride: (@Sendable (Data) async -> CGImage?)?
    ) async -> ImageReadResult {
        if let decodeDataOverride {
            if let image = await decodeDataOverride(data) {
                return .image(image)
            }
            return .unsupported
        }
        return await Task.detached(priority: priority) {
            Self.decodeImageData(data)
        }.value
    }

    nonisolated private static func readImage(at url: URL) -> ImageReadResult {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true,
              let fileSize = values.fileSize else {
            return .unsupported
        }
        guard fileSize <= maxEncodedImageSize else { return .tooLarge }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return .unsupported
        }
        return readImage(from: source)
    }

    private static func readImage(from pasteboard: NSPasteboard) -> ImageReadResult {
        let available = Set(pasteboard.types ?? [])
        var foundOversizedData = false
        for type in supportedImagePasteboardTypes where available.isEmpty || available.contains(type) {
            guard let data = pasteboard.data(forType: type) else { continue }
            guard data.count <= maxEncodedImageSize else {
                foundOversizedData = true
                continue
            }
            switch decodeImageData(data) {
            case let .image(image): return .image(image)
            case .tooLarge: foundOversizedData = true
            case .unsupported: continue
            }
        }
        return foundOversizedData ? .tooLarge : .unsupported
    }

    nonisolated private static func decodeImageData(_ data: Data) -> ImageReadResult {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return .unsupported
        }
        return readImage(from: source)
    }

    nonisolated private static func readImage(from source: CGImageSource) -> ImageReadResult {
        guard CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
            return .unsupported
        }
        guard isSafeImageDimensions(width: width, height: height) else { return .tooLarge }

        let options = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldAllowFloat: false,
        ] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              isSafeImageDimensions(width: image.width, height: image.height) else {
            return .unsupported
        }
        return .image(image)
    }

    private static func plainAttributedString(_ text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 18, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        )
    }

    private static func renderCard(
        _ attributed: NSAttributedString,
        visibleFrame: CGRect?
    ) -> CGImage? {
        let screenFrame = visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let maxContentWidth = max(320, min(760, screenFrame.width * 0.72))
        let measured = attributed.boundingRect(
            with: NSSize(width: maxContentWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let maxWidth = ceil(maxContentWidth + padding.left + padding.right)
        let width = min(maxWidth, max(320, ceil(measured.width + padding.left + padding.right)))
        let height = min(8_000, max(120, ceil(measured.height + padding.top + padding.bottom)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: Int(width),
                height: Int(height),
                bitsPerComponent: 8,
                bytesPerRow: Int(width) * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        context.translateBy(x: 0, y: height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }

        NSColor.textBackgroundColor.usingColorSpace(.sRGB)?.setFill()
        NSBezierPath(
            roundedRect: NSRect(x: 0, y: 0, width: width, height: height),
            xRadius: 14,
            yRadius: 14
        ).fill()
        attributed.draw(
            with: NSRect(
                x: padding.left,
                y: padding.top,
                width: width - padding.left - padding.right,
                height: height - padding.top - padding.bottom
            ),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return context.makeImage()
    }

    private static func clipboardColor(from text: String) -> NSColor? {
        if let hexadecimal = hexadecimalColor(from: text) {
            return hexadecimal
        }

        let lowercased = text.lowercased()
        let components: Substring
        if lowercased.hasPrefix("rgb("), lowercased.hasSuffix(")") {
            components = lowercased.dropFirst(4).dropLast()
        } else {
            components = Substring(lowercased)
        }
        let values = components.split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard values.count == 3, values.allSatisfy({ (0...255).contains($0) }) else { return nil }
        let divisor = values.allSatisfy({ $0 <= 1 }) ? 1.0 : 255.0
        return NSColor(
            srgbRed: values[0] / divisor,
            green: values[1] / divisor,
            blue: values[2] / divisor,
            alpha: 1
        )
    }

    private static func hexadecimalColor(from text: String) -> NSColor? {
        guard text.hasPrefix("#") else { return nil }
        let hex = String(text.dropFirst())
        guard hex.count == 6, let value = UInt64(hex, radix: 16) else { return nil }
        return NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    private static func renderColorCard(color: NSColor, label: String) -> CGImage? {
        let width = 360
        let height = 180
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let srgb = color.usingColorSpace(.sRGB) else {
            return nil
        }

        context.setFillColor(srgb.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }

        let foreground: NSColor = srgb.brightnessComponent > 0.58 ? .black : .white
        NSString(string: label.uppercased()).draw(
            at: NSPoint(x: 24, y: height - 52),
            withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 22, weight: .semibold),
                .foregroundColor: foreground,
            ]
        )
        return context.makeImage()
    }
}
