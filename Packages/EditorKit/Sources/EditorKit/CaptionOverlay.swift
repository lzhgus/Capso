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
    /// Immutable evidence of speech when no transcript words can be aligned.
    public let recognizedText: String?

    public init(id: UUID = UUID(), startTime: TimeInterval, endTime: TimeInterval, text: String,
                recognizedText: String? = nil) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.recognizedText = recognizedText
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
        let content = content
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let isVTT = content.hasPrefix("WEBVTT")
        let lines = content.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }

        var cues: [CaptionCue] = []
        var index = 0
        while index < lines.count {
            guard let (start, end) = timing(lines[index]) else {
                index += 1
                continue
            }
            index += 1
            var text: [String] = []
            while index < lines.count, !lines[index].isEmpty, timing(lines[index]) == nil {
                text.append(lines[index])
                index += 1
            }
            // Without a blank line in between, the next cue's number ends up in this one's text.
            if index < lines.count, !lines[index].isEmpty, let last = text.last, last.allSatisfy(isDigit) {
                text.removeLast()
            }
            let cue = CaptionCue(
                startTime: start, endTime: end,
                text: text.map { plainText($0, isVTT: isVTT) }.filter { !$0.isEmpty }.joined(separator: "\n")
            )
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

    /// Reads `start --> end`, ignoring any settings behind it.
    private static func timing(_ line: String) -> (start: TimeInterval, end: TimeInterval)? {
        guard let arrow = line.range(of: "-->"),
              let start = seconds(line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)),
              let endField = line[arrow.upperBound...].split(whereSeparator: \.isWhitespace).first,
              let end = seconds(String(endField)) else { return nil }
        return (start, end)
    }

    /// Reads `HH:MM:SS,mmm`, with either decimal separator and optional hours.
    private static func seconds(_ timestamp: String) -> TimeInterval? {
        let fields = timestamp.replacingOccurrences(of: ",", with: ".").components(separatedBy: ":")
        guard (2...3).contains(fields.count),
              fields.dropLast().allSatisfy({ (1...4).contains($0.count) && $0.allSatisfy(isDigit) }),
              let last = fields.last, last.first.map(isDigit) == true,
              last.allSatisfy({ isDigit($0) || $0 == "." }), let seconds = Double(last), seconds < 60
        else { return nil }
        let values = fields.dropLast().compactMap(Double.init)
        guard let minutes = values.last, minutes < 60 || values.count == 1 else { return nil }
        let hours = values.count == 2 ? values[0] : 0
        return hours * 3600 + minutes * 60 + seconds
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

    private static func plainText(_ line: String, isVTT: Bool) -> String {
        var text = line.replacingOccurrences(
            // Known tags only, as `<` may just as well be part of the text. The rest are WebVTT's
            // karaoke times and the positioning codes some SubRip files have.
            of: #"</?(?:i|b|u|s|em|strong|font|span|c|v|lang|ruby|rt|br)(?:[\s./][^<>]*)?>|<[\d:.]+>|\{\\[^}]*\}"#,
            with: "", options: [.regularExpression, .caseInsensitive]
        )
        if isVTT {
            text = text.replacingOccurrences(of: "&nbsp;", with: "\u{A0}")
            for (character, entity) in entities.reversed() {
                text = text.replacingOccurrences(of: entity, with: character)
            }
        }
        return text.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Timeline

public struct CaptionTimeline: Sendable, Equatable {
    /// In order of their start, without those that would never be visible.
    public let cues: [CaptionCue]

    public init(cues: [CaptionCue]) {
        self.cues = cues.filter(\.isShowable).sorted { $0.startTime < $1.startTime }
    }

    public var isEmpty: Bool { cues.isEmpty }

    /// Where cues overlap, the one that starts last is shown.
    public func activeCue(at time: TimeInterval) -> CaptionCue? {
        cues.last { $0.startTime <= time && time < $0.endTime }
    }
}

// MARK: - Caption edits

/// A source-timed rendering snapshot. Character offsets always refer to the
/// original cue, so the editor can show what was removed without rewriting it.
public struct CaptionVisibility: Sendable {
    public struct Change: Sendable {
        public let removedCharacters: IndexSet
        public let needsReview: Bool
    }

    public let timeline: CaptionTimeline
    public private(set) var changes: [UUID: Change] = [:]

    /// Both inputs are merged source ranges. Cuts apply to all captions.
    /// Mutes require aligned words or a close match to the recognized cue.
    init(cues: [CaptionCue], transcript: Transcript? = nil, cuts: [TrimRegion] = [], hiddenSpeech: [TrimRegion] = []) {
        guard !hiddenSpeech.isEmpty else {
            timeline = CaptionTimeline(cues: cues)
            return
        }
        let deleted = transcript?.deletedWords(in: hiddenSpeech) ?? []
        var visible: [CaptionCue] = []
        for var cue in cues where cue.isShowable {
            guard let firstHidden = hiddenSpeech.firstIndex(where: { $0.endTime > cue.startTime }),
                  hiddenSpeech[firstHidden].startTime < cue.endTime else {
                visible.append(cue)
                continue
            }
            let firstCut = cuts.firstIndex { $0.endTime > cue.startTime && $0.startTime < cue.endTime }
            let hidden = hiddenSpeech[firstHidden]
            let fullyHidden = hidden.startTime <= cue.startTime && hidden.endTime >= cue.endTime
            if let firstCut, cuts[firstCut].startTime <= cue.startTime, cuts[firstCut].endTime >= cue.endTime {
                changes[cue.id] = Change(removedCharacters: IndexSet(integersIn: 0..<cue.text.count), needsReview: false)
                continue
            }
            let characters = Array(cue.text)
            let aligned = transcript.flatMap { Self.align(characters, cue: cue, transcript: $0) }
            let removed: IndexSet
            let followsSpeech = aligned != nil || Self.matchesRecognition(cue, characters)
            if fullyHidden && followsSpeech {
                changes[cue.id] = Change(removedCharacters: IndexSet(integersIn: characters.indices), needsReview: false)
                continue
            }
            if let aligned {
                removed = IndexSet(aligned.indices.filter { deleted[aligned[$0]] })
            } else if followsSpeech {
                removed = Self.proportionalRemoval(characters, cue: cue, hidden: hiddenSpeech[firstHidden...])
            } else if let firstCut {
                removed = Self.proportionalRemoval(characters, cue: cue, hidden: cuts[firstCut...])
            } else {
                visible.append(cue)
                continue
            }
            if !removed.isEmpty || aligned == nil {
                changes[cue.id] = Change(removedCharacters: removed, needsReview: aligned == nil)
            }
            if !removed.isEmpty {
                cue.text = Self.cleaned(characters, removing: removed)
            }
            if cue.isShowable { visible.append(cue) }
        }
        timeline = CaptionTimeline(cues: visible)
    }

    static func align(_ edited: [Character], cue: CaptionCue, transcript: Transcript) -> [Int]? {
        let words = transcript.words(in: cue)
        var original: [Character] = []
        var owners: [Int] = []
        var previous: Int?
        for i in words where !transcript.texts[i].isEmpty {
            let word = transcript.texts[i]
            if let previous, !Transcript.separator(between: transcript.texts[previous], and: word).isEmpty {
                original.append(" ")
                owners.append(previous)
            }
            original.append(contentsOf: word)
            owners.append(contentsOf: repeatElement(i, count: original.count - owners.count))
            previous = i
        }
        guard !original.isEmpty else { return nil }
        if original == edited { return owners }
        guard let costs = alignmentCosts(original: original, edited: edited) else { return nil }
        // Substitutions keep their word, insertions follow the character on their left.
        let cols = edited.count + 1
        var i = original.count, j = edited.count
        var result = Array(repeating: owners[0], count: j)
        while j > 0 && i > 0 {
            let k = i * cols + j
            if costs[k] == costs[k - cols] + 1 {
                i -= 1
            } else {
                result[j - 1] = owners[i - 1]
                if costs[k] != costs[k - 1] + 1 { i -= 1 }
                j -= 1
            }
        }
        return result
    }

    private static func matchesRecognition(_ cue: CaptionCue, _ edited: [Character]) -> Bool {
        guard let original = cue.recognizedText, !original.isEmpty else { return false }
        return original == cue.text || alignmentCosts(original: Array(original), edited: edited) != nil
    }

    /// Bound the matrix for arbitrary imported text. Both sources of speech
    /// use the same case-insensitive distance and accept up to half changed.
    private static func alignmentCosts(original: [Character], edited: [Character]) -> [Int]? {
        let rows = original.count + 1, cols = edited.count + 1
        guard rows <= 65_536 / cols else { return nil }
        var costs = Array(repeating: 0, count: rows * cols)
        for j in edited.indices { costs[j + 1] = j + 1 }
        for i in original.indices {
            costs[(i + 1) * cols] = i + 1
            for j in edited.indices {
                let k = (i + 1) * cols + j + 1
                let substitution = original[i] == edited[j] || original[i].lowercased() == edited[j].lowercased() ? 0 : 1
                costs[k] = min(costs[k - 1] + 1, costs[k - cols] + 1, costs[k - cols - 1] + substitution)
            }
        }
        return costs[rows * cols - 1] * 2 <= max(original.count, edited.count) ? costs : nil
    }

    /// With no usable word alignment, give each whole word (CJK character)
    /// an equal share of the cue, including its trailing punctuation.
    private static func proportionalRemoval(
        _ text: [Character], cue: CaptionCue, hidden: ArraySlice<TrimRegion>
    ) -> IndexSet {
        var units: [Range<Int>] = []
        var startsWord = true
        for (i, character) in text.enumerated() {
            if character.isWhitespace {
                startsWord = true
                continue
            }
            let cjk = character.unicodeScalars.contains { $0.properties.isIdeographic || (0x3040...0x30ff).contains($0.value) }
            if units.isEmpty || cjk || (startsWord && !character.isPunctuation) {
                units.append(i..<(i + 1))
            } else {
                units[units.count - 1] = units[units.count - 1].lowerBound..<(i + 1)
            }
            startsWord = cjk
        }
        var result = IndexSet()
        let step = cue.duration / Double(units.count)
        for (i, unit) in units.enumerated() {
            let start = cue.startTime + Double(i) * step
            if TrimRegion.isDeleted(start: start, end: start + step, in: hidden) {
                result.insert(integersIn: unit)
            }
        }
        return result
    }

    private static func cleaned(_ text: [Character], removing removed: IndexSet) -> String {
        var result = ""
        var space: Character?
        for (i, character) in text.enumerated() where !removed.contains(i) {
            if character.isWhitespace {
                if !result.isEmpty { space = character }
                continue
            }
            if ",.!?;:，。！？、；：…".contains(character) {
                if result.isEmpty { continue }
            } else if let space {
                result.append(space)
            }
            space = nil
            result.append(character)
        }
        return result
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
