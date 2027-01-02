import Foundation
import NaturalLanguage

public struct TranslationDirection: Equatable, Sendable {
    public let source: String?
    public let target: String
    public var isSameLanguage: Bool { source == target }

    /// Pass nil for the second language after a manual target selection.
    public init(text: String, target: String, second: String?) {
        source = Self.detectLanguage(in: text, target: target)
        self.target = source == target ? second ?? target : target
    }

    static func detectLanguage(in text: String, target: String? = nil) -> String? {
        let stripped = text.contains(".") || text.contains("://") ? text.replacingOccurrences(
            of: #"(?i)(?:https?://|www\.|(?<![a-z0-9-])(?:[a-z0-9-]+\.)+[a-z]{2,}\b)[^\s，。！？、]*"#,
            with: " ", options: .regularExpression
        ) : text
        var han = ""
        var other = ""
        var words = 0
        var letters = 0
        var inWord = false
        var wordsBeforeHan = 0
        var wordsAtLastHan = 0
        for scalar in stripped.unicodeScalars {
            guard scalar.properties.isAlphabetic else {
                inWord = false
                continue
            }
            switch scalar.value {
            case 0x3041...0x309F, 0x30A1...0x30FF, 0xFF66...0xFF9F:
                return "ja"
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF:
                if han.isEmpty { wordsBeforeHan = words }
                wordsAtLastHan = words
                han.unicodeScalars.append(scalar)
                inWord = false
            default:
                if !inWord {
                    // Keep a neutral slot for an embedded label. Joining the
                    // words on either side invents a different phrase.
                    if words > 0 { other += wordsAtLastHan == words ? " X " : " " }
                    words += 1
                    inWord = true
                }
                letters += 1
                other.unicodeScalars.append(scalar)
            }
        }
        let count = han.unicodeScalars.count
        guard count + words > 0 else { return nil }
        if count == 1 && letters == 1 { return nil }

        // Compare Han characters with words, not the length of identifiers.
        // When foreign words frame one or more labels, allow two characters
        // per word. A short trailing label can also follow a single command.
        let startsWithWord = wordsBeforeHan > 0
        let embeddedLabels = startsWithWord && wordsBeforeHan < words && count <= words * 2
        let trailingLabel = startsWithWord && wordsBeforeHan == words && count <= 2
        let inlineComment = startsWithWord && wordsBeforeHan == words && stripped.contains("//")
        if count >= words && !trailingLabel && !inlineComment && !embeddedLabels {
            return chineseScript(han, target: target)
        }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(other)
        guard let language = recognizer.dominantLanguage,
              language != .undetermined else { return nil }
        // For a few letters the top guess can be almost arbitrary. Require
        // a majority before reversing direction for short tokens like "PDF".
        if letters <= 3, (recognizer.languageHypotheses(withMaximum: 1)[language] ?? 0) < 0.5 {
            return nil
        }
        return language == .portuguese ? "pt-BR" : language.rawValue
    }

    private static func chineseScript(_ han: String, target: String?) -> String {
        // Test the target script first. If conversion leaves the text alone,
        // both shared characters and that script should use the second language.
        let preferTraditional = target == "zh-Hant"
        let preferred = preferTraditional ? "zh-Hant" : "zh-Hans"
        let alternate = preferTraditional ? "zh-Hans" : "zh-Hant"
        let transform = StringTransform(preferTraditional ? "Hans-Hant" : "Hant-Hans")
        if han.applyingTransform(transform, reverse: false) == han { return preferred }
        if han.applyingTransform(transform, reverse: true) == han { return alternate }

        // Both conversions changed the text, so let the recognizer choose
        // the dominant script in a mixture of simplified and traditional.
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.simplifiedChinese, .traditionalChinese]
        recognizer.processString(han)
        return recognizer.dominantLanguage?.rawValue ?? preferred
    }
}
