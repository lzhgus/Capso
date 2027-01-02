import Foundation
import NaturalLanguage

public struct TranslationDirection: Equatable, Sendable {
    public let source: String?
    public let target: String
    public var isSameLanguage: Bool { source == target }

    /// Pass nil for the second language after a manual target selection.
    public init(text: String, target: String, second: String?) {
        source = Self.detectLanguage(in: text)
        self.target = source == target ? second ?? target : target
    }

    static func detectLanguage(in text: String) -> String? {
        let stripped = text.replacingOccurrences(
            of: #"(?i)(?:https?://|www\.|(?<![a-z0-9-])(?:[a-z0-9-]+\.)+[a-z]{2,}\b)[^\s，。！？、]*"#,
            with: " ", options: .regularExpression
        )
        var han = ""
        var other = ""
        for scalar in stripped.unicodeScalars {
            guard scalar.properties.isAlphabetic else {
                if other.last != " " { other.append(" ") }
                continue
            }
            switch scalar.value {
            case 0x3041...0x309F, 0x30A1...0x30FF, 0xFF66...0xFF9F:
                return "ja"
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF:
                han.unicodeScalars.append(scalar)
            default:
                other.unicodeScalars.append(scalar)
            }
        }
        let otherCount = other.unicodeScalars.count { $0.properties.isAlphabetic }
        let hanCount = han.unicodeScalars.count
        guard hanCount != otherCount else { return nil }

        let recognizer = NLLanguageRecognizer()
        if hanCount > otherCount {
            recognizer.languageConstraints = [.simplifiedChinese, .traditionalChinese]
            recognizer.processString(han)
            return recognizer.dominantLanguage?.rawValue
        }
        recognizer.processString(other.trimmingCharacters(in: .whitespaces))
        guard let language = recognizer.dominantLanguage,
              language != .undetermined else { return nil }
        // For a few letters the top guess can be almost arbitrary. Require
        // a majority before reversing direction for short tokens like "PDF".
        if otherCount <= 3, (recognizer.languageHypotheses(withMaximum: 1)[language] ?? 0) < 0.5 {
            return nil
        }
        return language == .portuguese ? "pt-BR" : language.rawValue
    }
}
