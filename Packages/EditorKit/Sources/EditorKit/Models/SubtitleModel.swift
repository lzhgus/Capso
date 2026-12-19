// Packages/EditorKit/Sources/EditorKit/Models/SubtitleModel.swift

import Foundation

/// A single word-level speech recognition token with source-video timestamps.
public struct TranscriptWord: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: UUID
    public var text: String
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var confidence: Float

    public init(
        id: UUID = UUID(),
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval,
        confidence: Float = 1.0
    ) {
        self.id = id
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.confidence = confidence
    }

    public var duration: TimeInterval {
        max(0, endTime - startTime)
    }
}

/// A timed subtitle cue supporting optional bilingual secondary text and word-level timing.
public struct SubtitleCue: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var primaryText: String
    public var secondaryText: String?
    public var words: [TranscriptWord]

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        primaryText: String,
        secondaryText: String? = nil,
        words: [TranscriptWord] = []
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.primaryText = primaryText
        self.secondaryText = secondaryText
        self.words = words
    }

    public var duration: TimeInterval {
        max(0, endTime - startTime)
    }

    public func contains(_ time: TimeInterval) -> Bool {
        time >= startTime && time <= endTime
    }
}

/// Vertical anchor position for rendered subtitles.
public enum SubtitlePosition: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    case top
    case center
    case bottom
}

/// Typography, color, stroke, and backdrop styling for burned-in and previewed subtitles.
public struct SubtitleStyle: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var showBilingual: Bool
    public var fontName: String
    public var fontSize: Double
    public var secondaryFontScale: Double
    public var textColor: CodableColor
    public var secondaryTextColor: CodableColor
    public var strokeColor: CodableColor
    public var strokeWidth: Double
    public var backgroundEnabled: Bool
    public var backgroundColor: CodableColor
    public var backgroundCornerRadius: Double
    public var shadowEnabled: Bool
    public var position: SubtitlePosition
    public var verticalMarginRatio: Double
    public var maxWidthRatio: Double

    public init(
        enabled: Bool = true,
        showBilingual: Bool = false,
        fontName: String = "SF Pro Display",
        fontSize: Double = 36.0,
        secondaryFontScale: Double = 0.78,
        textColor: CodableColor = .white,
        secondaryTextColor: CodableColor = CodableColor(red: 0.92, green: 0.92, blue: 0.92, alpha: 0.95),
        strokeColor: CodableColor = .black,
        strokeWidth: Double = 2.0,
        backgroundEnabled: Bool = true,
        backgroundColor: CodableColor = CodableColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.65),
        backgroundCornerRadius: Double = 10.0,
        shadowEnabled: Bool = true,
        position: SubtitlePosition = .bottom,
        verticalMarginRatio: Double = 0.06,
        maxWidthRatio: Double = 0.84
    ) {
        self.enabled = enabled
        self.showBilingual = showBilingual
        self.fontName = fontName
        self.fontSize = fontSize
        self.secondaryFontScale = secondaryFontScale
        self.textColor = textColor
        self.secondaryTextColor = secondaryTextColor
        self.strokeColor = strokeColor
        self.strokeWidth = strokeWidth
        self.backgroundEnabled = backgroundEnabled
        self.backgroundColor = backgroundColor
        self.backgroundCornerRadius = backgroundCornerRadius
        self.shadowEnabled = shadowEnabled
        self.position = position
        self.verticalMarginRatio = verticalMarginRatio
        self.maxWidthRatio = maxWidthRatio
    }

    public static let `default` = SubtitleStyle()
}
