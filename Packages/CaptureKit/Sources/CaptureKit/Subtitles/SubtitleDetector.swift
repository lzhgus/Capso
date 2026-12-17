import Foundation

/// Compare only with the last visible line. A blank reading may be a fade or
/// a missed OCR sample. The same line can appear again after another speaker.
public struct SubtitleDetector: Sendable {
    private var previous: String

    public init(previous: String) {
        self.previous = Self.key(previous)
    }

    public mutating func accepts(_ text: String) -> Bool {
        let key = Self.key(text)
        guard !key.isEmpty, key != previous else { return false }
        previous = key
        return true
    }

    private static func key(_ text: String) -> String {
        text.folding(options: [.widthInsensitive, .caseInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }
}
