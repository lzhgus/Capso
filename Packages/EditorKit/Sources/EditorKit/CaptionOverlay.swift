// Packages/EditorKit/Sources/EditorKit/CaptionOverlay.swift

import CoreGraphics
import CoreImage
import CoreText
import Foundation
import os

// MARK: - Model

/// One caption, timed against the source recording.
public struct CaptionCue: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var text: String

    public init(id: UUID = UUID(), startTime: TimeInterval, endTime: TimeInterval, text: String) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
    }

    public var duration: TimeInterval { max(0, endTime - startTime) }

    var isShowable: Bool {
        endTime > startTime && text.contains { !$0.isWhitespace }
    }
}

public enum CaptionPosition: String, Codable, CaseIterable, Sendable {
    case bottom
    case top
}

public enum CaptionSize: String, Codable, CaseIterable, Sendable {
    case small
    case medium
    case large

    /// Font size relative to the canvas's short side.
    var fontFraction: CGFloat {
        switch self {
        case .small: 0.026
        case .medium: 0.034
        case .large: 0.044
        }
    }
}

public enum CaptionAppearance: String, Codable, CaseIterable, Sendable {
    case pill
    case outline
    case light
}

/// How captions are drawn over the recording.
public struct CaptionStyle: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var position: CaptionPosition
    public var size: CaptionSize
    public var appearance: CaptionAppearance

    public init(
        enabled: Bool = true,
        position: CaptionPosition = .bottom,
        size: CaptionSize = .medium,
        appearance: CaptionAppearance = .pill
    ) {
        self.enabled = enabled
        self.position = position
        self.size = size
        self.appearance = appearance
    }

    public static let `default` = CaptionStyle()

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = Self.default
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
        position = try c.decodeIfPresent(CaptionPosition.self, forKey: .position) ?? fallback.position
        size = try c.decodeIfPresent(CaptionSize.self, forKey: .size) ?? fallback.size
        appearance = try c.decodeIfPresent(CaptionAppearance.self, forKey: .appearance) ?? fallback.appearance
    }
}

// MARK: - Subtitle files

public enum SubtitleFormat: String, Sendable {
    case srt
    case vtt
}

/// Reads and writes SubRip and WebVTT files.
public enum SubtitleFileCodec {
    /// Recognizes the format by itself. Whatever isn't a valid cue is skipped.
    public static func parse(_ content: String) -> [CaptionCue] {
        var normalized = content
        if normalized.utf8.contains(0xEF) && normalized.contains("\u{FEFF}") {
            normalized = normalized.replacingOccurrences(of: "\u{FEFF}", with: "")
        }
        if normalized.utf8.contains(UInt8(ascii: "\r")) {
            normalized = normalized
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        }
        let isVTT = normalized.hasPrefix("WEBVTT")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            .map { trimHorizontalWhitespace($0) }

        var cues: [CaptionCue] = []
        var index = 0
        while index < lines.count {
            guard let (start, end) = timing(lines[index]) else {
                index += 1
                continue
            }
            index += 1
            var text: [Substring] = []
            while index < lines.count, !lines[index].isEmpty, timing(lines[index]) == nil {
                text.append(lines[index])
                index += 1
            }
            // Without a blank line in between, the next cue's number ends up in this one's text.
            if index < lines.count, !lines[index].isEmpty, let last = text.last, last.allSatisfy(isDigit) {
                text.removeLast()
            }
            var plainLines: [String] = []
            plainLines.reserveCapacity(text.count)
            for line in text {
                let cleaned = plainText(line, isVTT: isVTT)
                if !cleaned.isEmpty { plainLines.append(cleaned) }
            }
            let joined = plainLines.count == 1 ? plainLines[0] : plainLines.joined(separator: "\n")
            let cue = CaptionCue(startTime: start, endTime: end, text: joined)
            if cue.isShowable { cues.append(cue) }
        }
        return cues.sorted { $0.startTime < $1.startTime }
    }

    public static func serialize(_ cues: [CaptionCue], format: SubtitleFormat) -> String {
        let blocks = cues
            .filter { $0.isShowable && milliseconds($0.endTime) > milliseconds($0.startTime) }
            .sorted { $0.startTime < $1.startTime }
            .enumerated()
            .map { index, cue in
                // A blank line would end the cue.
                var text = cue.text.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                let times = [cue.startTime, cue.endTime].map { timestamp($0, format: format) }.joined(separator: " --> ")
                switch format {
                case .srt:
                    return "\(index + 1)\n\(times)\n\(text)\n\n"
                case .vtt:
                    for (character, entity) in entities { text = text.replacingOccurrences(of: character, with: entity) }
                    return "\(times)\n\(text)\n\n"
                }
            }
        return (format == .vtt ? "WEBVTT\n\n" : "") + blocks.joined()
    }

    /// Moves cues from the source's time to that of the edited recording. Both sides of a cut meet
    /// there, so a cue reaching across one stays whole. Cues that are cut out entirely are dropped.
    public static func remapForExport(_ cues: [CaptionCue], speedMap: TimelineSpeedMap) -> [CaptionCue] {
        cues.compactMap { cue in
            var cue = cue
            cue.startTime = speedMap.effectiveTime(forSourceTime: cue.startTime)
            cue.endTime = speedMap.effectiveTime(forSourceTime: cue.endTime)
            return cue.isShowable && cue.duration >= 0.001 ? cue : nil
        }
        .sorted { $0.startTime < $1.startTime }
    }

    // MARK: - Times

    @inline(__always)
    private static func trimHorizontalWhitespace(_ s: Substring) -> Substring {
        var start = s.startIndex
        var end = s.endIndex
        let utf8 = s.utf8
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 {
                start = utf8.index(after: start)
            } else if b >= 0x80 && s[start].isWhitespace {
                start = s.index(after: start)
            } else {
                break
            }
        }
        while end > start {
            let prevUTF8 = utf8.index(before: end)
            let b = utf8[prevUTF8]
            if b == 0x20 || b == 0x09 {
                end = prevUTF8
            } else if b >= 0x80 {
                let prevChar = s.index(before: end)
                if s[prevChar].isWhitespace {
                    end = prevChar
                } else {
                    break
                }
            } else {
                break
            }
        }
        return s[start..<end]
    }

    /// Reads `start --> end`, ignoring any settings behind it, without Foundation NSString bridging.
    private static func timing(_ line: Substring) -> (start: TimeInterval, end: TimeInterval)? {
        let utf8 = line.utf8
        guard utf8.count >= 9 else { return nil } // minimum: "0:0-->0:0"
        // Fast UTF-8 scan for "-->"
        var idx = utf8.startIndex
        let endIdx = utf8.endIndex
        var arrowStart: String.Index?
        while idx < endIdx {
            if utf8[idx] == 0x2D { // '-'
                let i1 = utf8.index(after: idx)
                if i1 < endIdx && utf8[i1] == 0x2D {
                    let i2 = utf8.index(after: i1)
                    if i2 < endIdx && utf8[i2] == 0x3E { // '>'
                        arrowStart = idx
                        break
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        guard let arrowLower = arrowStart else { return nil }
        let arrowUpper = utf8.index(arrowLower, offsetBy: 3)

        let startSlice = trimHorizontalWhitespace(line[..<arrowLower])
        guard let start = seconds(startSlice) else { return nil }

        // Extract first non-whitespace token after "-->" (ASCII fast path + Unicode whitespace parity
        // with `split(whereSeparator: \.isWhitespace)`, e.g. U+00A0 NBSP / U+3000 ideographic space).
        var endTokenStart = arrowUpper
        while endTokenStart < endIdx {
            let b = utf8[endTokenStart]
            if b == 0x20 || b == 0x09 || (b >= 0x0A && b <= 0x0D) {
                endTokenStart = utf8.index(after: endTokenStart)
            } else if b >= 0x80 && line[endTokenStart].isWhitespace {
                endTokenStart = line.index(after: endTokenStart)
            } else {
                break
            }
        }
        var endTokenEnd = endTokenStart
        while endTokenEnd < endIdx {
            let b = utf8[endTokenEnd]
            if b == 0x20 || b == 0x09 || (b >= 0x0A && b <= 0x0D) {
                break
            } else if b >= 0x80 {
                if line[endTokenEnd].isWhitespace {
                    break
                }
                endTokenEnd = line.index(after: endTokenEnd)
            } else {
                endTokenEnd = utf8.index(after: endTokenEnd)
            }
        }
        guard endTokenStart < endTokenEnd,
              let end = seconds(line[endTokenStart..<endTokenEnd]) else { return nil }
        return (start, end)
    }

    /// Zero-allocation ASCII parser for `HH:MM:SS,mmm` (with `,` or `.` and optional hours).
    private static func seconds(_ timestamp: Substring) -> TimeInterval? {
        let utf8 = timestamp.utf8
        guard !utf8.isEmpty else { return nil }

        // Split on ':' into 2 or 3 numeric parts directly over UTF-8 indices.
        let part1Start = utf8.startIndex
        var colon1: String.Index?
        var colon2: String.Index?
        var idx = part1Start
        let end = utf8.endIndex
        while idx < end {
            if utf8[idx] == 0x3A { // ':'
                if colon1 == nil {
                    colon1 = idx
                } else if colon2 == nil {
                    colon2 = idx
                } else {
                    return nil // > 3 fields
                }
            }
            idx = utf8.index(after: idx)
        }
        guard let c1 = colon1 else { return nil }

        @inline(__always)
        func parseIntField(_ from: String.Index, _ to: String.Index) -> Double? {
            var count = 0
            var value = 0
            var cur = from
            while cur < to {
                let b = utf8[cur]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                value = value * 10 + Int(b - 0x30)
                count += 1
                if count > 4 { return nil }
                cur = utf8.index(after: cur)
            }
            guard count >= 1 else { return nil }
            return Double(value)
        }

        @inline(__always)
        func parseSecondsField(_ from: String.Index, _ to: String.Index) -> Double? {
            guard from < to else { return nil }
            let first = utf8[from]
            guard first >= 0x30 && first <= 0x39 else { return nil }
            var intPart: Double = 0
            var fracPart: Double = 0
            var fracScale: Double = 0.1
            var sawDecimal = false
            var cur = from
            while cur < to {
                let b = utf8[cur]
                if b >= 0x30 && b <= 0x39 {
                    let digit = Double(b - 0x30)
                    if sawDecimal {
                        fracPart += digit * fracScale
                        fracScale *= 0.1
                    } else {
                        intPart = intPart * 10 + digit
                    }
                } else if b == 0x2E || b == 0x2C { // '.' or ','
                    guard !sawDecimal else { return nil }
                    sawDecimal = true
                } else {
                    return nil
                }
                cur = utf8.index(after: cur)
            }
            let total = intPart + fracPart
            return total < 60 ? total : nil
        }

        if let c2 = colon2 {
            // HH:MM:SS.mmm
            guard let hours = parseIntField(part1Start, c1),
                  let minutes = parseIntField(utf8.index(after: c1), c2),
                  minutes < 60,
                  let secs = parseSecondsField(utf8.index(after: c2), end) else { return nil }
            return hours * 3600 + minutes * 60 + secs
        } else {
            // MM:SS.mmm
            guard let minutes = parseIntField(part1Start, c1),
                  let secs = parseSecondsField(utf8.index(after: c1), end) else { return nil }
            return minutes * 60 + secs
        }
    }

    private static func isDigit(_ character: Character) -> Bool { ("0"..."9").contains(character) }

    private static func milliseconds(_ time: TimeInterval) -> Int {
        Int((min(max(0, time), 9_999 * 3600) * 1000).rounded())
    }

    private static func timestamp(_ time: TimeInterval, format: SubtitleFormat) -> String {
        let total = milliseconds(time)
        return String(
            format: "%02d:%02d:%02d%@%03d",
            total / 3_600_000, total / 60_000 % 60, total / 1000 % 60, format == .srt ? "," : ".", total % 1000
        )
    }

    // MARK: - Text

    /// `&` comes first, so that the other entities aren't escaped again.
    private static let entities = [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;")]

    /// Precompiled tag/karaoke/SubRip-positioning regex (avoids recompiling NSRegularExpression on every line).
    private static let tagStripRegex = try! NSRegularExpression(
        pattern: #"</?(?:i|b|u|s|em|strong|font|span|c|v|lang|ruby|rt|br)(?:[\s./][^<>]*)?>|<[\d:.]+>|\{\\[^}]*\}"#,
        options: [.caseInsensitive]
    )

    private static func plainText(_ line: Substring, isVTT: Bool) -> String {
        let utf8 = line.utf8
        let hasMarkup = utf8.contains(UInt8(ascii: "<")) || utf8.contains(UInt8(ascii: "{"))
        let hasEntity = isVTT && utf8.contains(UInt8(ascii: "&"))
        if !hasMarkup && !hasEntity {
            return String(trimHorizontalWhitespace(line))
        }
        var text = String(line)
        if hasMarkup {
            let range = NSRange(location: 0, length: (text as NSString).length)
            text = tagStripRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }
        if hasEntity {
            text = text.replacingOccurrences(of: "&nbsp;", with: "\u{A0}")
            for (character, entity) in entities.reversed() {
                text = text.replacingOccurrences(of: entity, with: character)
            }
        }
        return String(trimHorizontalWhitespace(text[...]))
    }
}

// MARK: - Timeline

public struct CaptionTimeline: Sendable, Equatable {
    /// In order of their start, without those that would never be visible.
    public let cues: [CaptionCue]

    /// `prefixMaxEnd[i]` is the maximum `endTime` across `cues[0...i]`, allowing
    /// `O(log N)` queries with exact last-start-wins semantics even when cues overlap.
    private let prefixMaxEnd: [TimeInterval]

    public static func == (lhs: CaptionTimeline, rhs: CaptionTimeline) -> Bool {
        lhs.cues == rhs.cues
    }

    public init(cues: [CaptionCue]) {
        let sorted = cues.filter(\.isShowable).sorted { $0.startTime < $1.startTime }
        self.cues = sorted
        var maxEnds = [TimeInterval](repeating: -.infinity, count: sorted.count)
        var runningMax = -TimeInterval.infinity
        for i in sorted.indices {
            if sorted[i].endTime > runningMax { runningMax = sorted[i].endTime }
            maxEnds[i] = runningMax
        }
        self.prefixMaxEnd = maxEnds
    }

    public var isEmpty: Bool { cues.isEmpty }

    /// Where cues overlap, the one that starts last is shown.
    public func activeCue(at time: TimeInterval) -> CaptionCue? {
        guard !cues.isEmpty, time.isFinite, cues[0].startTime <= time else { return nil }

        // Binary search for the largest index `lo` with `cues[lo].startTime <= time`.
        var lo = 0
        var hi = cues.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if cues[mid].startTime <= time {
                lo = mid
            } else {
                hi = mid - 1
            }
        }

        // Walk backward only while an earlier cue can still reach `time`.
        // For non-overlapping cues this executes at most 1 iteration (0 in gaps).
        var index = lo
        while index >= 0 && prefixMaxEnd[index] > time {
            if cues[index].endTime > time {
                return cues[index]
            }
            index -= 1
        }
        return nil
    }
}

// MARK: - Renderer

/// Where a caption was drawn, in Core Image's coordinates.
struct CaptionPlacement {
    let position: CaptionPosition
    let frame: CGRect
}

/// Draws captions, keeping recent ones so that they aren't drawn again for every frame.
public final class CaptionOverlayRenderer: @unchecked Sendable {
    public static let shared = CaptionOverlayRenderer()

    struct Badge {
        /// The caption with its lower left corner at the origin; its shadow reaches beyond that.
        let image: CIImage
        /// Without the shadow.
        let size: CGSize
        let lineCount: Int
    }

    private struct Key: Hashable {
        let text: String
        let size: CaptionSize
        let appearance: CaptionAppearance
        let canvasWidth: Int
        let canvasHeight: Int
    }

    static let maximumLineCount = 3
    private static let cacheLimit = 32
    private let cache = OSAllocatedUnfairLock<[Key: Badge]>(uncheckedState: [:])

    public init() {}

    var cachedBadgeCount: Int { cache.withLockUnchecked { $0.count } }

    /// The lower left corner of a caption, in Core Image's coordinates.
    public static func badgeOrigin(badgeSize: CGSize, canvasSize: CGSize, position: CaptionPosition) -> CGPoint {
        let margin = verticalMargin(canvasSize: canvasSize)
        let y: CGFloat = switch position {
        case .bottom: margin
        case .top: canvasSize.height - margin - badgeSize.height
        }
        return CGPoint(
            x: max(0, (canvasSize.width - badgeSize.width) / 2),
            y: max(0, min(y, canvasSize.height - badgeSize.height))
        )
    }

    private static func verticalMargin(canvasSize: CGSize) -> CGFloat {
        max(20, canvasSize.height * 0.065)
    }

    func draw(
        _ text: String, style: CaptionStyle, over background: CIImage, canvasSize: CGSize
    ) -> (image: CIImage, placement: CaptionPlacement)? {
        guard let badge = badge(text: text, style: style, canvasSize: canvasSize) else { return nil }
        let origin = Self.badgeOrigin(badgeSize: badge.size, canvasSize: canvasSize, position: style.position)
        // Whole pixels keep the text sharp.
        let frame = CGRect(origin: CGPoint(x: origin.x.rounded(), y: origin.y.rounded()), size: badge.size)
        let image = badge.image
            .transformed(by: CGAffineTransform(translationX: frame.minX, y: frame.minY))
            .composited(over: background)
            .cropped(to: CGRect(origin: .zero, size: canvasSize))
        return (image, CaptionPlacement(position: style.position, frame: frame))
    }

    func badge(text: String, style: CaptionStyle, canvasSize: CGSize) -> Badge? {
        let key = Key(
            text: text, size: style.size, appearance: style.appearance,
            canvasWidth: Int(canvasSize.width.rounded()), canvasHeight: Int(canvasSize.height.rounded())
        )
        if let cached = cache.withLockUnchecked({ $0[key] }) { return cached }
        guard let badge = Self.makeBadge(text: text, style: style, canvasSize: canvasSize) else { return nil }
        cache.withLockUnchecked { cache in
            // Simple cap: clears when full; evict oldest if redrawing ever shows up in a profile.
            if cache.count >= Self.cacheLimit { cache.removeAll() }
            cache[key] = badge
        }
        return badge
    }

    // MARK: - Drawing

    private static func makeBadge(text: String, style: CaptionStyle, canvasSize: CGSize) -> Badge? {
        let paragraphs = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let available = CGSize(
            width: canvasSize.width * 0.84, height: canvasSize.height - 2 * verticalMargin(canvasSize: canvasSize)
        )
        guard !paragraphs.isEmpty, available.width > 0, available.height > 0 else { return nil }

        let colors = Colors(style.appearance)
        let fullSize = min(96, max(14, min(canvasSize.width, canvasSize.height) * style.size.fontFraction))
        let layout = makeLayout(
            paragraphs, fullFontSize: fullSize, color: colors.text, availableWidth: available.width,
            padding: style.appearance == .outline ? CGSize(width: 0.2, height: 0.1) : CGSize(width: 0.7, height: 0.35)
        )
        let (lines, fontSize, size) = (layout.lines, layout.fontSize, layout.size)

        let blur = fontSize * 0.4
        let drop = fontSize * 0.12
        let inset = (blur + drop).rounded(.up) + 1
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil,
            width: Int(size.width + 2 * inset),
            height: Int(size.height + 2 * inset),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.translateBy(x: inset, y: inset)

        if let fill = colors.fill, let border = colors.border {
            KeystrokeOverlayRenderer.drawPanel(
                in: context, size: size, radius: min(size.height * 0.32, fontSize * 0.6),
                fill: fill, border: border, borderWidth: max(1, (fontSize * 0.03).rounded()),
                shadowBlur: blur, shadowDrop: drop, shadowInset: inset
            )
        } else {
            // The outline goes below the letters, so that it only shows around them.
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -drop), blur: blur, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.6)
            )
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            context.setLineJoin(.round)
            draw(lines.map(\.outline), fontSize: fontSize, size: size, in: context)
            context.endTransparencyLayer()
            context.restoreGState()
        }
        draw(lines.map(\.fill), fontSize: fontSize, size: size, in: context)

        guard let image = context.makeImage() else { return nil }
        // Only a tiny canvas has too little room even for the smallest font.
        let fit = min(1, canvasSize.width / size.width, available.height / size.height)
        return Badge(
            image: CIImage(cgImage: image)
                .transformed(by: CGAffineTransform(scaleX: fit, y: fit).translatedBy(x: -inset, y: -inset)),
            size: CGSize(width: size.width * fit, height: size.height * fit),
            lineCount: lines.count
        )
    }

    private static let lineHeight: CGFloat = 1.3

    private static func draw(_ lines: [CTLine], fontSize: CGFloat, size: CGSize, in context: CGContext) {
        let font = makeFont(size: fontSize)
        let height = fontSize * lineHeight
        // The same for every line, whichever fonts its characters need.
        let baseline = (height - CTFontGetAscent(font) + CTFontGetDescent(font)) / 2
        let top = (size.height + CGFloat(lines.count) * height) / 2
        for (index, line) in lines.enumerated() {
            context.textPosition = CGPoint(
                x: (size.width - width(of: line)) / 2,
                y: top - CGFloat(index + 1) * height + baseline
            )
            CTLineDraw(line, context)
        }
    }

    // MARK: - Layout

    private struct Line {
        let fill: CTLine
        let outline: CTLine
    }

    private struct Layout {
        let lines: [Line]
        let fontSize: CGFloat
        let size: CGSize
    }

    /// Shrinks a long text a little to keep it within three lines, and shortens it if that isn't enough.
    /// - Parameter padding: Relative to the font size.
    private static func makeLayout(
        _ paragraphs: [String], fullFontSize: CGFloat, color: CGColor, availableWidth: CGFloat, padding: CGSize
    ) -> Layout {
        var fontSize = fullFontSize
        var texts: [String] = []
        for scale in [1, 0.85, 0.7] {
            fontSize = fullFontSize * scale
            let lineWidth = max(fontSize, availableWidth - 2 * padding.width * fontSize)
            texts = paragraphs.flatMap { wrap($0, fontSize: fontSize, width: lineWidth) }
            if texts.count <= maximumLineCount { break }
        }
        let lineWidth = max(fontSize, availableWidth - 2 * padding.width * fontSize)
        let last = maximumLineCount - 1
        if texts.count > maximumLineCount {
            texts = texts[..<last] + [texts[last...].joined(separator: " ")]
        }
        let lines = texts.enumerated().map { index, text in
            let fill = makeLine(text, fontSize: fontSize, color: color)
            let outline = makeLine(text, fontSize: fontSize, color: color, outlined: true)
            guard index == last else { return Line(fill: fill, outline: outline) }
            return Line(
                fill: truncate(fill, to: lineWidth, token: makeLine("…", fontSize: fontSize, color: color)),
                outline: truncate(
                    outline, to: lineWidth, token: makeLine("…", fontSize: fontSize, color: color, outlined: true)
                )
            )
        }

        // Even, so that a centred caption starts on a whole pixel of an even canvas.
        let textWidth = lines.map { width(of: $0.fill) }.max() ?? 0
        let textHeight = CGFloat(lines.count) * fontSize * lineHeight
        return Layout(lines: lines, fontSize: fontSize, size: CGSize(
            width: 2 * ((textWidth + 2 * padding.width * fontSize) / 2).rounded(.up),
            height: 2 * ((textHeight + 2 * padding.height * fontSize) / 2).rounded(.up)
        ))
    }

    private static func wrap(_ text: String, fontSize: CGFloat, width: CGFloat) -> [String] {
        let string = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): makeFont(size: fontSize),
        ])
        let typesetter = CTTypesetterCreateWithAttributedString(string)
        var lines: [String] = []
        var start = 0
        while start < string.length {
            let length = max(1, CTTypesetterSuggestLineBreak(typesetter, start, Double(width)))
            let range = NSRange(location: start, length: min(length, string.length - start))
            lines.append((string.string as NSString).substring(with: range).trimmingCharacters(in: .whitespaces))
            start += length
        }
        return lines
    }

    private static func truncate(_ line: CTLine, to width: CGFloat, token: CTLine) -> CTLine {
        CTLineCreateTruncatedLine(line, Double(width), .end, token) ?? line
    }

    private static func makeFont(size: CGFloat) -> CTFont {
        CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
    }

    private static func makeLine(_ text: String, fontSize: CGFloat, color: CGColor, outlined: Bool = false) -> CTLine {
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): makeFont(size: fontSize),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        if outlined {
            // A percentage of the font size, half of which the letters cover.
            attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = 16
            attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] =
                CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        }
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    private static func width(of line: CTLine) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private struct Colors {
        /// Without one, the text is outlined instead.
        let fill: CGColor?
        let border: CGColor?
        let text: CGColor

        init(_ appearance: CaptionAppearance) {
            func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat) -> CGColor {
                CGColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: alpha)
            }
            switch appearance {
            case .pill:
                fill = color(16, 16, 20, 0.80)
                border = color(255, 255, 255, 0.16)
                text = color(255, 255, 255, 1)
            case .outline:
                fill = nil
                border = nil
                text = color(255, 255, 255, 1)
            case .light:
                fill = color(248, 248, 250, 0.90)
                border = color(190, 190, 198, 0.9)
                text = color(28, 28, 32, 1)
            }
        }
    }
}
