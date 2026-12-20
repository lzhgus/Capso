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

    private static let scriptStyleRegex = try! NSRegularExpression(
        pattern: #"<(script|style)\b[^>]*>.*?</\1\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let blockBreakRegex = try! NSRegularExpression(
        pattern: #"<\s*(br\s*/?|/\s*(p|div|li|h[1-6]|tr))\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let htmlTagRegex = try! NSRegularExpression(
        pattern: #"<[^>]+>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let namedHTMLEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"",
        "apos": "'", "#39": "'", "nbsp": " ",
    ]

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
        var text = replacingMatches(in: html, using: scriptStyleRegex, with: "")
        text = replacingMatches(in: text, using: blockBreakRegex, with: "\n")
        text = replacingMatches(in: text, using: htmlTagRegex, with: "")
        text = decodeHTMLEntities(in: text)

        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let result = lines.joined(separator: "\n")
        return result.isEmpty ? nil : result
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

    private static func replacingMatches(
        in string: String,
        using expression: NSRegularExpression,
        with replacement: String
    ) -> String {
        let range = NSRange(string.startIndex..., in: string)
        return expression.stringByReplacingMatches(
            in: string,
            range: range,
            withTemplate: replacement
        )
    }

    private static func decodeHTMLEntities(in string: String) -> String {
        var result = ""
        result.reserveCapacity(string.count)
        var index = string.startIndex
        while index < string.endIndex {
            guard string[index] == "&" else {
                result.append(string[index])
                index = string.index(after: index)
                continue
            }

            let entityStart = string.index(after: index)
            var cursor = entityStart
            var semicolon: String.Index?
            for _ in 0..<12 where cursor < string.endIndex {
                if string[cursor] == ";" {
                    semicolon = cursor
                    break
                }
                if string[cursor] == "&" { break }
                cursor = string.index(after: cursor)
            }
            guard let semicolon else {
                result.append(string[index])
                index = string.index(after: index)
                continue
            }

            let entity = String(string[entityStart..<semicolon])
            let decoded: String?
            if let named = namedHTMLEntities[entity.lowercased()] {
                decoded = named
            } else if entity.lowercased().hasPrefix("#x"),
                      let value = UInt32(entity.dropFirst(2), radix: 16),
                      let scalar = UnicodeScalar(value) {
                decoded = String(scalar)
            } else if entity.hasPrefix("#"),
                      let value = UInt32(entity.dropFirst()),
                      let scalar = UnicodeScalar(value) {
                decoded = String(scalar)
            } else {
                decoded = nil
            }

            if let decoded {
                result.append(decoded)
                index = string.index(after: semicolon)
            } else {
                result.append(string[index])
                index = string.index(after: index)
            }
        }
        return result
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
