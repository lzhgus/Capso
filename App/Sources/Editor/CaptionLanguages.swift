import Foundation
import Speech

/// A choice belongs to this Mac, not to a recording project.
struct CaptionLanguages {
    private static let key = "captionLanguage"
    enum Engine: Sendable { case transcriber, legacy }

    // Keep recognition tied to the same capability check that populated the menu.
    let engine: Engine
    let preferred: [Locale]
    let other: [Locale]
    private(set) var selected: Locale?
    private let names: [Locale: String]

    static func available() async throws -> Self {
        var transcriberLocales: [Locale]?
        if #available(macOS 26, *), SpeechTranscriber.isAvailable {
            transcriberLocales = await SpeechTranscriber.supportedLocales
        }
        return try available(transcriberLocales: transcriberLocales)
    }

    static func available(
        transcriberLocales: [Locale]?, legacyLocales: () -> [Locale] = { Array(SFSpeechRecognizer.supportedLocales()) }
    ) throws -> Self {
        let languages = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"]
        let preferences = languages as? [String] ?? Locale.preferredLanguages
        if let transcriberLocales, !transcriberLocales.isEmpty {
            return Self(supported: transcriberLocales, preferences: preferences, engine: .transcriber)
        }
        let legacy = legacyLocales()
        guard !legacy.isEmpty else { throw SpeechCaptionError.unavailable }
        return Self(supported: legacy, preferences: preferences, engine: .legacy)
    }

    init(supported: [Locale], preferences: [String], engine: Engine = .legacy, defaults: UserDefaults = .standard) {
        self.engine = engine
        let sorted = supported.sorted { $0.identifier < $1.identifier }
        var matches: [Locale] = []
        for preference in preferences {
            if let match = Self.match(preference, in: sorted), !matches.contains(match) {
                matches.append(match)
            }
        }
        let grouped = Dictionary(grouping: sorted, by: Self.name)
        let labels = sorted.reduce(into: [Locale: String]()) { labels, locale in
            let name = Self.name(locale)
            if grouped[name]?.count != 1, let region = locale.region?.identifier {
                labels[locale] = name + " (" + region + ")"
            } else {
                labels[locale] = name
            }
        }
        names = labels
        preferred = matches
        other = sorted.filter { !matches.contains($0) }.sorted {
            labels[$0, default: ""].localizedStandardCompare(labels[$1, default: ""]) == .orderedAscending
        }
        let saved = defaults.string(forKey: Self.key)
        selected = sorted.first { $0.identifier(.bcp47) == saved } ?? matches.first
    }

    mutating func select(_ locale: Locale, defaults: UserDefaults = .standard) {
        guard preferred.contains(locale) || other.contains(locale) else { return }
        selected = locale
        defaults.set(locale.identifier(.bcp47), forKey: Self.key)
    }

    func label(for locale: Locale) -> String {
        names[locale] ?? Self.name(locale)
    }

    static func name(_ locale: Locale) -> String {
        guard let code = locale.language.languageCode?.identifier else { return locale.identifier }
        if code == "zh" {
            let script = Locale.Language(identifier: locale.language.maximalIdentifier).script
            return script?.identifier == "Hant" ? "繁體中文" : "简体中文"
        }
        return locale.localizedString(forLanguageCode: code) ?? locale.identifier
    }

    private static func match(_ identifier: String, in supported: [Locale]) -> Locale? {
        let requested = Locale.Language(identifier: identifier)
        // Expand likely subtags to match e.g. zh-Hans-CN to zh_CN, never zh_TW.
        if let exact = supported.first(where: { $0.language.isEquivalent(to: requested) }) {
            return exact
        }
        guard let code = requested.languageCode?.identifier else { return nil }
        let script = Locale.Language(identifier: requested.maximalIdentifier).script
        let candidates = supported.filter {
            $0.language.languageCode == requested.languageCode &&
                Locale.Language(identifier: $0.language.maximalIdentifier).script == script
        }
        let typical = Locale.Language(identifier: code)
        return candidates.first { $0.language.isEquivalent(to: typical) } ?? candidates.first
    }
}
